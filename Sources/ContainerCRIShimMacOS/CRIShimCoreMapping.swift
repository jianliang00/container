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
import ContainerResource
import ContainerizationOCI
import CryptoKit
import Foundation

func makeCRIShimSandboxMetadata(
    id: String,
    request: Runtime_V1_RunPodSandboxRequest,
    handler: ResolvedRuntimeHandler,
    now: Date = Date()
) throws -> CRIShimSandboxMetadata {
    let sandboxID = id.trimmed
    guard !sandboxID.isEmpty else {
        throw CRIShimError.invalidArgument("sandbox id is required")
    }

    let config = request.config
    let runtimeSandboxID: String
    if config.annotations[CRIShimMachineStateAnnotation.enabled] == "true" {
        runtimeSandboxID = try requireSafeIdentifier(
            config.annotations[CRIShimMachineStateAnnotation.persistenceID],
            annotation: CRIShimMachineStateAnnotation.persistenceID,
            maximumLength: 64
        )
    } else {
        runtimeSandboxID = sandboxID
    }
    return CRIShimSandboxMetadata(
        id: sandboxID,
        runtimeSandboxID: runtimeSandboxID,
        podUID: emptyStringAsNil(config.metadata.uid),
        namespace: emptyStringAsNil(config.metadata.namespace),
        name: emptyStringAsNil(config.metadata.name),
        attempt: config.metadata.attempt,
        runtimeHandler: handler.name ?? "",
        sandboxImage: handler.sandboxImage,
        network: handler.network,
        labels: config.labels,
        annotations: config.annotations,
        state: .pending,
        createdAt: now,
        updatedAt: now
    )
}

func makeCRIShimSandboxConfiguration(
    id: String,
    request: Runtime_V1_RunPodSandboxRequest,
    handler: ResolvedRuntimeHandler,
    sandboxImage: CRIShimImageRecord,
    metadata: CRIShimSandboxMetadata? = nil,
    networkMTUOverride: UInt32? = nil,
    vmnetDisconnectRecovery: ContainerConfiguration.MacOSGuestOptions.VMNetDisconnectRecovery = .disabled,
    vmnetRecoveryStatePath: String? = nil,
    vmnetRecoveryRequestPath: String? = nil,
    vmnetRecoveryBootSessionID: String? = nil,
    machineStateConfig: MachineStateConfig? = nil
) throws -> ContainerConfiguration {
    let sandboxID = id.trimmed
    guard !sandboxID.isEmpty else {
        throw CRIShimError.invalidArgument("sandbox id is required")
    }
    let machineState = try makeCRIShimMachineStateMapping(
        annotations: request.config.annotations,
        nodeConfig: machineStateConfig,
        imageParentCount: sandboxImage.nativeASIFParentCount
    )

    if sandboxImage.bootOS == .linux, machineState.machineState != nil {
        throw CRIShimError.unsupported("linux EFI environments require cold boot with a private disk")
    }

    var configuration = ContainerConfiguration(
        id: metadata?.runtimeSandboxID ?? sandboxID,
        image: try makeCRIShimImageDescription(sandboxImage, requestedReference: handler.sandboxImage),
        process: ProcessConfiguration(
            executable: "/bin/sh",
            arguments: ["-c", "trap : TERM INT; while :; do sleep 3600; done"],
            environment: [],
            workingDirectory: "/",
            terminal: false,
            user: .id(uid: 0, gid: 0)
        )
    )
    configuration.platform = Platform(
        arch: handler.workloadPlatform.architecture ?? "arm64",
        os: handler.workloadPlatform.os ?? "darwin"
    )
    configuration.runtimeHandler = "container-runtime-macos"
    configuration.labels = request.config.labels
    if request.config.hasDnsConfig {
        let dns = request.config.dnsConfig
        configuration.dns = ContainerConfiguration.DNSConfiguration(
            nameservers: dns.servers,
            searchDomains: dns.searches,
            options: dns.options
        )
    }
    if handler.usesPodNetworking {
        let hostname = machineState.machineState?.persistenceID ?? sandboxID
        configuration.networks = [
            AttachmentConfiguration(
                network: handler.network,
                options: AttachmentOptions(
                    hostname: hostname,
                    mtu: networkMTUOverride ?? handler.networkMTU
                )
            )
        ]
    }
    let resources = try resolveCRIShimPodResources(annotations: request.config.annotations, defaults: handler.resources)
    configuration.resources.cpus = resources.cpus
    configuration.resources.memoryInBytes = resources.memoryInBytes
    if let metadata {
        configuration.labels[CRIShimCoreLabel.sandboxMetadata] = try makeCRIShimCoreMetadataLabel(metadata)
    }
    configuration.macosGuest = ContainerConfiguration.MacOSGuestOptions(
        snapshotEnabled: machineState.machineState != nil,
        guiEnabled: handler.guiEnabled,
        agentPort: 27_000,
        networkBackend: try makeCRIShimMacOSNetworkBackend(handler.networkBackend),
        vmnetDisconnectRecovery: vmnetDisconnectRecovery,
        vmnetRecoveryStatePath: vmnetRecoveryStatePath,
        vmnetRecoveryRequestPath: vmnetRecoveryRequestPath,
        vmnetRecoveryBootSessionID: vmnetRecoveryBootSessionID,
        blockDevices: machineState.blockDevices,
        machineState: machineState.machineState
    )
    configuration.macosGuest?.bootOS = sandboxImage.bootOS
    return configuration
}

