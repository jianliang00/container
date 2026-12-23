//===----------------------------------------------------------------------===//
// Copyright © 2026 Apple Inc. and the container project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerCRI
import ContainerKit
import ContainerResource
import ContainerVersion
import ContainerizationError
import Darwin
import Foundation
import GRPC
import Synchronization

public struct CRIShimRuntimeVersionInfo: Equatable, Sendable {
    public var runtimeName: String
    public var runtimeVersion: String
    public var runtimeAPIVersion: String

    public init(
        runtimeName: String = "container-macos",
        runtimeVersion: String = ReleaseVersion.version(),
        runtimeAPIVersion: String = CRIProtocol.runtimeImplementationAPIVersion
    ) {
        self.runtimeName = runtimeName
        self.runtimeVersion = runtimeVersion
        self.runtimeAPIVersion = runtimeAPIVersion
    }
}

private let criShimPodSandboxStopOptions = ContainerStopOptions(timeoutInSeconds: 0, signal: SIGKILL)
private let criShimLifecycleConfirmationAttempts = 3
private let criShimLifecycleConfirmationInterval = Duration.milliseconds(100)

private actor CRIShimLifecycleCoordinator {
    private var lockedKeys: Set<String> = []
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func acquire(_ key: String) async {
        guard lockedKeys.contains(key) else {
            lockedKeys.insert(key)
            return
        }
        await withCheckedContinuation { continuation in
            waiters[key, default: []].append(continuation)
        }
    }

    static func sandboxKey(_ id: String) -> String { "sandbox:\(id.trimmed)" }
    static func containerKey(_ id: String) -> String { "container:\(id.trimmed)" }

    /// Lists can report the last committed state while a lifecycle transition owns the object.
    /// Reserve every key together so observation never queues behind a VM boot with a partial lock.
    func listedMetadata<Metadata: Sendable>(
        for keys: String...,
        read: @Sendable () async throws -> Metadata?,
        reconcile: @Sendable (Metadata) async throws -> Metadata?
    ) async rethrows -> Metadata? {
        guard lockedKeys.isDisjoint(with: keys) else { return try await read() }
        lockedKeys.formUnion(keys)
        defer {
            for key in keys { release(key) }
        }
        guard let current = try await read() else { return nil }
        return try await reconcile(current)
    }

    func release(_ key: String) {
        guard var queuedWaiters = waiters[key], !queuedWaiters.isEmpty else {
            lockedKeys.remove(key)
            waiters.removeValue(forKey: key)
            return
        }
        let next = queuedWaiters.removeFirst()
        if queuedWaiters.isEmpty {
            waiters.removeValue(forKey: key)
        } else {
            waiters[key] = queuedWaiters
        }
        next.resume()
    }
}

private enum CRIShimWorkloadObservation {
    case snapshot(WorkloadSnapshot)
    case missing
}

private enum CRIShimStoppedWorkloadObservation {
    case snapshot(WorkloadSnapshot)
    case missing
}

private enum CRIShimSandboxObservation {
    case snapshot(SandboxSnapshot)
    case missing
}

public enum CRIShimPodAnnotation {
    public static let sandboxImage = "container-macos.io/sandbox-image"
}

public final class CRIShimRuntimeServiceProvider: Runtime_V1_RuntimeServiceAsyncProvider, @unchecked Sendable {
    public var versionInfo: CRIShimRuntimeVersionInfo
    public var config: CRIShimConfig
    private let metadataStore: CRIShimMetadataStore
    private let readinessChecker: any CRIShimReadinessChecking
    private let runtimeManager: any CRIShimRuntimeManaging
    private let imageManager: any CRIShimImageManaging
    private let cniManager: any CRIShimCNIManaging
    private let logManager: any CRIShimLogManaging
    private let podNetworkStateStore: PodNetworkStateStore
    private let vmnetRecoveryController: CRIShimVMNetRecoveryController
    private let streamingServer: CRIShimStreamingServer?
    private let handlerLogger: CRIShimGRPCHandlerLogger
    private let lifecycleCoordinator = CRIShimLifecycleCoordinator()
    private let listedStoppedSandboxes = Mutex<Set<CRIShimSandboxMetadata>>([])
    private let imageGCProtection: CRIShimImageGCProtection
    private let provider: (any CRIShimRuntimeProvider)?

    private func provider(for handler: String) -> (any CRIShimRuntimeProvider)? {
        provider?.handler == handler ? provider : nil
    }
    let sandboxImagePulls = CRIShimSandboxImagePulls()

    public init(
        config: CRIShimConfig,
        metadataStore: CRIShimMetadataStore,
        versionInfo: CRIShimRuntimeVersionInfo = CRIShimRuntimeVersionInfo(),
        readinessChecker: any CRIShimReadinessChecking = ContainerKitCRIShimReadinessChecker(),
        runtimeManager: any CRIShimRuntimeManaging = ContainerKitCRIShimRuntimeManager(),
        imageManager: any CRIShimImageManaging = ContainerKitCRIShimImageManager(),
        cniManager: any CRIShimCNIManaging = ProcessCRIShimCNIManager(),
        logManager: (any CRIShimLogManaging)? = nil,
        podNetworkStateStore: PodNetworkStateStore = PodNetworkStateStore(),
        vmnetRecoveryController: CRIShimVMNetRecoveryController? = nil,
        streamingServer: CRIShimStreamingServer? = nil,
        handlerLogger: CRIShimGRPCHandlerLogger = .runtimeService(),
        imageGCProtection: CRIShimImageGCProtection? = nil,
        provider: (any CRIShimRuntimeProvider)? = nil
    ) {
        self.config = config
        self.versionInfo = versionInfo
        self.provider = provider
        self.metadataStore = metadataStore
        self.imageGCProtection = imageGCProtection ?? CRIShimImageGCProtection(config: config, metadataStore: metadataStore, runtimeManager: runtimeManager)
        self.readinessChecker = readinessChecker
        self.runtimeManager = runtimeManager
        self.imageManager = imageManager
        self.cniManager = cniManager
        self.podNetworkStateStore = podNetworkStateStore
        self.vmnetRecoveryController =
            vmnetRecoveryController
            ?? CRIShimVMNetRecoveryController(
                config: config,
                admissionRejectionRecorder: VMNetRecoveryAdmissionRejectionJournal()
            )
        self.logManager =
            logManager
            ?? CRIShimLogManager(
                stateDirectoryURL: URL(fileURLWithPath: config.normalizedStateDirectory)
            )
        self.streamingServer = streamingServer
        self.handlerLogger = handlerLogger
    }

