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

import ContainerAPIClient
import ContainerImagesServiceClient
import ContainerResource
import ContainerRuntimeClient
import ContainerXPC
import Containerization
import ContainerizationArchive
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Logging
import NIO
import RuntimeMacOSSidecarShared
import SocketForwarder
import TerminalProgress

final class AttachmentOutputPump: @unchecked Sendable {
    private let fileHandle: FileHandle
    private let writeQueue: DispatchQueue
    private let maxBufferedBytes: Int
    private let onFailure: @Sendable (String) -> Void

    private let lock = NSLock()
    private var pendingWrites: [Data] = []
    private var bufferedBytes = 0
    private var draining = false
    private var closed = false

    init(
        fileHandle: FileHandle,
        label: String,
        maxBufferedBytes: Int = 1 << 20,
        onFailure: @escaping @Sendable (String) -> Void
    ) {
        self.fileHandle = fileHandle
        self.writeQueue = DispatchQueue(label: label)
        self.maxBufferedBytes = maxBufferedBytes
        self.onFailure = onFailure
    }

    func enqueue(_ data: Data) {
        guard !data.isEmpty else {
            return
        }

        let result = lock.withLock { () -> (scheduleDrain: Bool, failureMessage: String?) in
            guard !closed else {
                return (false, nil)
            }
            if bufferedBytes + data.count > maxBufferedBytes {
                closed = true
                pendingWrites.removeAll(keepingCapacity: false)
                bufferedBytes = 0
                draining = false
                return (false, "attachment output buffer exceeded \(maxBufferedBytes) bytes")
            }

            pendingWrites.append(data)
            bufferedBytes += data.count
            guard !draining else {
                return (false, nil)
            }
            draining = true
            return (true, nil)
        }

        if let failureMessage = result.failureMessage {
            try? fileHandle.close()
            onFailure(failureMessage)
            return
        }
        guard result.scheduleDrain else {
            return
        }

        writeQueue.async { [self] in
            drain()
        }
    }

    func close() {
        let shouldClose = lock.withLock {
            guard !closed else {
                return false
            }
            closed = true
            pendingWrites.removeAll(keepingCapacity: false)
            bufferedBytes = 0
            return true
        }

        guard shouldClose else {
            return
        }
        try? fileHandle.close()
    }

    private func drain() {
        while true {
            let nextWrite: Data? = lock.withLock {
                guard !closed || !pendingWrites.isEmpty else {
                    draining = false
                    return nil
                }
                guard !pendingWrites.isEmpty else {
                    draining = false
                    return nil
                }

                let next = pendingWrites.removeFirst()
                bufferedBytes -= next.count
                return next
            }

            guard let nextWrite else {
                return
            }

            do {
                try fileHandle.write(contentsOf: nextWrite)
            } catch {
                let shouldNotify = lock.withLock {
                    guard !closed else {
                        return false
                    }
                    closed = true
                    pendingWrites.removeAll(keepingCapacity: false)
                    bufferedBytes = 0
                    draining = false
                    return true
                }
                try? fileHandle.close()
                if shouldNotify {
                    onFailure("failed to write attachment stream: \(error.localizedDescription)")
                }
                return
            }
        }
    }
}

public actor MacOSSandboxService {
    private static let defaultAgentPort: UInt32 = 27000
    private static let guestAgentLogGuestPath = "/var/log/container-macos-guest-agent.log"
    private static let guestWorkloadsRootPath = "/var/lib/container/workloads"
    private static let primaryAttachmentID = "__primary__"
    private static let closedWorkloadSessionLifetime: TimeInterval = 30
    private static let maximumClosedWorkloadSessionCount = 256

    private enum State: Equatable {
        case created
        case booted
        case running
        case stopping
        case stopped(Int32)
        case shuttingDown
    }

    struct WorkloadLogFiles {
        let stdoutURL: URL
        let stderrURL: URL
        let stdoutHandle: FileHandle
        let stderrHandle: FileHandle
        let stdioHandle: FileHandle?
    }

    struct Session {
        struct Attachment {
            let id: String
            let stdin: FileHandle?
            var stdinPump: AttachmentInputPump?
            var stdoutPump: AttachmentOutputPump?
            var stderrPump: AttachmentOutputPump?
            let takesControl: Bool
            var stdinClosed: Bool = false
        }

        let processID: String
        var config: ProcessConfiguration
        let targetWorkloadID: String?
        let includeInSnapshots: Bool
        let stdoutLogURL: URL
        let stderrLogURL: URL
        var stdoutLogHandle: FileHandle?
        var stderrLogHandle: FileHandle?
        var stdioLogHandle: FileHandle?
        var stdoutLogWriter: ProcessLogWriter?
        var stderrLogWriter: ProcessLogWriter?
        var stdioLogWriter: ProcessLogWriter?
        var attachments: [String: Attachment] = [:]
        var controllerAttachmentID: String?
        var started: Bool = false
        var startedAt: Date?
        var exitStatus: ExitStatus?
        var lastAgentError: String?
        var lastStderr: String?
        var durableEventCursor: UInt64 = 0
        var adoptionReceipt: WorkloadAdoptionReceipt?
    }

    struct WorkloadRecord {
        let id: String
        var configuration: WorkloadConfiguration
        var sessionID: String?
        var startedAt: Date?
        var exitStatus: ExitStatus?
        var stdoutLogPath: String
        var stderrLogPath: String
    }

    private struct ClosedWorkloadSession {
        let workloadID: String
        let fallbackExitedAt: Date
        let expiresAt: Date
    }

    struct SidecarHandle {
        let launchLabel: String
        let client: MacOSSidecarClient
    }

    struct SessionWaiter {
        let id: UUID
        let continuation: CheckedContinuation<ExitStatus, Never>
    }

    let root: URL
    private let connection: xpc_connection_t?
    let log: Logger
    private let contentStore: any ContentStore
    let networkControl: SandboxNetworkControl

    private var sandboxState: State = .created
    private var sandboxFailureReason: SandboxFailureReason?
    var configuration: ContainerConfiguration?
    private var sandboxImageConfig: ContainerizationOCI.Image?
    private var sandboxImageConfigResolved = false
    var sessions: [String: Session] = [:]
    private var workloads: [String: WorkloadRecord] = [:]
    private var workloadSessions: [String: String] = [:]
    private var closedWorkloadSessions: [String: ClosedWorkloadSession] = [:]
    private var externalProcessIDs: Set<String> = []
    private var waiters: [String: [SessionWaiter]] = [:]
    var projectedVolumeTask: Task<Void, Never>?
    var projectedVolumeGenerations: [String: String] = [:]
    var projectedVolumeFailures: Set<String> = []
    var guestMountsPrepared = false
    var guestMountPreparation: Task<Void, Error>?
    var readOnlyInjectionsPrepared = false
    private var guestAgentLogCaptureProcessID: String?

    var logHandle: FileHandle?
    private var bootLogHandle: FileHandle?
    var sidecarHandle: SidecarHandle?
    var sidecarEventPump: SidecarEventPump?
    var sidecarEventPumpTask: Task<Void, Never>?
    var machineStateLeaseFD: Int32 = -1
    private var sidecarControlRecoveryInProgress = false
    private var eventLoopGroup: MultiThreadedEventLoopGroup?
    private var socketForwarders: [SocketForwarderResult] = []

    public init(
        root: URL,
        connection: xpc_connection_t? = nil,
        log: Logger,
        contentStore: any ContentStore = RemoteContentStoreClient(),
        networkControl: SandboxNetworkControl = .live
    ) {
        self.root = root
        self.connection = connection
        self.log = log
        self.contentStore = contentStore
        self.networkControl = networkControl
    }

    deinit {
        projectedVolumeTask?.cancel()
        guestMountPreparation?.cancel()
        for forwarder in socketForwarders {
            forwarder.close()
        }
        if let eventLoopGroup {
            try? eventLoopGroup.syncShutdownGracefully()
        }
    }

    private var layout: MacOSSandboxLayout {
        MacOSSandboxLayout(root: root)
    }
}

extension SocketForwarderProtocol {
    fileprivate var publishProtocol: PublishProtocol {
        switch self {
        case .tcp:
            return .tcp
        case .udp:
            return .udp
        }
    }
}

// MARK: - Route handlers

extension MacOSSandboxService {
    @Sendable
    public func createEndpoint(_ message: XPCMessage) async throws -> XPCMessage {
        guard let connection else {
            throw ContainerizationError(.invalidState, message: "sandbox service has no XPC connection")
        }
        let endpoint = xpc_endpoint_create(connection)
        let reply = message.reply()
        reply.set(key: RuntimeKeys.runtimeServiceEndpoint.rawValue, value: endpoint)
        return reply
    }

    @Sendable
    public func createSandbox(_ message: XPCMessage) async throws -> XPCMessage {
        _ = try await prepareSandboxIfNeeded()
        return message.reply()
    }

    @Sendable
    public func startSandbox(_ message: XPCMessage) async throws -> XPCMessage {
        let progressUpdateService = ProgressUpdateService(message: message)
        let hasPresentGUI = message.contains(key: RuntimeKeys.presentGUI.rawValue)
        let presentGUI =
            hasPresentGUI
            ? message.bool(key: RuntimeKeys.presentGUI.rawValue)
            : true
        log.info(
            "macOS runtime startSandbox request",
            metadata: [
                "has_present_gui": "\(hasPresentGUI)",
                "present_gui": "\(presentGUI)",
                "state": "\(sandboxState)",
            ])
        try await startSandboxIfNeeded(
            stdio: message.stdio(),
            presentGUI: presentGUI,
            progressUpdate: progressUpdateService?.handler
        )
        return message.reply()
    }

    @Sendable
    public func showGUI(_ message: XPCMessage) async throws -> XPCMessage {
        log.info("macOS runtime showGUI request", metadata: ["state": "\(sandboxState)"])
        try await showGUIWindowViaSidecar()
        return message.reply()
    }

    @Sendable
    public func bootstrap(_ message: XPCMessage) async throws -> XPCMessage {
        guard case .created = sandboxState else {
            throw ContainerizationError(.invalidState, message: "container expected to be in created state, got: \(sandboxState)")
        }
        let progressUpdateService = ProgressUpdateService(message: message)
        let config = try await prepareSandboxIfNeeded(progressUpdate: progressUpdateService?.handler)
        let hasPresentGUI = message.contains(key: RuntimeKeys.presentGUI.rawValue)
        let presentGUI =
            hasPresentGUI
            ? message.bool(key: RuntimeKeys.presentGUI.rawValue)
            : true
        log.info(
            "macOS runtime bootstrap request",
            metadata: [
                "id": "\(config.id)",
                "has_present_gui": "\(hasPresentGUI)",
                "present_gui": "\(presentGUI)",
                "state": "\(sandboxState)",
            ])
        try await startSandboxIfNeeded(
            stdio: message.stdio(),
            presentGUI: presentGUI,
            progressUpdate: progressUpdateService?.handler
        )
        try await startWorkloadIfNeeded(workloadID: config.id)
        return message.reply()
    }

    @Sendable
    public func createWorkload(_ message: XPCMessage) async throws -> XPCMessage {
        let id = try message.id()
        try await createWorkloadIfNeeded(
            workloadConfiguration: try message.workloadConfiguration(id: id),
            stdio: message.stdio()
        )
        return message.reply()
    }

    @Sendable
    public func startWorkload(_ message: XPCMessage) async throws -> XPCMessage {
        let workloadID = try message.id()
        try await startWorkloadIfNeeded(workloadID: workloadID)
        return message.reply()
    }

    @Sendable
    public func attachWorkload(_ message: XPCMessage) async throws -> XPCMessage {
        let workloadID = try message.id()
        let attachmentID = try message.attachmentIdentifier()
        let options = try message.attachOptions()
        try attachToRunningWorkload(
            workloadID: workloadID,
            attachmentID: attachmentID,
            options: options,
            stdio: message.stdio()
        )
        return message.reply()
    }

    @Sendable
    public func detachWorkloadAttachment(_ message: XPCMessage) async throws -> XPCMessage {
        let workloadID = try message.id()
        let attachmentID = try message.attachmentIdentifier()
        try detachAttachmentFromWorkloadIfPresent(
            workloadID: workloadID,
            attachmentID: attachmentID
        )
        return message.reply()
    }

    @Sendable
    public func stopWorkload(_ message: XPCMessage) async throws -> XPCMessage {
        let workloadID = try message.id()
        let stopOptions = try message.stopOptions()
        try await stopWorkloadIfNeeded(workloadID: workloadID, stopOptions: stopOptions)
        return message.reply()
    }

    @Sendable
    public func removeWorkload(_ message: XPCMessage) async throws -> XPCMessage {
        let workloadID = try message.id()
        do {
            try await removeWorkloadIfNeeded(workloadID: workloadID)
        } catch let error as ContainerizationError where error.isCode(.notFound) {
            return message.reply()
        }
        return message.reply()
    }

    @Sendable
    public func createProcess(_ message: XPCMessage) async throws -> XPCMessage {
        let processID = try message.id()
        let config = try message.processConfig()
        let workloadID = message.string(key: RuntimeKeys.workloadIdentifier.rawValue)
        let stdio = message.stdio()
        try await createExecProcessIfNeeded(
            processID: processID,
            config: config,
            targetWorkloadID: workloadID,
            stdio: stdio
        )
        return message.reply()
    }

    @Sendable
    public func startProcess(_ message: XPCMessage) async throws -> XPCMessage {
        let processID = try message.id()
        if workloads[processID] != nil {
            try await startWorkloadIfNeeded(workloadID: processID)
        } else {
            try await startExecProcessIfNeeded(processID: processID)
        }
        return message.reply()
    }

    @Sendable
    public func wait(_ message: XPCMessage) async throws -> XPCMessage {
        let processID = try message.id()
        let status: ExitStatus
        if workloads[processID] != nil {
            writeContainerLog(Data(("wait requested for workload \(processID)\n").utf8))
            status = try await waitForWorkload(processID)
            writeContainerLog(Data(("wait completed for workload \(processID) code=\(status.exitCode)\n").utf8))
        } else {
            guard externalProcessIDs.contains(processID) else {
                throw ContainerizationError(.notFound, message: "process \(processID) not found")
            }
            writeContainerLog(Data(("wait requested for process \(processID)\n").utf8))
            status = try await waitForProcess(processID)
            writeContainerLog(Data(("wait completed for process \(processID) code=\(status.exitCode)\n").utf8))
            cleanupExitedExternalProcessIfNeeded(processID: processID)
        }
        let reply = message.reply()
        reply.set(key: RuntimeKeys.exitCode.rawValue, value: Int64(status.exitCode))
        reply.set(key: RuntimeKeys.exitedAt.rawValue, value: status.exitedAt)
        return reply
    }

    @Sendable
    public func kill(_ message: XPCMessage) async throws -> XPCMessage {
        try handleKill(message)
        return message.reply()
    }