enum CRIShimCoreLabel {
    static let sandboxMetadata = "org.apple.container.cri.macos.sandbox-metadata"
}

func makeCRIShimCoreMetadataLabel(_ metadata: CRIShimSandboxMetadata) throws -> String {
    let data = try JSONEncoder.criShimMetadataEncoder.encode(metadata)
    return String(decoding: data, as: UTF8.self)
}

func decodeCRIShimCoreSandboxMetadataLabel(_ labels: [String: String]) -> CRIShimSandboxMetadata? {
    guard let value = labels[CRIShimCoreLabel.sandboxMetadata] else {
        return nil
    }
    return try? JSONDecoder.criShimMetadataDecoder.decode(CRIShimSandboxMetadata.self, from: Data(value.utf8))
}

func removeCRIShimCoreLabels(_ labels: [String: String]) -> [String: String] {
    labels.filter { key, _ in key != CRIShimCoreLabel.sandboxMetadata }
}

public func makeCRIShimContainerMetadata(
    id: String,
    request: Runtime_V1_CreateContainerRequest,
    sandbox: CRIShimSandboxMetadata,
    now: Date = Date()
) throws -> CRIShimContainerMetadata {
    let containerID = id.trimmed
    guard !containerID.isEmpty else {
        throw CRIShimError.invalidArgument("container id is required")
    }

    let config = request.config
    let image = try CRIShimImageReference.resolve(config.image)
    let runtimeWorkloadID = try makeCRIShimRuntimeWorkloadID(
        criContainerID: containerID,
        request: request,
        sandbox: sandbox
    )
    return CRIShimContainerMetadata(
        id: containerID,
        sandboxID: sandbox.id,
        runtimeWorkloadID: runtimeWorkloadID,
        name: containerName(from: config),
        attempt: config.metadata.attempt,
        image: image,
        runtimeHandler: sandbox.runtimeHandler,
        labels: config.labels,
        annotations: config.annotations,
        command: config.command,
        args: config.args,
        workingDirectory: emptyStringAsNil(config.workingDir),
        logPath: makeCRIShimLogPath(
            logDirectory: request.sandboxConfig.logDirectory,
            logPath: config.logPath
        ),
        state: .created,
        createdAt: now
    )
}

func makeCRIShimImageDescription(
    _ image: CRIShimImageRecord,
    requestedReference: String
) throws -> ImageDescription {
    let digest = image.digest.trimmed
    guard !digest.isEmpty else {
        throw CRIShimError.invalidArgument("image \(requestedReference) is missing a resolved digest")
    }

    let mediaType = image.mediaType.trimmed
    guard !mediaType.isEmpty else {
        throw CRIShimError.invalidArgument("image \(requestedReference) is missing a descriptor media type")
    }

    return ImageDescription(
        reference: image.reference.trimmed.isEmpty ? requestedReference : image.reference,
        descriptor: Descriptor(
            mediaType: mediaType,
            digest: digest,
            size: Int64(min(image.size, UInt64(Int64.max))),
            annotations: image.annotations.isEmpty ? nil : image.annotations
        )
    )
}