    public func version(
        request: Runtime_V1_VersionRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_VersionResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.version.rawValue) {
            var response = Runtime_V1_VersionResponse()
            response.version =
                request.version.isEmpty ? CRIProtocol.kubeletRuntimeAPIVersion : request.version
            response.runtimeName = versionInfo.runtimeName
            response.runtimeVersion = versionInfo.runtimeVersion
            response.runtimeApiVersion = versionInfo.runtimeAPIVersion
            return response
        }
    }

    public func status(
        request: Runtime_V1_StatusRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_StatusResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.status.rawValue) {
            let snapshot = vmnetRecoveryController.apply(
                to: await readinessChecker.snapshot(config: config)
            )
            var response = Runtime_V1_StatusResponse()
            var status = Runtime_V1_RuntimeStatus()
            status.conditions = [
                makeRuntimeCondition(snapshot.runtime),
                makeRuntimeCondition(snapshot.network),
            ]
            response.status = status
            response.runtimeHandlers = runtimeHandlers(from: config, additional: provider?.handler)
            response.features = Runtime_V1_RuntimeFeatures()
            if request.verbose {
                response.info = snapshot.info
                response.info[CRIShimLocalDiskCapabilities.infoKey] = makeCRIStatusJSONString(
                    CRIShimLocalDiskCapabilities(enabled: config.machineState?.enabled == true && config.machineState?.localDiskEnabled == true)
                )
                response.info[CRIShimNativeASIFCapabilities.infoKey] = makeCRIStatusJSONString(
                    CRIShimNativeASIFCapabilities(policy: config.machineState)
                )
                response.info["container.macos.native-asif-image-base.v1"] = "true"
                let chain = CRIShimNativeASIFChainCapabilities(policy: config.machineState)
                response.info["container.macos.native-asif-chain.v1"] = makeCRIStatusJSONString(["enabled": chain.admissionEnabled])
                response.info[CRIShimNativeASIFChainCapabilities.infoKey] = makeCRIStatusJSONString(chain)
                response.info[CRIShimRestoreInfoKey.capabilities] = makeCRIStatusJSONString(
                    CRIShimRestoreCapabilities()
                )
                if let policy = config.machineState, policy.enabled == true,
                    let retention = try? CRIShimMachineStateRetentionSnapshot(policy: policy)
                {
                    response.info[CRIShimMachineStateRetentionSnapshot.infoKey] = makeCRIStatusJSONString(retention)
                }
            }
            return response
        }
    }

    public func runtimeConfig(
        request: Runtime_V1_RuntimeConfigRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RuntimeConfigResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.runtimeConfig.rawValue) {
            Runtime_V1_RuntimeConfigResponse()
        }
    }

    public func updateRuntimeConfig(
        request: Runtime_V1_UpdateRuntimeConfigRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_UpdateRuntimeConfigResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.updateRuntimeConfig.rawValue) {
            guard let podNetwork = config.podNetwork, podNetwork.enabled == true else {
                return Runtime_V1_UpdateRuntimeConfigResponse()
            }

            let configuredPodCIDRs = request.runtimeConfig.networkConfig.podCidr.trimmed
            guard !configuredPodCIDRs.isEmpty else {
                return Runtime_V1_UpdateRuntimeConfigResponse()
            }

            let podCIDRs: PodNetworkCIDRs
            do {
                podCIDRs = try canonicalPodNetworkCIDRs(
                    configuredPodCIDRs,
                    dualStackEnabled: podNetwork.dualStackEnabled
                )
            } catch {
                let requirement =
                    podNetwork.dualStackEnabled
                    ? "exactly one valid IPv4 CIDR and one valid IPv6 CIDR"
                    : "exactly one valid IPv4 CIDR"
                throw CRIShimError.invalidArgument("pod CIDRs must contain \(requirement)")
            }

            guard let networkName = podNetwork.networkName?.trimmed,
                !networkName.isEmpty,
                let runtimeStatePath = podNetwork.runtimeStatePath?.trimmed,
                !runtimeStatePath.isEmpty
            else {
                throw CRIShimError.internalError("pod network runtime state is not configured")
            }

            do {
                try await podNetworkStateStore.updateRuntimeState(
                    networkName: networkName,
                    podCIDRs: podCIDRs,
                    path: runtimeStatePath
                )
            } catch let error as PodNetworkStateError
                where error == .invalidIPv4PodCIDR
                || error == .invalidIPv6PodCIDR
                || error == .invalidPodCIDRList
            {
                let requirement =
                    podNetwork.dualStackEnabled
                    ? "exactly one valid IPv4 CIDR and one valid IPv6 CIDR"
                    : "exactly one valid IPv4 CIDR"
                throw CRIShimError.invalidArgument("pod CIDRs must contain \(requirement)")
            } catch {
                throw CRIShimError.internalError("failed to persist pod network runtime state")
            }
            return Runtime_V1_UpdateRuntimeConfigResponse()
        }
    }

    public func runPodSandbox(
        request: Runtime_V1_RunPodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RunPodSandboxResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.runPodSandbox.rawValue) {
            let admissionAttemptID = UUID()
            try vmnetRecoveryController.requireAdmission(
                gate: .beforeRequestValidation,
                attemptID: admissionAttemptID
            )
            try CRIShimUnsupportedFieldValidator.validate(request)

            if let provider = provider(for: request.runtimeHandler) {
                let resources = try CRIShimPodResourceRequest(annotations: request.config.annotations)
                return try await provider.run(request, resources: resources)
            }
            var handler = try config.resolveRuntimeHandler(request.runtimeHandler)
            // Validate before image pulls or any sandbox provisioning side effects.
            _ = try resolveCRIShimPodResources(annotations: request.config.annotations, defaults: handler.resources)
            handler.sandboxImage = try sandboxImageReference(request: request, handler: handler)
            let resolvedHandler = handler
            return try await imageGCProtection.withProtectedImage(handler.sandboxImage) {
                try await self.runProtectedPodSandbox(request: request, handler: resolvedHandler, admissionAttemptID: admissionAttemptID)
            }
        }
    }

    private func runProtectedPodSandbox(
        request: Runtime_V1_RunPodSandboxRequest, handler: ResolvedRuntimeHandler, admissionAttemptID: UUID
    ) async throws -> Runtime_V1_RunPodSandboxResponse {
        let proposedSandboxID = UUID().uuidString.lowercased()
        let sandboxImage = try await resolveSandboxImage(reference: handler.sandboxImage)
        try Task.checkCancellation()
        try validateCRIShimImage(
            sandboxImage,
            expectedRole: .sandbox,
            requestedReference: handler.sandboxImage
        )
        let networkMTUOverride = try await resolvePodNetworkMTUOverride(handler: handler)
        let machineState = try makeCRIShimMachineStateMapping(
            annotations: request.config.annotations,
            nodeConfig: config.machineState,
            imageParentCount: sandboxImage.nativeASIFParentCount
        )
        let provision = {
            // The pending record is visible before the runtime registers the sandbox.
            // Keep concurrent reconciliation from treating that gap as confirmed removal.
            try await self.withSandboxLifecycleLock(id: proposedSandboxID) {
                try await self.provisionPodSandbox(
                    request: request,
                    handler: handler,
                    sandboxImage: sandboxImage,
                    networkMTUOverride: networkMTUOverride,
                    machineState: machineState,
                    proposedSandboxID: proposedSandboxID,
                    admissionAttemptID: admissionAttemptID
                )
            }
        }
        guard let resolved = machineState.machineState else {
            return try await provision()
        }
        guard let policy = config.machineState else {
            throw CRIShimError.internalError("machine-state policy disappeared during admission")
        }
        return try await withLifecycleLock(key: "machine-state:\(resolved.persistenceID)") {
            let admissionLock = try CRIShimMachineStateLeaseStore.acquireAdmissionLock(
                policy: policy,
                persistenceID: resolved.persistenceID
            )
            defer { withExtendedLifetime(admissionLock) {} }
            return try await provision()
        }
    }

    private func provisionPodSandbox(
        request: Runtime_V1_RunPodSandboxRequest,
        handler: ResolvedRuntimeHandler,
        sandboxImage: CRIShimImageRecord,
        networkMTUOverride: UInt32?,
        machineState: CRIShimMachineStateMapping,
        proposedSandboxID: String,
        admissionAttemptID: UUID
    ) async throws -> Runtime_V1_RunPodSandboxResponse {
        var leaseAcquisition: CRIShimMachineStateLeaseAcquisition?
        if let resolved = machineState.machineState {
            guard let policy = config.machineState else {
                throw CRIShimError.internalError("machine-state policy disappeared during admission")
            }
            if try CRIShimMachineStateLeaseStore.load(
                policy: policy,
                persistenceID: resolved.persistenceID
            ) == nil {
                try await validateFreshMachineStateAdmission(resolved, policy: policy)
            }
            var acquisition = try CRIShimMachineStateLeaseStore.acquire(
                policy: policy,
                machineState: resolved,
                podUID: request.config.metadata.uid,
                proposedSandboxID: proposedSandboxID
            )
            if !acquisition.created,
                try metadataStore.sandbox(id: acquisition.lease.sandboxID)?.state == .stopped
            {
                let stoppedLease = acquisition.lease
                let retired = try await withSandboxLifecycleLock(id: stoppedLease.sandboxID) {
                    guard let current = try metadataStore.sandbox(id: stoppedLease.sandboxID),
                        current.state == .stopped
                    else { return false }
                    // Kubelet can Run again after Stop, before its GC sends
                    // Remove. Retire the stopped binding through the same exit
                    // proof and cleanup checks as an explicit Remove request.
                    _ = try await removePodSandboxResources(
                        metadata: current, lease: stoppedLease, policy: policy, leaseIsActive: true
                    )
                    return true
                }
                if retired {
                    acquisition = try CRIShimMachineStateLeaseStore.acquire(
                        policy: policy, machineState: resolved,
                        podUID: request.config.metadata.uid, proposedSandboxID: proposedSandboxID
                    )
                    guard acquisition.created else {
                        throw CRIShimError.unavailable("machine-state binding changed while recreating a stopped sandbox")
                    }
                }
            }
            if !acquisition.created, try metadataStore.sandbox(id: acquisition.lease.sandboxID) == nil {
                let runtimeSnapshots = try await runtimeManager.listSandboxSnapshots()
                let reconciliation = try CRIShimMachineStateLeaseReconciler().reconcile(
                    policy: policy,
                    metadataStore: metadataStore,
                    runtimeSnapshots: runtimeSnapshots,
                    leases: [acquisition.lease]
                )
                if reconciliation.released == [acquisition.lease] {
                    acquisition = try CRIShimMachineStateLeaseStore.acquire(
                        policy: policy,
                        machineState: resolved,
                        podUID: request.config.metadata.uid,
                        proposedSandboxID: proposedSandboxID
                    )
                    guard acquisition.created else {
                        throw CRIShimError.unavailable(
                            "machine-state persistence id \(resolved.persistenceID) changed while reconciling an orphan lease"
                        )
                    }
                }
            }
            leaseAcquisition = acquisition
        }

        let sandboxID = leaseAcquisition?.lease.sandboxID ?? proposedSandboxID
        if let leaseAcquisition, !leaseAcquisition.created {
            guard let existing = try metadataStore.sandbox(id: sandboxID),
                existing.podUID == leaseAcquisition.lease.podUID,
                existing.state != .pending,
                existing.state != .released
            else {
                throw CRIShimError.unavailable(
                    "machine-state persistence id \(leaseAcquisition.lease.persistenceID) has a lease without a completed sandbox; refusing automatic takeover"
                )
            }
            let requested = try resolveCRIShimPodResources(annotations: request.config.annotations, defaults: handler.resources)
            let snapshot = try await runtimeManager.inspectSandbox(id: existing.runtimeSandboxID)
            try validateCRIShimReusedPodResources(requested: requested, snapshot: snapshot)
            var response = Runtime_V1_RunPodSandboxResponse()
            response.podSandboxID = sandboxID
            return response
        }
        var metadataPersisted = false
        var runtimeCreationAttempted = false
        var networkAttachAttempted = false

        do {
            var metadata = try makeCRIShimSandboxMetadata(
                id: sandboxID,
                request: request,
                handler: handler
            )
            var sandboxConfiguration = try makeCRIShimSandboxConfiguration(
                id: sandboxID,
                request: request,
                handler: handler,
                sandboxImage: sandboxImage,
                metadata: metadata,
                networkMTUOverride: networkMTUOverride,
                vmnetDisconnectRecovery: config.podNetwork?.vmnetDisconnectRecovery ?? .disabled,
                vmnetRecoveryStatePath: vmnetRecoveryController.statePath,
                vmnetRecoveryRequestPath: vmnetRecoveryController.requestPath,
                vmnetRecoveryBootSessionID: vmnetRecoveryController.bootSessionID,
                machineStateConfig: config.machineState
            )
            if let barrier = leaseAcquisition?.lease.sidecarLifecycleBarrier {
                guard sandboxConfiguration.macosGuest?.machineState != nil else {
                    throw CRIShimError.internalError("machine-state lifecycle barrier has no runtime configuration")
                }
                sandboxConfiguration.macosGuest?.machineState?.sidecarLifecycleBarrier = .init(
                    protocolVersion: barrier.protocolVersion,
                    bootNonce: barrier.bootNonce
                )
            }
            try vmnetRecoveryController.requireAdmission(
                gate: .beforeSandboxCreate,
                attemptID: admissionAttemptID
            )
            if var acquisition = leaseAcquisition, acquisition.created {
                guard let policy = config.machineState else {
                    throw CRIShimError.internalError("machine-state policy disappeared before runtime creation")
                }
                acquisition.lease = try CRIShimMachineStateLeaseStore.markRuntimeCreationStarted(
                    policy: policy,
                    expected: acquisition.lease
                )
                leaseAcquisition = acquisition
            }
            try metadataStore.upsertSandbox(metadata)
            metadataPersisted = true
            runtimeCreationAttempted = true
            try await runtimeManager.createSandbox(configuration: sandboxConfiguration)
            if handler.usesPodNetworking {
                try vmnetRecoveryController.requireAdmission(
                    gate: .beforeNetworkAttach,
                    attemptID: admissionAttemptID
                )
                metadata.networkAttachments = [handler.network]
                metadata.updatedAt = Date()
                try metadataStore.upsertSandbox(metadata)
                networkAttachAttempted = true
                let network: CRIShimCNIResult
                if let identityManager = cniManager as? any CRIShimCNIIdentityManaging {
                    network = try await identityManager.add(
                        identity: cniSandboxIdentity(metadata),
                        networkName: handler.network,
                        config: config
                    )
                } else {
                    network = try await cniManager.add(
                        sandboxID: metadata.runtimeSandboxID,
                        networkName: handler.network,
                        config: config
                    )
                }
                metadata.networkLeaseID = network.sandboxURI
                metadata.networkAttachments = [network.networkName]
            }
            metadata.state = .ready
            metadata.updatedAt = Date()
            try metadataStore.upsertSandbox(metadata)
        } catch {
            let admissionError = error
            if let leaseAcquisition, leaseAcquisition.created, let policy = config.machineState {
                var networkRollbackError: (any Error)?
                if networkAttachAttempted {
                    do {
                        let runtimeSandboxID = machineState.machineState?.persistenceID ?? sandboxID
                        if let identityManager = cniManager as? any CRIShimCNIIdentityManaging {
                            try await identityManager.delete(
                                identity: .init(
                                    runtimeSandboxID: runtimeSandboxID,
                                    criSandboxID: sandboxID,
                                    restoreRequestID: request.config.annotations[CRIShimMachineStateAnnotation.restoreRequestID],
                                    podUID: request.config.metadata.uid
                                ),
                                networkName: handler.network,
                                config: config
                            )
                        } else {
                            try await cniManager.delete(
                                sandboxID: runtimeSandboxID,
                                networkName: handler.network,
                                config: config
                            )
                        }
                    } catch {
                        networkRollbackError = error
                    }
                }
                switch leaseAcquisition.lease.admissionState {
                case .runtimeCreationStarted, nil:
                    let cleanupConfirmation = try await CRIShimMachineStateRuntimeCleaner(
                        runtimeManager: runtimeManager
                    ).cleanup(lease: leaseAcquisition.lease, policy: policy)
                    if let networkRollbackError {
                        throw networkRollbackError
                    }
                    if metadataPersisted {
                        try metadataStore.deleteSandbox(id: sandboxID)
                    }
                    try CRIShimMachineStateLeaseStore.release(
                        policy: policy,
                        expected: cleanupConfirmation.lease
                    )
                    withExtendedLifetime(cleanupConfirmation) {}
                case .runtimeDeletionConfirmed:
                    if let networkRollbackError {
                        throw networkRollbackError
                    }
                    if metadataPersisted {
                        try metadataStore.deleteSandbox(id: sandboxID)
                    }
                    try CRIShimMachineStateLeaseStore.release(
                        policy: policy,
                        expected: leaseAcquisition.lease
                    )
                case .reserved:
                    if let networkRollbackError {
                        throw networkRollbackError
                    }
                    try CRIShimMachineStateLeaseStore.release(
                        policy: policy,
                        expected: leaseAcquisition.lease
                    )
                }
            } else {
                var rollbackError: (any Error)?
                if runtimeCreationAttempted {
                    do {
                        try await runtimeManager.removeSandbox(id: sandboxID, force: true)
                    } catch {
                        do {
                            try throwUnlessNotFound(error)
                        } catch {
                            rollbackError = error
                        }
                    }
                }
                if networkAttachAttempted {
                    do {
                        if let identityManager = cniManager as? any CRIShimCNIIdentityManaging {
                            try await identityManager.delete(
                                identity: .init(
                                    runtimeSandboxID: sandboxID,
                                    criSandboxID: sandboxID,
                                    restoreRequestID: request.config.annotations[CRIShimMachineStateAnnotation.restoreRequestID],
                                    podUID: request.config.metadata.uid
                                ),
                                networkName: handler.network,
                                config: config
                            )
                        } else {
                            try await cniManager.delete(
                                sandboxID: sandboxID,
                                networkName: handler.network,
                                config: config
                            )
                        }
                    } catch {
                        if rollbackError == nil {
                            rollbackError = error
                        }
                    }
                }
                if let rollbackError {
                    throw rollbackError
                }
                if metadataPersisted {
                    try metadataStore.deleteSandbox(id: sandboxID)
                }
            }
            throw admissionError
        }

        var response = Runtime_V1_RunPodSandboxResponse()
        response.podSandboxID = sandboxID
        return response
    }

    private func validateFreshMachineStateAdmission(
        _ machineState: ContainerConfiguration.MacOSGuestOptions.MachineState,
        policy: MachineStateConfig
    ) async throws {
        let snapshots = try await runtimeManager.listSandboxSnapshots()
        try validateMachineStateLeaseCoverage(
            metadataStore: metadataStore,
            runtimeSnapshots: snapshots,
            leases: try CRIShimMachineStateLeaseStore.list(policy: policy)
        )
        try requireControlSocketAbsent(machineState.controlSocketPath)
    }

    private func requireControlSocketAbsent(_ path: String) throws {
        var value = stat()
        if lstat(path, &value) == 0 {
            throw CRIShimError.unavailable(
                "machine-state control socket is still present"
            )
        }
        guard errno == ENOENT else {
            throw CRIShimError.internalError(
                "failed to verify the machine-state control socket before lease creation"
            )
        }
    }

    private func resolvePodNetworkMTUOverride(handler: ResolvedRuntimeHandler) async throws -> UInt32? {
        guard handler.usesPodNetworking,
            let podNetwork = config.podNetwork,
            podNetwork.enabled == true
        else {
            return nil
        }

        do {
            return try await podNetworkStateStore.resolveReadyLease(config: podNetwork).mtu
        } catch {
            throw CRIShimError.internalError("pod network MTU is unavailable: \(error)")
        }
    }

    public func stopPodSandbox(
        request: Runtime_V1_StopPodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_StopPodSandboxResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.stopPodSandbox.rawValue) {
            guard
                let initialMetadata = try sandboxMetadataForCleanup(
                    id: request.podSandboxID,
                    operation: "StopPodSandbox"
                )
            else { return Runtime_V1_StopPodSandboxResponse() }
            guard let lease = try machineStateLease(for: initialMetadata),
                let policy = config.machineState
            else {
                return try await stopPodSandboxWithLifecycleLock(id: request.podSandboxID)
            }
            return try await withLifecycleLock(key: "machine-state:\(lease.persistenceID)") {
                let admissionLock = try CRIShimMachineStateLeaseStore.acquireAdmissionLock(
                    policy: policy,
                    persistenceID: lease.persistenceID
                )
                defer { withExtendedLifetime(admissionLock) {} }
                _ = try CRIShimMachineStateLeaseStore.hasActiveBinding(policy: policy, expected: lease)
                return try await stopPodSandboxWithLifecycleLock(
                    id: request.podSandboxID,
                    expectedLease: lease
                )
            }
        }
    }

    private func stopPodSandboxWithLifecycleLock(
        id: String,
        expectedLease: CRIShimMachineStateLease? = nil
    ) async throws -> Runtime_V1_StopPodSandboxResponse {
        try await withSandboxLifecycleLock(id: id) {
            guard
                var metadata = try sandboxMetadataForCleanup(
                    id: id,
                    operation: "StopPodSandbox"
                )
            else { return Runtime_V1_StopPodSandboxResponse() }
            if let expectedLease {
                guard let currentLease = try machineStateLease(for: metadata),
                    currentLease.hasSameBinding(as: expectedLease)
                else {
                    throw CRIShimError.unavailable(
                        "machine-state lease identity changed while stopping the sandbox"
                    )
                }
            }
            if metadata.state != .released {
                try await stopSandboxResources(metadata: &metadata)
            }
            return Runtime_V1_StopPodSandboxResponse()
        }
    }

    public func removePodSandbox(
        request: Runtime_V1_RemovePodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RemovePodSandboxResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.removePodSandbox.rawValue) {
            guard
                let initialMetadata = try sandboxMetadataForCleanup(
                    id: request.podSandboxID,
                    operation: "RemovePodSandbox"
                )
            else { return Runtime_V1_RemovePodSandboxResponse() }
            guard let lease = try machineStateLease(for: initialMetadata),
                let policy = config.machineState
            else {
                return try await withSandboxLifecycleLock(id: request.podSandboxID) {
                    guard
                        let metadata = try sandboxMetadataForCleanup(
                            id: request.podSandboxID,
                            operation: "RemovePodSandbox"
                        )
                    else { return Runtime_V1_RemovePodSandboxResponse() }
                    return try await removePodSandboxResources(metadata: metadata)
                }
            }

            return try await withLifecycleLock(key: "machine-state:\(lease.persistenceID)") {
                let admissionLock = try CRIShimMachineStateLeaseStore.acquireAdmissionLock(
                    policy: policy,
                    persistenceID: lease.persistenceID
                )
                defer { withExtendedLifetime(admissionLock) {} }
                return try await withSandboxLifecycleLock(id: request.podSandboxID) {
                    guard
                        let metadata = try sandboxMetadataForCleanup(
                            id: request.podSandboxID,
                            operation: "RemovePodSandbox"
                        )
                    else { return Runtime_V1_RemovePodSandboxResponse() }
                    guard let currentLease = try machineStateLease(for: metadata),
                        currentLease.hasSameBinding(as: lease)
                    else {
                        throw CRIShimError.unavailable(
                            "machine-state lease identity changed while removing the sandbox"
                        )
                    }
                    let persistedLease = try CRIShimMachineStateLeaseStore.load(
                        policy: policy,
                        persistenceID: currentLease.persistenceID
                    )
                    if let persistedLease, !persistedLease.hasSameBinding(as: currentLease) {
                        throw CRIShimError.unavailable(
                            "machine-state lease identity changed while removing the sandbox"
                        )
                    }
                    return try await removePodSandboxResources(
                        metadata: metadata,
                        lease: persistedLease ?? currentLease,
                        policy: policy,
                        leaseIsActive: persistedLease != nil
                    )
                }
            }
        }
    }

    private func removePodSandboxResources(
        metadata initialMetadata: CRIShimSandboxMetadata,
        lease: CRIShimMachineStateLease? = nil,
        policy: MachineStateConfig? = nil,
        leaseIsActive: Bool = false
    ) async throws -> Runtime_V1_RemovePodSandboxResponse {
        if let provider = provider(for: initialMetadata.runtimeHandler) {
            try await provider.stopSandbox(initialMetadata.id, remove: true)
            return Runtime_V1_RemovePodSandboxResponse()
        }
        var metadata = initialMetadata
        let cleaner = CRIShimMachineStateRuntimeCleaner(runtimeManager: runtimeManager)
        let cleanupPreparation: CRIShimMachineStateRuntimeCleanupPreparation?
        if let lease, let policy {
            cleanupPreparation = try await cleaner.prepare(binding: lease, policy: policy)
        } else {
            cleanupPreparation = nil
        }
        if metadata.state != .released {
            try await stopSandboxResources(metadata: &metadata)
        }

        let leaseToRelease: CRIShimMachineStateLease?
        var cleanupConfirmation: CRIShimMachineStateRuntimeCleanupConfirmation?
        var runtimeCleanupProof: CRIShimMachineStateSidecarExitProof?
        if let lease, let policy {
            if leaseIsActive {
                let confirmation = try await cleaner.cleanup(
                    lease: lease,
                    policy: policy,
                    preparation: cleanupPreparation
                )
                cleanupConfirmation = confirmation
                leaseToRelease = confirmation.lease
            } else {
                runtimeCleanupProof = try await cleaner.cleanupRuntime(
                    binding: lease,
                    policy: policy,
                    preparation: cleanupPreparation
                )
                leaseToRelease = nil
            }
        } else {
            do {
                try await runtimeManager.removeSandbox(id: metadata.runtimeSandboxID, force: true)
            } catch {
                try throwUnlessNotFound(error)
            }
            leaseToRelease = nil
        }

        let containers = try metadataStore.listContainers()
            .filter { $0.sandboxID == metadata.id }
        for container in containers {
            await logManager.stop(containerID: container.id, removeState: true)
            try metadataStore.deleteContainer(id: container.id)
        }
        try metadataStore.deleteSandbox(id: metadata.id)
        if let leaseToRelease, let policy {
            try metadataStore.synchronizeEntityDirectories()
            try CRIShimMachineStateLeaseStore.release(policy: policy, expected: leaseToRelease)
        }
        withExtendedLifetime(cleanupPreparation) {}
        withExtendedLifetime(cleanupConfirmation) {}
        withExtendedLifetime(runtimeCleanupProof) {}
        return Runtime_V1_RemovePodSandboxResponse()
    }

    public func execSync(
        request: Runtime_V1_ExecSyncRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ExecSyncResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.execSync.rawValue) {
            var invocation = try makeCRIShimExecSyncInvocation(request)
            let metadata = try containerMetadata(id: invocation.containerID, operation: "ExecSync")
            if let provider = provider(for: metadata.runtimeHandler) {
                return try await provider.execSync(request, in: metadata)
            }
            let sandbox = try sandboxMetadata(id: metadata.sandboxID, operation: "ExecSync")
            let workload = try await runtimeManager.inspectWorkload(
                sandboxID: sandbox.runtimeSandboxID,
                workloadID: metadata.runtimeWorkloadID
            )
            invocation.containerID = sandbox.runtimeSandboxID
            invocation.configuration = makeCRIShimExecProcessConfiguration(
                requested: invocation.configuration,
                workload: workload
            )
            let result = try await runtimeManager.execSync(
                containerID: invocation.containerID,
                workloadID: metadata.runtimeWorkloadID,
                configuration: invocation.configuration,
                timeout: invocation.timeout
            )
            return makeCRIShimExecSyncResponse(result)
        }
    }

    public func exec(
        request: Runtime_V1_ExecRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ExecResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.exec.rawValue) {
            guard let streamingServer else {
                throw CRIShimError.internalError("streaming server is not configured")
            }
            var invocation = try makeCRIShimExecStreamingInvocation(request)
            let metadata = try containerMetadata(id: invocation.containerID, operation: "Exec")
            guard provider(for: metadata.runtimeHandler) == nil else {
                throw CRIShimError.unsupported("streaming exec is unavailable for this runtime handler")
            }
            let sandbox = try sandboxMetadata(id: metadata.sandboxID, operation: "Exec")
            let workload = try await runtimeManager.inspectWorkload(
                sandboxID: sandbox.runtimeSandboxID,
                workloadID: metadata.runtimeWorkloadID
            )
            invocation.containerID = sandbox.runtimeSandboxID
            invocation.workloadID = metadata.runtimeWorkloadID
            invocation.configuration = makeCRIShimExecProcessConfiguration(
                requested: invocation.configuration,
                workload: workload
            )
            var response = Runtime_V1_ExecResponse()
            response.url = try await streamingServer.registerExecURL(invocation)
            return response
        }
    }

    public func portForward(
        request: Runtime_V1_PortForwardRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_PortForwardResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.portForward.rawValue) {
            guard let streamingServer else {
                throw CRIShimError.internalError("streaming server is not configured")
            }
            var invocation = try makeCRIShimPortForwardInvocation(request)
            let sandbox = try sandboxMetadata(id: invocation.sandboxID, operation: "PortForward")
            invocation.sandboxID = sandbox.runtimeSandboxID
            if let provider = provider(for: sandbox.runtimeHandler) {
                invocation.opener = try await provider.preparePortForward(invocation.ports, sandboxID: invocation.sandboxID)
            }
            var response = Runtime_V1_PortForwardResponse()
            response.url = try await streamingServer.registerPortForwardURL(invocation)
            return response
        }
    }

    public func podSandboxStatus(
        request: Runtime_V1_PodSandboxStatusRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_PodSandboxStatusResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.podSandboxStatus.rawValue) {
            let sandboxID = request.podSandboxID.trimmed
            guard !sandboxID.isEmpty else {
                throw CRIShimError.invalidArgument("PodSandboxStatus pod_sandbox_id is required")
            }

            let storedContainers = try metadataStore.listContainers()
                .filter { $0.sandboxID == sandboxID }
                .sorted(by: { lhs, rhs in
                    if lhs.createdAt == rhs.createdAt {
                        return lhs.id < rhs.id
                    }
                    return lhs.createdAt < rhs.createdAt
                })
            for container in storedContainers {
                _ = try await reconciledContainerMetadata(container)
            }

            return try await withSandboxLifecycleLock(id: sandboxID) {
                guard let current = try metadataStore.sandbox(id: sandboxID) else {
                    throw CRIShimMetadataStoreError.notFound(kind: .sandbox, id: sandboxID)
                }
                let currentContainers = try metadataStore.listContainers()
                    .filter { $0.sandboxID == sandboxID }
                    .sorted(by: { lhs, rhs in
                        if lhs.createdAt == rhs.createdAt {
                            return lhs.id < rhs.id
                        }
                        return lhs.createdAt < rhs.createdAt
                    })
                let hasActiveContainers = currentContainers.contains {
                    $0.state == .created || $0.state == .running
                }
                let observation = try await reconciledSandboxObservationLocked(
                    for: current,
                    hasActiveContainers: hasActiveContainers
                )
                guard let metadata = observation?.metadata else {
                    throw CRIShimMetadataStoreError.notFound(kind: .sandbox, id: sandboxID)
                }
                let snapshot = observation?.snapshot
                let effectiveSnapshot =
                    snapshot?.status != .running
                        && hasActiveContainers
                    ? nil : snapshot

                var response = Runtime_V1_PodSandboxStatusResponse()
                response.status = makeCRIPodSandboxStatus(
                    metadata,
                    sandboxSnapshot: effectiveSnapshot,
                    dualStackEnabled: config.podNetwork?.dualStackEnabled == true
                )
                response.containersStatuses = currentContainers.map(makeCRIContainerStatus)
                response.timestamp = Int64((Date().timeIntervalSince1970 * 1_000_000_000).rounded())
                if request.verbose {
                    response.info = makeCRIPodSandboxStatusInfo(
                        metadata,
                        sandboxSnapshot: effectiveSnapshot,
                        containers: currentContainers,
                        machineStateConfig: config.machineState
                    )
                }
                return response
            }
        }
    }

    public func listPodSandbox(
        request: Runtime_V1_ListPodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListPodSandboxResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.listPodSandbox.rawValue) {
            var response = Runtime_V1_ListPodSandboxResponse()
            var sandboxes: [CRIShimSandboxMetadata] = []
            let storedSandboxes = try metadataStore.listSandboxes()
            listedStoppedSandboxes.withLock { $0.formIntersection(storedSandboxes) }
            let activeIndex = Mutex<CRIShimMetadataStore.ActiveContainerIndex?>(nil)
            sandboxes.reserveCapacity(storedSandboxes.count)
            for metadata in storedSandboxes {
                let reconciled = try await lifecycleCoordinator.listedMetadata(
                    for: CRIShimLifecycleCoordinator.sandboxKey(metadata.id),
                    read: { try self.metadataStore.sandbox(id: metadata.id) }
                ) { current in
                    let hasActiveContainers = try activeIndex.withLock {
                        try metadataStore.hasActiveContainers(sandboxID: current.id, index: &$0)
                    }
                    if hasActiveContainers {
                        _ = listedStoppedSandboxes.withLock { $0.remove(current) }
                    } else if listedStoppedSandboxes.withLock({ $0.contains(current) }) {
                        return current
                    }
                    let observed = try await reconciledSandboxObservationLocked(
                        for: current,
                        hasActiveContainers: hasActiveContainers
                    )
                    // A stored terminal state alone is insufficient for records from older runtimes.
                    // List can reuse a stopped snapshot or confirmed absence until the record changes.
                    if !hasActiveContainers, current.state == .stopped || current.state == .released,
                        let observed, observed.snapshot == nil || observed.snapshot?.status == .stopped
                    {
                        _ = listedStoppedSandboxes.withLock { $0.insert(current) }
                    }
                    return observed?.metadata
                }
                if let reconciled {
                    sandboxes.append(reconciled)
                }
            }
            response.items = filterCRIPodSandboxes(sandboxes, request: request)
                .map(makeCRIPodSandbox)
            return response
        }
    }

    public func listContainers(
        request: Runtime_V1_ListContainersRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListContainersResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.listContainers.rawValue) {
            var response = Runtime_V1_ListContainersResponse()
            var candidateRequest = request
            if candidateRequest.hasFilter {
                var candidateFilter = candidateRequest.filter
                candidateFilter.clearState()
                candidateRequest.filter = candidateFilter
            }
            let storedContainers = try filterCRIContainers(
                metadataStore.listContainers(),
                request: candidateRequest
            )
            var containers: [CRIShimContainerMetadata] = []
            containers.reserveCapacity(storedContainers.count)
            for metadata in storedContainers {
                let reconciled = try await reconciledContainerMetadata(metadata, purpose: .list)
                if let reconciled {
                    containers.append(reconciled)
                }
            }
            response.containers = filterCRIContainers(containers, request: request)
                .map(makeCRIContainer)
            return response
        }
    }

    public func createContainer(
        request: Runtime_V1_CreateContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_CreateContainerResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.createContainer.rawValue) {
            try CRIShimUnsupportedFieldValidator.validate(request)

            let sandboxID = request.podSandboxID.trimmed
            guard !sandboxID.isEmpty else {
                throw CRIShimError.invalidArgument("CreateContainer pod_sandbox_id is required")
            }

            return try await withSandboxLifecycleLock(id: sandboxID) {
                guard let sandbox = try metadataStore.sandbox(id: sandboxID) else {
                    throw CRIShimMetadataStoreError.notFound(kind: .sandbox, id: sandboxID)
                }

                guard sandbox.state.allowsContainerCreation else {
                    throw CRIShimError.invalidArgument(
                        "CreateContainer requires a ready or running sandbox, got \(sandbox.state.rawValue)"
                    )
                }

                if let provider = provider(for: sandbox.runtimeHandler) {
                    return try await provider.create(request, in: sandbox)
                }
                let containerID = UUID().uuidString.lowercased()
                let requestedImage = try CRIShimImageReference.resolve(request.config.image)
                let workloadImage = try await findImage(reference: requestedImage)
                try validateCRIShimImage(
                    workloadImage,
                    expectedRole: .workload,
                    requestedReference: requestedImage
                )
                let workloadImageDigest = workloadImage.digest.trimmed
                guard !workloadImageDigest.isEmpty else {
                    throw CRIShimError.invalidArgument("workload image \(requestedImage) is missing a resolved digest")
                }
                let metadata = try makeCRIShimContainerMetadata(
                    id: containerID,
                    request: request,
                    sandbox: sandbox
                )
                let workloadConfiguration = try makeCRIShimWorkloadConfiguration(
                    id: metadata.runtimeWorkloadID,
                    request: request,
                    workloadImageDigest: workloadImageDigest,
                    sandbox: sandbox
                )

                if let expected = workloadConfiguration.executionIdentity {
                    let previous = try metadataStore.listContainers().filter {
                        $0.sandboxID == sandbox.id && $0.runtimeWorkloadID == metadata.runtimeWorkloadID
                    }
                    guard previous.count <= 1 else {
                        throw CRIShimError.unavailable("multiple CRI containers claim the same runtime workload")
                    }
                    if let previous = previous.first {
                        if previous.attempt == metadata.attempt {
                            let snapshot = try await runtimeManager.inspectWorkload(
                                sandboxID: sandbox.runtimeSandboxID, workloadID: previous.runtimeWorkloadID
                            )
                            guard snapshot.configuration.executionIdentity == expected
                            else {
                                throw CRIShimError.invalidArgument("CreateContainer retry changed the workload execution identity")
                            }
                            var response = Runtime_V1_CreateContainerResponse()
                            response.containerID = previous.id
                            return response
                        }
                        guard previous.attempt < metadata.attempt else {
                            throw CRIShimError.invalidArgument("CreateContainer cannot replay an older container attempt")
                        }
                        // The stable workload slot survives CRI attempts. Retire
                        // the prior attempt before reusing it, including guest
                        // incarnation deletion, so late GC cannot remove its successor.
                        try await removeContainerResourcesLocked(previous)
                    }
                }

                try await runtimeManager.createWorkload(
                    sandboxID: sandbox.runtimeSandboxID,
                    configuration: workloadConfiguration
                )

                do {
                    try metadataStore.upsertContainer(metadata)
                } catch {
                    try? await runtimeManager.removeWorkload(
                        sandboxID: sandbox.runtimeSandboxID,
                        workloadID: metadata.runtimeWorkloadID
                    )
                    throw error
                }

                var response = Runtime_V1_CreateContainerResponse()
                response.containerID = containerID
                return response
            }
        }
    }

    public func startContainer(
        request: Runtime_V1_StartContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_StartContainerResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.startContainer.rawValue) {
            let initialContainer = try containerMetadata(
                id: request.containerID,
                operation: "StartContainer"
            )
            let initialSandbox = try sandboxMetadata(
                id: initialContainer.sandboxID,
                operation: "StartContainer"
            )
            guard let lease = try machineStateLease(for: initialSandbox),
                let policy = config.machineState
            else {
                return try await startContainerWithLifecycleLocks(request: request)
            }
            return try await withLifecycleLock(key: "machine-state:\(lease.persistenceID)") {
                let admissionLock = try CRIShimMachineStateLeaseStore.acquireAdmissionLock(
                    policy: policy,
                    persistenceID: lease.persistenceID
                )
                defer { withExtendedLifetime(admissionLock) {} }
                guard
                    let persistedLease = try CRIShimMachineStateLeaseStore.load(
                        policy: policy,
                        persistenceID: lease.persistenceID
                    ), persistedLease.hasSameBinding(as: lease)
                else {
                    throw CRIShimError.unavailable(
                        "machine-state persistence id \(lease.persistenceID) has no matching active lease; refusing VM start"
                    )
                }
                return try await startContainerWithLifecycleLocks(
                    request: request,
                    expectedLease: persistedLease
                )
            }
        }
    }

    private func startContainerWithLifecycleLocks(
        request: Runtime_V1_StartContainerRequest,
        expectedLease: CRIShimMachineStateLease? = nil
    ) async throws -> Runtime_V1_StartContainerResponse {
        try await withContainerLifecycleLock(id: request.containerID) {
            let initialMetadata = try containerMetadata(
                id: request.containerID,
                operation: "StartContainer"
            )
            return try await withSandboxLifecycleLock(id: initialMetadata.sandboxID) {
                let metadata = try containerMetadata(
                    id: request.containerID,
                    operation: "StartContainer"
                )
                guard metadata.state == .created else {
                    throw CRIShimError.invalidArgument(
                        "StartContainer requires a created container, got \(metadata.state.rawValue)"
                    )
                }
                let sandbox = try sandboxMetadata(id: metadata.sandboxID, operation: "StartContainer")
                guard sandbox.state.allowsContainerCreation else {
                    throw CRIShimError.invalidArgument(
                        "StartContainer requires a ready or running sandbox, got \(sandbox.state.rawValue)"
                    )
                }
                if let provider = provider(for: metadata.runtimeHandler) {
                    try await provider.start(metadata)
                    return Runtime_V1_StartContainerResponse()
                }
                if let expectedLease {
                    guard let currentLease = try machineStateLease(for: sandbox),
                        currentLease.hasSameBinding(as: expectedLease),
                        let policy = config.machineState
                    else {
                        throw CRIShimError.unavailable(
                            "machine-state lease identity changed while starting the sandbox"
                        )
                    }
                    guard
                        let persistedLease = try CRIShimMachineStateLeaseStore.load(
                            policy: policy,
                            persistenceID: currentLease.persistenceID
                        ), persistedLease == expectedLease
                    else {
                        throw CRIShimError.unavailable(
                            "machine-state lease changed while starting the sandbox"
                        )
                    }
                }
                if sandbox.state == .ready {
                    let runtimeHandler = sandbox.runtimeHandler.trimmed.isEmpty ? nil : sandbox.runtimeHandler
                    let handler = try config.resolveRuntimeHandler(runtimeHandler)
                    if let expectedLease, let policy = config.machineState {
                        _ = try CRIShimMachineStateLeaseStore.markSidecarLaunchMayHaveStarted(
                            policy: policy,
                            expected: expectedLease
                        )
                    }
                    do {
                        try await runtimeManager.startSandbox(id: sandbox.runtimeSandboxID, presentGUI: handler.guiEnabled)
                    } catch let startupError {
                        do {
                            try await reconcileFailedSandboxStart(sandbox)
                        } catch {
                            handlerLogger.logger.warning(
                                "failed to reconcile sandbox after startup error",
                                metadata: ["sandbox": "\(sandbox.id)", "error": "\(error)"]
                            )
                        }
                        throw startupError
                    }
                    _ = try metadataStore.updateSandbox(id: sandbox.id) { current in
                        if current.state == .ready {
                            current.state = .running
                            current.updatedAt = Date()
                        }
                    }
                }

                let workloadSnapshot = try await runtimeManager.inspectWorkload(
                    sandboxID: sandbox.runtimeSandboxID,
                    workloadID: metadata.runtimeWorkloadID
                )
                try await logManager.start(
                    container: metadata,
                    workloadSnapshot: workloadSnapshot
                )

                do {
                    try await runtimeManager.startWorkload(
                        sandboxID: sandbox.runtimeSandboxID,
                        workloadID: metadata.runtimeWorkloadID
                    )
                } catch {
                    await logManager.stop(containerID: metadata.id, removeState: false)
                    throw error
                }
                let startedWorkloadSnapshot = try await runtimeManager.inspectWorkload(
                    sandboxID: sandbox.runtimeSandboxID,
                    workloadID: metadata.runtimeWorkloadID
                )

                let startedAt = Date()
                guard
                    let updated = try metadataStore.updateContainer(
                        id: metadata.id,
                        expectedLifecycleVersion: metadata.lifecycleVersion,
                        { current in
                            guard current.state == .created else {
                                return
                            }
                            current.state = .running
                            current.startedAt = startedAt
                            current.exitedAt = nil
                            current.adoptionReceipt = startedWorkloadSnapshot.adoptionReceipt
                        })
                else {
                    throw CRIShimMetadataStoreError.notFound(kind: .container, id: metadata.id)
                }
                guard updated.state == .running else {
                    throw CRIShimError.internalError("container lifecycle changed while StartContainer was in progress")
                }
                return Runtime_V1_StartContainerResponse()
            }
        }
    }

    public func stopContainer(
        request: Runtime_V1_StopContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_StopContainerResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.stopContainer.rawValue) {
            try await withContainerLifecycleLock(id: request.containerID) {
                let initialMetadata = try containerMetadata(
                    id: request.containerID,
                    operation: "StopContainer"
                )
                return try await withSandboxLifecycleLock(id: initialMetadata.sandboxID) {
                    let metadata = try containerMetadata(
                        id: request.containerID,
                        operation: "StopContainer"
                    )
                    if let provider = provider(for: metadata.runtimeHandler) {
                        try await provider.stop(metadata.id, remove: false)
                        return Runtime_V1_StopContainerResponse()
                    }
                    let options = try makeCRIShimStopOptions(request)
                    if metadata.state == .exited {
                        return Runtime_V1_StopContainerResponse()
                    }
                    guard metadata.state == .running else {
                        throw CRIShimError.invalidArgument(
                            "StopContainer requires a running container, got \(metadata.state.rawValue)"
                        )
                    }
                    let sandbox = try sandboxMetadata(id: metadata.sandboxID, operation: "StopContainer")

                    var stopError: (any Error)?
                    do {
                        try await runtimeManager.stopWorkload(
                            sandboxID: sandbox.runtimeSandboxID,
                            workloadID: metadata.runtimeWorkloadID,
                            options: options
                        )
                    } catch {
                        stopError = error
                    }

                    guard
                        let observation = await waitForStoppedWorkload(
                            metadata: metadata,
                            stopOptions: options
                        )
                    else {
                        if let stopError {
                            throw stopError
                        }
                        throw CRIShimError.internalError(
                            "workload did not reach a terminal state after StopContainer"
                        )
                    }

                    let observedAt = Date()
                    guard
                        let updated = try metadataStore.updateContainer(
                            id: metadata.id,
                            expectedLifecycleVersion: metadata.lifecycleVersion,
                            { current in
                                switch observation {
                                case .snapshot(let snapshot):
                                    current = current.applying(workloadSnapshot: snapshot)
                                case .missing:
                                    current.recordUnknownExit(at: observedAt)
                                }
                            })
                    else {
                        throw CRIShimMetadataStoreError.notFound(kind: .container, id: metadata.id)
                    }
                    guard updated.state == .exited || updated.state == .removed else {
                        throw CRIShimError.internalError(
                            "workload terminal state could not be persisted after StopContainer"
                        )
                    }
                    await logManager.stop(containerID: metadata.id, removeState: false)
                    return Runtime_V1_StopContainerResponse()
                }
            }
        }
    }

    public func removeContainer(
        request: Runtime_V1_RemoveContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RemoveContainerResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.removeContainer.rawValue) {
            try await withContainerLifecycleLock(id: request.containerID) {
                let initialMetadata = try containerMetadata(
                    id: request.containerID,
                    operation: "RemoveContainer"
                )
                return try await withSandboxLifecycleLock(id: initialMetadata.sandboxID) {
                    let storedMetadata = try containerMetadata(
                        id: request.containerID,
                        operation: "RemoveContainer"
                    )
                    try await removeContainerResourcesLocked(storedMetadata)
                    return Runtime_V1_RemoveContainerResponse()
                }
            }
        }
    }

    // Container lifecycle operations share the sandbox lifecycle lock. Callers
    // already hold it; acquiring a container lock here would invert lock order.
    private func removeContainerResourcesLocked(_ storedMetadata: CRIShimContainerMetadata) async throws {
        if let provider = provider(for: storedMetadata.runtimeHandler) {
            try await provider.stop(storedMetadata.id, remove: true)
            return
        }
        guard
            let metadata = try await reconciledContainerMetadataLocked(storedMetadata, purpose: .remove)
        else {
            throw CRIShimMetadataStoreError.notFound(kind: .container, id: storedMetadata.id)
        }
        guard metadata.state != .running else {
            throw CRIShimError.invalidArgument("RemoveContainer requires a stopped container")
        }
        if let sandbox = try metadataStore.sandbox(id: metadata.sandboxID),
            sandbox.state == .ready || sandbox.state == .running
        {
            do {
                try await runtimeManager.removeWorkload(sandboxID: sandbox.runtimeSandboxID, workloadID: metadata.runtimeWorkloadID)
            } catch {
                try throwUnlessNotFound(error)
            }
        }
        await logManager.stop(containerID: metadata.id, removeState: true)
        try metadataStore.deleteContainer(id: metadata.id)
    }

    public func containerStatus(
        request: Runtime_V1_ContainerStatusRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ContainerStatusResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.containerStatus.rawValue) {
            let containerID = request.containerID.trimmed
            guard !containerID.isEmpty else {
                throw CRIShimError.invalidArgument("ContainerStatus container_id is required")
            }

            guard let storedMetadata = try metadataStore.container(id: containerID) else {
                throw CRIShimMetadataStoreError.notFound(kind: .container, id: containerID)
            }
            guard
                let reconciled = try await reconciledContainerMetadata(storedMetadata)
            else {
                throw CRIShimMetadataStoreError.notFound(kind: .container, id: containerID)
            }

            var response = Runtime_V1_ContainerStatusResponse()
            response.status = makeCRIContainerStatus(reconciled)
            if request.verbose {
                response.info = makeCRIStatusInfo(reconciled)
            }
            return response
        }
    }

    public func containerStats(
        request: Runtime_V1_ContainerStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ContainerStatsResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.containerStats.rawValue) {
            let metadata = try containerMetadata(
                id: request.containerID,
                operation: "ContainerStats"
            )
            var response = Runtime_V1_ContainerStatsResponse()
            response.stats = makeCRIContainerStats(metadata)
            return response
        }
    }

    public func listContainerStats(
        request: Runtime_V1_ListContainerStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListContainerStatsResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.listContainerStats.rawValue) {
            var response = Runtime_V1_ListContainerStatsResponse()
            response.stats = try filterCRIContainers(metadataStore.listContainers(), request: request)
                .map(makeCRIContainerStats)
            return response
        }
    }

    public func podSandboxStats(
        request: Runtime_V1_PodSandboxStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_PodSandboxStatsResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.podSandboxStats.rawValue) {
            let metadata = try sandboxMetadata(
                id: request.podSandboxID,
                operation: "PodSandboxStats"
            )
            var response = Runtime_V1_PodSandboxStatsResponse()
            response.stats = makeCRIPodSandboxStats(metadata)
            return response
        }
    }

    public func listPodSandboxStats(
        request: Runtime_V1_ListPodSandboxStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListPodSandboxStatsResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.listPodSandboxStats.rawValue) {
            var response = Runtime_V1_ListPodSandboxStatsResponse()
            response.stats = try filterCRIPodSandboxes(metadataStore.listSandboxes(), request: request)
                .map(makeCRIPodSandboxStats)
            return response
        }
    }

    public func reopenContainerLog(
        request: Runtime_V1_ReopenContainerLogRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ReopenContainerLogResponse {
        try await handlerLogger.handle(operation: CRIRuntimeOperation.reopenContainerLog.rawValue) {
            let metadata = try containerMetadata(
                id: request.containerID,
                operation: "ReopenContainerLog"
            )
            try await logManager.reopen(container: metadata)
            return Runtime_V1_ReopenContainerLogResponse()
        }
    }

    private func containerMetadata(id rawID: String, operation: String) throws -> CRIShimContainerMetadata {
        let containerID = rawID.trimmed
        guard !containerID.isEmpty else {
            throw CRIShimError.invalidArgument("\(operation) container_id is required")
        }
        guard let metadata = try metadataStore.container(id: containerID) else {
            throw CRIShimMetadataStoreError.notFound(kind: .container, id: containerID)
        }
        return metadata
    }

    private enum ContainerObservationPurpose {
        case list, status, remove
    }

    private func reconciledContainerMetadata(
        _ metadata: CRIShimContainerMetadata,
        purpose: ContainerObservationPurpose = .status
    ) async throws -> CRIShimContainerMetadata? {
        // A VM boot can hold both keys for longer than the status RPC deadline.
        // Report the committed state during boot, but still serialize status with a running process's stop.
        if purpose == .list || metadata.state == .created {
            return try await lifecycleCoordinator.listedMetadata(
                for: CRIShimLifecycleCoordinator.containerKey(metadata.id),
                CRIShimLifecycleCoordinator.sandboxKey(metadata.sandboxID),
                read: { try self.metadataStore.container(id: metadata.id) }
            ) { current in
                try await self.reconciledContainerMetadataLocked(current, purpose: purpose)
            }
        }
        return try await withContainerLifecycleLock(id: metadata.id) {
            try await withSandboxLifecycleLock(id: metadata.sandboxID) {
                guard let current = try metadataStore.container(id: metadata.id) else {
                    return nil
                }
                return try await reconciledContainerMetadataLocked(current, purpose: .status)
            }
        }
    }

    private func reconciledContainerMetadataLocked(
        _ metadata: CRIShimContainerMetadata,
        purpose: ContainerObservationPurpose
    ) async throws -> CRIShimContainerMetadata? {
        if provider(for: metadata.runtimeHandler) != nil { return metadata }
        if purpose != .status,
            metadata.state == .exited || metadata.state == .removed
        {
            return metadata
        }

        let runtimeSandboxID = try metadataStore.sandbox(id: metadata.sandboxID)?.runtimeSandboxID ?? metadata.sandboxID
        let observation: CRIShimWorkloadObservation
        do {
            observation = try await confirmedWorkloadObservation(
                for: metadata, runtimeSandboxID: runtimeSandboxID, allowPreStart: purpose != .remove
            )
        } catch {
            if error is CancellationError { throw error }
            try Task.checkCancellation()
            // Keep the last committed record visible to PLEG. A failed probe
            // cannot prove exit or authorize removal of a workload.
            if purpose == .list {
                handlerLogger.logger.debug(
                    "using committed workload state after inspection failed",
                    metadata: ["sandbox": "\(runtimeSandboxID)", "container": "\(metadata.id)", "error": "\(error)"]
                )
                return metadata
            }
            if purpose == .status, let sandbox = try? await runtimeManager.inspectSandbox(id: runtimeSandboxID),
                sandbox.status == .stopping
            {
                return metadata
            }
            throw error
        }
        let observedAt = Date()
        guard
            let reconciledMetadata = try metadataStore.updateContainer(
                id: metadata.id,
                expectedLifecycleVersion: metadata.lifecycleVersion,
                { currentMetadata in
                    switch observation {
                    case .snapshot(let workloadSnapshot):
                        currentMetadata = currentMetadata.applying(workloadSnapshot: workloadSnapshot)
                    case .missing:
                        currentMetadata.recordUnknownExit(at: observedAt)
                    }
                })
        else {
            return nil
        }

        if metadata.state == .running, reconciledMetadata.state == .exited {
            await logManager.stop(containerID: metadata.id, removeState: false)
        }
        return reconciledMetadata
    }

    private func confirmedWorkloadObservation(
        for metadata: CRIShimContainerMetadata,
        runtimeSandboxID: String,
        allowPreStart: Bool = false,
        confirmSuccessfulTerminal: Bool = false
    ) async throws -> CRIShimWorkloadObservation {
        let requiresConfirmation = metadata.state == .created || metadata.state == .running
        let attempts = requiresConfirmation ? criShimLifecycleConfirmationAttempts : 1
        var inconclusiveSnapshot: WorkloadSnapshot?
        var successfulTerminalSnapshot: WorkloadSnapshot?
        var consecutiveSuccessfulTerminalObservations = 0

        for attempt in 0..<attempts {
            do {
                let snapshot = try await runtimeManager.inspectWorkload(
                    sandboxID: runtimeSandboxID,
                    workloadID: metadata.runtimeWorkloadID
                )
                switch snapshot.status {
                case .running, .stopping:
                    return .snapshot(snapshot)
                case .stopped:
                    if allowPreStart && metadata.isPreStartSnapshot(snapshot) {
                        return .snapshot(snapshot)
                    }
                    if hasCompleteRuntimeExit(snapshot) {
                        guard confirmSuccessfulTerminal, snapshot.exitCode == 0 else {
                            return .snapshot(snapshot)
                        }
                        successfulTerminalSnapshot = snapshot
                        consecutiveSuccessfulTerminalObservations += 1
                        if consecutiveSuccessfulTerminalObservations >= criShimLifecycleConfirmationAttempts {
                            return .snapshot(snapshot)
                        }
                    } else {
                        successfulTerminalSnapshot = nil
                        consecutiveSuccessfulTerminalObservations = 0
                        inconclusiveSnapshot = snapshot
                    }
                case .unknown:
                    successfulTerminalSnapshot = nil
                    consecutiveSuccessfulTerminalObservations = 0
                    inconclusiveSnapshot = snapshot
                }
            } catch {
                successfulTerminalSnapshot = nil
                consecutiveSuccessfulTerminalObservations = 0
                guard isNotFound(error) else {
                    throw error
                }
            }

            if attempt < attempts - 1 {
                try await Task.sleep(for: criShimLifecycleConfirmationInterval)
            }
        }

        if let successfulTerminalSnapshot {
            return .snapshot(successfulTerminalSnapshot)
        }
        if let inconclusiveSnapshot {
            return .snapshot(inconclusiveSnapshot)
        }
        return .missing
    }

    private func waitForStoppedWorkload(
        metadata: CRIShimContainerMetadata,
        stopOptions: ContainerStopOptions
    ) async -> CRIShimStoppedWorkloadObservation? {
        let runtimeSandboxID =
            (try? metadataStore.sandbox(id: metadata.sandboxID))?.runtimeSandboxID
            ?? metadata.sandboxID
        let confirmationSeconds = max(30, Int(stopOptions.timeoutInSeconds) + 5)
        let attempts = confirmationSeconds * 10
        var consecutiveMissingObservations = 0
        var consecutiveMissingSandboxObservations = 0
        var consecutiveStoppedSandboxObservations = 0
        var incompleteStoppedSnapshot: WorkloadSnapshot?
        var consecutiveIncompleteStoppedObservations = 0
        var successfulStoppedSnapshot: WorkloadSnapshot?
        var consecutiveSuccessfulStoppedObservations = 0
        let confirmSuccessfulTerminal = stopOptions.signal == String(SIGKILL)
        for attempt in 0..<attempts {
            do {
                let snapshot = try await runtimeManager.inspectWorkload(
                    sandboxID: runtimeSandboxID,
                    workloadID: metadata.runtimeWorkloadID
                )
                consecutiveMissingObservations = 0
                if snapshot.status == .stopped {
                    if hasCompleteRuntimeExit(snapshot) {
                        guard confirmSuccessfulTerminal, snapshot.exitCode == 0 else {
                            return .snapshot(snapshot)
                        }
                        successfulStoppedSnapshot = snapshot
                        consecutiveSuccessfulStoppedObservations += 1
                        if consecutiveSuccessfulStoppedObservations >= criShimLifecycleConfirmationAttempts {
                            return .snapshot(snapshot)
                        }
                    } else {
                        successfulStoppedSnapshot = nil
                        consecutiveSuccessfulStoppedObservations = 0
                        incompleteStoppedSnapshot = snapshot
                        consecutiveIncompleteStoppedObservations += 1
                        if consecutiveIncompleteStoppedObservations >= criShimLifecycleConfirmationAttempts {
                            return .snapshot(snapshot)
                        }
                    }
                } else {
                    successfulStoppedSnapshot = nil
                    consecutiveSuccessfulStoppedObservations = 0
                    incompleteStoppedSnapshot = nil
                    consecutiveIncompleteStoppedObservations = 0
                }
            } catch {
                successfulStoppedSnapshot = nil
                consecutiveSuccessfulStoppedObservations = 0
                if isNotFound(error) {
                    consecutiveMissingObservations += 1
                } else {
                    consecutiveMissingObservations = 0
                }
            }

            do {
                let sandboxSnapshot = try await runtimeManager.inspectSandbox(id: runtimeSandboxID)
                consecutiveMissingSandboxObservations = 0
                if sandboxSnapshot.status == .stopped {
                    consecutiveStoppedSandboxObservations += 1
                } else {
                    consecutiveStoppedSandboxObservations = 0
                }
            } catch {
                consecutiveStoppedSandboxObservations = 0
                if isNotFound(error) {
                    consecutiveMissingSandboxObservations += 1
                } else {
                    consecutiveMissingSandboxObservations = 0
                }
            }
            if consecutiveMissingObservations >= criShimLifecycleConfirmationAttempts
                || consecutiveMissingSandboxObservations >= criShimLifecycleConfirmationAttempts
                || consecutiveStoppedSandboxObservations >= criShimLifecycleConfirmationAttempts
            {
                if let successfulStoppedSnapshot {
                    return .snapshot(successfulStoppedSnapshot)
                }
                return incompleteStoppedSnapshot.map(CRIShimStoppedWorkloadObservation.snapshot) ?? .missing
            }
            if attempt < attempts - 1 {
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        if let successfulStoppedSnapshot {
            return .snapshot(successfulStoppedSnapshot)
        }
        return incompleteStoppedSnapshot.map(CRIShimStoppedWorkloadObservation.snapshot)
    }

    private func waitForStoppedSandbox(
        metadata: CRIShimSandboxMetadata,
        stopOptions: ContainerStopOptions,
        stopError: any Error
    ) async throws -> Bool {
        var retryStop = sandboxStartPreventedStop(stopError)
        let confirmationSeconds = max(30, Int(stopOptions.timeoutInSeconds) + 5)
        let attempts = confirmationSeconds * 10
        var consecutiveMissingObservations = 0
        for attempt in 0..<attempts {
            try Task.checkCancellation()
            do {
                let snapshot = try await runtimeManager.inspectSandbox(id: metadata.runtimeSandboxID)
                consecutiveMissingObservations = 0
                if snapshot.status == .stopped {
                    return true
                }
                // A concurrent start can reject stop before shutdown begins.
                // Retry only that refusal, within the existing confirmation window.
                if retryStop, snapshot.status != .stopping, attempt % 5 == 1 {
                    do {
                        try await runtimeManager.stopSandbox(id: metadata.runtimeSandboxID, options: stopOptions)
                        return true
                    } catch {
                        retryStop = sandboxStartPreventedStop(error)
                    }
                }
            } catch {
                if sandboxRuntimeIsNotFound(error, metadata: metadata) {
                    consecutiveMissingObservations += 1
                    if consecutiveMissingObservations >= criShimLifecycleConfirmationAttempts {
                        return true
                    }
                } else {
                    consecutiveMissingObservations = 0
                }
            }
            if attempt < attempts - 1 {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        return false
    }

    private func reconciledSandboxObservationLocked(
        for metadata: CRIShimSandboxMetadata,
        hasActiveContainers: Bool
    ) async throws -> (metadata: CRIShimSandboxMetadata, snapshot: SandboxSnapshot?)? {
        if provider(for: metadata.runtimeHandler) != nil { return (metadata, nil) }
        switch try await confirmedSandboxObservation(for: metadata) {
        case .snapshot(let snapshot):
            var observed = metadata.applying(sandboxSnapshot: snapshot)
            if hasActiveContainers,
                snapshot.status != .running,
                snapshot.status != .stopping,
                snapshot.failureReason != .networkInvalidated
            {
                observed.state = metadata.state
            }
            return (observed, snapshot)
        case .missing:
            guard !hasActiveContainers else {
                return (metadata, nil)
            }
            let observedAt = Date()
            guard
                let updated = try metadataStore.updateSandbox(
                    id: metadata.id,
                    { current in
                        if current.state != .stopped, current.state != .released {
                            current.state = .stopped
                            current.updatedAt = observedAt
                        }
                    })
            else {
                return nil
            }
            return (updated, nil)
        }
    }

    private func confirmedSandboxObservation(
        for metadata: CRIShimSandboxMetadata
    ) async throws -> CRIShimSandboxObservation {
        let requiresConfirmation = metadata.state == .pending || metadata.state == .ready || metadata.state == .running
        let attempts = requiresConfirmation ? criShimLifecycleConfirmationAttempts : 1
        var inconclusiveSnapshot: SandboxSnapshot?
        for attempt in 0..<attempts {
            do {
                let snapshot = try await runtimeManager.inspectSandbox(id: metadata.runtimeSandboxID)
                if snapshot.status == .running {
                    return .snapshot(snapshot)
                }
                inconclusiveSnapshot = snapshot
            } catch {
                guard sandboxRuntimeIsNotFound(error, metadata: metadata) else {
                    throw error
                }
            }
            if attempt < attempts - 1 {
                try await Task.sleep(for: criShimLifecycleConfirmationInterval)
            }
        }
        if let inconclusiveSnapshot {
            return .snapshot(inconclusiveSnapshot)
        }
        return .missing
    }

    private func withContainerLifecycleLock<Result>(
        id: String,
        _ operation: () async throws -> Result
    ) async throws -> Result {
        try await withLifecycleLock(key: CRIShimLifecycleCoordinator.containerKey(id), operation)
    }

    private func withSandboxLifecycleLock<Result>(
        id: String,
        _ operation: () async throws -> Result
    ) async throws -> Result {
        try await withLifecycleLock(key: CRIShimLifecycleCoordinator.sandboxKey(id), operation)
    }

    private func withLifecycleLock<Result>(
        key: String,
        _ operation: () async throws -> Result
    ) async throws -> Result {
        await lifecycleCoordinator.acquire(key)
        do {
            let result = try await operation()
            await lifecycleCoordinator.release(key)
            return result
        } catch {
            await lifecycleCoordinator.release(key)
            throw error
        }
    }

    private func sandboxRuntimeIsNotFound(_ error: any Error, metadata: CRIShimSandboxMetadata) -> Bool {
        if metadata.annotations[CRIShimMachineStateAnnotation.enabled] == "true" {
            return criRuntimeObjectIsNotFound(error)
        }
        return isNotFound(error)
    }

    /// An absent CRI record is idempotent only when no durable binding remains.
    /// In particular, a crash between metadata deletion and lease release must
    /// not hide an orphaned lease from kubelet or bypass exit-proof recovery.
    private func sandboxMetadataForCleanup(id rawID: String, operation: String) throws -> CRIShimSandboxMetadata? {
        let sandboxID = rawID.trimmed
        guard !sandboxID.isEmpty else {
            throw CRIShimError.invalidArgument("\(operation) sandbox id is required")
        }
        if let metadata = try metadataStore.sandbox(id: sandboxID) { return metadata }
        if let policy = config.machineState, policy.enabled == true,
            try CRIShimMachineStateLeaseStore.list(policy: policy).contains(where: { $0.sandboxID == sandboxID })
        {
            throw CRIShimError.unavailable("sandbox metadata is absent but its machine-state lease still requires exit-proof recovery")
        }
        return nil
    }

    private func sandboxMetadata(id rawID: String, operation: String) throws -> CRIShimSandboxMetadata {
        let sandboxID = rawID.trimmed
        guard !sandboxID.isEmpty else {
            throw CRIShimError.invalidArgument("\(operation) sandbox id is required")
        }
        guard let metadata = try metadataStore.sandbox(id: sandboxID) else {
            throw CRIShimMetadataStoreError.notFound(kind: .sandbox, id: sandboxID)
        }
        return metadata
    }

    private func machineStateLease(
        for metadata: CRIShimSandboxMetadata
    ) throws -> CRIShimMachineStateLease? {
        guard metadata.annotations[CRIShimMachineStateAnnotation.enabled] == "true" else {
            return nil
        }
        guard config.machineState != nil else {
            throw CRIShimError.internalError("persisted machine-state lease policy is unavailable")
        }
        let values = try decodeEnabledMachineStateAnnotationValues(metadata.annotations)
        guard let podUID = metadata.podUID?.trimmed, !podUID.isEmpty else {
            throw CRIShimError.internalError("persisted machine-state lease identity is incomplete")
        }
        return CRIShimMachineStateLease(
            persistenceID: values.persistenceID,
            podUID: podUID,
            sandboxID: metadata.id,
            runtimeSandboxID: metadata.runtimeSandboxID,
            restoreStateID: values.restoreStateID,
            restoreStateGeneration: values.restoreStateGeneration,
            storageGeneration: values.storageGeneration
        )
    }

    private func reconcileFailedSandboxStart(_ sandbox: CRIShimSandboxMetadata) async throws {
        let snapshot = try await runtimeManager.inspectSandbox(id: sandbox.runtimeSandboxID)
        if snapshot.status == .stopping, sandbox.annotations[CRIShimMachineStateAnnotation.enabled] != "true" {
            // A prepared runtime can survive a failed start. Finish its verified
            // stop here. Machine-state sandboxes require their own lease recovery.
            var failedSandbox = sandbox
            try await stopSandboxResources(metadata: &failedSandbox)
        } else if snapshot.failureReason != nil {
            // A stopped snapshot alone can also describe an unstarted VM.
            _ = try metadataStore.updateSandbox(id: sandbox.id) { current in
                current = current.applying(sandboxSnapshot: snapshot)
                current.updatedAt = Date()
            }
        }
    }

    private func stopSandboxResources(metadata: inout CRIShimSandboxMetadata) async throws {
        if let provider = provider(for: metadata.runtimeHandler) {
            try await provider.stopSandbox(metadata.id, remove: false)
            return
        }
        var firstError: (any Error)?
        func record(_ error: any Error) {
            if firstError == nil {
                firstError = error
            }
        }

        let containers = try metadataStore.listContainers()
            .filter { $0.sandboxID == metadata.id }
        let usesMachineState =
            metadata.annotations[CRIShimMachineStateAnnotation.enabled] == "true"
        // Ordinary macOS cleanup requires independent process and file proof
        // before metadata can advance to stopped.
        var sandboxStopped = usesMachineState && metadata.state == .stopped

        if !sandboxStopped {
            do {
                try await runtimeManager.stopSandbox(
                    id: metadata.runtimeSandboxID,
                    options: criShimPodSandboxStopOptions
                )
                sandboxStopped = true
            } catch {
                let isStopped = try await waitForStoppedSandbox(
                    metadata: metadata,
                    stopOptions: criShimPodSandboxStopOptions,
                    stopError: error
                )
                // Keep the network attached while the VM may still be running.
                guard isStopped else { throw error }
                sandboxStopped = true
            }
        }

        if sandboxStopped {
            let stoppedAt = Date()
            guard
                let stoppedMetadata = try metadataStore.updateSandbox(
                    id: metadata.id,
                    { current in
                        if current.state != .released {
                            current.state = .stopped
                            current.updatedAt = stoppedAt
                        }
                    })
            else {
                throw CRIShimMetadataStoreError.notFound(kind: .sandbox, id: metadata.id)
            }
            metadata = stoppedMetadata

            let finalSandboxObservation = try? await confirmedSandboxObservation(for: metadata)
            let finalSandboxSnapshot: SandboxSnapshot?
            if case .snapshot(let snapshot) = finalSandboxObservation {
                finalSandboxSnapshot = snapshot
            } else {
                finalSandboxSnapshot = nil
            }
            let finalWorkloads = workloadSnapshotsByID(finalSandboxSnapshot)
            for container in containers where container.state == .created || container.state == .running {
                var finalWorkloadSnapshot = finalWorkloads[container.runtimeWorkloadID]
                if finalWorkloadSnapshot.map(hasCompleteRuntimeExit) != true || finalWorkloadSnapshot?.exitCode == 0,
                    let observation = try? await confirmedWorkloadObservation(
                        for: container,
                        runtimeSandboxID: metadata.runtimeSandboxID,
                        confirmSuccessfulTerminal: true
                    ),
                    case .snapshot(let snapshot) = observation
                {
                    finalWorkloadSnapshot = snapshot
                }

                _ = try metadataStore.updateContainer(id: container.id) { current in
                    if let finalWorkloadSnapshot, finalWorkloadSnapshot.status == .stopped {
                        current = current.applying(workloadSnapshot: finalWorkloadSnapshot)
                    }
                    // A confirmed sandbox stop also terminates workloads that never started.
                    if current.state == .created || current.state == .running {
                        current.recordUnknownExit(at: stoppedAt)
                    }
                }
                await logManager.stop(containerID: container.id, removeState: false)
            }
        }

        if config.networkPolicy?.enabled == true {
            do {
                try await runtimeManager.removeSandboxPolicy(sandboxID: metadata.runtimeSandboxID)
            } catch {
                if !isNotFound(error) {
                    record(error)
                }
            }
        }

        if let networkName = sandboxNetworkName(metadata) {
            do {
                if let identityManager = cniManager as? any CRIShimCNIIdentityManaging {
                    try await identityManager.delete(
                        identity: cniSandboxIdentity(metadata),
                        networkName: networkName,
                        config: config
                    )
                } else {
                    try await cniManager.delete(
                        sandboxID: metadata.runtimeSandboxID,
                        networkName: networkName,
                        config: config
                    )
                }
            } catch {
                record(error)
            }
        }

        if let firstError {
            throw firstError
        }

        guard
            let updatedMetadata = try metadataStore.updateSandbox(
                id: metadata.id,
                { current in
                    current.networkLeaseID = nil
                    current.networkAttachments = []
                    if current.state != .released {
                        current.state = .stopped
                        current.updatedAt = Date()
                    }
                })
        else {
            throw CRIShimMetadataStoreError.notFound(kind: .sandbox, id: metadata.id)
        }
        metadata = updatedMetadata
    }

    private func resolveSandboxImage(reference: String) async throws -> CRIShimImageRecord {
        if let image = try await findOptionalImage(reference: reference) {
            return image
        }
        return try await sandboxImagePulls.pull(reference: reference) { [self] in
            // The request's GC protection ends when it times out. The shared pull
            // needs its own protection until the image is fully prepared.
            try await imageGCProtection.withProtectedImage(reference) {
                // Another pull may have completed between the initial lookup and
                // joining the coordinator, so resolve again before downloading.
                if let image = try await self.findOptionalImage(reference: reference) {
                    return image
                }
                return try await imageManager.pullImage(reference: reference, authentication: nil)
            }
        }
    }

    private func sandboxImageReference(
        request: Runtime_V1_RunPodSandboxRequest,
        handler: ResolvedRuntimeHandler
    ) throws -> String {
        guard let override = request.config.annotations[CRIShimPodAnnotation.sandboxImage] else {
            return handler.sandboxImage
        }
        let reference = override.trimmed
        guard !reference.isEmpty else {
            throw CRIShimError.invalidArgument("\(CRIShimPodAnnotation.sandboxImage) annotation must not be empty")
        }
        return reference
    }

    private func findImage(reference: String) async throws -> CRIShimImageRecord {
        if let image = try await findOptionalImage(reference: reference) {
            return image
        }
        throw CRIShimError.notFound("image not found: \(reference)")
    }

    private func findOptionalImage(reference: String) async throws -> CRIShimImageRecord? {
        try await imageManager.listImages(matching: reference, protectedReferences: []).first
    }
}

private func sandboxNetworkName(_ metadata: CRIShimSandboxMetadata) -> String? {
    guard metadata.networkLeaseID != nil || !metadata.networkAttachments.isEmpty else {
        return nil
    }
    if let network = metadata.network?.trimmed, !network.isEmpty {
        return network
    }
    return metadata.networkAttachments.first(where: { !$0.trimmed.isEmpty })
}

private func cniSandboxIdentity(_ metadata: CRIShimSandboxMetadata) -> CRIShimCNISandboxIdentity {
    CRIShimCNISandboxIdentity(
        runtimeSandboxID: metadata.runtimeSandboxID,
        criSandboxID: metadata.id,
        restoreRequestID: metadata.annotations[CRIShimMachineStateAnnotation.restoreRequestID],
        podUID: metadata.podUID
    )
}

private func workloadSnapshotsByID(_ sandboxSnapshot: SandboxSnapshot?) -> [String: WorkloadSnapshot] {
    guard let sandboxSnapshot else {
        return [:]
    }
    return sandboxSnapshot.workloads.reduce(into: [:]) { snapshots, workload in
        snapshots[workload.id] = workload
    }
}

private func hasCompleteRuntimeExit(_ snapshot: WorkloadSnapshot) -> Bool {
    snapshot.status == .stopped
        && snapshot.exitCode != nil
        && (snapshot.exitedAt?.timeIntervalSince1970 ?? 0) > 0
}

private func sandboxStartPreventedStop(_ error: any Error) -> Bool {
    guard let error = error as? ContainerizationError else { return false }
    if error.code == .internalError, let cause = error.cause {
        return sandboxStartPreventedStop(cause)
    }
    return error.code == .invalidState && error.message == "sandbox start is in progress; retry stop after it completes"
}

private func isNotFound(_ error: any Error) -> Bool {
    if CRIShimErrorMapper.disposition(for: error).kind == .notFound {
        return true
    }
    if let error = error as? ContainerizationError, let cause = error.cause {
        return isNotFound(cause)
    }
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
        return true
    }
    if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(POSIXErrorCode.ENOENT.rawValue) {
        return true
    }
    if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? any Error, isNotFound(underlyingError) {
        return true
    }
    let description = String(describing: error)
    if description.contains("notFound:") {
        return true
    }
    if description.contains("NSCocoaErrorDomain Code=\(NSFileNoSuchFileError)")
        || description.contains("NSPOSIXErrorDomain Code=\(Int(POSIXErrorCode.ENOENT.rawValue))")
        || description.contains("No such file or directory")
    {
        return true
    }
    return false
}

private func throwUnlessNotFound(_ error: any Error) throws {
    if !isNotFound(error) {
        throw error
    }
}

extension CRIShimSandboxMetadata.State {
    fileprivate var allowsContainerCreation: Bool {
        switch self {
        case .ready, .running:
            return true
        case .pending, .stopped, .released:
            return false
        }
    }
}

public final class CRIShimImageServiceProvider: Runtime_V1_ImageServiceAsyncProvider, @unchecked Sendable {
    private let imageManager: any CRIShimImageManaging
    private let protection: CRIShimImageGCProtection
    private let handlerLogger: CRIShimGRPCHandlerLogger
    private let images: (any CRIShimImageProvider)?

    public init(
        imageManager: any CRIShimImageManaging = ContainerKitCRIShimImageManager(),
        handlerLogger: CRIShimGRPCHandlerLogger = .imageService(),
        protection: CRIShimImageGCProtection = CRIShimImageGCProtection(),
        images: (any CRIShimImageProvider)? = nil
    ) {
        self.images = images
        self.imageManager = imageManager
        self.protection = protection
        self.handlerLogger = handlerLogger
    }

    public func listImages(
        request: Runtime_V1_ListImagesRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListImagesResponse {
        try await handlerLogger.handle(operation: CRIImageOperation.listImages.rawValue) {
            var response = Runtime_V1_ListImagesResponse()
            let reference = request.hasFilter && request.filter.hasImage ? try? CRIShimImageReference.resolve(request.filter.image) : nil
            let images = try await imageManager.listImages(matching: reference, protectedReferences: protection.references())
            response.images = images.map(makeCRIImage)
            for record in try await self.images?.list() ?? [] {
                if let reference, reference != record.reference, reference != record.digest, !record.repoDigests.contains(reference) { continue }
                response.images.append(makeCRIImage(record))
            }
            return response
        }
    }

    public func imageStatus(
        request: Runtime_V1_ImageStatusRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ImageStatusResponse {
        try await handlerLogger.handle(operation: CRIImageOperation.imageStatus.rawValue) {
            do {
                let reference = try CRIShimImageReference.resolve(request.image)
                var response = Runtime_V1_ImageStatusResponse()
                if let images, images.handles(reference) {
                    if let record = try await images.status(reference) { response.image = makeCRIImage(record) }
                    return response
                }
                let image = try await findImage(reference: reference)
                response.image = makeCRIImage(image)
                if request.verbose {
                    response.info = ["image": jsonString(image.info)]
                }
                return response
            } catch CRIShimError.notFound {
                return Runtime_V1_ImageStatusResponse()
            }
        }
    }

    public func removeImage(
        request: Runtime_V1_RemoveImageRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RemoveImageResponse {
        try await handlerLogger.handle(operation: CRIImageOperation.removeImage.rawValue) {
            let reference = try CRIShimImageReference.resolve(request.image)
            if let images, images.handles(reference) {
                try await images.remove(reference)
                return Runtime_V1_RemoveImageResponse()
            }
            try await protection.withRemoval { protectedReferences in
                let references = try removableCRIImageReferences(
                    await self.imageManager.listImages(), reference: reference, protectedReferences: protectedReferences
                )
                try await self.imageManager.removeImages(references: references)
            }
            return Runtime_V1_RemoveImageResponse()
        }
    }

    public func pullImage(
        request: Runtime_V1_PullImageRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_PullImageResponse {
        try await handlerLogger.handle(operation: CRIImageOperation.pullImage.rawValue) {
            let reference = try CRIShimImageReference.resolve(request.image)
            if let images, images.handles(reference) {
                var response = Runtime_V1_PullImageResponse()
                response.imageRef = try await images.pull(reference, request: request).digest
                return response
            }
            let authentication = try CRIShimImagePullAuthentication.resolve(request)
            let image = try await imageManager.pullImage(reference: reference, authentication: authentication)
            var response = Runtime_V1_PullImageResponse()
            response.imageRef = image.digest.isEmpty ? image.reference : image.digest
            return response
        }
    }

    public func imageFsInfo(
        request: Runtime_V1_ImageFsInfoRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ImageFsInfoResponse {
        try await handlerLogger.handle(operation: CRIImageOperation.imageFsInfo.rawValue) {
            let usage = try await imageManager.imageFilesystemUsage()
            var response = Runtime_V1_ImageFsInfoResponse()
            response.imageFilesystems = [makeCRIFilesystemUsage(usage)]
            return response
        }
    }

    private func findImage(reference: String) async throws -> CRIShimImageRecord {
        guard let image = try await imageManager.listImages(matching: reference, protectedReferences: protection.references()).first else {
            throw CRIShimError.notFound("image not found: \(reference)")
        }
        return image
    }
}

public enum CRIShimGRPCStatusMapper {
    public static func unsupportedError(_ operation: CRIRuntimeOperation) -> CRIShimError {
        CRIShimError.unsupported(CRIRuntimeOperationSurface.unsupportedReason(for: operation))
    }

    public static func unsupportedError(_ operation: CRIImageOperation) -> CRIShimError {
        CRIShimError.unsupported(CRIImageOperationSurface.unsupportedReason(for: operation))
    }

    public static func unsupported(_ operation: CRIRuntimeOperation) -> GRPCStatus {
        status(for: unsupportedError(operation))
    }

    public static func unsupported(_ operation: CRIImageOperation) -> GRPCStatus {
        status(for: unsupportedError(operation))
    }

    public static func status(for error: any Error) -> GRPCStatus {
        if let status = error as? GRPCStatus {
            return status
        }

        let disposition = CRIShimErrorMapper.disposition(for: error)
        let code: GRPCStatus.Code =
            switch disposition.kind {
            case .unsupported:
                .unimplemented
            case .invalidArgument:
                .invalidArgument
            case .notFound:
                .notFound
            case .unavailable:
                .unavailable
            case .internalError:
                .internalError
            }
        return GRPCStatus(code: code, message: disposition.message)
    }
}

extension Runtime_V1_RuntimeServiceAsyncProvider {
    public func runPodSandbox(
        request: Runtime_V1_RunPodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RunPodSandboxResponse {
        try await CRIShimGRPCHandlerLogger.runtimeService().handle(
            operation: CRIRuntimeOperation.runPodSandbox.rawValue
        ) {
            try CRIShimUnsupportedFieldValidator.validate(request)
            throw CRIShimGRPCStatusMapper.unsupportedError(.runPodSandbox)
        }
    }

    public func stopPodSandbox(
        request: Runtime_V1_StopPodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_StopPodSandboxResponse {
        try await unsupportedRuntime(.stopPodSandbox)
    }

    public func removePodSandbox(
        request: Runtime_V1_RemovePodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RemovePodSandboxResponse {
        try await unsupportedRuntime(.removePodSandbox)
    }

    public func podSandboxStatus(
        request: Runtime_V1_PodSandboxStatusRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_PodSandboxStatusResponse {
        try await unsupportedRuntime(.podSandboxStatus)
    }

    public func listPodSandbox(
        request: Runtime_V1_ListPodSandboxRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListPodSandboxResponse {
        try await unsupportedRuntime(.listPodSandbox)
    }

    public func createContainer(
        request: Runtime_V1_CreateContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_CreateContainerResponse {
        try await CRIShimGRPCHandlerLogger.runtimeService().handle(
            operation: CRIRuntimeOperation.createContainer.rawValue
        ) {
            try CRIShimUnsupportedFieldValidator.validate(request)
            throw CRIShimGRPCStatusMapper.unsupportedError(.createContainer)
        }
    }

    public func startContainer(
        request: Runtime_V1_StartContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_StartContainerResponse {
        try await unsupportedRuntime(.startContainer)
    }

    public func stopContainer(
        request: Runtime_V1_StopContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_StopContainerResponse {
        try await unsupportedRuntime(.stopContainer)
    }

    public func removeContainer(
        request: Runtime_V1_RemoveContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_RemoveContainerResponse {
        try await unsupportedRuntime(.removeContainer)
    }

    public func listContainers(
        request: Runtime_V1_ListContainersRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListContainersResponse {
        try await unsupportedRuntime(.listContainers)
    }

    public func containerStatus(
        request: Runtime_V1_ContainerStatusRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ContainerStatusResponse {
        try await unsupportedRuntime(.containerStatus)
    }

    public func updateContainerResources(
        request: Runtime_V1_UpdateContainerResourcesRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_UpdateContainerResourcesResponse {
        try await CRIShimGRPCHandlerLogger.runtimeService().handle(
            operation: CRIRuntimeOperation.updateContainerResources.rawValue
        ) {
            throw CRIShimError.invalidArgument("macOS VM resources cannot be updated in place; recreate the pod sandbox")
        }
    }

    public func reopenContainerLog(
        request: Runtime_V1_ReopenContainerLogRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ReopenContainerLogResponse {
        try await unsupportedRuntime(.reopenContainerLog)
    }

    public func execSync(
        request: Runtime_V1_ExecSyncRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ExecSyncResponse {
        try await unsupportedRuntime(.execSync)
    }

    public func exec(
        request: Runtime_V1_ExecRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ExecResponse {
        try await unsupportedRuntime(.exec)
    }

    public func attach(
        request: Runtime_V1_AttachRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_AttachResponse {
        try await unsupportedRuntime(.attach)
    }

    public func portForward(
        request: Runtime_V1_PortForwardRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_PortForwardResponse {
        try await unsupportedRuntime(.portForward)
    }

    public func containerStats(
        request: Runtime_V1_ContainerStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ContainerStatsResponse {
        try await unsupportedRuntime(.containerStats)
    }

    public func listContainerStats(
        request: Runtime_V1_ListContainerStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListContainerStatsResponse {
        try await unsupportedRuntime(.listContainerStats)
    }

    public func podSandboxStats(
        request: Runtime_V1_PodSandboxStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_PodSandboxStatsResponse {
        try await unsupportedRuntime(.podSandboxStats)
    }

    public func listPodSandboxStats(
        request: Runtime_V1_ListPodSandboxStatsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListPodSandboxStatsResponse {
        try await unsupportedRuntime(.listPodSandboxStats)
    }

    public func checkpointContainer(
        request: Runtime_V1_CheckpointContainerRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_CheckpointContainerResponse {
        try await unsupportedRuntime(.checkpointContainer)
    }

    public func getContainerEvents(
        request: Runtime_V1_GetEventsRequest,
        responseStream: GRPCAsyncResponseStreamWriter<Runtime_V1_ContainerEventResponse>,
        context: GRPCAsyncServerCallContext
    ) async throws {
        let _: Void = try await CRIShimGRPCHandlerLogger.runtimeService().handle(
            operation: CRIRuntimeOperation.getContainerEvents.rawValue
        ) {}
    }

    public func listMetricDescriptors(
        request: Runtime_V1_ListMetricDescriptorsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListMetricDescriptorsResponse {
        try await CRIShimGRPCHandlerLogger.runtimeService().handle(
            operation: CRIRuntimeOperation.listMetricDescriptors.rawValue
        ) {
            Runtime_V1_ListMetricDescriptorsResponse()
        }
    }

    public func listPodSandboxMetrics(
        request: Runtime_V1_ListPodSandboxMetricsRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_ListPodSandboxMetricsResponse {
        try await CRIShimGRPCHandlerLogger.runtimeService().handle(
            operation: CRIRuntimeOperation.listPodSandboxMetrics.rawValue
        ) {
            Runtime_V1_ListPodSandboxMetricsResponse()
        }
    }

    // Kubelet treats Unimplemented as a successful best-effort resize. Return
    // InvalidArgument so it cannot record an unchanged VM as resized.
    public func updatePodSandboxResources(
        request: Runtime_V1_UpdatePodSandboxResourcesRequest,
        context: GRPCAsyncServerCallContext
    ) async throws -> Runtime_V1_UpdatePodSandboxResourcesResponse {
        try await CRIShimGRPCHandlerLogger.runtimeService().handle(
            operation: CRIRuntimeOperation.updatePodSandboxResources.rawValue
        ) {
            throw CRIShimError.invalidArgument("macOS VM resources cannot be updated in place; recreate the pod sandbox")
        }
    }
}

private func makeRuntimeCondition(
    _ snapshot: CRIShimRuntimeConditionSnapshot
) -> Runtime_V1_RuntimeCondition {
    var condition = Runtime_V1_RuntimeCondition()
    condition.type = snapshot.type
    condition.status = snapshot.status
    condition.reason = snapshot.reason
    condition.message = snapshot.message
    return condition
}

func runtimeHandlers(from config: CRIShimConfig, additional: String?) -> [Runtime_V1_RuntimeHandler] {
    var handlers: [Runtime_V1_RuntimeHandler] = [makeRuntimeHandler(name: "")]
    var names = Set(config.runtimeHandlers.keys)
    if let additional { names.insert(additional) }
    handlers.append(contentsOf: names.sorted().map { makeRuntimeHandler(name: $0) })
    return handlers
}

private func makeRuntimeHandler(name: String) -> Runtime_V1_RuntimeHandler {
    var handler = Runtime_V1_RuntimeHandler()
    handler.name = name
    handler.features = Runtime_V1_RuntimeHandlerFeatures()
    return handler
}

private func makeCRIImage(_ image: CRIShimImageRecord) -> Runtime_V1_Image {
    var result = Runtime_V1_Image()
    result.id = image.digest
    if image.reference.contains("@") {
        result.repoDigests = [image.reference]
    } else {
        result.repoTags = [image.reference]
        result.repoDigests = image.repoDigests
    }
    result.size = image.size
    result.spec = makeImageSpec(image)
    result.pinned = image.pinned
    return result
}

private func makeImageSpec(_ image: CRIShimImageRecord) -> Runtime_V1_ImageSpec {
    var spec = Runtime_V1_ImageSpec()
    spec.image = image.reference
    spec.annotations = image.annotations
    return spec
}

private func makeCRIFilesystemUsage(_ usage: CRIShimImageFilesystemUsage) -> Runtime_V1_FilesystemUsage {
    var filesystem = Runtime_V1_FilesystemUsage()
    filesystem.timestamp = usage.timestampNanoseconds

    var identifier = Runtime_V1_FilesystemIdentifier()
    identifier.mountpoint = usage.mountpoint
    filesystem.fsID = identifier

    var usedBytes = Runtime_V1_UInt64Value()
    usedBytes.value = usage.usedBytes
    filesystem.usedBytes = usedBytes

    if let inodesUsedValue = usage.inodesUsed {
        var inodesUsed = Runtime_V1_UInt64Value()
        inodesUsed.value = inodesUsedValue
        filesystem.inodesUsed = inodesUsed
    }

    return filesystem
}

extension CRIShimImageRecord {
    fileprivate var info: [String: String] {
        [
            "digest": digest,
            "reference": reference,
            "size": String(size),
        ]
    }
}

private func jsonString(_ value: [String: String]) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(value) else {
        return "{}"
    }
    return String(decoding: data, as: UTF8.self)
}