    private func handleKill(_ message: XPCMessage) throws {
        let processID = try message.id()
        guard message.contains(key: RuntimeKeys.signal.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "missing signal in xpc message")
        }
        let signal: Int32
        if let signalName = message.string(key: RuntimeKeys.signal.rawValue) {
            signal = try Signal(signalName, from: Signal.platform).rawValue
        } else {
            let rawSignal = message.int64(key: RuntimeKeys.signal.rawValue)
            guard let convertedSignal = Int32(exactly: rawSignal) else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "signal value \(rawSignal) is outside the supported range"
                )
            }
            signal = convertedSignal
        }
        let attachmentID = message.optionalAttachmentIdentifier()
        if workloads[processID] != nil {
            try sendSignalToWorkload(
                workloadID: processID,
                signal: signal,
                attachmentID: attachmentID
            )
        } else {
            guard attachmentID == nil else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "attachment identifiers only apply to workloads"
                )
            }
            guard externalProcessIDs.contains(processID) else {
                throw ContainerizationError(.notFound, message: "process \(processID) not found")
            }
            try sendSignalToProcess(processID: processID, signal: signal)
        }
    }

    @Sendable
    public func resize(_ message: XPCMessage) async throws -> XPCMessage {
        let processID = try message.id()
        let width = UInt16(message.uint64(key: RuntimeKeys.width.rawValue))
        let height = UInt16(message.uint64(key: RuntimeKeys.height.rawValue))
        let attachmentID = message.optionalAttachmentIdentifier()
        if workloads[processID] != nil {
            try sendResizeToWorkload(
                workloadID: processID,
                width: width,
                height: height,
                attachmentID: attachmentID
            )
        } else {
            guard attachmentID == nil else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "attachment identifiers only apply to workloads"
                )
            }
            guard externalProcessIDs.contains(processID) else {
                throw ContainerizationError(.notFound, message: "process \(processID) not found")
            }
            try sendResizeToProcess(processID: processID, width: width, height: height)
        }
        return message.reply()
    }

    @Sendable
    public func stop(_ message: XPCMessage) async throws -> XPCMessage {
        let stopOptions = try message.stopOptions()
        try await stopSandbox(stopOptions: stopOptions)
        return message.reply()
    }

    func stopSandbox(stopOptions: ContainerStopOptions) async throws {
        let stopSignalName = stopOptions.signal ?? "SIGTERM"
        let stopSignal = try Signal(stopSignalName, from: Signal.platform).rawValue
        projectedVolumeTask?.cancel()
        projectedVolumeTask = nil
        guestMountPreparation?.cancel()
        projectedVolumeGenerations.removeAll()
        let guestBootstrapped = sandboxState != .created
        sandboxState = .stopping
        writeContainerLog(Data(("stop requested signal=\(stopSignalName) timeout=\(stopOptions.timeoutInSeconds)\n").utf8))

        var lifecycleState: MacOSVMRuntimeState?
        #if arch(arm64)
        if guestBootstrapped, let handle = sidecarHandle {
            do {
                lifecycleState = try handle.client.capabilities(timeoutSeconds: 1).lifecycleState
            } catch {
                writeContainerLog(Data(("stop: sidecar lifecycle unavailable; retaining guest shutdown: \(describeError(error))\n").utf8))
            }
        }
        #endif
        try await MacOSSandboxStopSequence.run(guestBootstrapped: guestBootstrapped, lifecycleState: lifecycleState) {
            await self.stopGuestWorkloadsIfNeeded(stopOptions: stopOptions, signal: stopSignal)
        } stopVirtualMachine: {
            await self.stopSocketForwarders()
            #if arch(arm64)
            self.writeContainerLog(Data(("stop: sidecar shutdown start\n").utf8))
            try await self.stopAndQuitSidecarIfPresent()
            self.writeContainerLog(Data(("stop: sidecar shutdown done\n").utf8))
            #endif
        }

        await releaseSandboxNetworkStateIfNeeded()

        closeAllSessions()
        writeContainerLog(Data(("stop: sessions closed\n").utf8))
        sandboxState = .stopped(0)
    }

    private func stopGuestWorkloadsIfNeeded(stopOptions: ContainerStopOptions, signal stopSignal: Int32) async {
        let stopSignalName = stopOptions.signal ?? "SIGTERM"
        let waitTimeout = Self.stopWaitTimeout(for: stopOptions)
        if let configuration {
            await stopAttachedWorkloadsIfNeeded(containerConfig: configuration, stopOptions: stopOptions)
        }

        if let workloadID = configuration?.id,
            let sessionID = try? sessionID(forWorkload: workloadID),
            let current = sessions[sessionID],
            current.started
        {
            if current.exitStatus == nil {
                writeContainerLog(Data(("stop: init workload \(workloadID) still running; sending signal \(stopSignalName)\n").utf8))
                try? sendSignalToSession(processID: sessionID, signal: stopSignal)
                _ = try? await waitForSession(sessionID, timeout: waitTimeout)
                writeContainerLog(Data(("stop: wait for init workload \(workloadID) finished\n").utf8))
            } else {
                writeContainerLog(Data(("stop: init workload \(workloadID) already exited; skipping signal/wait\n").utf8))
            }
        }

        if let configuration {
            await cleanupGuestWorkloadsIfNeeded(containerConfig: configuration)
        }
    }

    private func stopAttachedWorkloadsIfNeeded(
        containerConfig: ContainerConfiguration,
        stopOptions: ContainerStopOptions
    ) async {
        let runningWorkloadIDs = workloads.values
            .filter { $0.id != containerConfig.id && isWorkloadRunning($0) }
            .map(\.id)
            .sorted()
        guard !runningWorkloadIDs.isEmpty else {
            return
        }

        for workloadID in runningWorkloadIDs {
            writeContainerLog(Data(("stop: stopping attached workload \(workloadID)\n").utf8))
            do {
                try await stopWorkloadIfNeeded(workloadID: workloadID, stopOptions: stopOptions)
                writeContainerLog(Data(("stop: attached workload \(workloadID) stopped\n").utf8))
            } catch {
                writeContainerLog(
                    Data(
                        ("stop: failed to stop attached workload \(workloadID): \(describeError(error))\n").utf8
                    )
                )
            }
        }
    }

    @Sendable
    public func shutdown(_ message: XPCMessage) async throws -> XPCMessage {
        switch sandboxState {
        case .created, .stopping, .stopped(_):
            await stopSocketForwarders()
            #if arch(arm64)
            try await stopAndQuitSidecarIfPresent()
            #endif
            await releaseSandboxNetworkStateIfNeeded()
            closeAllSessions()
            sandboxState = .shuttingDown
            return message.reply()
        default:
            throw ContainerizationError(.invalidState, message: "cannot shutdown while container is running")
        }
    }

    private func startSocketForwarders(
        attachments: [ContainerResource.Attachment],
        publishedPorts: [PublishPort]
    ) async throws {
        await stopSocketForwarders()
        guard !publishedPorts.isEmpty else {
            return
        }
        guard !publishedPorts.hasOverlaps() else {
            throw ContainerizationError(
                .invalidArgument,
                message: "host ports for different publish port specs may not overlap"
            )
        }
        guard let attachment = attachments.first else {
            throw ContainerizationError(
                .invalidState,
                message: "cannot configure --publish for --os darwin without a host-visible network attachment"
            )
        }

        let eventLoopGroup = socketForwarderEventLoopGroup()
        let policyEvaluator = makePublishedPortPolicyEvaluator()
        var forwarders: [SocketForwarderResult] = []
        do {
            try await withThrowingTaskGroup(of: SocketForwarderResult.self) { group in
                for publishedPort in publishedPorts {
                    guard case .v4 = publishedPort.hostAddress else {
                        throw ContainerizationError(
                            .unsupported,
                            message: "--publish for --os darwin currently supports IPv4 host bindings only"
                        )
                    }
                    for index in 0..<publishedPort.count {
                        let proxyAddress = try SocketAddress(
                            ipAddress: publishedPort.hostAddress.description,
                            port: Int(publishedPort.hostPort + index)
                        )
                        let serverAddress = try SocketAddress(
                            ipAddress: attachment.ipv4Address.address.description,
                            port: Int(publishedPort.containerPort + index)
                        )
                        log.info(
                            "creating macOS guest forwarder",
                            metadata: [
                                "proxy": "\(proxyAddress)",
                                "server": "\(serverAddress)",
                                "protocol": "\(publishedPort.proto)",
                            ]
                        )
                        group.addTask { [eventLoopGroup, log, policyEvaluator] in
                            let forwarder: SocketForwarder
                            switch publishedPort.proto {
                            case .tcp:
                                forwarder = try TCPForwarder(
                                    proxyAddress: proxyAddress,
                                    serverAddress: serverAddress,
                                    eventLoopGroup: eventLoopGroup,
                                    log: log,
                                    policyEvaluator: policyEvaluator
                                )
                            case .udp:
                                forwarder = try UDPForwarder(
                                    proxyAddress: proxyAddress,
                                    serverAddress: serverAddress,
                                    eventLoopGroup: eventLoopGroup,
                                    log: log,
                                    policyEvaluator: policyEvaluator
                                )
                            }
                            do {
                                return try await forwarder.run().get()
                            } catch let error as IOError where error.errnoCode == EACCES {
                                if let port = proxyAddress.port, port < 1024 {
                                    throw ContainerizationError(
                                        .invalidArgument,
                                        message: "Permission denied while binding to host port \(port). Binding to ports below 1024 requires root privileges."
                                    )
                                }
                                throw error
                            }
                        }
                    }
                }
                for try await result in group {
                    forwarders.append(result)
                }
            }
        } catch {
            for forwarder in forwarders {
                forwarder.close()
            }
            for forwarder in forwarders {
                try? await forwarder.wait()
            }
            shutdownSocketForwarderEventLoopGroup()
            throw error
        }

        socketForwarders = forwarders
    }

    private func makePublishedPortPolicyEvaluator() -> SocketForwarderPolicyEvaluator {
        let root = self.root
        let auditWriter = MacOSGuestNetworkAuditLogWriter(logURL: layout.networkAuditLogURL)
        return { evaluation in
            guard let policyState = try? MacOSGuestNetworkPolicyStore.load(from: root),
                let source = Self.networkEndpoint(from: evaluation.sourceAddress),
                let destination = Self.networkEndpoint(from: evaluation.destinationAddress)
            else {
                return .allow
            }

            let proto = evaluation.proto.publishProtocol
            let policyDecision = policyState.policy.evaluate(
                direction: .ingress,
                proto: proto,
                endpoint: source.ip,
                port: destination.port
            )
            let auditEvent = SandboxNetworkAuditEvent(
                timestamp: Date(),
                sandboxID: policyState.sandboxID,
                networkID: policyState.networkID,
                policyGeneration: policyState.generation,
                direction: .ingress,
                proto: proto,
                sourceIP: source.ip,
                sourcePort: source.port,
                destinationIP: destination.ip,
                destinationPort: destination.port,
                action: policyDecision.action,
                ruleID: policyDecision.ruleID,
                enforcementSource: .publishedPort
            )
            auditWriter.append(auditEvent, auditMode: policyState.policy.auditMode)

            switch policyDecision.action {
            case .allow:
                return .allow
            case .deny:
                return .deny
            }
        }
    }

    private static func networkEndpoint(from socketAddress: SocketAddress) -> (ip: IPAddress, port: UInt16)? {
        guard let ipAddress = socketAddress.ipAddress,
            let port = socketAddress.port,
            let parsedPort = UInt16(exactly: port),
            let parsedIP = try? IPAddress(ipAddress)
        else {
            return nil
        }
        return (parsedIP, parsedPort)
    }

    private func socketForwarderEventLoopGroup() -> MultiThreadedEventLoopGroup {
        if let eventLoopGroup {
            return eventLoopGroup
        }
        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.eventLoopGroup = eventLoopGroup
        return eventLoopGroup
    }

    private func shutdownSocketForwarderEventLoopGroup() {
        guard let eventLoopGroup else {
            return
        }
        self.eventLoopGroup = nil
        try? eventLoopGroup.syncShutdownGracefully()
    }

    private func stopSocketForwarders() async {
        guard !socketForwarders.isEmpty else {
            shutdownSocketForwarderEventLoopGroup()
            return
        }
        log.info("closing forwarders")
        let forwarders = socketForwarders
        socketForwarders = []
        for forwarder in forwarders {
            forwarder.close()
        }
        for forwarder in forwarders {
            try? await forwarder.wait()
        }
        shutdownSocketForwarderEventLoopGroup()
        log.info("closed forwarders")
    }

    @Sendable
    public func state(_ message: XPCMessage) async throws -> XPCMessage {
        guard let configuration else {
            throw ContainerizationError(.invalidState, message: "container not bootstrapped")
        }
        let status: RuntimeStatus =
            switch sandboxState {
            case .booted, .running: .running
            case .stopping: .stopping
            default: .stopped
            }
        let networks = await inspectSandboxNetworkState(containerConfig: configuration).attachments
        let networkPolicy = try MacOSGuestNetworkPolicyStore.load(from: root)

        let snapshot = SandboxSnapshot(
            configuration: try sandboxConfigurationSnapshot(),
            status: status,
            networks: networks,
            containers: [
                ContainerSnapshot(
                    configuration: configuration,
                    status: status,
                    networks: networks,
                    startedDate: workloads[configuration.id]?.startedAt
                )
            ],
            workloads: workloadSnapshots(),
            networkPolicy: networkPolicy,
            failureReason: currentSandboxFailureReason()
        )
        let reply = message.reply()
        try reply.setState(snapshot)
        return reply
    }

    @Sendable
    public func inspectWorkload(_ message: XPCMessage) async throws -> XPCMessage {
        let processID = try message.id()
        let snapshot = try workloadSnapshot(processID: processID)
        let reply = message.reply()
        try reply.setWorkloadSnapshot(snapshot)
        return reply
    }

    @Sendable
    public func dial(_ message: XPCMessage) async throws -> XPCMessage {
        #if arch(arm64)
        let port = UInt32(message.uint64(key: RuntimeKeys.port.rawValue))
        let fh = try sidecarDial(port: port)
        let reply = message.reply()
        reply.set(key: RuntimeKeys.fd.rawValue, value: fh)
        return reply
        #else
        throw ContainerizationError(.unsupported, message: "macOS runtime requires an arm64 host")
        #endif
    }

    @Sendable
    public func statistics(_ message: XPCMessage) async throws -> XPCMessage {
        let stats = ContainerStats(
            id: configuration?.id ?? "unknown",
            memoryUsageBytes: nil,
            memoryLimitBytes: nil,
            cpuUsageUsec: nil,
            networkRxBytes: nil,
            networkTxBytes: nil,
            blockReadBytes: nil,
            blockWriteBytes: nil,
            numProcesses: UInt64(runningWorkloadCount())
        )
        let data = try JSONEncoder().encode(stats)
        let reply = message.reply()
        reply.set(key: RuntimeKeys.statistics.rawValue, value: data)
        return reply
    }
}

// MARK: - Bundle and VM setup

extension MacOSSandboxService {
    private func prepareSandboxIfNeeded(progressUpdate: ProgressUpdateHandler? = nil) async throws -> ContainerConfiguration {
        if let configuration {
            try restorePersistedWorkloadsIfNeeded(containerConfig: configuration)
            if shouldResetImageBackedWorkloadsForRecovery() {
                try resetImageBackedWorkloadsForColdBootIfNeeded()
            }
            return configuration
        }

        let config = try await createBundleIfNeeded(progressUpdate: progressUpdate)
        self.configuration = config
        try persistSandboxMetadata(for: config)
        try restorePersistedWorkloadsIfNeeded(containerConfig: config)
        if shouldResetImageBackedWorkloadsForRecovery() {
            try resetImageBackedWorkloadsForColdBootIfNeeded()
        }
        return config
    }

    private func startSandboxIfNeeded(
        stdio: [FileHandle?],
        presentGUI: Bool = true,
        progressUpdate: ProgressUpdateHandler? = nil
    ) async throws {
        try requireUsableSandboxNetwork()
        if case .booted = sandboxState {
            return
        }
        if case .running = sandboxState {
            return
        }
        guard case .created = sandboxState else {
            throw ContainerizationError(.invalidState, message: "cannot start sandbox from state \(sandboxState)")
        }

        var config = try await prepareSandboxIfNeeded(progressUpdate: progressUpdate)
        config = try prepareBootMountConfiguration(containerConfig: config)
        try openLogsIfNeeded()
        try writeBootLog("bootstrapping container \(config.id)")
        try writeBootLog("startSandboxIfNeeded presentGUI=\(presentGUI) state=\(sandboxState)")
        log.info(
            "macOS runtime startSandboxIfNeeded",
            metadata: [
                "id": "\(config.id)",
                "present_gui": "\(presentGUI)",
                "state": "\(sandboxState)",
            ])
        _ = try ensureWorkloadSessionIfNeeded(workloadID: config.id, stdio: stdio)

        do {
            let networkState = try await prepareSandboxNetworkState(containerConfig: config)
            #if arch(arm64)
            try await startOrRestoreVirtualMachine(config: config, presentGUI: presentGUI)
            await startGuestAgentLogCaptureIfPossible(containerConfig: config)
            try await startSocketForwarders(
                attachments: networkState.attachments,
                publishedPorts: config.publishedPorts
            )
            try requireUsableSandboxNetwork()
            #else
            throw ContainerizationError(.unsupported, message: "macOS runtime requires an arm64 host")
            #endif
        } catch let error as MacOSMachineStateOutcomeIndeterminate {
            writeContainerLog(
                Data(
                    ("machine-state startup remains in progress; preserving sidecar, lease, and network resources: \(error.containerizationError.message)\n").utf8
                )
            )
            throw error.containerizationError
        } catch let startupError {
            await stopSocketForwarders()
            #if arch(arm64)
            do {
                try await stopAndQuitSidecarIfPresent()
            } catch {
                // Retain the handle and leases until an explicit stop can prove exit.
                writeContainerLog(Data(("sidecar cleanup pending after failed bootstrap: \(describeError(error))\n").utf8))
                throw startupError
            }
            #endif
            if let guestAgentLogCaptureProcessID,
                let session = sessions.removeValue(forKey: guestAgentLogCaptureProcessID)
            {
                closeSessionResources(session)
                self.guestAgentLogCaptureProcessID = nil
            }
            await releaseSandboxNetworkStateIfNeeded()
            discardWorkloadSession(workloadID: config.id)
            recordTerminatedBootstrapFailure()
            throw startupError
        }

        sandboxState = .booted
    }

    private func prepareBootMountConfiguration(containerConfig: ContainerConfiguration) throws -> ContainerConfiguration {
        let workloadMounts = workloads.values
            .sorted { $0.id < $1.id }
            .map(\.configuration.mounts)
        let mergedMounts = try MacOSGuestMountMapping.mergeHostPathMounts(
            [containerConfig.mounts] + workloadMounts
        )
        if mountIdentitySet(mergedMounts) == mountIdentitySet(containerConfig.mounts) {
            return containerConfig
        }

        var updated = containerConfig
        updated.mounts = mergedMounts
        configuration = updated
        try persistSandboxConfiguration(updated)
        return updated
    }

    private func validateLateWorkloadMounts(
        _ workloadConfiguration: WorkloadConfiguration,
        containerConfig: ContainerConfiguration
    ) throws {
        guard !workloadConfiguration.mounts.isEmpty else {
            return
        }

        let bootMounts = try MacOSGuestMountMapping.mergeHostPathMounts([containerConfig.mounts])
        let requestedMounts = try MacOSGuestMountMapping.mergeHostPathMounts([
            containerConfig.mounts,
            workloadConfiguration.mounts,
        ])
        guard mountIdentitySet(requestedMounts).isSubset(of: mountIdentitySet(bootMounts)) else {
            throw ContainerizationError(
                .invalidState,
                message: "cannot add macOS guest workload mounts after sandbox VM has booted"
            )
        }
    }

    private func mountIdentitySet(_ mounts: [Filesystem]) -> Set<String> {
        Set(
            mounts.map { mount in
                "\(mount.source)\u{0}\(mount.destination)\u{0}\(mount.options.readonly)\u{0}\(mount.options.contains(MacOSGuestMountMapping.shareProjectionOption))"
            })
    }

    private func createWorkloadIfNeeded(workloadConfiguration: WorkloadConfiguration, stdio: [FileHandle?]) async throws {
        let workloadConfiguration = try await resolveCreatedWorkloadConfiguration(workloadConfiguration)
        let workloadID = workloadConfiguration.id
        guard let containerConfiguration = configuration else {
            throw ContainerizationError(.invalidState, message: "sandbox not prepared")
        }
        switch sandboxState {
        case .created:
            break
        case .booted, .running:
            try validateLateWorkloadMounts(workloadConfiguration, containerConfig: containerConfiguration)
        default:
            throw ContainerizationError(.invalidState, message: "cannot create workload from sandbox state \(sandboxState)")
        }
        guard workloads[workloadID] == nil else {
            throw ContainerizationError(.exists, message: "workload \(workloadID) already exists")
        }

        try stageWorkloadReadOnlyInjections(workloadConfiguration)
        try persistWorkloadConfiguration(workloadConfiguration)
        do {
            upsertWorkloadRecord(configuration: workloadConfiguration)
            _ = try ensureWorkloadSessionIfNeeded(workloadID: workloadID, stdio: stdio)
        } catch {
            workloads.removeValue(forKey: workloadID)
            try? FileManager.default.removeItem(at: workloadConfigurationPath(for: workloadID))
            try? FileManager.default.removeItem(at: layout.workloadReadonlyInjectionDirectoryURL(id: workloadID))
            throw error
        }
    }

    private func createExecProcessIfNeeded(
        processID: String,
        config: ProcessConfiguration,
        targetWorkloadID: String? = nil,
        stdio: [FileHandle?]
    ) async throws {
        guard let _ = configuration else {
            throw ContainerizationError(.invalidState, message: "sandbox not prepared")
        }
        guard sandboxState == .booted || sandboxState == .running else {
            throw ContainerizationError(.invalidState, message: "sandbox not started")
        }
        guard workloads[processID] == nil else {
            throw ContainerizationError(.exists, message: "workload \(processID) already exists")
        }
        guard sessions[processID] == nil else {
            throw ContainerizationError(.exists, message: "process \(processID) already exists")
        }
        if let targetWorkloadID {
            guard let workload = workloads[targetWorkloadID] else {
                throw ContainerizationError(.notFound, message: "workload \(targetWorkloadID) not found")
            }
            guard isWorkloadRunning(workload) else {
                throw ContainerizationError(.invalidState, message: "workload \(targetWorkloadID) is not running")
            }
        }

        let session = try makeSession(
            processID: processID,
            config: config,
            stdio: stdio,
            includeInSnapshots: false,
            targetWorkloadID: targetWorkloadID
        )
        sessions[processID] = session
        externalProcessIDs.insert(processID)
    }

    private func removeWorkloadIfNeeded(workloadID: String) async throws {
        guard let containerConfiguration = configuration else {
            throw ContainerizationError(.invalidState, message: "sandbox not prepared")
        }
        guard workloadID != containerConfiguration.id else {
            throw ContainerizationError(.invalidArgument, message: "cannot remove the init workload \(workloadID)")
        }
        guard let record = workloads[workloadID] else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        guard !isWorkloadRunning(record) else {
            throw ContainerizationError(.invalidState, message: "cannot remove running workload \(workloadID)")
        }

        if let identity = record.configuration.executionIdentity,
            sandboxState == .booted || sandboxState == .running,
            let sidecarHandle
        {
            guard let incarnation = identity.incarnation else {
                throw ContainerizationError(
                    .invalidState,
                    message: "durable workload \(workloadID) is missing its process incarnation"
                )
            }
            do {
                let port = containerConfiguration.macosGuest?.agentPort ?? Self.defaultAgentPort
                try sidecarHandle.client.processDelete(
                    port: port,
                    identity: .init(
                        executionID: identity.executionID,
                        trustedLaunchFingerprint: identity.launchFingerprint,
                        incarnation: incarnation,
                        storageGeneration: containerConfiguration.macosGuest?.machineState?.storageGeneration
                    )
                )
                writeContainerLog(
                    Data(("deleted durable guest execution \(identity.executionID) for workload \(workloadID)\n").utf8)
                )
            } catch let error as ContainerizationError where error.code == .notFound {
                writeContainerLog(
                    Data(("durable guest execution already absent for workload \(workloadID)\n").utf8)
                )
            }
        }

        if record.configuration.isImageBacked, sandboxState == .booted || sandboxState == .running {
            try await cleanupGuestWorkloadInstance(workloadID: workloadID, containerConfig: containerConfiguration)
        }

        if let sessionID = record.sessionID {
            resumeWaiters(
                for: sessionID,
                fallbackStatus: record.exitStatus ?? sessions[sessionID]?.exitStatus ?? ExitStatus(exitCode: 255, exitedAt: Date()),
                reason: "workload_removed"
            )
        }
        discardWorkloadSession(workloadID: workloadID)
        workloads.removeValue(forKey: workloadID)
        try removeWorkloadStateDirectoryIfPresent(workloadID: workloadID)
    }

    private func stopWorkloadIfNeeded(workloadID: String, stopOptions: ContainerStopOptions) async throws {
        guard let containerConfiguration = configuration else {
            throw ContainerizationError(.invalidState, message: "sandbox not prepared")
        }
        guard workloadID != containerConfiguration.id else {
            throw ContainerizationError(.invalidArgument, message: "cannot stop the init workload \(workloadID); use StopSandbox")
        }
        guard sandboxState == .booted || sandboxState == .running || sandboxState == .stopping else {
            throw ContainerizationError(.invalidState, message: "sandbox not started")
        }
        guard let record = workloads[workloadID] else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        guard isWorkloadRunning(record) else {
            return
        }

        let stopSignalName = stopOptions.signal ?? "SIGTERM"
        let waitTimeout = Self.stopWaitTimeout(for: stopOptions)
        writeContainerLog(
            Data(
                ("stopWorkload requested id=\(workloadID) signal=\(stopSignalName) timeout=\(stopOptions.timeoutInSeconds)\n").utf8
            )
        )

        let stopSignal = try Signal(stopSignalName, from: Signal.platform).rawValue
        do {
            try sendSignalToWorkload(workloadID: workloadID, signal: stopSignal)
            _ = try await waitForWorkload(workloadID, timeout: waitTimeout)
        } catch let error as ContainerizationError where error.code == .timeout {
            writeContainerLog(Data(("stopWorkload timeout for \(workloadID); escalating to SIGKILL\n").utf8))
            try sendSignalToWorkload(workloadID: workloadID, signal: SIGKILL)
            _ = try await waitForWorkload(workloadID, timeout: waitTimeout)
        }
    }

    static func stopWaitTimeout(for options: ContainerStopOptions) -> Int32 {
        max(options.timeoutInSeconds, 1)
    }