func makeCRIShimWorkloadConfiguration(
    id: String,
    request: Runtime_V1_CreateContainerRequest,
    workloadImageDigest: String? = nil,
    sandbox: CRIShimSandboxMetadata? = nil
) throws -> WorkloadConfiguration {
    let containerID = id.trimmed
    guard !containerID.isEmpty else {
        throw CRIShimError.invalidArgument("container id is required")
    }

    let config = request.config
    let image = try CRIShimImageReference.resolve(config.image)
    let paths = try readOnlyProjectionShares(sandbox?.annotations ?? [:], container: containerName(from: config))
    let mounts = try makeCRIShimMountPlan(config.mounts, sharePaths: paths)
    return WorkloadConfiguration(
        id: containerID,
        processConfiguration: makeProcessConfiguration(config),
        mounts: mounts.filesystems,
        readOnlyFiles: mounts.readOnlyFiles,
        workloadImageReference: image,
        workloadImageDigest: emptyStringAsNil(workloadImageDigest ?? ""),
        executionIdentity: try makeCRIShimWorkloadExecutionIdentity(
            request: request,
            workloadImageDigest: workloadImageDigest,
            sandbox: sandbox,
            mounts: mounts.filesystems
        )
    )
}

private struct CRIShimWorkloadLaunchFingerprintInput: Codable {
    struct Mount: Codable {
        let type: Filesystem.FSType
        let source: String
        let destination: String
        let options: [String]
    }

    let schemaVersion: Int
    let imageDigest: String
    let containerName: String
    let containerAttempt: UInt32
    let processConfiguration: ProcessConfiguration
    let mounts: [Mount]
}

private func makeCRIShimWorkloadExecutionIdentity(
    request: Runtime_V1_CreateContainerRequest,
    workloadImageDigest: String?,
    sandbox: CRIShimSandboxMetadata?,
    mounts: [Filesystem]
) throws -> WorkloadExecutionIdentity? {
    guard let sandbox,
        sandbox.annotations[CRIShimMachineStateAnnotation.enabled] == "true"
    else {
        return nil
    }
    let machineState = try decodeEnabledMachineStateAnnotationValues(sandbox.annotations)

    let name = containerName(from: request.config)
    // Kubernetes resets the CRI attempt to zero when it recreates a Pod. Use
    // the attempt-zero representation as the stable logical container slot so
    // an execution captured after an in-Pod restart can be adopted by the
    // replacement Pod. This also preserves compatibility with identity records
    // written by the original schema for attempt-zero containers.
    let logicalAttempt: UInt32 = 0
    let executionID = stableRuntimeWorkloadID(
        persistenceID: machineState.persistenceID,
        containerName: name,
        logicalAttempt: logicalAttempt
    )
    let digest = emptyStringAsNil(workloadImageDigest ?? "") ?? "unresolved"
    let fingerprintInput = CRIShimWorkloadLaunchFingerprintInput(
        schemaVersion: 1,
        imageDigest: digest,
        containerName: name,
        containerAttempt: logicalAttempt,
        // Values are consumed only by this in-memory digest. The persisted
        // identity never contains environment values or credentials.
        processConfiguration: makeProcessConfiguration(request.config),
        mounts: mounts.map {
            .init(
                type: $0.type,
                source: $0.source,
                destination: $0.destination,
                options: $0.options.sorted()
            )
        }.sorted {
            if $0.destination != $1.destination { return $0.destination < $1.destination }
            if $0.source != $1.source { return $0.source < $1.source }
            return $0.options.lexicographicallyPrecedes($1.options)
        }
    )
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let launchFingerprint = "sha256:\(sha256Hex(try encoder.encode(fingerprintInput)))"
    let podIncarnation = sandbox.podUID ?? sandbox.id
    let incarnation = "sha256:\(sha256Hex(Data("\(podIncarnation)\u{0}\(name)\u{0}\(request.config.metadata.attempt)".utf8)))"

    let restoreBinding: WorkloadExecutionIdentity.RestoreBinding?
    if machineState.restoreStateID != nil {
        guard let generation = machineState.restoreStateGeneration else {
            throw CRIShimError.invalidArgument("persisted macOS VM restore generation is incomplete")
        }
        restoreBinding = try .init(executionID: executionID, generation: generation)
    } else {
        restoreBinding = nil
    }
    return try WorkloadExecutionIdentity(
        executionID: executionID,
        launchFingerprint: launchFingerprint,
        incarnation: incarnation,
        restoreBinding: restoreBinding
    )
}

private func makeCRIShimRuntimeWorkloadID(
    criContainerID: String,
    request: Runtime_V1_CreateContainerRequest,
    sandbox: CRIShimSandboxMetadata
) throws -> String {
    guard sandbox.annotations[CRIShimMachineStateAnnotation.enabled] == "true" else {
        return criContainerID
    }
    let machineState = try decodeEnabledMachineStateAnnotationValues(sandbox.annotations)
    return stableRuntimeWorkloadID(
        persistenceID: machineState.persistenceID,
        containerName: containerName(from: request.config),
        logicalAttempt: 0
    )
}