    private func startWorkloadIfNeeded(workloadID: String) async throws {
        guard let configuration else {
            throw ContainerizationError(.invalidState, message: "sandbox not prepared")
        }
        if case .created = sandboxState {
            try await startSandboxIfNeeded(
                stdio: [nil, nil, nil],
                presentGUI: configuration.macosGuest?.guiEnabled ?? true
            )
        }
        guard sandboxState == .booted || sandboxState == .running else {
            throw ContainerizationError(.invalidState, message: "sandbox not started")
        }
        var stage = "payload_injection"
        do {
            try await ensureImageBackedWorkloadInjectedIfNeeded(workloadID: workloadID, containerConfig: configuration)
            if let record = workloads[workloadID] {
                try validateWorkloadConfigurationForStart(record.configuration)
            }

            let sessionID = try sessionID(forWorkload: workloadID)
            guard var session = sessions[sessionID] else {
                throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
            }
            if session.started {
                return
            }

            #if arch(arm64)
            stage = "guest_mounts"
            try await prepareGuestMountsIfNeeded(containerConfig: configuration)
            guard sandboxState == .booted || sandboxState == .running else {
                throw ContainerizationError(.invalidState, message: "sandbox stopped during guest mount preparation")
            }
            stage = "readonly_injection"
            try await prepareReadOnlyInjectionsIfNeeded()
            try await prepareWorkloadReadOnlyInjectionsIfNeeded(workloadID: workloadID)
            try resetWorkloadExitStateForStart(workloadID: workloadID, session: &session)
            stage = "process_start"
            try await startSessionViaSidecarProcessStream(&session, containerConfig: configuration)
            writeContainerLog(Data(("startWorkload using sidecar process stream path for \(workloadID) session=\(sessionID)\n").utf8))
            #else
            throw ContainerizationError(.unsupported, message: "macOS runtime requires an arm64 host")
            #endif

            let startedAt = session.startedAt ?? Date()
            if var current = sessions[sessionID] {
                current.started = true
                current.startedAt = current.startedAt ?? startedAt
                sessions[sessionID] = current
            } else {
                session.started = true
                session.startedAt = startedAt
                sessions[sessionID] = session
            }
            markWorkloadStarted(workloadID: workloadID, startedAt: startedAt)

            if workloadID == configuration.id {
                sandboxState = .running
            }
        } catch let error as ContainerizationError {
            throw ContainerizationError(
                error.code,
                message: "workload start stage \(stage) failed for \(workloadID): \(error.message)",
                cause: error
            )
        }
    }

    private func startExecProcessIfNeeded(processID: String) async throws {
        guard let configuration else {
            throw ContainerizationError(.invalidState, message: "sandbox not prepared")
        }
        guard sandboxState == .booted || sandboxState == .running else {
            throw ContainerizationError(.invalidState, message: "sandbox not started")
        }
        guard externalProcessIDs.contains(processID), var session = sessions[processID] else {
            throw ContainerizationError(.notFound, message: "process \(processID) not found")
        }
        if session.started {
            return
        }

        do {
            #if arch(arm64)
            try await prepareGuestMountsIfNeeded(containerConfig: configuration)
            guard sandboxState == .booted || sandboxState == .running else {
                throw ContainerizationError(.invalidState, message: "sandbox stopped during guest mount preparation")
            }
            try await prepareReadOnlyInjectionsIfNeeded()
            try await startSessionViaSidecarProcessStream(&session, containerConfig: configuration)
            writeContainerLog(Data(("startProcess using sidecar process stream path for \(processID)\n").utf8))
            #else
            throw ContainerizationError(.unsupported, message: "macOS runtime requires an arm64 host")
            #endif
        } catch {
            // An unstarted exec will never reach wait(). Release its pipe writers
            // here so the client can observe EOF even when the guest ACK was lost.
            if sessions[processID]?.started == false {
                resumeWaiters(for: processID, fallbackStatus: ExitStatus(exitCode: 255, exitedAt: Date()), reason: "exec_start_failed")
                externalProcessIDs.remove(processID)
                cleanupTemporarySession(processID: processID)
            }
            throw error
        }

        let startedAt = session.startedAt ?? Date()
        if var current = sessions[processID] {
            current.started = true
            current.startedAt = current.startedAt ?? startedAt
            sessions[processID] = current
        } else {
            session.started = true
            session.startedAt = startedAt
            sessions[processID] = session
        }
    }

    private func runtimeConfigurationPath() -> URL {
        layout.runtimeConfigurationURL
    }

    private func optionsPath() -> URL {
        layout.optionsURL
    }

    private func configPath() -> URL {
        layout.containerConfigurationURL
    }

    private func diskImagePath() -> URL {
        layout.diskImageURL
    }

    private func auxiliaryStoragePath() -> URL {
        layout.auxiliaryStorageURL
    }

    private func hardwareModelPath() -> URL {
        layout.hardwareModelURL
    }

    private func stdioLogPath() -> URL {
        layout.stdioLogURL
    }

    private func bootLogPath() -> URL {
        layout.bootLogURL
    }

    private func guestAgentHostLogPath() -> URL {
        layout.guestAgentHostLogURL
    }

    private func guestAgentHostStderrLogPath() -> URL {
        layout.guestAgentHostStderrLogURL
    }

    private func workloadsDirectory() -> URL {
        layout.workloadsDirectoryURL
    }

    private func workloadDirectory(for processID: String) -> URL {
        layout.workloadDirectoryURL(id: processID)
    }

    private func sandboxConfigurationPath() -> URL {
        layout.sandboxConfigurationURL
    }

    private func workloadConfigurationPath(for processID: String) -> URL {
        layout.workloadConfigurationURL(id: processID)
    }

    private func workloadStdoutLogPath(for processID: String) -> URL {
        layout.workloadStdoutLogURL(id: processID)
    }

    private func workloadStderrLogPath(for processID: String) -> URL {
        layout.workloadStderrLogURL(id: processID)
    }

    private func sandboxConfigurationSnapshot() throws -> SandboxConfiguration? {
        if let persisted = try loadJSONIfPresent(SandboxConfiguration.self, from: sandboxConfigurationPath()) {
            return persisted
        }
        if let configuration {
            return SandboxConfiguration(containerConfiguration: configuration)
        }
        return nil
    }

    private func workloadConfigurationSnapshot(for processID: String, fallback: ProcessConfiguration) throws -> WorkloadConfiguration {
        if let persisted = try loadJSONIfPresent(WorkloadConfiguration.self, from: workloadConfigurationPath(for: processID)) {
            return normalizeWorkloadConfiguration(persisted)
        }
        return WorkloadConfiguration(id: processID, processConfiguration: fallback)
    }

    private func persistSandboxMetadata(for configuration: ContainerConfiguration) throws {
        try layout.prepareBaseDirectories()
        try persistSandboxConfiguration(configuration)
        if configuration.readOnlyFiles.isEmpty {
            try MacOSReadOnlyFileInjectionStore.stage([], in: layout)
        } else if !FileManager.default.fileExists(atPath: layout.readonlyInjectionManifestURL.path) {
            try MacOSReadOnlyFileInjectionStore.stage(configuration.readOnlyFiles, in: layout)
        }
        try persistWorkloadConfiguration(.init(id: configuration.id, processConfiguration: configuration.initProcess))
    }

    private func persistSandboxConfiguration(_ configuration: ContainerConfiguration) throws {
        try layout.prepareBaseDirectories()
        try persistJSON(SandboxConfiguration(containerConfiguration: configuration), to: sandboxConfigurationPath())
    }

    private func persistWorkloadConfiguration(_ configuration: WorkloadConfiguration) throws {
        try layout.prepareBaseDirectories()
        let normalized = normalizeWorkloadConfiguration(configuration)
        try persistJSON(normalized, to: workloadConfigurationPath(for: normalized.id))
    }

    private func persistWorkloadExitState(workloadID: String, status: ExitStatus) throws {
        try WorkloadExitStateStore.save(
            WorkloadExitState(exitCode: status.exitCode, exitedAt: status.exitedAt),
            workloadID: workloadID,
            in: layout
        )
    }

    private func removePersistedWorkloadExitState(workloadID: String) throws {
        try WorkloadExitStateStore.remove(workloadID: workloadID, from: layout)
    }

    private func persistJSON<Value: Encodable>(_ value: Value, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    private func loadJSON<Value: Decodable>(_ type: Value.Type, from url: URL) throws -> Value {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(type, from: data)
    }

    private func loadJSONIfPresent<Value: Decodable>(_ type: Value.Type, from url: URL) throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        return try loadJSON(type, from: url)
    }

    private func restorePersistedWorkloadsIfNeeded(containerConfig: ContainerConfiguration) throws {
        let initConfiguration = WorkloadConfiguration(
            id: containerConfig.id,
            processConfiguration: containerConfig.initProcess
        )
        upsertWorkloadRecord(configuration: initConfiguration)
        try restorePersistedWorkloadExitStateIfPresent(workloadID: initConfiguration.id)

        let fm = FileManager.default
        guard fm.fileExists(atPath: workloadsDirectory().path) else {
            return
        }

        for candidate in try fm.contentsOfDirectory(
            at: workloadsDirectory(),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            let configURL = candidate.appendingPathComponent("config.json")
            guard fm.fileExists(atPath: configURL.path) else {
                continue
            }
            let workloadConfiguration = normalizeWorkloadConfiguration(
                try loadJSON(WorkloadConfiguration.self, from: configURL)
            )
            upsertWorkloadRecord(configuration: workloadConfiguration)
            try restorePersistedWorkloadExitStateIfPresent(workloadID: workloadConfiguration.id)
        }
    }

    private func restorePersistedWorkloadExitStateIfPresent(workloadID: String) throws {
        guard let persisted = try WorkloadExitStateStore.load(workloadID: workloadID, from: layout),
            var record = workloads[workloadID]
        else {
            return
        }
        record.exitStatus = ExitStatus(exitCode: persisted.exitCode, exitedAt: persisted.exitedAt)
        workloads[workloadID] = record
    }

    private func normalizeWorkloadConfiguration(_ configuration: WorkloadConfiguration) -> WorkloadConfiguration {
        guard configuration.isImageBacked else {
            return configuration
        }

        let guestRoot = guestWorkloadRootPath(for: configuration)
        return WorkloadConfiguration(
            id: configuration.id,
            processConfiguration: configuration.processConfiguration,
            mounts: configuration.mounts,
            readOnlyFiles: configuration.readOnlyFiles,
            workloadImageReference: configuration.workloadImageReference,
            workloadImageDigest: configuration.workloadImageDigest,
            guestPayloadPath: configuration.guestPayloadPath ?? "\(guestRoot)/rootfs",
            guestMetadataPath: configuration.guestMetadataPath ?? "\(guestRoot)/meta.json",
            injectionState: configuration.injectionState == .notRequired ? .pending : configuration.injectionState,
            executionIdentity: configuration.executionIdentity
        )
    }

    private func validateWorkloadConfigurationForStart(_ configuration: WorkloadConfiguration) throws {
        guard configuration.isImageBacked else {
            return
        }
        guard configuration.injectionState == .injected else {
            throw ContainerizationError(
                .invalidState,
                message: "image-backed workload \(configuration.id) has not been injected into the guest yet"
            )
        }
        guard configuration.guestPayloadPath != nil, configuration.guestMetadataPath != nil else {
            throw ContainerizationError(
                .invalidState,
                message: "image-backed workload \(configuration.id) is missing guest payload metadata"
            )
        }
    }

    private func guestWorkloadRootPath(for configuration: WorkloadConfiguration) -> String {
        if let payloadPath = configuration.guestPayloadPath, !payloadPath.isEmpty {
            return (payloadPath as NSString).deletingLastPathComponent
        }
        if let identity = configuration.executionIdentity {
            let digest = SHA256.hash(data: Data(identity.executionID.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
            return "\(Self.guestWorkloadsRootPath)/execution-\(digest.prefix(32))"
        }
        return "\(Self.guestWorkloadsRootPath)/\(configuration.id)"
    }

    private struct ResolvedWorkloadImage {
        let imageDigest: String
        let manifest: Manifest
        let imageConfig: ContainerizationOCI.Image
    }

    private struct ResolvedWorkloadRootfs {
        let root: URL
        let metadata: WorkloadRootfsMetadata
    }

    private enum WorkloadLayerEntryKind {
        case directory
        case file
        case symlink
    }

    private struct WorkloadLayerEntry {
        let url: URL
        let relativePath: String
        let kind: WorkloadLayerEntryKind
    }

    private struct WorkloadRootfsMetadata: Codable {
        var entries: [String: WorkloadRootfsEntryMetadata] = [:]

        mutating func removeEntryAndDescendants(at relativePath: String) {
            entries = entries.filter { key, _ in
                key != relativePath && !key.hasPrefix("\(relativePath)/")
            }
        }

        mutating func removeChildren(under relativePath: String) {
            if relativePath.isEmpty {
                entries.removeAll()
                return
            }
            entries = entries.filter { key, _ in
                !key.hasPrefix("\(relativePath)/")
            }
        }
    }

    private struct WorkloadRootfsEntryMetadata: Codable {
        let mode: UInt32?
        let uid: UInt32?
        let gid: UInt32?
        let mtime: Int64?
    }

    private func resetImageBackedWorkloadsForColdBootIfNeeded() throws {
        for configuration in workloads.values.map(\.configuration) {
            guard configuration.isImageBacked, configuration.injectionState == .injected else {
                continue
            }
            var updated = configuration
            updated.injectionState = .pending
            try updateWorkloadConfiguration(updated)
        }
    }

    private func shouldResetImageBackedWorkloadsForRecovery() -> Bool {
        if case .created = sandboxState {
            return true
        }
        return false
    }

    private func resolveCreatedWorkloadConfiguration(_ configuration: WorkloadConfiguration) async throws -> WorkloadConfiguration {
        let normalized = normalizeWorkloadConfiguration(configuration)
        guard normalized.isImageBacked else {
            return normalized
        }

        let resolvedImage = try await resolveWorkloadImage(for: normalized)
        let sandboxImageConfig = try await sandboxImageConfigForWorkloadDefaults()
        let processConfiguration = try resolveEffectiveProcessConfiguration(
            sandboxImageConfig: sandboxImageConfig,
            imageConfig: resolvedImage.imageConfig.config,
            requestedConfiguration: normalized.processConfiguration
        )
        return WorkloadConfiguration(
            id: normalized.id,
            processConfiguration: processConfiguration,
            mounts: normalized.mounts,
            readOnlyFiles: normalized.readOnlyFiles,
            workloadImageReference: normalized.workloadImageReference,
            workloadImageDigest: resolvedImage.imageDigest,
            guestPayloadPath: normalized.guestPayloadPath,
            guestMetadataPath: normalized.guestMetadataPath,
            injectionState: .pending,
            executionIdentity: normalized.executionIdentity
        )
    }

    private func ensureImageBackedWorkloadInjectedIfNeeded(
        workloadID: String,
        containerConfig: ContainerConfiguration
    ) async throws {
        guard let record = workloads[workloadID], record.configuration.isImageBacked else {
            return
        }
        guard record.configuration.injectionState != .injected else {
            return
        }
        if record.configuration.executionIdentity?.restoreBinding != nil {
            do {
                try await verifyRestoredWorkloadPayload(record.configuration)
                guard sandboxState == .booted || sandboxState == .running,
                    var restored = workloads[workloadID]?.configuration,
                    restored.executionIdentity == record.configuration.executionIdentity
                else {
                    throw ContainerizationError(.invalidState, message: "workload changed during restored payload verification")
                }
                restored.injectionState = .injected
                try updateWorkloadConfiguration(restored)
                writeContainerLog(
                    Data(("reusing snapshotted guest payload for workload \(workloadID)\n").utf8)
                )
                return
            } catch let error as ContainerizationError where error.code == .notFound {
                // A selected machine state may still contain a durable process
                // written under an older attempt-sensitive execution ID. There
                // is no safe way to prove that a missing manifest represents a
                // genuinely new container rather than that legacy process, so
                // warm restore fails closed instead of starting a second writer.
                throw ContainerizationError(
                    .invalidState,
                    message:
                        "restored workload manifest is missing for \(workloadID); refusing to create a replacement execution"
                )
            }
        }
        guard let guestPayloadPath = record.configuration.guestPayloadPath,
            let guestMetadataPath = record.configuration.guestMetadataPath
        else {
            throw ContainerizationError(
                .invalidState,
                message: "image-backed workload \(workloadID) is missing guest payload metadata"
            )
        }

        let resolvedImage = try await resolveWorkloadImage(for: record.configuration)
        let hostRootfs = try await unpackWorkloadRootfs(resolvedImage)
        let metadata = try workloadGuestMetadata(
            workloadImageDigest: resolvedImage.imageDigest,
            processConfiguration: record.configuration.processConfiguration,
            executionIdentity: record.configuration.executionIdentity
        )
        let metadataFile = try writeTemporaryWorkloadMetadataFile(metadata, workloadID: workloadID)
        defer { try? FileManager.default.removeItem(at: metadataFile) }

        writeContainerLog(
            Data(
                ("injecting image-backed workload \(workloadID) digest=\(resolvedImage.imageDigest) guestRoot=\(guestPayloadPath)\n").utf8
            )
        )

        do {
            try await prepareGuestWorkloadInstanceDirectory(workloadID: workloadID, containerConfig: containerConfig)
            try await injectDirectoryTree(from: hostRootfs.root, metadata: hostRootfs.metadata, to: guestPayloadPath)
            try await writeGuestFile(from: metadataFile, to: guestMetadataPath)

            var updated = record.configuration
            updated.workloadImageDigest = resolvedImage.imageDigest
            updated.injectionState = .injected
            try updateWorkloadConfiguration(updated)
        } catch {
            try? await cleanupGuestWorkloadInstance(workloadID: workloadID, containerConfig: containerConfig)
            throw error
        }
    }

    private func sandboxImageConfigForWorkloadDefaults() async throws -> ImageConfig? {
        if sandboxImageConfigResolved {
            return sandboxImageConfig?.config
        }
        guard let configuration else {
            throw ContainerizationError(.invalidState, message: "sandbox not prepared")
        }
        let resolvedImage = try await resolveSandboxImage(containerConfig: configuration)
        sandboxImageConfig = resolvedImage.imageConfig
        sandboxImageConfigResolved = true
        return resolvedImage.imageConfig.config
    }

    private func resolveWorkloadImage(for configuration: WorkloadConfiguration) async throws -> ResolvedWorkloadImage {
        guard let imageDigest = resolvedWorkloadImageDigest(for: configuration) else {
            throw ContainerizationError(
                .invalidArgument,
                message: "image-backed workload \(configuration.id) requires a resolved workload image digest"
            )
        }
        let platform = self.configuration?.platform ?? .init(arch: "arm64", os: "darwin")

        guard let indexContent: Content = try await contentStore.get(digest: imageDigest) else {
            throw ContainerizationError(.notFound, message: "missing workload image index blob \(imageDigest)")
        }
        let index: Index = try indexContent.decode()
        guard let manifestDescriptor = index.manifests.first(where: { $0.platform == platform }) else {
            throw ContainerizationError(.notFound, message: "no workload image manifest for platform \(platform)")
        }
        guard let manifestContent: Content = try await contentStore.get(digest: manifestDescriptor.digest) else {
            throw ContainerizationError(.notFound, message: "missing workload image manifest blob \(manifestDescriptor.digest)")
        }
        let manifest: Manifest = try manifestContent.decode()
        guard let configContent: Content = try await contentStore.get(digest: manifest.config.digest) else {
            throw ContainerizationError(.notFound, message: "missing workload image config blob \(manifest.config.digest)")
        }
        let imageConfig: ContainerizationOCI.Image = try configContent.decode()

        do {
            try MacOSImageContract.validateWorkloadImage(
                descriptorAnnotations: manifestDescriptor.annotations,
                manifest: manifest,
                imageConfig: imageConfig
            )
        } catch {
            throw ContainerizationError(
                .invalidArgument,
                message: "image \(configuration.workloadImageReference ?? imageDigest) cannot be used as a macOS workload payload: \(error.localizedDescription)"
            )
        }

        let supportedLayerMediaTypes = Set([
            MediaTypes.imageLayer,
            MediaTypes.imageLayerGzip,
            MediaTypes.imageLayerZstd,
            MediaTypes.dockerImageLayer,
            MediaTypes.dockerImageLayerGzip,
            MediaTypes.dockerImageLayerZstd,
        ])
        if let unsupported = manifest.layers.first(where: { !supportedLayerMediaTypes.contains($0.mediaType) }) {
            throw ContainerizationError(
                .unsupported,
                message: "macOS workload image layer media type \(unsupported.mediaType) is not supported"
            )
        }

        return ResolvedWorkloadImage(
            imageDigest: imageDigest,
            manifest: manifest,
            imageConfig: imageConfig
        )
    }

    private func resolvedWorkloadImageDigest(for configuration: WorkloadConfiguration) -> String? {
        if let digest = configuration.workloadImageDigest, !digest.isEmpty {
            return digest
        }
        guard let reference = configuration.workloadImageReference,
            let digestStart = reference.lastIndex(of: "@")
        else {
            return nil
        }
        let digest = String(reference[reference.index(after: digestStart)...])
        return digest.isEmpty ? nil : digest
    }

    // Image-backed workloads currently use a default-shaped ProcessConfiguration as an
    // internal "no explicit override" marker until the public workload image create
    // surface grows dedicated override fields.
    private func resolveEffectiveProcessConfiguration(
        sandboxImageConfig: ImageConfig?,
        imageConfig: ImageConfig?,
        requestedConfiguration: ProcessConfiguration
    ) throws -> ProcessConfiguration {
        let command: [String]
        let requestedExecutable = requestedConfiguration.executable.trimmingCharacters(in: .whitespacesAndNewlines)
        if !requestedExecutable.isEmpty {
            command = [requestedExecutable] + requestedConfiguration.arguments
        } else {
            var fallback: [String] = imageConfig?.entrypoint ?? []
            if !requestedConfiguration.arguments.isEmpty {
                fallback.append(contentsOf: requestedConfiguration.arguments)
            } else if let cmd = imageConfig?.cmd {
                fallback.append(contentsOf: cmd)
            }
            guard !fallback.isEmpty else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "workload image does not define an entrypoint/cmd and no explicit executable override was supplied"
                )
            }
            command = fallback
        }

        let resolvedWorkingDirectory: String = {
            let requested = requestedConfiguration.workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            if !requested.isEmpty, requested != "/" {
                return requested
            }
            if let imageWorkingDirectory = imageConfig?.workingDir, !imageWorkingDirectory.isEmpty {
                return imageWorkingDirectory
            }
            return requested.isEmpty ? "/" : requested
        }()

        let resolvedUser: ProcessConfiguration.User = {
            switch requestedConfiguration.user {
            case .raw(let userString) where !userString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty:
                return .raw(userString: userString)
            case .id(let uid, let gid) where uid != 0 || gid != 0:
                return .id(uid: uid, gid: gid)
            default:
                if let imageUser = imageConfig?.user, !imageUser.isEmpty {
                    return .raw(userString: imageUser)
                }
                return requestedConfiguration.user
            }
        }()

        let imageEnvironment = mergeEnvironmentEntries(
            base: imageEnvironmentEntries(sandboxImageConfig),
            overrides: imageEnvironmentEntries(imageConfig)
        )
        return ProcessConfiguration(
            executable: command[0],
            arguments: Array(command.dropFirst()),
            environment: mergeEnvironmentEntries(base: imageEnvironment, overrides: requestedConfiguration.environment),
            workingDirectory: resolvedWorkingDirectory,
            terminal: requestedConfiguration.terminal,
            user: resolvedUser,
            supplementalGroups: requestedConfiguration.supplementalGroups,
            rlimits: requestedConfiguration.rlimits
        )
    }

    private func imageEnvironmentEntries(_ imageConfig: ImageConfig?) -> [String] {
        guard let imageConfig else {
            return []
        }
        var environment = imageConfig.env ?? []
        if !environment.contains(where: { environmentEntryKey($0) == "USER" }),
            let user = imageConfig.user?.split(separator: ":", maxSplits: 1).first.map(String.init),
            !user.isEmpty
        {
            environment.append("USER=\(user)")
        }
        return environment
    }

    private func mergeEnvironmentEntries(base: [String], overrides: [String]) -> [String] {
        var orderedKeys: [String] = []
        var rawValues: [String: String] = [:]

        func insert(_ entry: String) {
            let key = environmentEntryKey(entry)
            if rawValues[key] == nil {
                orderedKeys.append(key)
            }
            rawValues[key] = entry
        }

        for entry in base {
            insert(entry)
        }
        for entry in overrides {
            insert(entry)
        }

        return orderedKeys.compactMap { rawValues[$0] }
    }

    private func environmentEntryKey(_ entry: String) -> String {
        entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? entry
    }

    private func resolveLaunchProcessConfiguration(
        for processID: String,
        sessionConfiguration: ProcessConfiguration
    ) async throws -> ProcessConfiguration {
        guard let workloadID = sessions[processID]?.targetWorkloadID,
            let record = workloads[workloadID],
            record.configuration.isImageBacked,
            let guestPayloadPath = record.configuration.guestPayloadPath
        else {
            return sessionConfiguration
        }

        let resolvedImage = try await resolveWorkloadImage(for: record.configuration)
        let hostRootfs = try await unpackWorkloadRootfs(resolvedImage)
        return mapImageBackedWorkloadProcessConfiguration(
            sessionConfiguration,
            guestPayloadPath: guestPayloadPath,
            hostRootfs: hostRootfs.root
        )
    }

    private func mapImageBackedWorkloadProcessConfiguration(
        _ configuration: ProcessConfiguration,
        guestPayloadPath: String,
        hostRootfs: URL
    ) -> ProcessConfiguration {
        ProcessConfiguration(
            executable: mapImageBackedWorkloadPath(
                configuration.executable,
                guestPayloadPath: guestPayloadPath,
                hostRootfs: hostRootfs
            ) ?? configuration.executable,
            arguments: configuration.arguments.map {
                mapImageBackedWorkloadArgument(
                    $0,
                    guestPayloadPath: guestPayloadPath,
                    hostRootfs: hostRootfs
                )
            },
            environment: configuration.environment,
            workingDirectory: mapImageBackedWorkloadWorkingDirectory(
                configuration.workingDirectory,
                guestPayloadPath: guestPayloadPath,
                hostRootfs: hostRootfs
            ),
            terminal: configuration.terminal,
            user: configuration.user,
            supplementalGroups: configuration.supplementalGroups,
            rlimits: configuration.rlimits
        )
    }

    private func mapImageBackedWorkloadArgument(
        _ argument: String,
        guestPayloadPath: String,
        hostRootfs: URL
    ) -> String {
        if let mapped = mapImageBackedWorkloadPath(
            argument,
            guestPayloadPath: guestPayloadPath,
            hostRootfs: hostRootfs
        ) {
            return mapped
        }

        guard let equalsIndex = argument.firstIndex(of: "=") else {
            return argument
        }
        let valueStart = argument.index(after: equalsIndex)
        let value = String(argument[valueStart...])
        guard
            let mappedValue = mapImageBackedWorkloadPath(
                value,
                guestPayloadPath: guestPayloadPath,
                hostRootfs: hostRootfs
            )
        else {
            return argument
        }
        return String(argument[..<valueStart]) + mappedValue
    }

    private func mapImageBackedWorkloadWorkingDirectory(
        _ workingDirectory: String,
        guestPayloadPath: String,
        hostRootfs: URL
    ) -> String {
        let normalized = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.isEmpty || normalized == "/" {
            return guestPayloadPath
        }
        return mapImageBackedWorkloadPath(
            normalized,
            guestPayloadPath: guestPayloadPath,
            hostRootfs: hostRootfs,
            requireDirectory: true
        ) ?? workingDirectory
    }

    private func mapImageBackedWorkloadPath(
        _ path: String,
        guestPayloadPath: String,
        hostRootfs: URL,
        requireDirectory: Bool? = nil
    ) -> String? {
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return nil
        }
        guard normalized.hasPrefix("/") else {
            return nil
        }

        let relativePath = normalized.drop(while: { $0 == "/" })
        guard !relativePath.isEmpty else {
            return guestPayloadPath
        }