private func stableRuntimeWorkloadID(
    persistenceID: String,
    containerName: String,
    logicalAttempt: UInt32
) -> String {
    let nameDigest = sha256Hex(Data("\(containerName)\u{0}\(logicalAttempt)".utf8))
    return "\(persistenceID):container:\(nameDigest.prefix(24))"
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func makeCRIShimMacOSNetworkBackend(
    _ value: String
) throws -> ContainerConfiguration.MacOSGuestOptions.NetworkBackend {
    switch value.trimmed {
    case "virtualizationNAT":
        return .virtualizationNAT
    case "vmnetShared":
        return .vmnetShared
    default:
        throw CRIShimError.invalidArgument("unsupported macOS network backend: \(value)")
    }
}

func makeCRIShimMounts(_ mounts: [Runtime_V1_Mount]) throws -> [Filesystem] {
    try makeCRIShimMountPlan(mounts).filesystems
}

func makeCRIShimReadOnlyFileInjections(_ mounts: [Runtime_V1_Mount]) throws -> [ReadOnlyFileInjection] {
    try makeCRIShimMountPlan(mounts).readOnlyFiles
}

private struct CRIShimMountPlan {
    var filesystems: [Filesystem]
    var readOnlyFiles: [ReadOnlyFileInjection]
}

private enum CRIShimHostPathMount {
    case directory(Filesystem)
    case regularFile(ReadOnlyFileInjection)
    case ignored
}

private func readOnlyProjectionShares(_ annotations: [String: String], container: String) throws -> Set<String> {
    guard let raw = annotations["container-macos.io/read-only-projection-shares"] else { return [] }
    guard let selections = try? JSONDecoder().decode([String: [String]].self, from: Data(raw.utf8)),
        !selections.isEmpty, selections.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty && $0.value.allSatisfy { $0.hasPrefix("/") } && Set($0.value).count == $0.value.count })
    else {
        throw CRIShimError.invalidArgument("invalid read-only projection share declaration")
    }
    return Set(selections[container] ?? [])
}

private func makeCRIShimMountPlan(_ mounts: [Runtime_V1_Mount], sharePaths: Set<String> = []) throws -> CRIShimMountPlan {
    var matched: Set<String> = []
    var filesystems: [Filesystem] = []
    var readOnlyFiles: [ReadOnlyFileInjection] = []
    filesystems.reserveCapacity(mounts.count)
    readOnlyFiles.reserveCapacity(mounts.count)

    for mount in mounts {
        switch try makeCRIShimHostPathMount(mount) {
        case .directory(var filesystem):
            if sharePaths.contains(filesystem.destination) {
                let share = MacOSGuestMountMapping.HostPathShare(name: "", source: filesystem.source, guestPath: filesystem.destination, readOnly: filesystem.options.readonly)
                guard share.isKubernetesProjection, matched.insert(filesystem.destination).inserted else {
                    throw CRIShimError.invalidArgument("shared projection requires one read-only kubelet directory mount at \(filesystem.destination)")
                }
                filesystem.options.append(MacOSGuestMountMapping.shareProjectionOption)
            }
            filesystems.append(filesystem)
        case .regularFile(let injection):
            readOnlyFiles.append(injection)
        case .ignored:
            break
        }
    }

    guard matched == sharePaths else {
        throw CRIShimError.invalidArgument("declared shared projection has no matching kubelet directory mount")
    }

    do {
        return CRIShimMountPlan(
            filesystems: try MacOSGuestMountMapping.mergeHostPathMounts([filesystems]),
            readOnlyFiles: try mergeReadOnlyFileInjections(readOnlyFiles)
        )
    } catch let error as MacOSGuestMountMapping.Error {
        throw CRIShimError.invalidArgument(error.localizedDescription)
    }
}