        let hostCandidate = hostRootfs.appendingPathComponent(String(relativePath))
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: hostCandidate.path, isDirectory: &isDirectory) else {
            return nil
        }
        if let requireDirectory, isDirectory.boolValue != requireDirectory {
            return nil
        }
        return joinGuestPath(guestPayloadPath, String(relativePath))
    }

    private func unpackWorkloadRootfs(_ resolvedImage: ResolvedWorkloadImage) async throws -> ResolvedWorkloadRootfs {
        let fileManager = FileManager.default
        let cacheRoot = MacOSGuestCache.workloadRootfsCacheDirectory(fileManager: fileManager)
        let cachedDirectory = cacheRoot.appendingPathComponent(MacOSGuestCache.safeDigest(resolvedImage.imageDigest), isDirectory: true)
        let cachedRootfs = cachedDirectory.appendingPathComponent("rootfs", isDirectory: true)
        let cachedMetadata = workloadRootfsMetadataURL(forRootfs: cachedRootfs)
        if fileManager.fileExists(atPath: cachedRootfs.path) {
            if fileManager.fileExists(atPath: cachedMetadata.path) {
                return ResolvedWorkloadRootfs(root: cachedRootfs, metadata: try readWorkloadRootfsMetadata(from: cachedMetadata))
            }
            try fileManager.removeItem(at: cachedDirectory)
        }

        try fileManager.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let stagingDirectory = cacheRoot.appendingPathComponent(".workload-\(UUID().uuidString)", isDirectory: true)
        let stagingRootfs = stagingDirectory.appendingPathComponent("rootfs", isDirectory: true)
        let stagingMetadata = workloadRootfsMetadataURL(forRootfs: stagingRootfs)
        try fileManager.createDirectory(at: stagingRootfs, withIntermediateDirectories: true)
        var rootfsMetadata = WorkloadRootfsMetadata()

        do {
            for (index, layer) in resolvedImage.manifest.layers.enumerated() {
                guard let layerContent: Content = try await contentStore.get(digest: layer.digest) else {
                    throw ContainerizationError(.notFound, message: "missing workload layer blob \(layer.digest)")
                }
                let extractedLayerDirectory = stagingDirectory.appendingPathComponent("layer-\(index)", isDirectory: true)
                let layerMetadata = try readWorkloadLayerMetadata(from: layerContent.path)
                let rejectedMembers: [String]
                do {
                    rejectedMembers = try ArchiveReader(file: layerContent.path).extractContents(to: extractedLayerDirectory)
                } catch ArchiveError.failedToExtractArchive(let reason) where reason == "no entries found in archive" {
                    try? fileManager.removeItem(at: extractedLayerDirectory)
                    continue
                }
                guard rejectedMembers.isEmpty else {
                    throw ContainerizationError(
                        .invalidArgument,
                        message: "workload layer \(layer.digest) contains rejected archive members: \(rejectedMembers.joined(separator: ", "))"
                    )
                }
                try applyExtractedWorkloadLayer(
                    at: extractedLayerDirectory,
                    to: stagingRootfs,
                    layerMetadata: layerMetadata,
                    rootfsMetadata: &rootfsMetadata
                )
                try? fileManager.removeItem(at: extractedLayerDirectory)
            }
            try writeWorkloadRootfsMetadata(rootfsMetadata, to: stagingMetadata)

            do {
                try fileManager.moveItem(at: stagingDirectory, to: cachedDirectory)
            } catch {
                if fileManager.fileExists(atPath: cachedRootfs.path) {
                    try? fileManager.removeItem(at: stagingDirectory)
                    return ResolvedWorkloadRootfs(
                        root: cachedRootfs,
                        metadata: try readWorkloadRootfsMetadata(from: cachedMetadata)
                    )
                }
                throw error
            }
        } catch {
            try? fileManager.removeItem(at: stagingDirectory)
            throw error
        }

        return ResolvedWorkloadRootfs(root: cachedRootfs, metadata: rootfsMetadata)
    }

    private func workloadRootfsMetadataURL(forRootfs rootfs: URL) -> URL {
        rootfs.deletingLastPathComponent().appendingPathComponent("metadata.json")
    }

    private func readWorkloadRootfsMetadata(from url: URL) throws -> WorkloadRootfsMetadata {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(WorkloadRootfsMetadata.self, from: data)
    }

    private func writeWorkloadRootfsMetadata(_ metadata: WorkloadRootfsMetadata, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(metadata).write(to: url, options: .atomic)
    }

    private func readWorkloadLayerMetadata(from layer: URL) throws -> WorkloadRootfsMetadata {
        let reader = try ArchiveReader(file: layer)
        var metadata = WorkloadRootfsMetadata()
        for (entry, _) in reader.makeStreamingIterator() {
            guard let relativePath = normalizedWorkloadLayerRelativePath(entry.path) else {
                continue
            }
            metadata.entries[relativePath] = WorkloadRootfsEntryMetadata(
                mode: UInt32(entry.permissions),
                uid: entry.owner.map { UInt32($0) },
                gid: entry.group.map { UInt32($0) },
                mtime: entry.modificationDate.map { Int64($0.timeIntervalSince1970) }
            )
        }
        return metadata
    }

    private func normalizedWorkloadLayerRelativePath(_ rawPath: String?) -> String? {
        guard var path = rawPath, !path.isEmpty else {
            return nil
        }
        while path.hasPrefix("./") {
            path.removeFirst(2)
        }
        while path.hasPrefix("/") {
            path.removeFirst()
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }
        guard !path.isEmpty && path != "." else {
            return nil
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return nil
        }
        return path
    }

    private func applyExtractedWorkloadLayer(
        at sourceRoot: URL,
        to destinationRoot: URL,
        layerMetadata: WorkloadRootfsMetadata,
        rootfsMetadata: inout WorkloadRootfsMetadata
    ) throws {
        try applyWhiteouts(from: sourceRoot, to: destinationRoot, rootfsMetadata: &rootfsMetadata)
        for entry in try walkWorkloadLayerTree(root: sourceRoot) {
            guard !isWhiteoutEntry(entry.url) else {
                continue
            }
            let destinationURL = destinationRoot.appendingPathComponent(entry.relativePath)
            switch entry.kind {
            case .directory:
                try createOrMergeDirectory(from: entry.url, to: destinationURL)
            case .file:
                try cloneOrCopyLeafItem(from: entry.url, to: destinationURL)
            case .symlink:
                try recreateSymbolicLink(from: entry.url, to: destinationURL)
            }
            if let metadata = layerMetadata.entries[entry.relativePath] {
                rootfsMetadata.entries[entry.relativePath] = metadata
            }
        }
    }

    private func applyWhiteouts(
        from sourceRoot: URL,
        to destinationRoot: URL,
        rootfsMetadata: inout WorkloadRootfsMetadata
    ) throws {
        let fileManager = FileManager.default
        for entry in try walkWorkloadLayerTree(root: sourceRoot) {
            let basename = entry.url.lastPathComponent
            if basename == ".wh..wh..opq" {
                let relativeDirectory = (entry.relativePath as NSString).deletingLastPathComponent
                let targetDirectory =
                    relativeDirectory.isEmpty
                    ? destinationRoot
                    : destinationRoot.appendingPathComponent(relativeDirectory)
                if fileManager.fileExists(atPath: targetDirectory.path) {
                    for child in try fileManager.contentsOfDirectory(at: targetDirectory, includingPropertiesForKeys: nil, options: []) {
                        try fileManager.removeItem(at: child)
                    }
                }
                rootfsMetadata.removeChildren(under: relativeDirectory == "." ? "" : relativeDirectory)
                try fileManager.removeItem(at: entry.url)
                continue
            }
            guard basename.hasPrefix(".wh.") else {
                continue
            }

            let parentDirectory = (entry.relativePath as NSString).deletingLastPathComponent
            let targetName = String(basename.dropFirst(4))
            let targetRelativePath = parentDirectory.isEmpty ? targetName : "\(parentDirectory)/\(targetName)"
            let targetURL = destinationRoot.appendingPathComponent(targetRelativePath)
            if fileManager.fileExists(atPath: targetURL.path) {
                try fileManager.removeItem(at: targetURL)
            }
            rootfsMetadata.removeEntryAndDescendants(at: targetRelativePath)
            try fileManager.removeItem(at: entry.url)
        }
    }

    private func walkWorkloadLayerTree(root: URL) throws -> [WorkloadLayerEntry] {
        var entries: [WorkloadLayerEntry] = []
        try collectWorkloadLayerTreeEntries(at: root, root: root, into: &entries)
        return entries
    }

    private func collectWorkloadLayerTreeEntries(
        at directory: URL,
        root: URL,
        into entries: inout [WorkloadLayerEntry]
    ) throws {
        let children = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }

        for child in children {
            let relativePath = String(child.path.dropFirst(root.path.count + 1))
            let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                entries.append(.init(url: child, relativePath: relativePath, kind: .symlink))
                continue
            }
            if values.isDirectory == true {
                entries.append(.init(url: child, relativePath: relativePath, kind: .directory))
                try collectWorkloadLayerTreeEntries(at: child, root: root, into: &entries)
                continue
            }
            entries.append(.init(url: child, relativePath: relativePath, kind: .file))
        }
    }

    private func isWhiteoutEntry(_ url: URL) -> Bool {
        let basename = url.lastPathComponent
        return basename == ".wh..wh..opq" || basename.hasPrefix(".wh.")
    }

    private func createOrMergeDirectory(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        var isDirectory = ObjCBool(false)
        if fileManager.fileExists(atPath: destination.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        try applyHostMetadata(from: source, to: destination)
    }

    private func cloneOrCopyLeafItem(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try FilesystemClone.cloneOrCopyItem(at: source, to: destination)
        try applyHostMetadata(from: source, to: destination)
    }

    private func recreateSymbolicLink(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        let target = try fileManager.destinationOfSymbolicLink(atPath: source.path)
        try fileManager.createSymbolicLink(atPath: destination.path, withDestinationPath: target)
    }

    private func applyHostMetadata(from source: URL, to destination: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        var updatedAttributes: [FileAttributeKey: Any] = [:]
        if let permissions = attributes[.posixPermissions] {
            updatedAttributes[.posixPermissions] = permissions
        }
        if let modificationDate = attributes[.modificationDate] {
            updatedAttributes[.modificationDate] = modificationDate
        }
        if !updatedAttributes.isEmpty {
            try FileManager.default.setAttributes(updatedAttributes, ofItemAtPath: destination.path)
        }
    }

    private func prepareGuestWorkloadInstanceDirectory(
        workloadID: String,
        containerConfig: ContainerConfiguration
    ) async throws {
        guard let configuration = workloads[workloadID]?.configuration else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        let rootPath = guestWorkloadRootPath(for: configuration)
        try await runGuestBootstrapScript(
            processIDPrefix: "workload-prepare",
            script: """
                set -euo pipefail
                root=\(shQuoteForWorkloadScript(rootPath))
                rm -rf "$root"
                mkdir -p "$root/rootfs"
                """,
            containerConfig: containerConfig
        )
    }

    private func cleanupGuestWorkloadInstance(
        workloadID: String,
        containerConfig: ContainerConfiguration
    ) async throws {
        guard let configuration = workloads[workloadID]?.configuration else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        let rootPath = guestWorkloadRootPath(for: configuration)
        try await runGuestBootstrapScript(
            processIDPrefix: "workload-cleanup",
            script: """
                set -euo pipefail
                root=\(shQuoteForWorkloadScript(rootPath))
                rm -rf "$root"
                """,
            containerConfig: containerConfig
        )
    }

    private func cleanupGuestWorkloadsIfNeeded(containerConfig: ContainerConfiguration) async {
        guard workloads.values.contains(where: { $0.configuration.isImageBacked }) else {
            return
        }
        do {
            try await runGuestBootstrapScript(
                processIDPrefix: "workload-cleanup-all",
                script: """
                        set -euo pipefail
                        rm -rf \(shQuoteForWorkloadScript(Self.guestWorkloadsRootPath))
                        mkdir -p \(shQuoteForWorkloadScript(Self.guestWorkloadsRootPath))
                    """,
                containerConfig: containerConfig
            )
            for configuration in workloads.values.map(\.configuration) where configuration.isImageBacked {
                var updated = configuration
                updated.injectionState = .pending
                try updateWorkloadConfiguration(updated)
            }
        } catch {
            writeContainerLog(Data(("failed to clean guest workloads before stop: \(describeError(error))\n").utf8))
        }
    }

    private func runGuestBootstrapScript(
        processIDPrefix: String,
        script: String,
        containerConfig: ContainerConfiguration,
        timeout: Int32 = 30
    ) async throws {
        let processID = "\(processIDPrefix)-\(UUID().uuidString)"
        var session = try makeSession(
            processID: processID,
            config: ProcessConfiguration(
                executable: "/bin/sh",
                arguments: ["-ceu", script],
                environment: [],
                workingDirectory: "/",
                terminal: false,
                user: .id(uid: 0, gid: 0)
            ),
            stdio: [nil, nil, nil],
            includeInSnapshots: false
        )

        sessions[processID] = session
        defer {
            cleanupTemporarySession(processID: processID)
        }

        do {
            try await startSessionViaSidecarProcessStream(&session, containerConfig: containerConfig)
            let status = try await waitForProcess(processID, timeout: timeout)
            guard status.exitCode == 0 else {
                let detail =
                    sessions[processID]?.lastAgentError ?? sessions[processID]?.lastStderr ?? "bootstrap script exited with status \(status.exitCode)"
                throw ContainerizationError(.internalError, message: detail)
            }
        } catch {
            try? sendSignalToProcess(processID: processID, signal: SIGKILL)
            throw error
        }
    }

    private func cleanupTemporarySession(processID: String) {
        guard let session = sessions.removeValue(forKey: processID) else {
            return
        }
        closeSessionResources(session)
    }

    private func injectDirectoryTree(
        from sourceRoot: URL,
        metadata: WorkloadRootfsMetadata,
        to guestRoot: String
    ) async throws {
        for entry in try walkWorkloadLayerTree(root: sourceRoot) {
            let destinationPath = joinGuestPath(guestRoot, entry.relativePath)
            let entryMetadata = metadata.entries[entry.relativePath]
            switch entry.kind {
            case .directory:
                try await createGuestDirectory(from: entry.url, metadata: entryMetadata, to: destinationPath)
            case .file:
                try await writeGuestFile(from: entry.url, metadata: entryMetadata, to: destinationPath)
            case .symlink:
                try await createGuestSymbolicLink(from: entry.url, metadata: entryMetadata, to: destinationPath)
            }
        }
    }

    private func createGuestDirectory(
        from source: URL,
        metadata: WorkloadRootfsEntryMetadata?,
        to destinationPath: String
    ) async throws {
        try await MacOSSidecarFileTransfer.createDirectory(
            at: destinationPath,
            options: fileTransferOptions(for: source, metadata: metadata),
            begin: { payload in
                try await self.sendFSBegin(payload)
            }
        )
    }

    private func writeGuestFile(
        from source: URL,
        metadata: WorkloadRootfsEntryMetadata? = nil,
        to destinationPath: String
    ) async throws {
        try await MacOSSidecarFileTransfer.writeFile(
            from: source,
            to: destinationPath,
            options: fileTransferOptions(for: source, metadata: metadata, overwrite: true),
            begin: { payload in
                try await self.sendFSBegin(payload)
            },
            chunk: { payload in
                try await self.sendFSChunk(payload)
            },
            end: { payload in
                try await self.sendFSEnd(payload)
            }
        )
    }

    private func createGuestSymbolicLink(
        from source: URL,
        metadata: WorkloadRootfsEntryMetadata?,
        to destinationPath: String
    ) async throws {
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: source.path)
        try await MacOSSidecarFileTransfer.createSymbolicLink(
            at: destinationPath,
            target: target,
            options: fileTransferOptions(for: source, metadata: metadata, includeMode: false, overwrite: true),
            begin: { payload in
                try await self.sendFSBegin(payload)
            }
        )
    }

    private func fileTransferOptions(
        for source: URL,
        metadata: WorkloadRootfsEntryMetadata?,
        includeMode: Bool = true,
        overwrite: Bool = true
    ) -> MacOSSidecarFileTransfer.WriteOptions {
        MacOSSidecarFileTransfer.WriteOptions(
            mode: includeMode ? metadata?.mode ?? hostFileMode(at: source) : nil,
            uid: metadata?.uid,
            gid: metadata?.gid,
            mtime: metadata?.mtime ?? hostModificationTime(at: source),
            overwrite: overwrite
        )
    }

    private func hostFileMode(at url: URL) -> UInt32? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? NSNumber)?.uint32Value
    }

    private func hostModificationTime(at url: URL) -> Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970) }
    }

    private func writeTemporaryWorkloadMetadataFile(
        _ metadata: MacOSWorkloadGuestMetadata,
        workloadID: String
    ) throws -> URL {
        try layout.prepareBaseDirectories()
        let url = layout.temporaryDirectoryURL.appendingPathComponent("workload-\(workloadID)-meta-\(UUID().uuidString).json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(metadata).write(to: url, options: .atomic)
        return url
    }

    private func workloadGuestMetadata(
        workloadImageDigest: String,
        processConfiguration: ProcessConfiguration,
        executionIdentity: WorkloadExecutionIdentity?
    ) throws -> MacOSWorkloadGuestMetadata {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return MacOSWorkloadGuestMetadata(
            workloadImageDigest: workloadImageDigest,
            createdAt: formatter.string(from: Date()),
            processConfiguration: processConfiguration,
            executionID: executionIdentity?.executionID,
            launchFingerprint: executionIdentity?.launchFingerprint
        )
    }

    private func verifyRestoredWorkloadPayload(_ configuration: WorkloadConfiguration) async throws {
        guard let identity = configuration.executionIdentity,
            identity.restoreBinding != nil,
            let metadataPath = configuration.guestMetadataPath,
            let imageDigest = configuration.workloadImageDigest
        else {
            throw ContainerizationError(
                .invalidState,
                message: "restored image-backed workload is missing its recovery identity"
            )
        }

        let data = try await readGuestFile(path: metadataPath, maximumSize: 1024 * 1024)
        let metadata: MacOSWorkloadGuestMetadata
        do {
            metadata = try JSONDecoder().decode(MacOSWorkloadGuestMetadata.self, from: data)
        } catch {
            throw ContainerizationError(
                .invalidState,
                message: "restored image-backed workload metadata is invalid"
            )
        }
        guard metadata.schemaVersion == MacOSWorkloadGuestMetadata.schemaVersion,
            metadata.workloadImageDigest == imageDigest,
            metadata.executionID == identity.executionID,
            metadata.launchFingerprint == identity.launchFingerprint
        else {
            throw ContainerizationError(
                .invalidState,
                message: "restored image-backed workload does not match the saved execution manifest"
            )
        }
    }

    private func readGuestFile(path: String, maximumSize: UInt64) async throws -> Data {
        let txID = "runtime-verify-\(UUID().uuidString)"
        let metadata = try await sendFSReadBegin(.init(txID: txID, path: path))
        do {
            guard metadata.fileType == .file,
                let size = metadata.size,
                size <= maximumSize,
                size <= UInt64(Int.max)
            else {
                throw ContainerizationError(
                    .invalidState,
                    message: "restored workload manifest is not a bounded regular file"
                )
            }

            var result = Data()
            result.reserveCapacity(Int(size))
            var offset: UInt64 = 0
            while offset < size {
                let length = Int(min(UInt64(64 * 1024), size - offset))
                guard let chunk = try await sendFSReadChunk(.init(txID: txID, offset: offset, maxLength: length)),
                    !chunk.isEmpty, chunk.count <= length
                else {
                    throw ContainerizationError(.invalidState, message: "restored workload manifest ended unexpectedly")
                }
                result.append(chunk)
                offset += UInt64(chunk.count)
            }
            try await sendFSReadEnd(txID: txID)
            return result
        } catch {
            try? await sendFSReadEnd(txID: txID)
            throw error
        }
    }

    private func updateWorkloadConfiguration(_ configuration: WorkloadConfiguration) throws {
        let existingSessionID = workloads[configuration.id]?.sessionID
        upsertWorkloadRecord(configuration: configuration)
        if let existingSessionID, var session = sessions[existingSessionID] {
            session.config = configuration.processConfiguration
            sessions[existingSessionID] = session
        }
        try persistWorkloadConfiguration(configuration)
    }

    private func stageWorkloadReadOnlyInjections(_ configuration: WorkloadConfiguration) throws {
        try layout.prepareBaseDirectories()
        try MacOSReadOnlyFileInjectionStore.stage(
            configuration.readOnlyFiles,
            in: layout.workloadReadonlyInjectionDirectoryURL(id: configuration.id)
        )
    }

    private func openAppendLogHandle(at url: URL) throws -> FileHandle {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            _ = fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }

    private func openWorkloadLogFiles(processID: String) throws -> WorkloadLogFiles {
        let stdoutURL = workloadStdoutLogPath(for: processID)
        let stderrURL = workloadStderrLogPath(for: processID)
        let files = try openLogFiles(stdoutURL: stdoutURL, stderrURL: stderrURL)
        do {
            return WorkloadLogFiles(
                stdoutURL: files.stdoutURL,
                stderrURL: files.stderrURL,
                stdoutHandle: files.stdoutHandle,
                stderrHandle: files.stderrHandle,
                stdioHandle: try openAppendLogHandle(at: layout.workloadStdioLogURL(id: processID))
            )
        } catch {
            try? files.stdoutHandle.close()
            try? files.stderrHandle.close()
            throw error
        }
    }

    private func openLogFiles(stdoutURL: URL, stderrURL: URL) throws -> WorkloadLogFiles {
        WorkloadLogFiles(
            stdoutURL: stdoutURL,
            stderrURL: stderrURL,
            stdoutHandle: try openAppendLogHandle(at: stdoutURL),
            stderrHandle: try openAppendLogHandle(at: stderrURL),
            stdioHandle: nil
        )
    }

    private func openLogs() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: stdioLogPath().path) {
            _ = fm.createFile(atPath: stdioLogPath().path, contents: nil)
        }
        if !fm.fileExists(atPath: bootLogPath().path) {
            _ = fm.createFile(atPath: bootLogPath().path, contents: nil)
        }
        logHandle = try FileHandle(forWritingTo: stdioLogPath())
        bootLogHandle = try FileHandle(forWritingTo: bootLogPath())
        try logHandle?.seekToEnd()
        try bootLogHandle?.seekToEnd()
    }

    private func openLogsIfNeeded() throws {
        if logHandle != nil || bootLogHandle != nil {
            return
        }
        try openLogs()
    }

    private func writeBootLog(_ line: String) throws {
        let data = Data((line + "\n").utf8)
        try bootLogHandle?.write(contentsOf: data)
    }

    func writeContainerLog(_ data: Data) {
        try? logHandle?.write(contentsOf: data)
    }

    private func createBundleIfNeeded(progressUpdate: ProgressUpdateHandler? = nil) async throws -> ContainerConfiguration {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        if fm.fileExists(atPath: configPath().path) {
            let data = try Data(contentsOf: configPath())
            let config = try JSONDecoder().decode(ContainerConfiguration.self, from: data)
            try await ensureTemplateArtifacts(for: config, progressUpdate: progressUpdate)
            return config
        }

        let runtimeConfig = try RuntimeConfiguration.readRuntimeConfiguration(from: root)
        guard var config = runtimeConfig.containerConfiguration else {
            throw ContainerizationError(.invalidState, message: "runtime configuration missing container configuration")
        }
        // The API service may have serialized the request with an older version of
        // ContainerConfiguration. Select the boot loader from the immutable image here.
        if config.macosGuest != nil, let blob: Content = try await contentStore.get(digest: config.image.digest) {
            let index: Index = try blob.decode()
            config.macosGuest?.bootOS = MacOSImageContract.sandboxBootOS(in: index) ?? .darwin
        }
        if let options = runtimeConfig.options {
            try JSONEncoder().encode(options).write(to: optionsPath(), options: .atomic)
        }
        try JSONEncoder().encode(config).write(to: configPath(), options: .atomic)
        try await ensureTemplateArtifacts(for: config, progressUpdate: progressUpdate)
        return config
    }

    private func ensureTemplateArtifacts(for config: ContainerConfiguration, progressUpdate: ProgressUpdateHandler? = nil) async throws {
        if config.macosGuest?.bootOS == .linux {
            guard config.macosGuest?.machineState == nil, config.macosGuest?.blockDevices.isEmpty == true else {
                throw ContainerizationError(.unsupported, message: "linux EFI environments require a private boot disk")
            }
            let destination = diskImagePath()
            if FileManager.default.fileExists(atPath: destination.path) { return }
            let image = try await resolveSandboxImage(containerConfig: config)
            let disk = try MacOSImageContract.linuxBootDisk(descriptorAnnotations: image.manifestDescriptor.annotations, manifest: image.manifest)
            guard let blob: Content = try await contentStore.get(digest: disk.digest) else {
                throw ContainerizationError(.notFound, message: "missing Linux EFI boot disk \(disk.digest)")
            }
            // Publish only a complete writable clone. A failed copy must not become the next boot disk.
            let staging = root.appendingPathComponent(".efi-disk-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staging) }
            try FilesystemClone.cloneOrCopyItem(at: blob.path, to: staging)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
            try FileManager.default.moveItem(at: staging, to: destination)
            sandboxImageConfig = image.imageConfig
            sandboxImageConfigResolved = true
            return
        }
        if let state = config.macosGuest?.machineState, let digest = state.diskBundleDigest {
            let devices = config.macosGuest?.blockDevices ?? []
            let native = devices.first?.kind.isNativeASIF == true
            let withData = devices.count == 2 && devices[1].isManagedDataDisk
            let raw = withData && devices[0].kind == .runtimeDiskImage && devices[0].path == "Disk.img"
            guard devices.isEmpty || raw || (native && (devices.count == 1 || withData) && devices[0].path == "active.asif" && devices[0].nativeBasePath == "base.img"),
                state.restoreStateID == nil, let generation = state.storageGeneration
            else {
                throw ContainerizationError(.invalidArgument, message: "disk bundle import requires local disk and cold restore")
            }
            var format: MacOSLocalDiskBundle.Format = native ? .nativeASIF : .raw
            if native, devices[0].kind == .nativeASIFChain {
                let parents = devices[0].nativeParentPaths ?? []
                guard MacOSNativeDisk.available, !parents.isEmpty, parents == MacOSNativeDisk.parentNames(count: parents.count) else {
                    throw ContainerizationError(.invalidArgument, message: "invalid native ASIF archive parent list")
                }
                format = .nativeASIFOCIChain(parentCount: parents.count)
            }
            try await MacOSLocalDiskBundle.install(
                storageDirectory: state.storageDirectory, persistenceID: state.persistenceID, generation: generation, digest: digest, destination: root,
                format: format, allowLegacyASIFChain: state.legacyASIFChainAllowed ?? true,
                sandboxImageDigest: config.image.digest,
                resolveImageBase: {
                    try await self.resolveTemplateLayers(containerConfig: config, progressUpdate: progressUpdate, baseOnly: true).diskImage
                },
                createOverlay: createNativeASIFOverlay(base:parents:output:))
            return
        }
        if config.macosGuest?.blockDevices.contains(where: { $0.kind.isNativeASIF }) == true {
            let devices = config.macosGuest?.blockDevices ?? []
            guard MacOSNativeDisk.available, devices.count == 1 || (devices.count == 2 && devices[1].isManagedDataDisk),
                devices[0].path == "active.asif", devices[0].nativeBasePath == "base.img",
                !devices[0].readOnly, devices[0].exportName == nil, devices[0].synchronizationMode == .full
            else {
                throw ContainerizationError(.invalidArgument, message: "native initial disk requires SDK 27 and macOS 27")
            }
            if let state = config.macosGuest?.machineState {
                guard state.restoreStateID == nil, let generation = state.storageGeneration, generation > 0 else {
                    throw ContainerizationError(.invalidArgument, message: "native initial disk requires a cold lifecycle")
                }
            }
            let parentNames = devices[0].nativeParentPaths ?? []
            if try MacOSNativeDisk.isPrepared(destination: root, imageDigest: config.image.digest, parentNames: parentNames) { return }
            let layers = try await resolveTemplateLayers(containerConfig: config, progressUpdate: progressUpdate)
            guard layers.parents.isEmpty ? devices[0].kind == .nativeASIFOverlay : devices[0].kind == .nativeASIFChain,
                parentNames == MacOSNativeDisk.parentNames(count: layers.parents.count)
            else {
                throw ContainerizationError(.invalidArgument, message: "native disk configuration does not match the OCI disk chain")
            }
            let needsMerge = layers.parents.count + 2 >= MacOSDiskChain.mergeThreshold
            let merged = needsMerge ? try? MacOSASIFMergeCache.ready(manifestDigest: layers.manifestDigest) : nil
            try MacOSNativeDisk.prepare(
                destination: root, imageDigest: config.image.digest, base: layers.diskImage, parents: layers.parents,
                hardware: layers.hardwareModel, auxiliary: layers.auxiliaryStorage,
                compactedParent: merged,
                createOverlay: createNativeASIFOverlay(base:parents:output:))
            if needsMerge, merged == nil, let size = layers.logicalSize {
                Task.detached(priority: .background) { [log] in
                    do {
                        try MacOSASIFMergeCache.compact(
                            manifestDigest: layers.manifestDigest, base: layers.diskImage,
                            parents: layers.parents, logicalSize: size)
                    } catch {
                        log.warning("native ASIF merge deferred", metadata: ["manifest": "\(layers.manifestDigest)", "error": "\(error)"])
                    }
                }
            }
            return
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: hardwareModelPath().path),
            fm.fileExists(atPath: auxiliaryStoragePath().path),
            fm.fileExists(atPath: diskImagePath().path)
        {
            return
        }

        let layers = try await resolveTemplateLayers(containerConfig: config, progressUpdate: progressUpdate)
        try copyTemplateArtifactIfNeeded(from: layers.hardwareModel, to: hardwareModelPath())
        try copyTemplateArtifactIfNeeded(from: layers.auxiliaryStorage, to: auxiliaryStoragePath())
        try copyTemplateArtifactIfNeeded(from: layers.diskImage, to: diskImagePath())
    }

    private func copyTemplateArtifactIfNeeded(from source: URL, to destination: URL) throws {
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            return
        }
        _ = try FilesystemClone.cloneOrCopyItem(at: source, to: destination)
    }

    private struct LayerPaths: Sendable {
        let manifestDigest: String
        let logicalSize: Int64?
        let hardwareModel: URL
        let auxiliaryStorage: URL
        let diskImage: URL
        let parents: [URL]
    }

    private struct ResolvedSandboxImage {
        let manifestDescriptor: Descriptor
        let manifest: Manifest
        let imageConfig: ContainerizationOCI.Image
    }

    private func resolveSandboxImage(containerConfig: ContainerConfiguration) async throws -> ResolvedSandboxImage {
        guard let indexContent: Content = try await contentStore.get(digest: containerConfig.image.digest) else {
            throw ContainerizationError(.notFound, message: "missing index blob \(containerConfig.image.digest)")
        }
        let index: Index = try indexContent.decode()
        let bootOS = containerConfig.macosGuest?.bootOS ?? .darwin
        let platform = ContainerizationOCI.Platform(arch: "arm64", os: bootOS.rawValue)
        guard let manifestDescriptor = index.manifests.first(where: { $0.platform?.os == platform.os && $0.platform == platform }) else {
            throw ContainerizationError(.notFound, message: "no manifest for platform \(platform)")
        }
        guard let manifestContent: Content = try await contentStore.get(digest: manifestDescriptor.digest) else {
            throw ContainerizationError(.notFound, message: "missing manifest blob \(manifestDescriptor.digest)")
        }
        let manifest: Manifest = try manifestContent.decode()
        do {
            if bootOS == .darwin {
                try MacOSImageContract.validateSandboxImage(descriptorAnnotations: manifestDescriptor.annotations, manifest: manifest)
            } else {
                _ = try MacOSImageContract.linuxBootDisk(descriptorAnnotations: manifestDescriptor.annotations, manifest: manifest)
            }
        } catch {
            throw ContainerizationError(
                .invalidArgument,
                message: "image \(containerConfig.image.reference) cannot boot a macOS sandbox: \(error.localizedDescription)"
            )
        }
        guard let configContent: Content = try await contentStore.get(digest: manifest.config.digest) else {
            throw ContainerizationError(.notFound, message: "missing sandbox image config blob \(manifest.config.digest)")
        }
        let imageConfig: ContainerizationOCI.Image = try configContent.decode()
        if bootOS == .linux, imageConfig.os != "linux" || imageConfig.architecture != "arm64" {
            throw ContainerizationError(.invalidArgument, message: "Linux EFI image config must specify linux/arm64")
        }
        return ResolvedSandboxImage(
            manifestDescriptor: manifestDescriptor,
            manifest: manifest,
            imageConfig: imageConfig
        )
    }

    private func resolveTemplateLayers(containerConfig: ContainerConfiguration, progressUpdate: ProgressUpdateHandler? = nil, baseOnly: Bool = false) async throws -> LayerPaths {
        let resolvedImage = try await resolveSandboxImage(containerConfig: containerConfig)
        sandboxImageConfig = resolvedImage.imageConfig
        sandboxImageConfigResolved = true
        let layers = try MacOSImageLayers(manifest: resolvedImage.manifest)

        guard let hardwareContent: Content = try await contentStore.get(digest: layers.hardwareModel.digest) else {
            throw ContainerizationError(.notFound, message: "missing hardware model blob \(layers.hardwareModel.digest)")
        }
        guard let auxiliaryContent: Content = try await contentStore.get(digest: layers.auxiliaryStorage.digest) else {
            throw ContainerizationError(.notFound, message: "missing auxiliary storage blob \(layers.auxiliaryStorage.digest)")
        }

        let diskImagePath: URL
        var parents: [URL] = []
        var logicalSize: Int64?
        switch layers {
        case .v0(_, _, let diskImage):
            guard let diskContent: Content = try await contentStore.get(digest: diskImage.digest) else {
                throw ContainerizationError(.notFound, message: "missing disk image blob \(diskImage.digest)")
            }
            diskImagePath = diskContent.path

        case .v1(_, _, let diskLayoutDesc, let diskChunks):
            diskImagePath = try await resolveV1DiskImage(
                store: contentStore,
                manifestDigest: resolvedImage.manifestDescriptor.digest,
                diskLayoutDescriptor: diskLayoutDesc,
                diskChunks: diskChunks,
                progressUpdate: progressUpdate, requireCompletedCache: baseOnly
            )
        case .derived(_, _, let chain):
            guard baseOnly || containerConfig.macosGuest?.blockDevices.first?.kind == .nativeASIFChain, MacOSNativeDisk.available else {
                throw ContainerizationError(.unsupported, message: "ASIF derived images require explicit admission and an SDK 27 runtime on macOS 27")
            }
            if baseOnly {
                diskImagePath = try await chain.resolveBase(in: contentStore)
            } else {
                let resolved = try await chain.resolve(in: contentStore)
                diskImagePath = resolved.base
                parents = resolved.overlays
            }
            logicalSize = chain.logicalSize
        }

        return LayerPaths(
            manifestDigest: resolvedImage.manifestDescriptor.digest,
            logicalSize: logicalSize,
            hardwareModel: hardwareContent.path,
            auxiliaryStorage: auxiliaryContent.path,
            diskImage: diskImagePath,
            parents: parents
        )
    }

    /// Resolve a v1 chunked disk image: check rebuild cache, rebuild if needed.
    private func resolveV1DiskImage(
        store: any ContentStore,
        manifestDigest: String,
        diskLayoutDescriptor: Descriptor,
        diskChunks: [Descriptor],
        progressUpdate: ProgressUpdateHandler? = nil, requireCompletedCache: Bool = false
    ) async throws -> URL {
        // Load disk layout
        guard let layoutContent: Content = try await store.get(digest: diskLayoutDescriptor.digest) else {
            throw ContainerizationError(.notFound, message: "missing disk layout blob \(diskLayoutDescriptor.digest)")
        }
        let layoutData = try layoutContent.data()
        let layout = try JSONDecoder().decode(DiskLayout.self, from: layoutData)

        // Check rebuild cache
        let cacheDir = rebuildCacheDirectory()
        let cachedPath = MacOSDiskRebuilder.rebuildCachePath(cacheDir: cacheDir, manifestDigest: manifestDigest)

        if MacOSDiskRebuilder.cacheExists(at: cachedPath, expectedSize: layout.logicalSize, requireCompletedCache: requireCompletedCache) {
            try MacOSGuestCache.cleanInterruptedRebuilds(in: cachedPath.deletingLastPathComponent())
            return cachedPath
        }

        // Rebuild: fetch all chunk blob paths
        var chunkBlobPaths: [String: URL] = [:]
        for chunk in diskChunks {
            guard let content: Content = try await store.get(digest: chunk.digest) else {
                throw ContainerizationError(.notFound, message: "missing disk chunk blob \(chunk.digest)")
            }
            chunkBlobPaths[chunk.digest] = content.path
        }

        let progressReporter = await makeMacOSDiskRebuildProgressReporter(
            totalChunks: layout.chunkCount,
            progressUpdate: progressUpdate
        )

        // Perform rebuild
        do {
            try MacOSDiskRebuilder.rebuild(
                layout: layout,
                chunkBlobPaths: chunkBlobPaths,
                outputPath: cachedPath,
                progressHandler: progressReporter.handler, requireCompletedCache: requireCompletedCache
            )
        } catch {
            await progressReporter.finish()
            throw error
        }
        await progressReporter.finish()
        if let progressUpdate {
            await progressUpdate([
                .setSubDescription("Booting macOS guest")
            ])
        }

        return cachedPath
    }

    private func makeMacOSDiskRebuildProgressReporter(
        totalChunks: Int,
        progressUpdate: ProgressUpdateHandler?
    ) async -> (handler: ((Int, Int) -> Void)?, finish: () async -> Void) {
        guard let progressUpdate else {
            return (nil, {})
        }

        let (stream, continuation) = AsyncStream.makeStream(of: [ProgressUpdateEvent].self)
        let progressTask = Task {
            for await events in stream {
                await progressUpdate(events)
            }
        }

        let handler: (Int, Int) -> Void = { completedChunks, totalChunks in
            let chunkName = totalChunks == 1 ? "chunk" : "chunks"
            continuation.yield([
                .setSubDescription("Rebuilding macOS disk image (\(completedChunks) of \(totalChunks) \(chunkName))")
            ])
        }
        let finish = {
            continuation.finish()
            await progressTask.value
        }
        return (handler, finish)
    }

    /// Get the rebuild cache directory path.
    private func rebuildCacheDirectory() -> URL {
        let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return cacheDir.appendingPathComponent("com.apple.container/rebuild-cache")
    }

    #if arch(arm64)
    private func startOrRestoreVirtualMachine(config: ContainerConfiguration, presentGUI: Bool = true) async throws {
        log.info(
            "macOS runtime startOrRestoreVirtualMachine",
            metadata: [
                "id": "\(config.id)",
                "present_gui": "\(presentGUI)",
            ])
        try await startVirtualMachineViaSidecar(config: config, presentGUI: presentGUI)
    }
    #endif
}

// MARK: - Process/session plumbing

extension MacOSSandboxService {
    private func visibleSessionCount() -> Int {
        workloads.count
    }

    private func runningWorkloadCount() -> Int {
        workloads.values.filter { $0.startedAt != nil && $0.exitStatus == nil }.count
    }

    private func isWorkloadRunning(_ record: WorkloadRecord) -> Bool {
        guard record.exitStatus == nil else {
            return false
        }
        if let sessionID = record.sessionID, let session = sessions[sessionID] {
            return session.started && session.exitStatus == nil
        }
        return record.startedAt != nil
    }

    private func makeWorkloadRecord(configuration: WorkloadConfiguration) -> WorkloadRecord {
        WorkloadRecord(
            id: configuration.id,
            configuration: configuration,
            sessionID: nil,
            startedAt: nil,
            exitStatus: nil,
            stdoutLogPath: workloadStdoutLogPath(for: configuration.id).path,
            stderrLogPath: workloadStderrLogPath(for: configuration.id).path
        )
    }

    private func upsertWorkloadRecord(configuration: WorkloadConfiguration) {
        if var existing = workloads[configuration.id] {
            existing.configuration = configuration
            workloads[configuration.id] = existing
        } else {
            workloads[configuration.id] = makeWorkloadRecord(configuration: configuration)
        }
    }

    private func attachSession(_ sessionID: String, toWorkload workloadID: String) {
        guard var record = workloads[workloadID] else {
            return
        }
        discardClosedWorkloadSessions(for: workloadID)
        closedWorkloadSessions.removeValue(forKey: sessionID)
        if let previousSessionID = record.sessionID, previousSessionID != sessionID {
            workloadSessions.removeValue(forKey: previousSessionID)
        }
        record.sessionID = sessionID
        workloads[workloadID] = record
        workloadSessions[sessionID] = workloadID
    }

    private func markWorkloadStarted(workloadID: String, startedAt: Date) {
        guard var record = workloads[workloadID] else {
            return
        }
        record.startedAt = record.startedAt ?? startedAt
        record.exitStatus = nil
        workloads[workloadID] = record
    }

    private func resetWorkloadExitStateForStart(workloadID: String, session: inout Session) throws {
        try removePersistedWorkloadExitState(workloadID: workloadID)
        discardClosedWorkloadSessions(for: workloadID)
        if var record = workloads[workloadID] {
            record.startedAt = nil
            record.exitStatus = nil
            workloads[workloadID] = record
        }
        session.startedAt = nil
        session.exitStatus = nil
    }

    private func markWorkloadExited(workloadID: String, status: ExitStatus) {
        guard var record = workloads[workloadID] else {
            return
        }
        discardClosedWorkloadSessions(for: workloadID)
        record.exitStatus = status
        workloads[workloadID] = record
        do {
            try persistWorkloadExitState(workloadID: workloadID, status: status)
        } catch {
            log.error(
                "failed to persist workload exit state",
                metadata: [
                    "workload": "\(workloadID)",
                    "error": "\(error)",
                ]
            )
        }
    }

    private func workloadID(forSession sessionID: String) -> String? {
        workloadSessions[sessionID]
    }

    func isWorkloadSession(_ sessionID: String) -> Bool {
        workloadSessions[sessionID] != nil
    }

    private func rememberClosedWorkloadSession(
        sessionID: String,
        workloadID: String,
        fallbackStatus: ExitStatus
    ) {
        pruneClosedWorkloadSessions()
        closedWorkloadSessions[sessionID] = ClosedWorkloadSession(
            workloadID: workloadID,
            fallbackExitedAt: fallbackStatus.exitedAt,
            expiresAt: Date().addingTimeInterval(Self.closedWorkloadSessionLifetime)
        )
        if closedWorkloadSessions.count > Self.maximumClosedWorkloadSessionCount,
            let oldest = closedWorkloadSessions.min(by: { $0.value.expiresAt < $1.value.expiresAt })
        {
            closedWorkloadSessions.removeValue(forKey: oldest.key)
        }
    }

    private func consumeClosedWorkloadSession(sessionID: String, status: ExitStatus) -> String? {
        pruneClosedWorkloadSessions()
        guard let closed = closedWorkloadSessions.removeValue(forKey: sessionID),
            var record = workloads[closed.workloadID],
            record.sessionID == nil,
            record.exitStatus?.exitCode == 255,
            record.exitStatus?.exitedAt == closed.fallbackExitedAt
        else {
            return nil
        }

        record.exitStatus = status
        workloads[closed.workloadID] = record
        do {
            try persistWorkloadExitState(workloadID: closed.workloadID, status: status)
        } catch {
            log.error(
                "failed to persist late workload exit state",
                metadata: [
                    "workload": "\(closed.workloadID)",
                    "error": "\(error)",
                ]
            )
        }
        return closed.workloadID
    }

    private func discardClosedWorkloadSessions(for workloadID: String) {
        closedWorkloadSessions = closedWorkloadSessions.filter { $0.value.workloadID != workloadID }
    }

    private func pruneClosedWorkloadSessions(now: Date = Date()) {
        closedWorkloadSessions = closedWorkloadSessions.filter { $0.value.expiresAt > now }
    }

    private func sessionID(forWorkload workloadID: String) throws -> String {
        guard let record = workloads[workloadID] else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        guard let sessionID = record.sessionID else {
            throw ContainerizationError(.invalidState, message: "workload \(workloadID) has no active session")
        }
        return sessionID
    }

    private func ensureWorkloadSessionIfNeeded(workloadID: String, stdio: [FileHandle?]) throws -> String {
        guard let record = workloads[workloadID] else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        if let sessionID = record.sessionID {
            return sessionID
        }

        let sessionID = "__workload__\(UUID().uuidString)"
        let session = try makeSession(
            processID: sessionID,
            config: record.configuration.processConfiguration,
            stdio: stdio,
            workloadID: workloadID
        )
        sessions[sessionID] = session
        attachSession(sessionID, toWorkload: workloadID)
        return sessionID
    }

    private func discardWorkloadSession(workloadID: String) {
        guard let record = workloads[workloadID], let sessionID = record.sessionID else {
            return
        }
        if let session = sessions.removeValue(forKey: sessionID) {
            closeSessionResources(session)
        }
        workloadSessions.removeValue(forKey: sessionID)
        if var updated = workloads[workloadID] {
            updated.sessionID = nil
            workloads[workloadID] = updated
        }
    }

    private func removeWorkloadStateDirectoryIfPresent(workloadID: String) throws {
        let directoryURL = workloadDirectory(for: workloadID)
        guard FileManager.default.fileExists(atPath: directoryURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: directoryURL)
    }

    func makeSession(
        processID: String,
        config: ProcessConfiguration,
        stdio: [FileHandle?],
        includeInSnapshots: Bool = true,
        workloadID: String? = nil,
        targetWorkloadID: String? = nil,
        logFiles: WorkloadLogFiles? = nil
    ) throws -> Session {
        let logs: WorkloadLogFiles
        if let logFiles {
            logs = logFiles
        } else if let workloadID {
            logs = try openWorkloadLogFiles(processID: workloadID)
        } else {
            logs = try openWorkloadLogFiles(processID: processID)
        }
        var session = Session(
            processID: processID,
            config: config,
            targetWorkloadID: targetWorkloadID ?? workloadID,
            includeInSnapshots: includeInSnapshots,
            stdoutLogURL: logs.stdoutURL,
            stderrLogURL: logs.stderrURL,
            stdoutLogHandle: logs.stdoutHandle,
            stderrLogHandle: logs.stderrHandle,
            stdioLogHandle: logs.stdioHandle
        )
        let log = self.log
        session.stdoutLogWriter = try ProcessLogWriter(fileHandle: logs.stdoutHandle) { error in
            log.error("process stdout log write failed", metadata: ["process_id": "\(processID)", "error": "\(error)"])
        }
        session.stderrLogWriter = try ProcessLogWriter(fileHandle: logs.stderrHandle) { error in
            log.error("process stderr log write failed", metadata: ["process_id": "\(processID)", "error": "\(error)"])
        }
        if let stdioHandle = logs.stdioHandle {
            session.stdioLogWriter = try ProcessLogWriter(fileHandle: stdioHandle) { error in
                log.error("process stdio log write failed", metadata: ["process_id": "\(processID)", "error": "\(error)"])
            }
        }
        installPrimaryAttachmentIfNeeded(
            on: &session,
            sessionID: processID,
            stdio: stdio
        )
        return session
    }

    private func installPrimaryAttachmentIfNeeded(
        on session: inout Session,
        sessionID: String,
        stdio: [FileHandle?]
    ) {
        guard stdio.contains(where: { $0 != nil }) else {
            return
        }
        session.attachments[Self.primaryAttachmentID] = makeAttachment(
            sessionID: sessionID,
            attachmentID: Self.primaryAttachmentID,
            stdio: stdio,
            takesControl: true
        )
        session.controllerAttachmentID = Self.primaryAttachmentID
        installControllerReadabilityHandler(processID: sessionID, session: &session)
    }

    private func makeAttachment(
        sessionID: String,
        attachmentID: String,
        stdio: [FileHandle?],
        takesControl: Bool
    ) -> Session.Attachment {
        func makePump(stream: String, fileHandle: FileHandle?) -> AttachmentOutputPump? {
            guard let fileHandle else {
                return nil
            }
            return AttachmentOutputPump(
                fileHandle: fileHandle,
                label: "com.apple.container.runtime.attach.\(sessionID).\(attachmentID).\(stream)"
            ) { [service = self] reason in
                Task {
                    await service.handleAttachmentOutputFailure(
                        sessionID: sessionID,
                        attachmentID: attachmentID,
                        reason: reason
                    )
                }
            }
        }

        return Session.Attachment(
            id: attachmentID,
            stdin: stdio[0],
            stdoutPump: makePump(stream: "stdout", fileHandle: stdio[1]),
            stderrPump: makePump(stream: "stderr", fileHandle: stdio[2]),
            takesControl: takesControl
        )
    }

    private func installControllerReadabilityHandler(processID: String, session: inout Session) {
        for id in Array(session.attachments.keys) where !session.started || id != session.controllerAttachmentID {
            session.attachments[id]?.stdinPump?.stop()
            session.attachments[id]?.stdinPump = nil
        }

        // Keep pre-start input in the pipe: forwarding cannot accept it until
        // the guest start request has succeeded.
        guard session.started,
            let controllerAttachmentID = session.controllerAttachmentID,
            let attachment = session.attachments[controllerAttachmentID],
            !attachment.stdinClosed,
            let stdin = attachment.stdin
        else {
            return
        }

        // An unrelated attachment change must not discard input already read
        // by the current controller while its forwarding task awaits this actor.
        guard attachment.stdinPump == nil else { return }

        let service = self
        let log = self.log
        let pump = AttachmentInputPump(
            fileHandle: stdin,
            forward: { pumpID, data in
                await service.forwardAttachmentStdin(
                    processID: processID,
                    attachmentID: controllerAttachmentID,
                    pumpID: pumpID,
                    data: data
                )
            },
            onFailure: { error in
                log.error("failed to read stdin", metadata: ["process_id": "\(processID)", "error": "\(error)"])
            }
        )
        session.attachments[controllerAttachmentID]?.stdinPump = pump
        pump.start()
    }

    private func closeAttachmentResources(_ attachment: Session.Attachment) {
        attachment.stdinPump?.stop()
        attachment.stdin?.readabilityHandler = nil
        try? attachment.stdin?.close()
        attachment.stdoutPump?.close()
        attachment.stderrPump?.close()
    }

    func closeSessionResources(_ session: Session) {
        for attachment in session.attachments.values {
            closeAttachmentResources(attachment)
        }
        session.stdoutLogWriter?.finish()
        session.stderrLogWriter?.finish()
        session.stdioLogWriter?.finish()
        try? session.stdoutLogHandle?.close()
        try? session.stderrLogHandle?.close()
        try? session.stdioLogHandle?.close()
    }

    private func handleAttachmentOutputFailure(
        sessionID: String,
        attachmentID: String,
        reason: String
    ) {
        writeContainerLog(
            Data(
                ("detaching attachment \(attachmentID) from \(sessionID): \(reason)\n").utf8
            )
        )
        detachAttachmentIfPresent(
            sessionID: sessionID,
            attachmentID: attachmentID
        )
    }

    private func attachToRunningWorkload(
        workloadID: String,
        attachmentID: String,
        options: WorkloadAttachOptions,
        stdio: [FileHandle?]
    ) throws {
        guard let record = workloads[workloadID] else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        guard isWorkloadRunning(record) else {
            throw ContainerizationError(.invalidState, message: "workload \(workloadID) is not running")
        }

        let sessionID = try sessionID(forWorkload: workloadID)
        guard var session = sessions[sessionID], session.started, session.exitStatus == nil else {
            throw ContainerizationError(.invalidState, message: "workload \(workloadID) has no running session")
        }
        guard session.attachments[attachmentID] == nil else {
            throw ContainerizationError(.exists, message: "attachment \(attachmentID) already exists")
        }
        if options.takesControl, let currentController = session.controllerAttachmentID {
            throw ContainerizationError(
                .invalidState,
                message: "workload \(workloadID) is already controlled by attachment \(currentController)"
            )
        }

        session.attachments[attachmentID] = makeAttachment(
            sessionID: sessionID,
            attachmentID: attachmentID,
            stdio: stdio,
            takesControl: options.takesControl
        )
        if options.takesControl {
            session.controllerAttachmentID = attachmentID
            installControllerReadabilityHandler(processID: sessionID, session: &session)
        }
        sessions[sessionID] = session
    }

    private func detachAttachmentFromWorkloadIfPresent(workloadID: String, attachmentID: String) throws {
        guard workloads[workloadID] != nil else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        guard let sessionID = workloads[workloadID]?.sessionID else {
            return
        }
        detachAttachmentIfPresent(sessionID: sessionID, attachmentID: attachmentID)
    }

    private func detachAttachmentIfPresent(sessionID: String, attachmentID: String) {
        guard var session = sessions[sessionID] else {
            return
        }
        guard let attachment = session.attachments.removeValue(forKey: attachmentID) else {
            return
        }

        if session.controllerAttachmentID == attachmentID {
            session.controllerAttachmentID = nil
        }
        closeAttachmentResources(attachment)
        installControllerReadabilityHandler(processID: sessionID, session: &session)
        sessions[sessionID] = session
    }

    private func requireControllingAttachment(
        for session: Session,
        processID: String,
        attachmentID: String
    ) throws {
        guard let controllerAttachmentID = session.controllerAttachmentID,
            controllerAttachmentID == attachmentID,
            let attachment = session.attachments[attachmentID],
            attachment.takesControl
        else {
            throw ContainerizationError(
                .invalidState,
                message: "attachment \(attachmentID) does not control workload \(processID)"
            )
        }
    }

    private func workloadSnapshot(processID: String) throws -> WorkloadSnapshot {
        guard let record = workloads[processID] else {
            throw ContainerizationError(.notFound, message: "workload \(processID) not found")
        }
        return workloadSnapshot(for: record)
    }

    private func workloadSnapshots() -> [WorkloadSnapshot] {
        workloads.values
            .sorted { $0.id < $1.id }
            .map(workloadSnapshot(for:))
    }

    private func startGuestAgentLogCaptureIfPossible(
        containerConfig: ContainerConfiguration
    ) async {
        guard guestAgentLogCaptureProcessID == nil else {
            return
        }

        let processID = "__guest-agent-log__"
        do {
            let logFiles = try openLogFiles(
                stdoutURL: guestAgentHostLogPath(),
                stderrURL: guestAgentHostStderrLogPath()
            )
            var session = try makeSession(
                processID: processID,
                config: ProcessConfiguration(
                    executable: "/usr/bin/tail",
                    // The image can contain logs from earlier boots. Limit the
                    // initial backlog during guest startup.
                    arguments: ["-n", "200", "-F", Self.guestAgentLogGuestPath],
                    environment: [],
                    workingDirectory: "/",
                    terminal: false,
                    user: .id(uid: 0, gid: 0)
                ),
                stdio: [nil, nil, nil],
                includeInSnapshots: false,
                logFiles: logFiles
            )
            sessions[processID] = session
            guestAgentLogCaptureProcessID = processID
            try await startSessionViaSidecarProcessStream(&session, containerConfig: containerConfig)
            writeContainerLog(
                Data(
                    ("started guest-agent host log capture path=\(guestAgentHostLogPath().path)\n").utf8
                )
            )
        } catch {
            if let session = sessions.removeValue(forKey: processID) {
                closeSessionResources(session)
            }
            guestAgentLogCaptureProcessID = nil
            writeContainerLog(
                Data(
                    ("failed to start guest-agent host log capture: \(error)\n").utf8
                )
            )
        }
    }