private func makeCRIShimHostPathMount(_ mount: Runtime_V1_Mount) throws -> CRIShimHostPathMount {
    guard !mount.hasImage else {
        throw CRIShimError.unsupported("CRI image mounts are not supported for macOS guest workloads")
    }
    guard mount.propagation == .propagationPrivate else {
        throw CRIShimError.unsupported("CRI mount propagation must be private for macOS guest workloads")
    }
    guard !mount.selinuxRelabel else {
        throw CRIShimError.unsupported("SELinux relabeling is not supported for macOS guest workloads")
    }
    guard mount.uidMappings.isEmpty, mount.gidMappings.isEmpty else {
        throw CRIShimError.unsupported("ID-mapped mounts are not supported for macOS guest workloads")
    }
    guard !mount.recursiveReadOnly else {
        throw CRIShimError.unsupported("recursive read-only mounts are not supported for macOS guest workloads")
    }

    let hostPath = mount.hostPath.trimmed
    guard !hostPath.isEmpty else {
        throw CRIShimError.invalidArgument("CRI mount host_path is required")
    }
    guard hostPath.hasPrefix("/") else {
        throw CRIShimError.invalidArgument("CRI mount host_path must be absolute")
    }

    let containerPath = mount.containerPath.trimmed
    guard !containerPath.isEmpty else {
        throw CRIShimError.invalidArgument("CRI mount container_path is required")
    }
    guard containerPath.hasPrefix("/") else {
        throw CRIShimError.invalidArgument("CRI mount container_path must be absolute")
    }

    let hostURL = URL(fileURLWithPath: hostPath).standardizedFileURL
    let containerURL = URL(fileURLWithPath: containerPath).standardizedFileURL
    if containerURL.path == "/dev/termination-log" {
        return .ignored
    }

    var isDirectory = ObjCBool(false)
    guard FileManager.default.fileExists(atPath: hostURL.path, isDirectory: &isDirectory) else {
        throw CRIShimError.invalidArgument("CRI mount host_path must exist: \(hostURL.path)")
    }
    if !isDirectory.boolValue {
        return .regularFile(
            ReadOnlyFileInjection(
                source: hostURL.path,
                destination: containerURL.path
            )
        )
    }

    var options: MountOptions = []
    if mount.readonly {
        options.append("ro")
    }
    return .directory(.virtiofs(source: hostURL.path, destination: containerURL.path, options: options))
}

private func mergeReadOnlyFileInjections(_ injections: [ReadOnlyFileInjection]) throws -> [ReadOnlyFileInjection] {
    var merged: [ReadOnlyFileInjection] = []
    var seenKeys: Set<String> = []
    var sourcesByDestination: [String: String] = [:]

    for injection in injections {
        let source = URL(fileURLWithPath: injection.source).standardizedFileURL.path
        let destination = URL(fileURLWithPath: injection.destination).standardizedFileURL.path
        if let existingSource = sourcesByDestination[destination], existingSource != source {
            throw CRIShimError.invalidArgument(
                "macOS guest read-only file destination has conflicting hostPath mappings: \(destination)"
            )
        }

        sourcesByDestination[destination] = source
        let key = "\(source)\u{0}\(destination)\u{0}\(injection.overwrite)"
        if seenKeys.insert(key).inserted {
            merged.append(
                ReadOnlyFileInjection(
                    source: source,
                    destination: destination,
                    mode: injection.mode,
                    overwrite: injection.overwrite
                )
            )
        }
    }

    return merged
}

private func makeProcessConfiguration(_ config: Runtime_V1_ContainerConfig) -> ProcessConfiguration {
    let command = config.command
    let executable = command.first ?? ""
    let arguments =
        if command.isEmpty {
            config.args
        } else {
            Array(command.dropFirst()) + config.args
        }

    return ProcessConfiguration(
        executable: executable,
        arguments: arguments,
        environment: config.envs.map { "\($0.key)=\($0.value)" },
        workingDirectory: config.workingDir.isEmpty ? "/" : config.workingDir,
        terminal: config.tty,
        user: .id(uid: 0, gid: 0)
    )
}

private func makeCRIShimLogPath(logDirectory: String, logPath: String) -> String? {
    let normalizedLogPath = logPath.trimmed
    guard !normalizedLogPath.isEmpty else {
        return nil
    }

    if normalizedLogPath.hasPrefix("/") {
        return URL(fileURLWithPath: normalizedLogPath).standardizedFileURL.path
    }

    let normalizedLogDirectory = logDirectory.trimmed
    guard !normalizedLogDirectory.isEmpty else {
        return normalizedLogPath
    }

    return URL(fileURLWithPath: normalizedLogDirectory)
        .appendingPathComponent(normalizedLogPath)
        .standardizedFileURL
        .path
}

private func containerName(from config: Runtime_V1_ContainerConfig) -> String {
    let name = config.metadata.name.trimmed
    guard !name.isEmpty else {
        return config.image.image.trimmed
    }
    return name
}

private func emptyStringAsNil(_ value: String) -> String? {
    let trimmed = value.trimmed
    return trimmed.isEmpty ? nil : trimmed
}