    private func workloadSnapshot(for record: WorkloadRecord) -> WorkloadSnapshot {
        let status: RuntimeStatus
        if record.exitStatus != nil {
            status = .stopped
        } else if record.startedAt != nil {
            status = .running
        } else {
            status = .stopped
        }

        return WorkloadSnapshot(
            configuration: record.configuration,
            status: status,
            exitCode: record.exitStatus?.exitCode,
            startedDate: record.startedAt,
            exitedAt: record.exitStatus?.exitedAt,
            stdoutLogPath: record.stdoutLogPath,
            stderrLogPath: record.stderrLogPath,
            adoptionReceipt: record.sessionID.flatMap { sessions[$0]?.adoptionReceipt }
        )
    }

    private func waitWithoutTimeoutForSession(_ sessionID: String) async throws -> ExitStatus {
        if let status = sessions[sessionID]?.exitStatus {
            writeContainerLog(Data(("waitWithoutTimeout immediate hit for session \(sessionID) code=\(status.exitCode)\n").utf8))
            return status
        }
        guard sessions[sessionID] != nil else {
            throw ContainerizationError(.notFound, message: "session \(sessionID) not found")
        }
        try Task.checkCancellation()

        let waiterID = UUID()
        let status: ExitStatus = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return await withCheckedContinuation { continuation in
                if let status = sessions[sessionID]?.exitStatus {
                    continuation.resume(returning: status)
                    return
                }
                guard sessions[sessionID] != nil else {
                    continuation.resume(returning: ExitStatus(exitCode: 255, exitedAt: Date()))
                    return
                }
                if Task.isCancelled {
                    continuation.resume(returning: ExitStatus(exitCode: 255, exitedAt: Date()))
                    return
                }
                addWaiter(id: sessionID, waiterID: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: sessionID, waiterID: waiterID, reason: "wait_cancelled") }
        }
        try Task.checkCancellation()
        return status
    }

    private func addWaiter(id: String, waiterID: UUID, continuation: CheckedContinuation<ExitStatus, Never>) {
        var current = waiters[id] ?? []
        current.append(SessionWaiter(id: waiterID, continuation: continuation))
        waiters[id] = current
        writeContainerLog(Data(("waiter added for \(id); total=\(current.count)\n").utf8))
    }

    private func removeWaiters(for id: String) -> [CheckedContinuation<ExitStatus, Never>] {
        let continuations = waiters[id]?.map(\.continuation) ?? []
        waiters[id] = []
        return continuations
    }

    private func removeWaiter(
        for id: String,
        waiterID: UUID
    ) -> CheckedContinuation<ExitStatus, Never>? {
        guard var current = waiters[id] else {
            return nil
        }
        guard let index = current.firstIndex(where: { $0.id == waiterID }) else {
            return nil
        }

        let continuation = current.remove(at: index).continuation
        waiters[id] = current
        return continuation
    }

    private func cancelWaiter(id: String, waiterID: UUID, reason: String) {
        guard let continuation = removeWaiter(for: id, waiterID: waiterID) else {
            return
        }

        let status = sessions[id]?.exitStatus ?? ExitStatus(exitCode: 255, exitedAt: Date())
        writeContainerLog(
            Data(("cancelling waiter for \(id) code=\(status.exitCode) reason=\(reason)\n").utf8)
        )
        continuation.resume(returning: status)
    }

    private func resumeWaiters(
        for id: String,
        fallbackStatus: ExitStatus,
        reason: String
    ) {
        let continuations = removeWaiters(for: id)
        guard !continuations.isEmpty else {
            return
        }

        let status = sessions[id]?.exitStatus ?? fallbackStatus
        writeContainerLog(
            Data(
                ("resuming waiters for \(id) code=\(status.exitCode) reason=\(reason) waiters=\(continuations.count)\n").utf8
            )
        )
        for continuation in continuations {
            continuation.resume(returning: status)
        }
    }

    private func resumeAllWaiters(reason: String, fallbackExitCode: Int32 = 255) {
        guard !waiters.isEmpty else {
            return
        }

        let fallbackStatus = ExitStatus(exitCode: fallbackExitCode, exitedAt: Date())
        for id in Array(waiters.keys) {
            resumeWaiters(for: id, fallbackStatus: fallbackStatus, reason: reason)
        }
    }

    @discardableResult
    private func completeProcess(id: String, status: ExitStatus) -> String? {
        guard var session = sessions[id] else {
            writeContainerLog(Data(("completeProcess missing session \(id) code=\(status.exitCode); waking waiters anyway\n").utf8))
            let workloadID = consumeClosedWorkloadSession(sessionID: id, status: status)
            resumeWaiters(for: id, fallbackStatus: status, reason: "process_completed_without_session")
            return workloadID
        }
        session.exitStatus = status
        sessions[id] = session
        let workloadID = workloadID(forSession: id)
        if let workloadID {
            if var record = workloads[workloadID] {
                record.startedAt = record.startedAt ?? session.startedAt
                workloads[workloadID] = record
            }
            markWorkloadExited(workloadID: workloadID, status: status)
        }

        let continuations = removeWaiters(for: id)
        writeContainerLog(Data(("completeProcess for \(id) code=\(status.exitCode) waiters=\(continuations.count)\n").utf8))
        for continuation in continuations {
            continuation.resume(returning: status)
        }
        return workloadID
    }

    func waitForWorkload(_ workloadID: String, timeout: Int32 = 0) async throws -> ExitStatus {
        guard let record = workloads[workloadID] else {
            throw ContainerizationError(.notFound, message: "workload \(workloadID) not found")
        }
        if let status = record.exitStatus {
            return status
        }
        guard let sessionID = record.sessionID else {
            throw ContainerizationError(.invalidState, message: "workload \(workloadID) has no active session")
        }
        return try await waitForSession(sessionID, timeout: timeout)
    }

    func waitForSession(_ sessionID: String, timeout: Int32 = 0) async throws -> ExitStatus {
        if let status = sessions[sessionID]?.exitStatus {
            return status
        }
        guard sessions[sessionID] != nil else {
            throw ContainerizationError(.notFound, message: "session \(sessionID) not found")
        }

        if timeout == 0 {
            return try await waitWithoutTimeoutForSession(sessionID)
        }

        return try await withThrowingTaskGroup(of: ExitStatus.self) { group in
            group.addTask {
                try await self.waitWithoutTimeoutForSession(sessionID)
            }
            group.addTask {
                let delay = UInt64(max(timeout, 0)) * 1_000_000_000
                try await Task.sleep(nanoseconds: delay)
                throw ContainerizationError(.timeout, message: "timed out waiting for session \(sessionID)")
            }

            do {
                guard let value = try await group.next() else {
                    throw ContainerizationError(.internalError, message: "wait cancelled for session \(sessionID)")
                }
                group.cancelAll()
                return value
            } catch {
                group.cancelAll()
                throw error
            }
        }
    }

    func waitForProcess(_ id: String, timeout: Int32 = 0) async throws -> ExitStatus {
        try await waitForSession(id, timeout: timeout)
    }

    private func closeAllSessions() {
        let fallbackStatus = ExitStatus(exitCode: 255, exitedAt: Date())
        for (sessionID, session) in sessions {
            if let workloadID = workloadID(forSession: sessionID), var record = workloads[workloadID] {
                let observedExitStatus = record.exitStatus ?? session.exitStatus
                let finalExitStatus = observedExitStatus ?? fallbackStatus
                record.startedAt = record.startedAt ?? session.startedAt
                record.exitStatus = finalExitStatus
                record.sessionID = nil
                workloads[workloadID] = record
                workloadSessions.removeValue(forKey: sessionID)
                if observedExitStatus == nil {
                    rememberClosedWorkloadSession(
                        sessionID: sessionID,
                        workloadID: workloadID,
                        fallbackStatus: finalExitStatus
                    )
                } else {
                    closedWorkloadSessions.removeValue(forKey: sessionID)
                }
                do {
                    try persistWorkloadExitState(workloadID: workloadID, status: finalExitStatus)
                } catch {
                    log.error(
                        "failed to persist workload exit state before closing sessions",
                        metadata: [
                            "workload": "\(workloadID)",
                            "error": "\(error)",
                        ]
                    )
                }
            }
        }
        resumeAllWaiters(reason: "sessions_closed")
        for session in sessions.values {
            closeSessionResources(session)
        }
        sessions.removeAll()
        externalProcessIDs.removeAll()
        guestAgentLogCaptureProcessID = nil
    }

    private func cleanupExitedExternalProcessIfNeeded(processID: String) {
        guard externalProcessIDs.contains(processID) else {
            return
        }
        guard waiters[processID]?.isEmpty ?? true else {
            return
        }
        guard sessions[processID]?.exitStatus != nil else {
            return
        }
        externalProcessIDs.remove(processID)
        cleanupTemporarySession(processID: processID)
    }

    #if arch(arm64)
    func startSessionViaSidecarProcessStream(
        _ session: inout Session,
        containerConfig: ContainerConfiguration
    ) async throws {
        let processID = session.processID
        let agentPort = containerConfig.macosGuest?.agentPort ?? Self.defaultAgentPort
        writeContainerLog(Data(("sidecar process.start begin for \(processID) on vsock port \(agentPort)\n").utf8))
        sessions[processID] = session

        let request = try await sidecarProcessStartRequest(for: session, containerConfig: containerConfig)

        do {
            try await startProcessViaSidecarWithRetries(port: agentPort, processID: processID, request: request)
            if let sourceStorageGeneration = request.previousStorageGeneration {
                guard let client = sidecarHandle?.client,
                    let executionID = request.durableExecutionID,
                    let trustedLaunchFingerprint = request.durableLaunchFingerprint,
                    let processIncarnation = request.durableIncarnation,
                    let storageGeneration = request.storageGeneration
                else {
                    throw ContainerizationError(
                        .invalidState,
                        message: "restored durable process is missing its adoption identity"
                    )
                }
                let status = try client.processInspect(
                    port: agentPort,
                    processID: processID,
                    request: request
                )
                guard status.executionID == executionID,
                    status.trustedLaunchFingerprint == trustedLaunchFingerprint,
                    status.incarnation == processIncarnation,
                    status.storageGeneration == storageGeneration,
                    storageGeneration > sourceStorageGeneration,
                    status.state == .running,
                    !status.replayTruncated
                else {
                    throw ContainerizationError(
                        .invalidState,
                        message: "restored durable process did not return a complete adoption receipt"
                    )
                }
                session.adoptionReceipt = WorkloadAdoptionReceipt(
                    runtimeWorkloadID: processID,
                    executionID: status.executionID,
                    trustedLaunchFingerprint: trustedLaunchFingerprint,
                    guestLaunchFingerprint: status.launchFingerprint,
                    processIncarnation: processIncarnation,
                    sourceStorageGeneration: sourceStorageGeneration,
                    storageGeneration: storageGeneration,
                    processIdentifier: status.processIdentifier,
                    eventSequence: status.cursor,
                    oldestAvailableEventSequence: status.oldestAvailableSequence,
                    replayTruncated: status.replayTruncated,
                    state: status.state.rawValue
                )
            }
            session.started = true
            session.startedAt = session.startedAt ?? Date()
            installControllerReadabilityHandler(processID: processID, session: &session)
            sessions[processID] = session
            writeContainerLog(Data(("sidecar process.start sent for \(processID)\n").utf8))
        } catch {
            let wrappedError: ContainerizationError = {
                if let containerError = error as? ContainerizationError {
                    return containerError
                }
                return ContainerizationError(.internalError, message: describeError(error), cause: error)
            }()
            let detail = wrappedError.message
            writeContainerLog(Data(("sidecar process.start failed for \(processID): \(detail)\n").utf8))
            throw ContainerizationError(
                wrappedError.code,
                message: """
                    failed to start process via macOS sidecar guest agent on vsock port \(agentPort): \(detail)
                    check host guest-agent log mirror: \(guestAgentHostLogPath().path)
                    check guest log: \(Self.guestAgentLogGuestPath)
                    """,
                cause: wrappedError.cause ?? ((error as? ContainerizationError) == nil ? error : nil)
            )
        }
    }

    private func sidecarProcessStartRequest(
        for session: Session,
        containerConfig: ContainerConfiguration
    ) async throws -> MacOSSidecarExecRequestPayload {
        let launchConfiguration = try await resolveLaunchProcessConfiguration(
            for: session.processID,
            sessionConfiguration: session.config
        )
        let execIdentity: (user: String?, uid: UInt32?, gid: UInt32?) =
            switch launchConfiguration.user {
            case .raw(let userString):
                (userString, nil, nil)
            case .id(let uid, let gid):
                (nil, uid, gid)
            }
        let durableExecutionIdentity: WorkloadExecutionIdentity? =
            if session.includeInSnapshots, let workloadID = session.targetWorkloadID {
                workloads[workloadID]?.configuration.executionIdentity
            } else {
                nil
            }
        let currentStorageGeneration = containerConfig.macosGuest?.machineState?.storageGeneration
        if durableExecutionIdentity != nil,
            currentStorageGeneration != nil,
            durableExecutionIdentity?.incarnation == nil
        {
            throw ContainerizationError(
                .invalidState,
                message: "generation-fenced durable workload is missing its process incarnation"
            )
        }
        let previousStorageGeneration =
            currentStorageGeneration == nil
            ? nil
            : durableExecutionIdentity?.restoreBinding?.generation
        return MacOSSidecarExecRequestPayload(
            executable: launchConfiguration.executable,
            arguments: launchConfiguration.arguments,
            environment: launchConfiguration.environment,
            workingDirectory: launchConfiguration.workingDirectory,
            terminal: launchConfiguration.terminal,
            user: execIdentity.user,
            uid: execIdentity.uid,
            gid: execIdentity.gid,
            supplementalGroups: launchConfiguration.supplementalGroups.isEmpty ? nil : launchConfiguration.supplementalGroups,
            stdin: nil,
            durableExecutionID: durableExecutionIdentity?.executionID,
            durableLaunchFingerprint: durableExecutionIdentity?.launchFingerprint,
            durableIncarnation: durableExecutionIdentity?.incarnation,
            storageGeneration: durableExecutionIdentity == nil ? nil : currentStorageGeneration,
            previousStorageGeneration: previousStorageGeneration,
            replayCursor: durableExecutionIdentity == nil ? nil : session.durableEventCursor
        )
    }
    #endif

    private func forwardAttachmentStdin(
        processID: String,
        attachmentID: String,
        pumpID: UUID,
        data: Data
    ) async {
        guard var session = sessions[processID], session.started else {
            return
        }
        guard session.controllerAttachmentID == attachmentID else {
            return
        }
        guard var attachment = session.attachments[attachmentID], attachment.takesControl,
            attachment.stdinPump?.id == pumpID
        else {
            return
        }

        do {
            if attachment.stdinClosed {
                return
            }
            guard let client = sidecarHandle?.client else {
                throw ContainerizationError(.invalidState, message: "macOS sidecar is not initialized")
            }
            if data.isEmpty {
                attachment.stdinClosed = true
                attachment.stdin?.readabilityHandler = nil
                session.attachments[attachmentID] = attachment
                sessions[processID] = session
                try client.processClose(processID: processID)
            } else {
                try client.processStdin(processID: processID, data: data)
            }
        } catch {
            log.error(
                "failed to forward stdin",
                metadata: [
                    "process_id": "\(processID)",
                    "attachment_id": "\(attachmentID)",
                    "error": "\(error)",
                ]
            )
        }
    }

    func sendSignalToProcess(processID: String, signal: Int32) throws {
        try sendSignalToSession(processID: processID, signal: signal)
    }

    private func sendSignalToSession(
        processID: String,
        signal: Int32,
        attachmentID: String? = nil
    ) throws {
        guard let session = sessions[processID] else {
            throw ContainerizationError(.notFound, message: "process \(processID) not found")
        }
        if let attachmentID {
            try requireControllingAttachment(
                for: session,
                processID: processID,
                attachmentID: attachmentID
            )
        }
        if session.exitStatus != nil {
            return
        }
        guard let client = sidecarHandle?.client else {
            throw ContainerizationError(.invalidState, message: "macOS sidecar is not initialized")
        }
        try client.processSignal(processID: processID, signal: signal)
    }

    private func sendSignalToWorkload(
        workloadID: String,
        signal: Int32,
        attachmentID: String? = nil
    ) throws {
        let sessionID = try sessionID(forWorkload: workloadID)
        try sendSignalToSession(
            processID: sessionID,
            signal: signal,
            attachmentID: attachmentID
        )
    }

    private func sendResizeToProcess(processID: String, width: UInt16, height: UInt16) throws {
        try sendResizeToSession(processID: processID, width: width, height: height)
    }

    private func sendResizeToSession(
        processID: String,
        width: UInt16,
        height: UInt16,
        attachmentID: String? = nil
    ) throws {
        guard let session = sessions[processID] else {
            throw ContainerizationError(.notFound, message: "process \(processID) not found")
        }
        if let attachmentID {
            try requireControllingAttachment(
                for: session,
                processID: processID,
                attachmentID: attachmentID
            )
        }
        if session.exitStatus != nil {
            return
        }
        guard let client = sidecarHandle?.client else {
            throw ContainerizationError(.invalidState, message: "macOS sidecar is not initialized")
        }
        try client.processResize(processID: processID, width: width, height: height)
    }

    private func sendResizeToWorkload(
        workloadID: String,
        width: UInt16,
        height: UInt16,
        attachmentID: String? = nil
    ) throws {
        let sessionID = try sessionID(forWorkload: workloadID)
        try sendResizeToSession(
            processID: sessionID,
            width: width,
            height: height,
            attachmentID: attachmentID
        )
    }

    func handleSidecarEvent(_ event: MacOSSidecarEvent) async {
        let processID = event.processID
        if event.event == .processExit, sessions[processID] == nil {
            let code = event.exitCode ?? 1
            writeContainerLog(Data(("late sidecar process exit event for \(processID) code=\(code)\n").utf8))
            let status = ExitStatus(exitCode: code, exitedAt: Date())
            let workloadID = completeProcess(id: processID, status: status)
            if workloadID == configuration?.id {
                await stopSocketForwarders()
                sandboxState = .stopped(status.exitCode)
            }
            return
        }
        guard var session = sessions[processID] else {
            return
        }
        if let sequence = event.sequence {
            guard sequence > session.durableEventCursor else {
                return
            }
            session.durableEventCursor = sequence
        }

        switch event.event {
        case .processStdout:
            if let data = event.data, !data.isEmpty {
                for attachment in session.attachments.values {
                    attachment.stdoutPump?.enqueue(data)
                }
                session.stdoutLogWriter?.enqueue(data)
                session.stdioLogWriter?.enqueue(data)
            }
        case .processStderr:
            if let data = event.data, !data.isEmpty {
                for attachment in session.attachments.values {
                    if let stderrPump = attachment.stderrPump {
                        stderrPump.enqueue(data)
                    } else {
                        attachment.stdoutPump?.enqueue(data)
                    }
                }
                session.stderrLogWriter?.enqueue(data)
                session.stdioLogWriter?.enqueue(data)
                if let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !text.isEmpty
                {
                    session.lastStderr = text
                }
            }
        case .processError:
            let text = event.message ?? "unknown sidecar process error"
            session.lastAgentError = text
            writeContainerLog(Data(("sidecar process error for \(processID): \(text)\n").utf8))
        case .processExit:
            if session.exitStatus != nil {
                return
            }
            let code = event.exitCode ?? 1
            let status = ExitStatus(exitCode: code, exitedAt: Date())
            await ProcessLogWriter.finishAndWait([
                session.stdoutLogWriter,
                session.stderrLogWriter,
                session.stdioLogWriter,
            ])
            // Other actor calls can remove or complete the session while logs
            // finish. Re-read it rather than overwriting their changes.
            guard let current = sessions[processID], current.exitStatus == nil else { return }
            session = current
            writeContainerLog(Data(("sidecar process exit event for \(processID) code=\(code)\n").utf8))
            session.exitStatus = status
            closeSessionResources(session)
            sessions[processID] = session
            if processID == guestAgentLogCaptureProcessID {
                guestAgentLogCaptureProcessID = nil
            }
            let workloadID = completeProcess(id: processID, status: status)
            if workloadID == configuration?.id {
                await stopSocketForwarders()
                sandboxState = .stopped(status.exitCode)
            }
            return
        }

        sessions[processID] = session
    }
}

private func describeError(_ error: Error) -> String {
    let nsError = error as NSError
    return "\(nsError.domain) Code=\(nsError.code) \"\(nsError.localizedDescription)\""
}

private func joinGuestPath(_ base: String, _ relativePath: String) -> String {
    guard !relativePath.isEmpty else {
        return base
    }
    return base.hasSuffix("/") ? base + relativePath : base + "/" + relativePath
}

private func shQuoteForWorkloadScript(_ value: String) -> String {
    if value.isEmpty {
        return "''"
    }
    return "'\(value.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
}

// MARK: - XPC helpers

extension XPCMessage {
    fileprivate func setState(_ state: SandboxSnapshot) throws {
        let data = try JSONEncoder().encode(state)
        self.set(key: RuntimeKeys.snapshot.rawValue, value: data)
    }

    func setSandboxNetworkState(_ state: SandboxNetworkState) throws {
        let data = try JSONEncoder().encode(state)
        self.set(key: RuntimeKeys.networkState.rawValue, value: data)
    }

    fileprivate func stdio() -> [FileHandle?] {
        var handles = [FileHandle?](repeating: nil, count: 3)
        if let stdin = self.fileHandle(key: RuntimeKeys.stdin.rawValue) {
            handles[0] = stdin
        }
        if let stdout = self.fileHandle(key: RuntimeKeys.stdout.rawValue) {
            handles[1] = stdout
        }
        if let stderr = self.fileHandle(key: RuntimeKeys.stderr.rawValue) {
            handles[2] = stderr
        }
        return handles
    }

    fileprivate func processConfig() throws -> ProcessConfiguration {
        guard let data = self.dataNoCopy(key: RuntimeKeys.processConfig.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "missing process configuration")
        }
        return try JSONDecoder().decode(ProcessConfiguration.self, from: data)
    }

    fileprivate func workloadConfiguration(id fallbackID: String) throws -> WorkloadConfiguration {
        if let data = self.dataNoCopy(key: RuntimeKeys.workloadConfig.rawValue) {
            let configuration = try JSONDecoder().decode(WorkloadConfiguration.self, from: data)
            guard configuration.id == fallbackID else {
                throw ContainerizationError(
                    .invalidArgument,
                    message: "workload configuration id \(configuration.id) does not match requested id \(fallbackID)"
                )
            }
            return configuration
        }
        return WorkloadConfiguration(id: fallbackID, processConfiguration: try processConfig())
    }

    fileprivate func stopOptions() throws -> ContainerStopOptions {
        guard let data = self.dataNoCopy(key: RuntimeKeys.stopOptions.rawValue) else {
            return .default
        }
        return try JSONDecoder().decode(ContainerStopOptions.self, from: data)
    }

    fileprivate func attachmentIdentifier() throws -> String {
        guard let attachmentID = self.string(key: RuntimeKeys.attachmentIdentifier.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "missing attachment identifier")
        }
        return attachmentID
    }

    fileprivate func optionalAttachmentIdentifier() -> String? {
        self.string(key: RuntimeKeys.attachmentIdentifier.rawValue)
    }

    fileprivate func attachOptions() throws -> WorkloadAttachOptions {
        guard let data = self.dataNoCopy(key: RuntimeKeys.attachOptions.rawValue) else {
            return .init()
        }
        return try JSONDecoder().decode(WorkloadAttachOptions.self, from: data)
    }
}

extension MacOSSandboxService {
    // These hooks are used by release-mode test builds in CI.
    func testingAddSession(
        id: String,
        config: ProcessConfiguration,
        started: Bool = false,
        exitCode: Int32? = nil,
        includeInSnapshots: Bool = true,
        sessionID: String? = nil
    ) {
        let actualSessionID = sessionID ?? id
        var session = try! makeSession(
            processID: actualSessionID,
            config: config,
            stdio: [nil, nil, nil],
            includeInSnapshots: includeInSnapshots,
            workloadID: includeInSnapshots ? id : nil
        )
        session.started = started
        session.startedAt = started ? Date() : nil
        if let exitCode {
            session.exitStatus = ExitStatus(exitCode: exitCode, exitedAt: Date())
            try? session.stdoutLogHandle?.close()
            try? session.stderrLogHandle?.close()
            try? session.stdioLogHandle?.close()
        }
        sessions[actualSessionID] = session
        if includeInSnapshots {
            let workloadConfiguration: WorkloadConfiguration
            if let persisted = try! loadJSONIfPresent(WorkloadConfiguration.self, from: workloadConfigurationPath(for: id)) {
                workloadConfiguration = persisted
            } else {
                workloadConfiguration = .init(id: id, processConfiguration: config)
            }
            upsertWorkloadRecord(configuration: workloadConfiguration)
            attachSession(actualSessionID, toWorkload: id)
            if started, let startedAt = session.startedAt {
                markWorkloadStarted(workloadID: id, startedAt: startedAt)
            }
            if let status = session.exitStatus {
                if var record = workloads[id] {
                    record.startedAt = record.startedAt ?? session.startedAt
                    record.exitStatus = status
                    workloads[id] = record
                }
            }
        }
    }

    func testingWaitForProcess(_ id: String, timeout: Int32 = 0) async throws -> ExitStatus {
        if workloads[id] != nil {
            return try await waitForWorkload(id, timeout: timeout)
        }
        return try await waitForProcess(id, timeout: timeout)
    }

    func testingCloseAllSessions() {
        closeAllSessions()
    }

    func testingClosedWorkloadSessionCount() -> Int {
        pruneClosedWorkloadSessions()
        return closedWorkloadSessions.count
    }

    func testingWaiterCount(for id: String) -> Int {
        if let sessionID = workloads[id]?.sessionID {
            return waiters[sessionID]?.count ?? 0
        }
        return waiters[id]?.count ?? 0
    }

    func testingInspectWorkload(_ id: String) throws -> WorkloadSnapshot {
        try workloadSnapshot(processID: id)
    }

    func testingWorkloadSnapshots() -> [WorkloadSnapshot] {
        workloadSnapshots()
    }

    func testingVisibleSessionCount() -> Int {
        visibleSessionCount()
    }

    func testingHasSidecarHandle() -> Bool {
        sidecarHandle != nil
    }

    func testingMachineStateLeaseIsHeld() -> Bool {
        machineStateLeaseFD >= 0
    }

    func testingRemoveSidecarClient() {
        sidecarHandle?.client.setEventHandler(nil)
        sidecarHandle?.client.setDisconnectHandler(nil)
        sidecarHandle?.client.closeControlConnection()
        sidecarHandle = nil
    }

    func testingSessionID(for workloadID: String) -> String? {
        workloads[workloadID]?.sessionID
    }

    func testingGuestAgentHostLogPath() -> String {
        guestAgentHostLogPath().path
    }

    func testingContainerLogPath() -> String {
        stdioLogPath().path
    }

    func testingOpenLogs() throws {
        try openLogsIfNeeded()
    }

    func testingEvaluatePublishedPortPolicy(
        proto: PublishProtocol,
        sourceIP: String,
        sourcePort: UInt16,
        destinationIP: String,
        destinationPort: UInt16
    ) throws -> SandboxNetworkPolicyAction {
        let socketProto: SocketForwarderProtocol =
            switch proto {
            case .tcp: .tcp
            case .udp: .udp
            }
        let decision = makePublishedPortPolicyEvaluator()(
            SocketForwarderPolicyEvaluation(
                proto: socketProto,
                sourceAddress: try SocketAddress(ipAddress: sourceIP, port: Int(sourcePort)),
                destinationAddress: try SocketAddress(ipAddress: destinationIP, port: Int(destinationPort))
            )
        )
        switch decision.action {
        case .allow:
            return .allow
        case .deny:
            return .deny
        }
    }

    func testingStateSnapshot() async throws -> SandboxSnapshot {
        guard let configuration else {
            throw ContainerizationError(.invalidState, message: "container not bootstrapped")
        }

        let status: RuntimeStatus =
            switch sandboxState {
            case .booted, .running: .running
            case .stopping: .stopping
            default: .stopped
            }
        let networks = await inspectSandboxNetworkState(containerConfig: configuration).attachments
        let networkPolicy = try MacOSGuestNetworkPolicyStore.load(from: root)

        return SandboxSnapshot(
            configuration: try sandboxConfigurationSnapshot(),
            status: status,
            networks: networks,
            containers: [
                ContainerSnapshot(
                    configuration: configuration,
                    status: status,
                    networks: networks,
                    startedDate: workloads[configuration.id]?.startedAt
                )
            ],
            workloads: workloadSnapshots(),
            networkPolicy: networkPolicy,
            failureReason: currentSandboxFailureReason()
        )
    }

    func testingPersistSandboxMetadata(_ configuration: ContainerConfiguration) throws {
        try persistSandboxMetadata(for: configuration)
    }

    func testingPersistWorkloadConfiguration(_ configuration: WorkloadConfiguration) throws {
        try persistWorkloadConfiguration(configuration)
    }

    func testingPrepareBundle() async throws -> ContainerConfiguration {
        try await prepareSandboxIfNeeded()
    }

    func testingPrepareSandbox(
        _ configuration: ContainerConfiguration,
        state: String = "booted",
        sandboxImageConfig: ContainerizationOCI.Image? = nil
    ) throws {
        self.configuration = configuration
        self.sandboxImageConfig = sandboxImageConfig
        self.sandboxImageConfigResolved = true
        switch state {
        case "created":
            self.sandboxState = .created
        case "stopping":
            self.sandboxState = .stopping
        case "stopped":
            self.sandboxState = .stopped(0)
        case "shuttingDown":
            self.sandboxState = .shuttingDown
        case "running":
            self.sandboxState = .running
        default:
            self.sandboxState = .booted
        }
        try persistSandboxMetadata(for: configuration)
        try restorePersistedWorkloadsIfNeeded(containerConfig: configuration)
        if shouldResetImageBackedWorkloadsForRecovery() {
            try resetImageBackedWorkloadsForColdBootIfNeeded()
        }
    }

    func testingInstallSidecarClient(socketPath: String, launchLabel: String = "testing-sidecar") {
        let client = MacOSSidecarClient(socketPath: socketPath, log: log)
        installSidecarEventPump(for: client)
        client.setDisconnectHandler { [weak self] error in
            guard let self else { return }
            Task {
                await self.handleUnexpectedSidecarDisconnect(error)
            }
        }
        sidecarHandle = SidecarHandle(launchLabel: launchLabel, client: client)
    }

    func handleUnexpectedSidecarDisconnect(
        _ error: ContainerizationError,
        recoveryAttempts: Int = 10,
        recoveryDelayNanoseconds: UInt64 = 200_000_000
    ) async {
        guard let handle = sidecarHandle else {
            return
        }

        projectedVolumeGenerations.removeAll()
        writeContainerLog(Data(("sidecar disconnected unexpectedly: \(error.message)\n").utf8))
        if let config = configuration, config.macosGuest?.machineState != nil {
            guard !sidecarControlRecoveryInProgress else { return }
            sidecarControlRecoveryInProgress = true
            defer { sidecarControlRecoveryInProgress = false }
            var confirmedTerminal = false

            for attempt in 1...max(1, recoveryAttempts) {
                guard sidecarHandle?.client === handle.client else { return }
                do {
                    let capabilities = try handle.client.capabilities(timeoutSeconds: 1)
                    if capabilities.lifecycleState == .stopped || capabilities.lifecycleState == .failed {
                        confirmedTerminal = true
                        break
                    }
                    #if arch(arm64)
                    await recoverDurableProcessStreamsAfterSidecarReconnect(containerConfig: config)
                    #endif
                    writeContainerLog(
                        Data(
                            ("sidecar control connection recovered [attempt=\(attempt)] [lifecycle=\(capabilities.lifecycleState.rawValue)]\n").utf8
                        )
                    )
                    return
                } catch {
                    writeContainerLog(
                        Data(
                            ("sidecar control reconnect attempt \(attempt)/\(max(1, recoveryAttempts)) failed: \(describeError(error))\n").utf8
                        )
                    )
                    if attempt < max(1, recoveryAttempts) {
                        try? await Task.sleep(nanoseconds: recoveryDelayNanoseconds)
                    }
                }
            }

            if !confirmedTerminal {
                // A transport failure alone cannot prove that a Virtualization
                // operation or durable guest process stopped. Keep the sidecar
                // handle, process sessions, and persistence lease for a later
                // control request to reconcile.
                writeContainerLog(
                    Data("sidecar control recovery remains pending; preserving sidecar, sessions, and machine-state lease\n".utf8)
                )
                return
            }
        }

        guard configuration?.macosGuest?.machineState != nil else {
            // A control transport failure does not prove that the sidecar,
            // guest workloads, or VM have exited. Explicit stop and API-level
            // recovery retain enough identity to perform verified cleanup.
            writeContainerLog(
                Data("sidecar control recovery pending; preserving sidecar and workload sessions\n".utf8)
            )
            return
        }

        sidecarHandle?.client.setEventHandler(nil)
        sidecarHandle?.client.setDisconnectHandler(nil)
        sidecarHandle = nil
        await finishAndDrainSidecarEventPump()
        releaseMachineStateLeaseIfPresent()
        await stopSocketForwarders()
        closeAllSessions()
        sandboxState = .stopped(255)
    }

    #if arch(arm64)
    private func recoverDurableProcessStreamsAfterSidecarReconnect(
        containerConfig: ContainerConfiguration
    ) async {
        let durableProcessIDs = sessions.values.compactMap { session -> String? in
            guard session.started,
                session.exitStatus == nil,
                session.includeInSnapshots,
                let workloadID = session.targetWorkloadID,
                workloads[workloadID]?.configuration.executionIdentity != nil
            else {
                return nil
            }
            return session.processID
        }

        for processID in durableProcessIDs.sorted() {
            guard var session = sessions[processID], session.exitStatus == nil else { continue }
            do {
                try await startSessionViaSidecarProcessStream(&session, containerConfig: containerConfig)
            } catch {
                session.lastAgentError = "sidecar reconnect failed: \(describeError(error))"
                sessions[processID] = session
                writeContainerLog(
                    Data(("failed to reattach durable process \(processID): \(describeError(error))\n").utf8)
                )
            }
        }
    }
    #endif

    func handleSandboxNetworkInvalidation(_ invalidation: SandboxNetworkInvalidation) async {
        let recovery =
            configuration?.macosGuest?.vmnetDisconnectRecovery
            ?? .disabled
        guard recovery != .disabled else {
            return
        }

        let detail =
            "vmnet helper disconnected network=\(invalidation.network) hostname=\(invalidation.hostname) recovery=\(recovery.rawValue)"
        log.warning("\(detail)")
        writeContainerLog(Data((detail + "\n").utf8))
        if recovery == .rebootNode {
            do {
                try configuration?.macosGuest?.recordVMNetRecoveryFence(
                    networkName: invalidation.network,
                    networkInstanceID: invalidation.networkInstanceID,
                    failureReason: "unexpected vmnet helper disconnect"
                )
            } catch {
                log.error(
                    "failed to persist node-wide vmnet recovery fence",
                    metadata: ["error": "\(error)"]
                )
            }
        }
        guard recovery == .stopSandbox || recovery == .rebootNode else {
            return
        }

        sandboxFailureReason = .networkInvalidated
        do {
            try MacOSGuestNetworkFailureStore.save(
                MacOSGuestNetworkFailure(
                    reason: .networkInvalidated,
                    network: invalidation.network,
                    hostname: invalidation.hostname
                ),
                in: root
            )
        } catch {
            log.error(
                "failed to persist vmnet helper disconnect",
                metadata: ["error": "\(error)"]
            )
        }
        try? MacOSGuestNetworkLeaseStore.remove(from: root)

        switch sandboxState {
        case .stopping, .stopped, .shuttingDown:
            return
        case .created, .booted, .running:
            do {
                try await stopSandbox(
                    stopOptions: ContainerStopOptions(timeoutInSeconds: 0, signal: "SIGKILL")
                )
            } catch {
                log.error(
                    "failed to stop sandbox after vmnet helper disconnect",
                    metadata: ["error": "\(error)"]
                )
                return
            }
            sandboxState = .stopped(255)
        }
    }

    func recordTerminatedBootstrapFailure() {
        // An attempted machine-state launch consumes its prepared lifecycle
        // attestation. Recreate the CRI sandbox instead of retrying that launch
        // with the old attestation. Unknown outcomes retain their resources
        // above and must not enter this terminal path.
        guard case .created = sandboxState, sidecarHandle == nil else { return }
        sandboxFailureReason = sandboxFailureReason ?? .bootstrapFailed
        sandboxState = .stopped(255)
    }

    private func currentSandboxFailureReason() -> SandboxFailureReason? {
        if let sandboxFailureReason {
            return sandboxFailureReason
        }
        return (try? MacOSGuestNetworkFailureStore.load(from: root))?.reason
    }

    private func requireUsableSandboxNetwork() throws {
        guard let reason = currentSandboxFailureReason() else {
            return
        }
        throw ContainerizationError(
            .invalidState,
            message: "sandbox must be recreated after terminal failure: \(reason.rawValue)"
        )
    }

    func testingAttachWorkload(
        _ workloadID: String,
        attachmentID: String,
        options: WorkloadAttachOptions,
        stdio: [FileHandle?]
    ) throws {
        try attachToRunningWorkload(
            workloadID: workloadID,
            attachmentID: attachmentID,
            options: options,
            stdio: stdio
        )
    }

    func testingDetachWorkloadAttachment(
        _ attachmentID: String,
        from workloadID: String
    ) throws {
        try detachAttachmentFromWorkloadIfPresent(
            workloadID: workloadID,
            attachmentID: attachmentID
        )
    }

    func testingSignalWorkload(
        _ workloadID: String,
        signal: Int32,
        attachmentID: String? = nil
    ) throws {
        try sendSignalToWorkload(
            workloadID: workloadID,
            signal: signal,
            attachmentID: attachmentID
        )
    }

    func testingResizeWorkload(
        _ workloadID: String,
        width: UInt16,
        height: UInt16,
        attachmentID: String? = nil
    ) throws {
        try sendResizeToWorkload(
            workloadID: workloadID,
            width: width,
            height: height,
            attachmentID: attachmentID
        )
    }

    func testingAttachmentIDs(for workloadID: String) -> [String] {
        guard let sessionID = workloads[workloadID]?.sessionID,
            let session = sessions[sessionID]
        else {
            return []
        }
        return session.attachments.keys.sorted()
    }

    func testingControllerAttachmentID(for workloadID: String) -> String? {
        guard let sessionID = workloads[workloadID]?.sessionID else {
            return nil
        }
        return sessions[sessionID]?.controllerAttachmentID
    }

    func testingCreateWorkload(_ configuration: WorkloadConfiguration) async throws {
        try await createWorkloadIfNeeded(workloadConfiguration: configuration, stdio: [nil, nil, nil])
    }

    func testingCreateProcess(
        _ id: String,
        config: ProcessConfiguration,
        targetWorkloadID: String? = nil,
        stdio: [FileHandle?] = [nil, nil, nil]
    ) async throws {
        try await createExecProcessIfNeeded(
            processID: id,
            config: config,
            targetWorkloadID: targetWorkloadID,
            stdio: stdio
        )
    }

    func testingStartProcess(_ id: String) async throws {
        try await startExecProcessIfNeeded(processID: id)
    }

    func testingWaitExternalProcess(_ id: String) async throws -> ExitStatus {
        guard externalProcessIDs.contains(id) else {
            throw ContainerizationError(.notFound, message: "process \(id) not found")
        }
        let status = try await waitForProcess(id)
        cleanupExitedExternalProcessIfNeeded(processID: id)
        return status
    }

    func testingSignalExternalProcess(_ id: String, signal: Int32) throws {
        guard externalProcessIDs.contains(id) else {
            throw ContainerizationError(.notFound, message: "process \(id) not found")
        }
        try sendSignalToProcess(processID: id, signal: signal)
    }

    func testingHandleKill(_ message: XPCMessage) throws {
        try handleKill(message)
    }

    func testingResizeExternalProcess(_ id: String, width: UInt16, height: UInt16) throws {
        guard externalProcessIDs.contains(id) else {
            throw ContainerizationError(.notFound, message: "process \(id) not found")
        }
        try sendResizeToProcess(processID: id, width: width, height: height)
    }

    func testingExternalProcessExists(_ id: String) -> Bool {
        externalProcessIDs.contains(id) && sessions[id] != nil
    }

    func testingStartWorkload(_ workloadID: String) async throws {
        try await startWorkloadIfNeeded(workloadID: workloadID)
    }

    func testingRemoveWorkload(_ workloadID: String) async throws {
        try await removeWorkloadIfNeeded(workloadID: workloadID)
    }

    func testingStopWorkload(_ workloadID: String, options: ContainerStopOptions = .default) async throws {
        try await stopWorkloadIfNeeded(workloadID: workloadID, stopOptions: options)
    }

    func testingStop(_ options: ContainerStopOptions = .default) async throws {
        try await stopSandbox(stopOptions: options)
    }

    func testingStartSocketForwarders(
        attachments: [ContainerResource.Attachment],
        publishedPorts: [PublishPort]
    ) async throws {
        try await startSocketForwarders(attachments: attachments, publishedPorts: publishedPorts)
    }

    func testingStopSocketForwarders() async {
        await stopSocketForwarders()
    }

    func testingHasSocketForwarderEventLoopGroup() -> Bool {
        eventLoopGroup != nil
    }

    func testingWorkloadConfiguration(_ workloadID: String) -> WorkloadConfiguration? {
        workloads[workloadID]?.configuration
    }
}
