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

import ArgumentParser
import Darwin
import Foundation
import RuntimeMacOSSidecarShared

@main
struct MacOSGuestAgent: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "container-macos-guest-agent",
        abstract: "Guest-side vsock agent for container-runtime-macos",
        subcommands: [ExecHelper.self]
    )

    @Option(name: .long, help: "vsock listen port")
    var port: UInt32 = 27000

    @Flag(name: .long, help: "Accept same-user connections on the GuestAgent Unix socket supplied by launchd")
    var launchdSocket = false

    @Flag(name: .customLong("print-capabilities"), help: "Print advertised protocol capabilities as JSON and exit")
    var printCapabilities = false

    mutating func run() throws {
        if printCapabilities {
            FileHandle.standardOutput.write(try MacOSGuestAgentCapabilities.encodedJSON())
            FileHandle.standardOutput.write(Data([0x0a]))
            return
        }
        configureGuestAgentSignals()
        logAgentStartupContext()
        do {
            try GuestDNSProxy.shared.restorePersistedConfigurationIfPresent()
        } catch {
            logAgentError("failed to restore DNS proxy configuration: \(describeError(error))")
        }
        let listener = try launchdSocket ? GuestAgentListener(launchdSocket: "GuestAgent") : GuestAgentListener(port: port)
        try listener.serveForever()
    }

    struct ExecHelper: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "exec-helper",
            abstract: "Internal process launcher",
            shouldDisplay: false
        )

        @Option(name: .long, help: "File descriptor containing the exec payload")
        var payloadFD: Int32

        @Option(name: .long, help: "File descriptor used to report exec startup errors")
        var statusFD: Int32

        mutating func run() throws {
            runExecHelper(payloadFD: payloadFD, statusFD: statusFD)
        }
    }
}

enum MacOSGuestAgentCapabilities {
    static let advertised = [
        "tcpConnectV1",
        MacOSGuestProcessProtocol.boundedProcessStartV1,
        MacOSGuestProcessProtocol.durableProcessV1,
        MacOSGuestProcessProtocol.durableProcessV2,
        MacOSGuestProcessProtocol.durableProcessV3,
        MacOSGuestProcessProtocol.durableProcessV4,
        "projectedVolumeV1",
        MacOSGuestFileSystemSyncRequest.capability,
    ]

    static func encodedJSON() throws -> Data {
        try JSONEncoder().encode(advertised)
    }
}

private final class GuestAgentListener {
    private let listenFD: Int32
    private let local: Bool

    init(launchdSocket name: String) throws {
        let output = UnsafeMutablePointer<UnsafeMutablePointer<Int32>>.allocate(capacity: 1)
        defer { output.deallocate() }
        var count = 0
        let status = launch_activate_socket(name, output, &count)
        guard status == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(status))
        }
        let descriptors = output.pointee
        defer { free(descriptors) }
        let sockets = UnsafeBufferPointer(start: descriptors, count: count)
        var address = sockaddr_storage()
        var length = socklen_t(MemoryLayout.size(ofValue: address))
        guard sockets.count == 1, let fd = sockets.first,
            withUnsafeMutablePointer(
                to: &address,
                { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
                }) == 0, address.ss_family == AF_UNIX
        else {
            for fd in sockets { Darwin.close(fd) }
            throw POSIXError(.EINVAL)
        }
        do {
            try setGuestAgentCloseOnExec(fd)
        } catch {
            Darwin.close(fd)
            throw error
        }
        listenFD = fd
        local = true
    }

    init(port: UInt32) throws {
        let fd = socket(AF_VSOCK, Int32(SOCK_STREAM), 0)
        guard fd >= 0 else {
            throw POSIXError.fromErrno()
        }
        var ownsFD = true
        defer {
            if ownsFD {
                closeIfValid(fd)
            }
        }
        try setGuestAgentCloseOnExec(fd)

        var on: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw POSIXError.fromErrno()
        }

        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_reserved1 = 0
        address.svm_port = port
        address.svm_cid = VMADDR_CID_ANY

        let addressLength = socklen_t(address.svm_len)
        let bindResult = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, addressLength)
            }
        }
        guard bindResult == 0 else {
            throw POSIXError.fromErrno()
        }
        logAgentInfo("vsock listener bind succeeded on cid=\(VMADDR_CID_ANY) port=\(port)")

        guard listen(fd, 16) == 0 else {
            throw POSIXError.fromErrno()
        }
        logAgentInfo("vsock listener listening on port \(port) backlog=16")

        self.listenFD = fd
        local = false
        ownsFD = false
    }

    deinit {
        _ = Darwin.close(listenFD)
    }

    func serveForever() throws {
        while true {
            if local {
                let fd = try acceptGuestAgentConnection(from: listenFD, address: nil, addressLength: nil)
                guard guestAgentLocalPeerMatches(fd: fd, uid: geteuid()) else {
                    Darwin.close(fd)
                    continue
                }
                serveGuestAgentConnection(fd: fd)
                continue
            }
            var clientAddr = sockaddr_vm()
            var clientLen = socklen_t(MemoryLayout<sockaddr_vm>.size)
            let clientFD = try withUnsafeMutablePointer(to: &clientAddr) { ptr in
                try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    try acceptGuestAgentConnection(
                        from: listenFD,
                        address: $0,
                        addressLength: &clientLen
                    )
                }
            }
            let peerPort = clientAddr.svm_port
            let peerCID = clientAddr.svm_cid
            logAgentInfo("accepted vsock client fd=\(clientFD) cid=\(peerCID) port=\(peerPort)")

            serveGuestAgentConnection(fd: clientFD)
        }
    }
}

/// Takes ownership of the accepted descriptor, including initialization failures.
/// A failed client must not terminate the listener or its other process sessions.
func serveGuestAgentConnection(fd: Int32) {
    do {
        let connection = try AgentConnection(fd: fd)
        Thread.detachNewThread {
            do {
                try connection.run()
            } catch {
                logAgentError("connection fd=\(fd): loop failed: \(describeError(error))")
            }
        }
    } catch {
        logAgentError("connection fd=\(fd): initialization failed: \(describeError(error))")
    }
}

final class AgentConnection: @unchecked Sendable {
    private enum FrameAction {
        case continueReading
        case close
        case relayTCP(targetFD: Int32, bufferedInput: Data)
    }

    fileprivate let fd: Int32
    private let processStartTraceSink: @Sendable (String) -> Void
    private let attachmentLock = NSLock()
    private let socketHandle: FileHandle
    private let processSupervisor: GuestProcessSupervisor
    private let filesystemSynchronizer: GuestFileSystemSynchronizer
    private let relayHalfCloseIdleTimeout: TimeInterval?
    private let relayPeerStateCheckInterval: TimeInterval
    fileprivate let writer: SocketFrameWriter
    fileprivate let outputBufferCapacity: Int
    fileprivate let outputDrainTimeout: TimeInterval

    private var buffer = Data()
    private var session: (any GuestAgentProcessSession)?
    private var durableAttachment: GuestProcessAttachmentHandle?
    private var fileTransactions: [String: GuestAgentFileTransferTransaction] = [:]
    private var fileReadTransactions: [String: FileHandle] = [:]

    init(
        fd: Int32,
        processSupervisor: GuestProcessSupervisor = .shared,
        filesystemSynchronizer: GuestFileSystemSynchronizer = .shared,
        // Raw relay EOF represents a TCP write-half-close, so no application idle deadline is imposed by default.
        relayHalfCloseIdleTimeout: TimeInterval? = nil,
        relayPeerStateCheckInterval: TimeInterval = 1,
        outputBufferCapacity: Int = 4 * 1024 * 1024,
        outputDrainTimeout: TimeInterval = 1,
        socketWriteTimeout: TimeInterval = 5,
        processStartTraceSink: @escaping @Sendable (String) -> Void = { logAgentInfo($0) }
    ) throws {
        var ownsFD = true
        defer { if ownsFD { closeIfValid(fd) } }
        // Configure the writer before handing the descriptor to FileHandle so
        // exactly one owner closes it when socket setup fails.
        let writer = try SocketFrameWriter(fd: fd, timeout: socketWriteTimeout)
        self.fd = fd
        self.processStartTraceSink = processStartTraceSink
        self.socketHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.processSupervisor = processSupervisor
        self.filesystemSynchronizer = filesystemSynchronizer
        self.relayHalfCloseIdleTimeout = relayHalfCloseIdleTimeout.map { max($0, 0) }
        self.relayPeerStateCheckInterval =
            relayPeerStateCheckInterval.isFinite
            ? max(relayPeerStateCheckInterval, 0.01)
            : 1
        self.writer = writer
        self.outputBufferCapacity = max(outputBufferCapacity, 1)
        self.outputDrainTimeout = max(outputDrainTimeout, 0)
        ownsFD = false
    }

    func run() throws {
        defer { cleanupConnection() }

        logAgentInfo("connection fd=\(fd): sending ready frame")
        try send(
            frame: .ready(
                capabilities: MacOSGuestAgentCapabilities.advertised
            )
        )
        logAgentInfo("connection fd=\(fd): ready frame sent")
        var chunkBuffer = [UInt8](repeating: 0, count: 64 * 1024)
        connectionLoop: while true {
            guard let chunk = try readSocketChunk(into: &chunkBuffer), !chunk.isEmpty else {
                logAgentInfo("connection fd=\(fd): peer closed stream")
                break
            }
            buffer.append(chunk)
            do {
                switch try consumeFrames() {
                case .continueReading:
                    continue
                case .close:
                    break connectionLoop
                case .relayTCP(let targetFD, let bufferedInput):
                    logAgentInfo("connection fd=\(fd): switching to raw TCP relay")
                    relayTCP(targetFD: targetFD, bufferedInput: bufferedInput)
                    closeIfValid(targetFD)
                    break connectionLoop
                }
            } catch {
                let message = "failed to consume frame: \(describeError(error))"
                logAgentError(message)
                try? send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
                try? send(frame: .exit(1))
                break
            }
        }
    }

    private func cleanupConnection() {
        writer.cancel()
        detachDurableProcess()
        session?.cleanup()
        for transaction in fileTransactions.values {
            logFileTransaction("aborting outstanding transaction", request: transaction.request, extra: ["reason": "connection_closed"])
            transaction.abort()
        }
        fileTransactions.removeAll()
        for (txID, handle) in fileReadTransactions {
            logAgentInfo("connection fd=\(fd): closing outstanding read transaction tx_id=\(txID) reason=connection_closed")
            try? handle.close()
        }
        fileReadTransactions.removeAll()
        try? socketHandle.close()
    }

    private func consumeFrames() throws -> FrameAction {
        while buffer.count >= MemoryLayout<UInt32>.size {
            let lengthBytes = buffer.prefix(MemoryLayout<UInt32>.size)
            let payloadLength = try MacOSSidecarSocketIO.frameLength(
                fromHeader: lengthBytes,
                maxSize: MacOSSidecarSocketIO.defaultMaxFrameSize
            )
            let total = MemoryLayout<UInt32>.size + payloadLength
            guard buffer.count >= total else {
                return .continueReading
            }

            let payload = buffer.subdata(in: MemoryLayout<UInt32>.size..<total)
            buffer.removeSubrange(0..<total)

            let frame = try JSONDecoder().decode(GuestAgentFrame.self, from: payload)
            logAgentInfo("connection fd=\(fd): received frame \(frame.type.rawValue)")
            switch try handle(frame: frame) {
            case .continueReading:
                continue
            case .close:
                buffer.removeAll(keepingCapacity: false)
                return .close
            case .relayTCP(let targetFD, _):
                let bufferedInput = buffer
                buffer.removeAll(keepingCapacity: false)
                return .relayTCP(targetFD: targetFD, bufferedInput: bufferedInput)
            }
        }
        return .continueReading
    }

    private func handle(frame: GuestAgentFrame) throws -> FrameAction {
        switch frame.type {
        case .exec:
            let trace = MacOSProcessStartTrace(processID: frame.id, emit: processStartTraceSink)
            trace.record(.received)
            if frame.durable == true {
                let previousAttachment = currentDurableAttachment()
                session?.cleanup()
                session = nil
                do {
                    let installed = try processSupervisor.createAndAttach(
                        frame: frame,
                        connection: self,
                        cursor: frame.cursor ?? 0,
                        trace: trace
                    )
                    if let previousAttachment, previousAttachment != installed {
                        processSupervisor.detach(previousAttachment)
                    }
                } catch {
                    trace.record(.failed)
                    let message = "failed to create durable process: \(describeError(error))"
                    logAgentError(message)
                    try? send(
                        frame: .error(
                            id: frame.id,
                            message: message,
                            errorCode: structuredPOSIXErrorCode(error)
                        )
                    )
                }
                return .continueReading
            }

            detachDurableProcess()
            do {
                try startProcess(frame: frame, trace: trace)
            } catch {
                trace.record(.failed)
                session?.cleanup()
                session = nil
                let message = "failed to start process: \(describeError(error))"
                logAgentError(message)
                try? send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
                try? send(frame: .exit(1))
            }
            return .continueReading
        case .processInspect:
            do {
                let status = try processSupervisor.inspect(executionID: frame.id)
                try send(frame: .ack(id: status.executionID, data: try JSONEncoder().encode(status)))
            } catch {
                try? send(
                    frame: .error(
                        id: frame.id,
                        message: "failed to inspect durable process: \(describeError(error))",
                        errorCode: structuredPOSIXErrorCode(error)
                    )
                )
            }
            return .continueReading
        case .processAttach:
            let previousAttachment = currentDurableAttachment()
            session?.cleanup()
            session = nil
            do {
                let installed = try processSupervisor.attach(
                    frame: frame,
                    connection: self,
                    cursor: frame.cursor ?? 0
                )
                if let previousAttachment, previousAttachment != installed {
                    processSupervisor.detach(previousAttachment)
                }
            } catch {
                try? send(
                    frame: .error(
                        id: frame.id,
                        message: "failed to attach durable process: \(describeError(error))",
                        errorCode: structuredPOSIXErrorCode(error)
                    )
                )
            }
            return .continueReading
        case .processEventAck:
            do {
                let handle = try requireDurableAttachment(for: frame.id)
                guard let sequence = frame.sequence else {
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(EINVAL),
                        userInfo: [NSLocalizedDescriptionKey: "durable process event acknowledgement is missing sequence"]
                    )
                }
                try processSupervisor.acknowledgeEvents(through: sequence, handle: handle)
            } catch {
                try? send(
                    frame: .error(
                        id: frame.id,
                        message: "failed to acknowledge durable process events: \(describeError(error))",
                        errorCode: structuredPOSIXErrorCode(error)
                    )
                )
            }
            return .continueReading
        case .processStop:
            do {
                let handle = try requireDurableAttachment(for: frame.id)
                try processSupervisor.stop(signal: frame.signal ?? SIGTERM, handle: handle) { status in
                    try send(frame: .ack(id: status.executionID, data: try JSONEncoder().encode(status)))
                }
            } catch {
                try? send(
                    frame: .error(
                        id: frame.id,
                        message: "failed to stop durable process: \(describeError(error))",
                        errorCode: structuredPOSIXErrorCode(error)
                    )
                )
            }
            return .continueReading
        case .processDelete:
            do {
                if frame.trustedLaunchFingerprint != nil || frame.incarnation != nil || frame.storageGeneration != nil {
                    let status = try processSupervisor.deleteOrTombstone(frame: frame)
                    if let handle = currentDurableAttachment(), handle.executionID == frame.id {
                        clearDurableAttachment(ifMatching: handle)
                    }
                    try send(
                        frame: .ack(
                            id: status?.executionID ?? frame.id ?? "",
                            data: try status.map { try JSONEncoder().encode($0) }
                        )
                    )
                } else {
                    let handle = try requireDurableAttachment(for: frame.id)
                    let status = try processSupervisor.delete(handle: handle)
                    clearDurableAttachment(ifMatching: handle)
                    try send(frame: .ack(id: status.executionID, data: try JSONEncoder().encode(status)))
                }
            } catch {
                try? send(
                    frame: .error(
                        id: frame.id,
                        message: "failed to delete durable process: \(describeError(error))",
                        errorCode: structuredPOSIXErrorCode(error)
                    )
                )
            }
            return .continueReading
        case .stdin:
            if let data = frame.data {
                do {
                    if let handle = currentDurableAttachment() {
                        try processSupervisor.writeStdin(data, handle: handle)
                    } else {
                        try session?.writeStdin(data)
                    }
                } catch {
                    let message = "failed to write stdin: \(describeError(error))"
                    logAgentError(message)
                    try? send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
                }
            }
            return .continueReading
        case .signal:
            if let signal = frame.signal {
                do {
                    if let handle = currentDurableAttachment() {
                        try processSupervisor.sendSignal(signal, handle: handle)
                    } else {
                        try session?.sendSignal(signal)
                    }
                } catch {
                    let message = "failed to send signal \(signal): \(describeError(error))"
                    logAgentError(message)
                    try? send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
                }
            }
            return .continueReading
        case .resize:
            if let width = frame.width, let height = frame.height {
                do {
                    if let handle = currentDurableAttachment() {
                        try processSupervisor.resize(width: width, height: height, handle: handle)
                    } else {
                        try session?.resize(width: width, height: height)
                    }
                } catch {
                    let message = "failed to resize tty to \(width)x\(height): \(describeError(error))"
                    logAgentError(message)
                    try? send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
                }
            }
            return .continueReading
        case .close:
            if let handle = currentDurableAttachment() {
                do {
                    try processSupervisor.closeStdin(handle: handle)
                } catch {
                    try? send(
                        frame: .error(
                            id: handle.executionID,
                            message: "failed to close stdin: \(describeError(error))",
                            errorCode: structuredPOSIXErrorCode(error)
                        )
                    )
                }
            } else {
                session?.closeStdin()
            }
            return .continueReading
        case .tcpConnect:
            return try handleTCPConnect(frame: frame)
        case .networkConfigure:
            try configureNetwork(frame: frame)
            return .continueReading
        case .filesystemSync:
            guard let id = frame.id, let data = frame.data else { throw POSIXError(.EINVAL) }
            let request = try JSONDecoder().decode(MacOSGuestFileSystemSyncRequest.self, from: data)
            guard request.requestID == id else { throw POSIXError(.EINVAL) }
            do {
                let result = try filesystemSynchronizer.synchronize(request)
                try send(frame: .init(type: .filesystemSyncResult, id: id, data: JSONEncoder().encode(result)))
            } catch {
                try send(frame: .error(id: id, message: "guest filesystem sync failed", errorCode: structuredPOSIXErrorCode(error)))
            }
            return .continueReading
        case .clockSync:
            try synchronizeClock(frame: frame)
            return .continueReading
        case .fsBegin:
            try beginFileTransaction(frame: frame)
            return .continueReading
        case .fsChunk:
            try appendFileTransaction(frame: frame)
            return .continueReading
        case .fsEnd:
            try finishFileTransaction(frame: frame)
            return .continueReading
        case .fsReadBegin:
            try handleFsReadBegin(frame: frame)
            return .continueReading
        case .fsReadChunk:
            try handleFsReadChunk(frame: frame)
            return .continueReading
        case .fsReadEnd:
            try handleFsReadEnd(frame: frame)
            return .continueReading
        case .fsListDir:
            try handleFsListDir(frame: frame)
            return .continueReading
        case .stdout, .stderr, .exit, .error, .ready, .ack, .networkResult, .clockResult, .filesystemSyncResult:
            return .continueReading
        }
    }

    func installDurableAttachment(_ handle: GuestProcessAttachmentHandle) {
        attachmentLock.lock()
        durableAttachment = handle
        attachmentLock.unlock()
    }

    private func currentDurableAttachment() -> GuestProcessAttachmentHandle? {
        attachmentLock.lock()
        defer { attachmentLock.unlock() }
        return durableAttachment
    }

    private func clearDurableAttachment(ifMatching handle: GuestProcessAttachmentHandle) {
        attachmentLock.lock()
        if durableAttachment == handle {
            durableAttachment = nil
        }
        attachmentLock.unlock()
    }

    private func detachDurableProcess() {
        attachmentLock.lock()
        let handle = durableAttachment
        durableAttachment = nil
        attachmentLock.unlock()
        if let handle {
            processSupervisor.detach(handle)
        }
    }

    private func requireDurableAttachment(for executionID: String?) throws -> GuestProcessAttachmentHandle {
        guard let handle = currentDurableAttachment() else {
            throw NSError(
                domain: "container.macos.guest-agent.durable-process",
                code: Int(ENOTCONN),
                userInfo: [NSLocalizedDescriptionKey: "connection is not attached to a durable process"]
            )
        }
        if let executionID, executionID != handle.executionID {
            throw NSError(
                domain: "container.macos.guest-agent.durable-process",
                code: Int(EINVAL),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "connection controls execution \(handle.executionID), not \(executionID)"
                ]
            )
        }
        return handle
    }

    private func handleTCPConnect(frame: GuestAgentFrame) throws -> FrameAction {
        guard let requestID = frame.id, !requestID.isEmpty else {
            try send(
                frame: .error(
                    id: frame.id,
                    message: "tcpConnect requires a non-empty request id",
                    errorCode: EINVAL
                )
            )
            return .close
        }
        guard let port = frame.port, port > 0, port <= UInt32(UInt16.max) else {
            try send(
                frame: .error(
                    id: requestID,
                    message: "tcpConnect port must be between 1 and 65535",
                    errorCode: EINVAL
                )
            )
            return .close
        }

        let targetFD: Int32
        do {
            targetFD = try connectLoopbackTCP(port: port)
        } catch {
            let message = "failed to connect to loopback TCP port \(port): \(describeError(error))"
            logAgentError("connection fd=\(fd): \(message)")
            try send(
                frame: .error(
                    id: requestID,
                    message: message,
                    errorCode: structuredPOSIXErrorCode(error)
                )
            )
            return .close
        }

        do {
            try send(frame: .ack(id: requestID))
            return .relayTCP(targetFD: targetFD, bufferedInput: Data())
        } catch {
            closeIfValid(targetFD)
            throw error
        }
    }

    private func relayTCP(targetFD: Int32, bufferedInput: Data) {
        let serverToClientDone = DispatchSemaphore(value: 0)
        let serverToClientProgress = TCPRelayProgress()
        let clientFD = fd

        Thread.detachNewThread {
            defer {
                serverToClientProgress.complete()
                serverToClientDone.signal()
            }
            do {
                try relayBytes(from: targetFD, to: clientFD) {
                    serverToClientProgress.recordActivity()
                }
                _ = Darwin.shutdown(clientFD, SHUT_WR)
            } catch {
                logAgentError("TCP relay server-to-client failed: \(describeError(error))")
                abortRelay(clientFD: clientFD, targetFD: targetFD)
            }
        }

        var clientHalfClosed = false
        do {
            if !bufferedInput.isEmpty {
                try writeAll(bufferedInput, to: targetFD)
            }
            try relayBytes(from: clientFD, to: targetFD)
            _ = Darwin.shutdown(targetFD, SHUT_WR)
            clientHalfClosed = true
        } catch {
            logAgentError("TCP relay client-to-server failed: \(describeError(error))")
            abortRelay(clientFD: clientFD, targetFD: targetFD)
        }

        if clientHalfClosed {
            switch serverToClientProgress.waitUntilComplete(
                idleTimeout: relayHalfCloseIdleTimeout,
                peerStateCheckInterval: relayPeerStateCheckInterval,
                peerIsDisconnected: { socketCannotSendToPeer(clientFD) }
            ) {
            case .completed:
                break
            case .idleTimedOut:
                logAgentInfo(
                    "connection fd=\(fd): raw TCP relay exceeded \(relayHalfCloseIdleTimeout ?? 0)s half-close idle timeout"
                )
                abortRelay(clientFD: clientFD, targetFD: targetFD)
            case .peerDisconnected:
                logAgentInfo("connection fd=\(fd): raw TCP relay peer fully disconnected")
                abortRelay(clientFD: clientFD, targetFD: targetFD)
            }
        }
        serverToClientDone.wait()
        logAgentInfo("connection fd=\(fd): raw TCP relay completed")
    }

    private func configureNetwork(frame: GuestAgentFrame) throws {
        guard let data = frame.data else {
            throw NSError(
                domain: "container.macos.guest-agent.network",
                code: Int(EINVAL),
                userInfo: [NSLocalizedDescriptionKey: "missing guest network configuration payload"]
            )
        }

        let request = try JSONDecoder().decode(MacOSGuestNetworkConfigurationRequest.self, from: data)
        do {
            let result = try GuestNetworkConfigurator().apply(request)
            try send(frame: .networkResult(result))
        } catch {
            let message = "failed to configure guest network: \(describeError(error))"
            logAgentError(message)
            try send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
        }
    }

    private func synchronizeClock(frame: GuestAgentFrame) throws {
        guard let data = frame.data else {
            throw POSIXError(.EINVAL)
        }

        let request = try JSONDecoder().decode(MacOSGuestClockSyncRequest.self, from: data)
        do {
            let result = try GuestClockSynchronizer().synchronize(request)
            logAgentInfo(
                "system clock synchronized to \(result.unixTimeSeconds).\(result.unixTimeNanoseconds)"
            )
            try send(frame: .clockResult(result))
        } catch {
            let message = "failed to synchronize system clock: \(describeError(error))"
            logAgentError(message)
            try send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
        }
    }

    private func startProcess(frame: GuestAgentFrame, trace: MacOSProcessStartTrace) throws {
        session?.cleanup()

        guard let processID = frame.id, !processID.isEmpty else {
            throw NSError(
                domain: "container.macos.guest-agent.exec",
                code: Int(EINVAL),
                userInfo: [NSLocalizedDescriptionKey: "missing process identifier"]
            )
        }

        guard let executable = frame.executable else {
            throw NSError(
                domain: "container.macos.guest-agent.exec",
                code: Int(EINVAL),
                userInfo: [NSLocalizedDescriptionKey: "missing executable"]
            )
        }

        // An ACK can be lost after exec. Never reuse a legacy ID, even after
        // its connection is gone; a new connection must not replay the command.
        try processSupervisor.reserveLegacyExecution(processID)
        let terminal = frame.terminal == true
        trace.record(.identityBegin)
        let explicitIdentity = try GuestAgentExecIdentity.resolve(from: frame)
        trace.record(.identityResolved)
        let spawnedIdentity = explicitIdentity.flatMap { identity in
            identity.requiresSpawnedSession() ? identity : nil
        }
        trace.record(.spawnBegin)
        let session = try SpawnedProcessSession.spawn(
            executable: executable,
            arguments: frame.arguments ?? [],
            environment: frame.environment ?? [],
            rootDirectory: frame.rootDirectory,
            workingDirectory: frame.workingDirectory,
            terminal: terminal,
            identity: spawnedIdentity ?? .currentProcess(),
            connection: self,
            trace: trace
        )
        trace.record(.spawnCompleted)
        self.session = session
        do {
            trace.record(.ackSendBegin)
            try send(frame: .ack(id: processID))
            trace.record(.ackSent)
            try session.start(stdoutHandle: nil, stderrHandle: nil)
        } catch {
            session.cleanup()
            self.session = nil
            throw error
        }
    }

    private func beginFileTransaction(frame: GuestAgentFrame) throws {
        guard let txID = frame.id, !txID.isEmpty else {
            throw POSIXError(.EINVAL)
        }
        guard fileTransactions[txID] == nil else {
            throw POSIXError(.EEXIST)
        }
        guard let op = frame.op, let path = frame.path else {
            throw POSIXError(.EINVAL)
        }

        let request = MacOSSidecarFSBeginRequestPayload(
            txID: txID,
            op: op,
            path: path,
            digest: frame.digest,
            mode: frame.mode,
            uid: frame.uid,
            gid: frame.gid,
            mtime: frame.mtime,
            linkTarget: frame.linkTarget,
            overwrite: frame.overwrite ?? true,
            inlineData: frame.data,
            autoCommit: frame.autoCommit ?? false
        )
        logFileTransaction(
            "begin",
            request: request,
            extra: [
                "auto_commit": "\(request.autoCommit)",
                "inline_bytes": "\(request.inlineData?.count ?? 0)",
                "digest": request.digest ?? "-",
            ]
        )

        do {
            let transaction = try GuestAgentFileTransferTransaction(request: request)

            if request.autoCommit {
                try transaction.complete(action: .commit, digest: request.digest)
                logFileTransaction("auto-commit completed", request: request)
            } else {
                fileTransactions[txID] = transaction
                logFileTransaction("transaction opened", request: request)
            }
        } catch {
            throw filesystemError(txID: txID, op: op, path: path, stage: "begin", error: error)
        }

        try send(frame: .ack(id: txID))
    }

    private func appendFileTransaction(frame: GuestAgentFrame) throws {
        guard let txID = frame.id, let offset = frame.offset, let data = frame.data else {
            throw POSIXError(.EINVAL)
        }
        guard let transaction = fileTransactions[txID] else {
            throw POSIXError(.ENOENT)
        }

        logFileTransaction(
            "chunk",
            request: transaction.request,
            extra: [
                "offset": "\(offset)",
                "bytes": "\(data.count)",
            ]
        )
        do {
            try transaction.append(data: data, offset: offset)
        } catch {
            throw filesystemError(transaction.request, stage: "chunk", error: error)
        }
        try send(frame: .ack(id: txID))
    }

    private func finishFileTransaction(frame: GuestAgentFrame) throws {
        guard let txID = frame.id else {
            throw POSIXError(.EINVAL)
        }
        guard let transaction = fileTransactions.removeValue(forKey: txID) else {
            throw POSIXError(.ENOENT)
        }

        let action = frame.action ?? .commit
        logFileTransaction(
            "end",
            request: transaction.request,
            extra: [
                "action": action.rawValue,
                "digest": frame.digest ?? "-",
            ]
        )

        do {
            try transaction.complete(action: action, digest: frame.digest)
            logFileTransaction(
                "transaction completed",
                request: transaction.request,
                extra: ["action": action.rawValue]
            )
            try send(frame: .ack(id: txID))
        } catch {
            transaction.abort()
            throw filesystemError(transaction.request, stage: "end(\(action.rawValue))", error: error)
        }
    }

    private func handleFsReadBegin(frame: GuestAgentFrame) throws {
        guard let txID = frame.id, !txID.isEmpty else {
            throw POSIXError(.EINVAL)
        }
        guard let path = frame.path else {
            throw POSIXError(.EINVAL)
        }
        logAgentInfo("connection fd=\(fd): filesystem read begin tx_id=\(txID) path=\(path)")

        // stat the path to determine file type and metadata
        var st = stat()
        guard lstat(path, &st) == 0 else {
            let code = errno
            let message = "failed to stat path \(path): \(String(cString: strerror(code)))"
            logAgentError(message)
            try send(frame: .error(message, errorCode: code))
            return
        }

        let fileType: MacOSSidecarFSFileType
        let fileMode = st.st_mode
        if fileMode & UInt16(S_IFMT) == UInt16(S_IFLNK) {
            fileType = .symlink
        } else if fileMode & UInt16(S_IFMT) == UInt16(S_IFDIR) {
            fileType = .directory
        } else {
            fileType = .file
        }

        var linkTarget: String? = nil
        if fileType == .symlink {
            linkTarget = readSymbolicLinkTarget(atPath: path)
        }

        let size: UInt64? = fileType == .file ? UInt64(st.st_size) : nil
        let mode = UInt32(fileMode & ~UInt16(S_IFMT))
        let mtime = Int64(st.st_mtimespec.tv_sec)

        let meta = MacOSSidecarFSReadBeginResponsePayload(
            fileType: fileType,
            size: size,
            mode: mode,
            uid: UInt32(st.st_uid),
            gid: UInt32(st.st_gid),
            mtime: mtime,
            linkTarget: linkTarget
        )

        if fileType == .file {
            // Open the file and store handle for subsequent chunk reads
            guard let handle = FileHandle(forReadingAtPath: path) else {
                let message = "failed to open file for reading: \(path)"
                logAgentError(message)
                try send(frame: .error(message, errorCode: EIO))
                return
            }
            fileReadTransactions[txID] = handle
        }

        let responseData = try JSONEncoder().encode(meta)
        try send(frame: .ack(id: txID, data: responseData))
        logAgentInfo("connection fd=\(fd): filesystem read begin ack sent tx_id=\(txID) file_type=\(fileType.rawValue)")
    }

    private func handleFsReadChunk(frame: GuestAgentFrame) throws {
        guard let txID = frame.id, !txID.isEmpty else {
            throw POSIXError(.EINVAL)
        }
        guard let offset = frame.offset else {
            throw POSIXError(.EINVAL)
        }
        let maxLength = frame.maxLength ?? (256 * 1024)

        guard let handle = fileReadTransactions[txID] else {
            let message = "filesystem read chunk: no open transaction for tx_id=\(txID)"
            logAgentError(message)
            try send(frame: .error(message, errorCode: ENOENT))
            return
        }

        logAgentInfo("connection fd=\(fd): filesystem read chunk tx_id=\(txID) offset=\(offset) max_length=\(maxLength)")

        do {
            try handle.seek(toOffset: offset)
            guard let data = try handle.read(upToCount: maxLength), !data.isEmpty else {
                try send(frame: .ack(id: txID))
                return
            }
            try send(frame: .ack(id: txID, data: data))
        } catch {
            let message = "filesystem read chunk failed tx_id=\(txID): \(describeError(error))"
            logAgentError(message)
            try? handle.close()
            fileReadTransactions.removeValue(forKey: txID)
            try send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
        }
    }

    private func handleFsReadEnd(frame: GuestAgentFrame) throws {
        guard let txID = frame.id, !txID.isEmpty else {
            throw POSIXError(.EINVAL)
        }
        logAgentInfo("connection fd=\(fd): filesystem read end tx_id=\(txID)")

        if let handle = fileReadTransactions.removeValue(forKey: txID) {
            try? handle.close()
        }
        try send(frame: .ack(id: txID))
    }

    private func handleFsListDir(frame: GuestAgentFrame) throws {
        guard let txID = frame.id, !txID.isEmpty else {
            throw POSIXError(.EINVAL)
        }
        guard let path = frame.path else {
            throw POSIXError(.EINVAL)
        }
        logAgentInfo("connection fd=\(fd): filesystem listdir tx_id=\(txID) path=\(path)")

        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: path)
            var entries: [MacOSSidecarFSListDirEntry] = []
            for name in names {
                let childPath = (path as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(childPath, &st) == 0 else {
                    continue
                }
                let fileMode = st.st_mode
                let entryType: MacOSSidecarFSFileType
                if fileMode & UInt16(S_IFMT) == UInt16(S_IFLNK) {
                    entryType = .symlink
                } else if fileMode & UInt16(S_IFMT) == UInt16(S_IFDIR) {
                    entryType = .directory
                } else {
                    entryType = .file
                }

                var linkTarget: String? = nil
                if entryType == .symlink {
                    linkTarget = readSymbolicLinkTarget(atPath: childPath)
                }

                let size: UInt64? = entryType == .file ? UInt64(st.st_size) : nil
                let mode = UInt32(fileMode & ~UInt16(S_IFMT))
                let mtime = Int64(st.st_mtimespec.tv_sec)

                entries.append(
                    MacOSSidecarFSListDirEntry(
                        name: name,
                        fileType: entryType,
                        size: size,
                        mode: mode,
                        uid: UInt32(st.st_uid),
                        gid: UInt32(st.st_gid),
                        mtime: mtime,
                        linkTarget: linkTarget
                    ))
            }
            let responseData = try JSONEncoder().encode(entries)
            try send(frame: .ack(id: txID, data: responseData))
            logAgentInfo("connection fd=\(fd): filesystem listdir ack sent tx_id=\(txID) count=\(entries.count)")
        } catch {
            let message = "filesystem listdir failed tx_id=\(txID) path=\(path): \(describeError(error))"
            logAgentError(message)
            try send(frame: .error(message, errorCode: structuredPOSIXErrorCode(error)))
        }
    }

    func send(frame: GuestAgentFrame, deadline: Date? = nil) throws {
        try writer.write(frame, deadline: deadline)
    }

    func invalidate() {
        writer.cancel()
    }

    private func readSocketChunk(into storage: inout [UInt8]) throws -> Data? {
        while true {
            let bytesRead = storage.withUnsafeMutableBytes { rawBuffer -> Int in
                guard let baseAddress = rawBuffer.baseAddress else { return 0 }
                return Darwin.read(fd, baseAddress, rawBuffer.count)
            }

            if bytesRead > 0 {
                return Data(storage.prefix(bytesRead))
            }
            if bytesRead == 0 {
                return nil
            }

            let code = errno
            if code == EINTR {
                continue
            }
            if code == EAGAIN || code == EWOULDBLOCK {
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let result = Darwin.poll(&descriptor, 1, -1)
                if result < 0, errno != EINTR {
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))]
                    )
                }
                continue
            }
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))]
            )
        }
    }

    private func logFileTransaction(
        _ message: String,
        request: MacOSSidecarFSBeginRequestPayload,
        extra: [String: String] = [:]
    ) {
        var segments = [
            "connection fd=\(fd): filesystem \(message)",
            "tx_id=\(request.txID)",
            "op=\(request.op.rawValue)",
            "path=\(request.path)",
        ]
        for key in extra.keys.sorted() {
            segments.append("\(key)=\(extra[key] ?? "")")
        }
        logAgentInfo(segments.joined(separator: " "))
    }

    private func filesystemError(
        _ request: MacOSSidecarFSBeginRequestPayload,
        stage: String,
        error: Error
    ) -> NSError {
        filesystemError(txID: request.txID, op: request.op, path: request.path, stage: stage, error: error)
    }

    private func filesystemError(
        txID: String,
        op: MacOSSidecarFSOperation,
        path: String,
        stage: String,
        error: Error
    ) -> NSError {
        let nsError = error as NSError
        let message =
            "filesystem transaction tx_id=\(txID) op=\(op.rawValue) path=\(path) stage=\(stage) failed: \(describeError(error))"
        return NSError(
            domain: "container.macos.guest-agent.fs",
            code: nsError.code,
            userInfo: [
                NSLocalizedDescriptionKey: message,
                NSUnderlyingErrorKey: nsError,
            ]
        )
    }
}

private func connectLoopbackTCP(port: UInt32) throws -> Int32 {
    let connectTimeoutMilliseconds: Int32 = 500
    guard port > 0, port <= UInt32(UInt16.max) else {
        throw POSIXError(.EINVAL)
    }

    var attemptDescriptions: [String] = []
    var lastErrorCode = ECONNREFUSED
    for host in ["::1", "127.0.0.1"] {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var results: UnsafeMutablePointer<addrinfo>?
        let lookupResult = getaddrinfo(host, String(port), &hints, &results)
        guard lookupResult == 0 else {
            attemptDescriptions.append("\(host): \(String(cString: gai_strerror(lookupResult)))")
            continue
        }
        defer { freeaddrinfo(results) }

        var current = results
        while let addressInfo = current?.pointee {
            defer { current = addressInfo.ai_next }
            guard addressInfo.ai_family == AF_INET || addressInfo.ai_family == AF_INET6 else {
                continue
            }

            let socketFD = Darwin.socket(addressInfo.ai_family, addressInfo.ai_socktype, addressInfo.ai_protocol)
            guard socketFD >= 0 else {
                lastErrorCode = errno
                attemptDescriptions.append("\(host): \(String(cString: strerror(lastErrorCode)))")
                continue
            }

            do {
                try setGuestAgentCloseOnExec(socketFD)
                try connectSocket(
                    socketFD,
                    address: addressInfo.ai_addr,
                    addressLength: addressInfo.ai_addrlen,
                    timeoutMilliseconds: connectTimeoutMilliseconds
                )
                return socketFD
            } catch {
                let nsError = error as NSError
                lastErrorCode = Int32(nsError.code)
                attemptDescriptions.append("\(host): \(nsError.localizedDescription)")
                closeIfValid(socketFD)
            }
        }
    }

    throw NSError(
        domain: NSPOSIXErrorDomain,
        code: Int(lastErrorCode),
        userInfo: [
            NSLocalizedDescriptionKey: attemptDescriptions.isEmpty
                ? "no IPv6 or IPv4 loopback address was available"
                : attemptDescriptions.joined(separator: "; ")
        ]
    )
}

func guestAgentLocalPeerMatches(fd: Int32, uid: uid_t) -> Bool {
    var peerUID = uid_t.max
    var peerGID = gid_t.max
    return getpeereid(fd, &peerUID, &peerGID) == 0 && peerUID == uid
}

func setGuestAgentCloseOnExec(_ fd: Int32) throws {
    let descriptorFlags = fcntl(fd, F_GETFD)
    guard descriptorFlags >= 0 else {
        throw POSIXError.fromErrno()
    }
    guard fcntl(fd, F_SETFD, descriptorFlags | FD_CLOEXEC) == 0 else {
        throw POSIXError.fromErrno()
    }
}

func acceptGuestAgentConnection(
    from listenFD: Int32,
    address: UnsafeMutablePointer<sockaddr>?,
    addressLength: UnsafeMutablePointer<socklen_t>?
) throws -> Int32 {
    while true {
        let clientFD = Darwin.accept(listenFD, address, addressLength)
        if clientFD >= 0 {
            do {
                try setGuestAgentCloseOnExec(clientFD)
                return clientFD
            } catch {
                closeIfValid(clientFD)
                throw error
            }
        }
        if errno == EINTR {
            continue
        }
        throw POSIXError.fromErrno()
    }
}

private func connectSocket(
    _ fd: Int32,
    address: UnsafePointer<sockaddr>?,
    addressLength: socklen_t,
    timeoutMilliseconds: Int32
) throws {
    let originalFlags = fcntl(fd, F_GETFL)
    guard originalFlags >= 0 else {
        throw POSIXError.fromErrno()
    }
    guard fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK) == 0 else {
        throw POSIXError.fromErrno()
    }

    if Darwin.connect(fd, address, addressLength) == 0 {
        guard fcntl(fd, F_SETFL, originalFlags) == 0 else {
            throw POSIXError.fromErrno()
        }
        return
    }

    let connectError = errno
    guard connectError == EINPROGRESS || connectError == EALREADY || connectError == EINTR else {
        throw POSIXError(POSIXErrorCode(rawValue: connectError) ?? .EIO)
    }

    let now = DispatchTime.now().uptimeNanoseconds
    let timeoutNanoseconds = UInt64(max(timeoutMilliseconds, 0)) * 1_000_000
    let (candidateDeadline, overflow) = now.addingReportingOverflow(timeoutNanoseconds)
    let deadline = overflow ? UInt64.max : candidateDeadline
    while true {
        let currentTime = DispatchTime.now().uptimeNanoseconds
        guard currentTime < deadline else {
            throw POSIXError(.ETIMEDOUT)
        }
        let remainingNanoseconds = deadline - currentTime
        let roundedMilliseconds = 1 + ((remainingNanoseconds - 1) / 1_000_000)
        let remainingMilliseconds = Int32(min(roundedMilliseconds, UInt64(Int32.max)))
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollResult = Darwin.poll(&descriptor, 1, remainingMilliseconds)
        if pollResult > 0 {
            break
        }
        if pollResult == 0 {
            throw POSIXError(.ETIMEDOUT)
        }
        if errno == EINTR {
            continue
        }
        throw POSIXError.fromErrno()
    }

    var socketError: Int32 = 0
    var socketErrorLength = socklen_t(MemoryLayout<Int32>.size)
    guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &socketErrorLength) == 0 else {
        throw POSIXError.fromErrno()
    }
    guard socketError == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: socketError) ?? .EIO)
    }
    guard fcntl(fd, F_SETFL, originalFlags) == 0 else {
        throw POSIXError.fromErrno()
    }
}

private enum TCPRelayWaitResult {
    case completed
    case idleTimedOut
    case peerDisconnected
}

private final class TCPRelayProgress: @unchecked Sendable {
    private struct Snapshot {
        var generation: UInt64
        var completed: Bool
    }

    private let wakeup = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var completed = false
    private var waiterActive = false
    private var wakeupPending = false

    func recordActivity() {
        let shouldSignal = lock.withLock {
            if !completed {
                generation &+= 1
            }
            guard waiterActive, !wakeupPending else {
                return false
            }
            wakeupPending = true
            return true
        }
        if shouldSignal {
            wakeup.signal()
        }
    }

    func complete() {
        let shouldSignal = lock.withLock {
            completed = true
            guard waiterActive, !wakeupPending else {
                return false
            }
            wakeupPending = true
            return true
        }
        if shouldSignal {
            wakeup.signal()
        }
    }

    func waitUntilComplete(
        idleTimeout: TimeInterval?,
        peerStateCheckInterval: TimeInterval,
        peerIsDisconnected: () -> Bool
    ) -> TCPRelayWaitResult {
        var snapshot = lock.withLock {
            waiterActive = true
            return Snapshot(generation: generation, completed: completed)
        }
        defer {
            lock.withLock {
                waiterActive = false
                wakeupPending = false
            }
        }
        var observedGeneration = snapshot.generation
        let started = DispatchTime.now().uptimeNanoseconds
        var idleDeadline = idleTimeout.map { tcpRelayDeadline(after: $0, now: started) }
        var peerCheckDeadline = started

        while true {
            if snapshot.completed {
                return .completed
            }

            let now = DispatchTime.now().uptimeNanoseconds
            if snapshot.generation != observedGeneration {
                observedGeneration = snapshot.generation
                idleDeadline = idleTimeout.map { tcpRelayDeadline(after: $0, now: now) }
            }
            if let idleDeadline, now >= idleDeadline {
                let latestSnapshot = lock.withLock {
                    Snapshot(generation: generation, completed: completed)
                }
                if latestSnapshot.completed {
                    return .completed
                }
                if latestSnapshot.generation != snapshot.generation {
                    snapshot = latestSnapshot
                    continue
                }
                return .idleTimedOut
            }

            if now >= peerCheckDeadline, peerIsDisconnected() {
                if lock.withLock({ completed }) {
                    return .completed
                }
                return .peerDisconnected
            }
            if now >= peerCheckDeadline {
                peerCheckDeadline = tcpRelayDeadline(after: peerStateCheckInterval, now: now)
            }

            let nextDeadline = min(peerCheckDeadline, idleDeadline ?? UInt64.max)
            _ = wakeup.wait(timeout: DispatchTime(uptimeNanoseconds: nextDeadline))
            snapshot = lock.withLock {
                wakeupPending = false
                return Snapshot(generation: generation, completed: completed)
            }
        }
    }
}

private func tcpRelayDeadline(after interval: TimeInterval, now: UInt64) -> UInt64 {
    guard interval.isFinite else {
        return UInt64.max
    }
    let clampedInterval = max(interval, 0)
    let maximumInterval = Double(UInt64.max - now) / 1_000_000_000
    guard clampedInterval < maximumInterval else {
        return UInt64.max
    }
    return now + UInt64(clampedInterval * 1_000_000_000)
}

private func socketCannotSendToPeer(_ fd: Int32) -> Bool {
    var descriptorInfo = socket_fdinfo()
    let result = proc_pidfdinfo(
        getpid(),
        fd,
        PROC_PIDFDSOCKETINFO,
        &descriptorInfo,
        Int32(MemoryLayout<socket_fdinfo>.size)
    )
    guard result >= Int32(MemoryLayout<socket_fdinfo>.size) else {
        return false
    }

    let state = descriptorInfo.psi.soi_state
    let terminalStates = Int16(SOI_S_CANTSENDMORE) | Int16(SOI_S_ISDISCONNECTED)
    return (state & terminalStates) != 0
}

private func relayBytes(
    from sourceFD: Int32,
    to destinationFD: Int32,
    didTransfer: (() -> Void)? = nil
) throws {
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            return Darwin.read(sourceFD, baseAddress, rawBuffer.count)
        }
        if bytesRead > 0 {
            try writeAll(Data(buffer.prefix(bytesRead)), to: destinationFD)
            didTransfer?()
            continue
        }
        if bytesRead == 0 {
            return
        }

        let code = errno
        if code == EINTR {
            continue
        }
        if code == EAGAIN || code == EWOULDBLOCK {
            usleep(10_000)
            continue
        }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

private func abortRelay(clientFD: Int32, targetFD: Int32) {
    _ = Darwin.shutdown(clientFD, SHUT_RDWR)
    _ = Darwin.shutdown(targetFD, SHUT_RDWR)
}

protocol GuestAgentProcessSession: AnyObject {
    func start(stdoutHandle: FileHandle?, stderrHandle: FileHandle?) throws
    func writeStdin(_ data: Data) throws
    func closeStdin()
    func sendSignal(_ signal: Int32) throws
    func resize(width: UInt16, height: UInt16) throws
    func cleanup()
}

struct GuestAgentExecIdentity {
    let uid: uid_t
    let gid: gid_t
    let supplementalGroups: [gid_t]

    static func currentProcess() -> Self {
        .init(uid: geteuid(), gid: getegid(), supplementalGroups: [])
    }

    func requiresSpawnedSession(relativeTo currentIdentity: Self = .currentProcess()) -> Bool {
        uid != currentIdentity.uid || gid != currentIdentity.gid || !supplementalGroups.isEmpty
    }

    func requiresUserBootstrapSession(agentEUID: uid_t = geteuid()) -> Bool {
        agentEUID == 0 && uid != 0
    }

    static func resolve(from frame: GuestAgentFrame) throws -> Self? {
        let supplementalGroups = frame.supplementalGroups ?? []
        if let user = frame.user, !user.isEmpty {
            return try resolve(rawUser: user, additionalGroups: supplementalGroups)
        }
        if let uid = frame.uid, let gid = frame.gid {
            return .init(uid: uid_t(uid), gid: gid_t(gid), supplementalGroups: supplementalGroups.map { gid_t($0) })
        }
        if frame.uid == nil, frame.gid == nil, supplementalGroups.isEmpty {
            return nil
        }
        throw NSError(
            domain: "container.macos.guest-agent.exec",
            code: Int(EINVAL),
            userInfo: [NSLocalizedDescriptionKey: "incomplete exec user identity"]
        )
    }

    private static func resolve(rawUser: String, additionalGroups: [UInt32]) throws -> Self {
        let parts = rawUser.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let rawUserToken = parts.first, !rawUserToken.isEmpty else {
            throw NSError(
                domain: "container.macos.guest-agent.exec",
                code: Int(EINVAL),
                userInfo: [NSLocalizedDescriptionKey: "USER may not be empty"]
            )
        }

        let resolvedUser = try resolveUser(token: rawUserToken)
        let gid = try parts.count == 2 ? resolveGroup(token: parts[1]) : resolvedUser.defaultGID
        let groups = try resolveSupplementalGroups(
            userName: resolvedUser.userName,
            primaryGID: gid,
            additionalGroups: additionalGroups
        )
        return .init(uid: resolvedUser.uid, gid: gid, supplementalGroups: groups)
    }

    private static func resolveUser(token: String) throws -> (uid: uid_t, defaultGID: gid_t, userName: String?) {
        if let uid = UInt32(token) {
            if let pw = getpwuid(uid_t(uid)) {
                let userName = String(cString: pw.pointee.pw_name)
                return (pw.pointee.pw_uid, pw.pointee.pw_gid, userName)
            }
            return (uid_t(uid), gid_t(uid), nil)
        }
        guard let pw = getpwnam(token) else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ENOENT),
                userInfo: [NSLocalizedDescriptionKey: "user \(token) not found"]
            )
        }
        let userName = String(cString: pw.pointee.pw_name)
        return (pw.pointee.pw_uid, pw.pointee.pw_gid, userName)
    }

    private static func resolveGroup(token: String) throws -> gid_t {
        guard !token.isEmpty else {
            throw NSError(
                domain: "container.macos.guest-agent.exec",
                code: Int(EINVAL),
                userInfo: [NSLocalizedDescriptionKey: "group may not be empty"]
            )
        }
        if let gid = UInt32(token) {
            return gid_t(gid)
        }
        guard let group = getgrnam(token) else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ENOENT),
                userInfo: [NSLocalizedDescriptionKey: "group \(token) not found"]
            )
        }
        return group.pointee.gr_gid
    }

    private static func resolveSupplementalGroups(
        userName: String?,
        primaryGID: gid_t,
        additionalGroups: [UInt32]
    ) throws -> [gid_t] {
        _ = userName

        // The primary group is applied via `setgid`. Carrying auto-resolved
        // group memberships through `setgroups` currently breaks special guest
        // accounts such as `nobody`, so only explicit supplemental groups are
        // forwarded for now.
        let groups = Set<gid_t>(additionalGroups.map { gid_t($0) })
        return Array(groups.filter { $0 != primaryGID }).sorted()
    }
}

struct GuestAgentExecBootstrapPayload: Codable {
    let executable: String
    let arguments: [String]
    let environment: [String]
    let rootDirectory: String?
    let workingDirectory: String?
    let uid: UInt32
    let gid: UInt32
    let supplementalGroups: [UInt32]

    init(
        executable: String,
        arguments: [String],
        environment: [String],
        rootDirectory: String?,
        workingDirectory: String?,
        identity: GuestAgentExecIdentity
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.rootDirectory = rootDirectory
        self.workingDirectory = workingDirectory
        self.uid = UInt32(identity.uid)
        self.gid = UInt32(identity.gid)
        self.supplementalGroups = identity.supplementalGroups.map { UInt32($0) }
    }

    var identity: GuestAgentExecIdentity {
        .init(
            uid: uid_t(uid),
            gid: gid_t(gid),
            supplementalGroups: supplementalGroups.map { gid_t($0) }
        )
    }
}

private struct UserBootstrapLaunch {
    let executable: String
    let arguments: [String]
    let environment: [String]
    let payloadFD: Int32
}

enum GuestProcessOutputChannel: Sendable {
    case stdout
    case stderr
}

protocol SpawnedProcessEventSink: AnyObject {
    func processSession(
        _ session: SpawnedProcessSession,
        didOutput channel: GuestProcessOutputChannel,
        data: Data
    )
    func processSession(_ session: SpawnedProcessSession, didExitWithCode code: Int32)
}

final class SpawnedProcessSession: GuestAgentProcessSession, @unchecked Sendable {
    private let pid: pid_t
    private let terminal: Bool
    private weak var connection: AgentConnection?
    private weak var eventSink: (any SpawnedProcessEventSink)?
    private let output: BoundedOutputBuffer<GuestAgentFrame>?
    private let outputDrainTimeout: TimeInterval
    private let masterHandle: FileHandle?
    private let stdinHandle: FileHandle?
    private let stdoutHandle: FileHandle?
    private let stderrHandle: FileHandle?
    private let inputLock = NSLock()
    private let outputLock = NSLock()
    private var exitSent = false
    private var cleanedUp = false
    private var exitObservedBeforeReap = false

    private init(
        pid: pid_t,
        terminal: Bool,
        connection: AgentConnection?,
        eventSink: (any SpawnedProcessEventSink)?,
        masterHandle: FileHandle?,
        stdinHandle: FileHandle?,
        stdoutHandle: FileHandle?,
        stderrHandle: FileHandle?
    ) {
        self.pid = pid
        self.terminal = terminal
        self.connection = connection
        self.eventSink = eventSink
        if let connection {
            self.output = BoundedOutputBuffer(capacity: connection.outputBufferCapacity) { count in
                .stderr(Data("\n[container: output truncated; discarded \(count) bytes]\n".utf8))
            }
            self.outputDrainTimeout = connection.outputDrainTimeout
        } else {
            self.output = nil
            self.outputDrainTimeout = 1
        }
        self.masterHandle = masterHandle
        self.stdinHandle = stdinHandle
        self.stdoutHandle = stdoutHandle
        self.stderrHandle = stderrHandle
    }

    static func spawn(
        executable: String,
        arguments: [String],
        environment: [String],
        rootDirectory: String?,
        workingDirectory: String?,
        terminal: Bool,
        identity: GuestAgentExecIdentity,
        connection: AgentConnection,
        trace: MacOSProcessStartTrace? = nil
    ) throws -> SpawnedProcessSession {
        try spawn(
            executable: executable,
            arguments: arguments,
            environment: environment,
            rootDirectory: rootDirectory,
            workingDirectory: workingDirectory,
            terminal: terminal,
            identity: identity,
            connection: connection,
            eventSink: nil,
            startupCancelled: { socketCannotSendToPeer(connection.fd) },
            trace: trace
        )
    }

    static func spawn(
        executable: String,
        arguments: [String],
        environment: [String],
        rootDirectory: String?,
        workingDirectory: String?,
        terminal: Bool,
        identity: GuestAgentExecIdentity,
        eventSink: any SpawnedProcessEventSink,
        trace: MacOSProcessStartTrace? = nil
    ) throws -> SpawnedProcessSession {
        try spawn(
            executable: executable,
            arguments: arguments,
            environment: environment,
            rootDirectory: rootDirectory,
            workingDirectory: workingDirectory,
            terminal: terminal,
            identity: identity,
            connection: nil,
            eventSink: eventSink,
            startupCancelled: nil,
            trace: trace
        )
    }

    private static func spawn(
        executable: String,
        arguments: [String],
        environment: [String],
        rootDirectory: String?,
        workingDirectory: String?,
        terminal: Bool,
        identity: GuestAgentExecIdentity,
        connection: AgentConnection?,
        eventSink: (any SpawnedProcessEventSink)?,
        startupCancelled: (() -> Bool)?,
        trace: MacOSProcessStartTrace?
    ) throws -> SpawnedProcessSession {
        let startupDeadline =
            DispatchTime.now().uptimeNanoseconds
            + UInt64(MacOSGuestProcessProtocol.processStartTimeoutSeconds * 1_000_000_000)
        if startupCancelled?() == true { throw POSIXError(.ECANCELED) }
        if let rootDirectory, !rootDirectory.hasPrefix("/") {
            throw POSIXError(.EINVAL)
        }
        if rootDirectory != nil, let workingDirectory, !workingDirectory.hasPrefix("/") {
            throw POSIXError(.EINVAL)
        }

        let execStatus = try makePipe()
        let bootstrapLaunch = try makeUserBootstrapLaunchIfNeeded(
            executable: executable,
            arguments: arguments,
            environment: environment,
            rootDirectory: rootDirectory,
            workingDirectory: workingDirectory,
            identity: identity,
            statusFD: execStatus.writeEnd
        )
        if bootstrapLaunch == nil {
            try setCloseOnExec(execStatus.writeEnd)
        }
        trace?.record(.bootstrapPrepared)

        let childExecutable = bootstrapLaunch?.executable ?? executable
        let childArguments = bootstrapLaunch?.arguments ?? arguments
        let childEnvironment = bootstrapLaunch?.environment ?? environment
        let childIdentity = bootstrapLaunch == nil ? identity : GuestAgentExecIdentity.currentProcess()
        let childWorkingDirectory = bootstrapLaunch == nil ? workingDirectory : nil
        let preparedExec = PreparedCStringArray([childExecutable] + childArguments)
        let preparedExecutableSearch = PreparedCStringArray(
            executableSearchCandidates(executable: childExecutable, environment: childEnvironment)
        )
        let preparedEnv = PreparedCStringArray(childEnvironment)
        let preparedRootDirectory = (bootstrapLaunch == nil ? rootDirectory : nil).map(PreparedCString.init)
        let preparedWorkingDirectory = childWorkingDirectory.map(PreparedCString.init)

        var stdinPipe: RawPipe?
        var stdoutPipe: RawPipe?
        var stderrPipe: RawPipe?
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1

        if terminal {
            guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
                throw POSIXError.fromErrno()
            }
        } else {
            stdinPipe = try makePipe()
            stdoutPipe = try makePipe()
            stderrPipe = try makePipe()
        }

        func closePreparedDescriptors() {
            closeIfValid(execStatus.readEnd)
            closeIfValid(execStatus.writeEnd)
            closeIfValid(bootstrapLaunch?.payloadFD)
            closeIfValid(masterFD)
            closeIfValid(slaveFD)
            closePipe(stdinPipe)
            closePipe(stdoutPipe)
            closePipe(stderrPipe)
        }

        if startupCancelled?() == true {
            closePreparedDescriptors()
            throw POSIXError(.ECANCELED)
        }
        guard DispatchTime.now().uptimeNanoseconds < startupDeadline else {
            closePreparedDescriptors()
            throw POSIXError(.ETIMEDOUT)
        }
        trace?.record(.forkBegin)
        let pid = sysFork()
        guard pid >= 0 else {
            let error = POSIXError.fromErrno()
            closePreparedDescriptors()
            throw error
        }

        if pid == 0 {
            closeIfValid(execStatus.readEnd)
            if terminal {
                closeIfValid(masterFD)
                runChild(
                    execStatusFD: execStatus.writeEnd,
                    executableSearch: preparedExecutableSearch.pointer,
                    arguments: preparedExec.pointer,
                    environment: preparedEnv.pointer,
                    rootDirectory: preparedRootDirectory?.pointer,
                    workingDirectory: preparedWorkingDirectory?.pointer,
                    identity: childIdentity,
                    stdinFD: slaveFD,
                    stdoutFD: slaveFD,
                    stderrFD: slaveFD,
                    terminal: true
                )
            } else {
                closeIfValid(stdinPipe?.writeEnd)
                closeIfValid(stdoutPipe?.readEnd)
                closeIfValid(stderrPipe?.readEnd)
                runChild(
                    execStatusFD: execStatus.writeEnd,
                    executableSearch: preparedExecutableSearch.pointer,
                    arguments: preparedExec.pointer,
                    environment: preparedEnv.pointer,
                    rootDirectory: preparedRootDirectory?.pointer,
                    workingDirectory: preparedWorkingDirectory?.pointer,
                    identity: childIdentity,
                    stdinFD: stdinPipe?.readEnd ?? -1,
                    stdoutFD: stdoutPipe?.writeEnd ?? -1,
                    stderrFD: stderrPipe?.writeEnd ?? -1,
                    terminal: false
                )
            }
        }

        // Emit only in the parent; logging is not safe in the post-fork child.
        trace?.record(.forkReturned)
        closeIfValid(execStatus.writeEnd)
        closeIfValid(bootstrapLaunch?.payloadFD)
        closeIfValid(slaveFD)
        closeIfValid(stdinPipe?.readEnd)
        closeIfValid(stdoutPipe?.writeEnd)
        closeIfValid(stderrPipe?.writeEnd)

        do {
            if let errorCode = try readExecStatus(
                execStatus.readEnd,
                requireHelperReady: bootstrapLaunch != nil,
                deadlineUptimeNanoseconds: startupDeadline,
                cancelled: startupCancelled,
                trace: trace
            ) {
                throw POSIXError(POSIXErrorCode(rawValue: errorCode) ?? .EIO)
            }
        } catch {
            closeIfValid(masterFD)
            closeIfValid(stdinPipe?.writeEnd)
            closeIfValid(stdoutPipe?.readEnd)
            closeIfValid(stderrPipe?.readEnd)
            // Also covers timeout, cancellation and malformed helper status.
            // Kill before reaping so neither a helper nor its descendants can
            // outlive a failed startup and the PID cannot be recycled early.
            try? sendSignalToProcessTree(pid: pid, signal: SIGKILL)
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            throw error
        }

        return .init(
            pid: pid,
            terminal: terminal,
            connection: connection,
            eventSink: eventSink,
            masterHandle: terminal ? FileHandle(fileDescriptor: masterFD, closeOnDealloc: true) : nil,
            stdinHandle: terminal ? nil : FileHandle(fileDescriptor: stdinPipe?.writeEnd ?? -1, closeOnDealloc: true),
            stdoutHandle: terminal ? nil : FileHandle(fileDescriptor: stdoutPipe?.readEnd ?? -1, closeOnDealloc: true),
            stderrHandle: terminal ? nil : FileHandle(fileDescriptor: stderrPipe?.readEnd ?? -1, closeOnDealloc: true)
        )
    }

    func start(stdoutHandle: FileHandle?, stderrHandle: FileHandle?) throws {
        _ = stdoutHandle
        _ = stderrHandle

        if let output, let connection {
            Thread.detachNewThread {
                while let frame = output.next() {
                    do {
                        try connection.send(frame: frame)
                    } catch {
                        output.cancel()
                        connection.invalidate()
                        return
                    }
                }
            }
        }

        if let masterHandle {
            masterHandle.readabilityHandler = { [weak self] handle in
                self?.forwardAvailableData(from: handle, channel: .stdout)
            }
        } else {
            self.stdoutHandle?.readabilityHandler = { [weak self] handle in
                self?.forwardAvailableData(from: handle, channel: .stdout)
            }
            self.stderrHandle?.readabilityHandler = { [weak self] handle in
                self?.forwardAvailableData(from: handle, channel: .stderr)
            }
        }

        Thread.detachNewThread { [weak self] in
            self?.waitForExit()
        }
    }

    var processIdentifier: Int32 {
        pid
    }

    func writeStdin(_ data: Data) throws {
        inputLock.lock()
        defer { inputLock.unlock() }
        if terminal {
            guard let masterHandle else { return }
            try masterHandle.write(contentsOf: data)
        } else {
            try stdinHandle?.write(contentsOf: data)
        }
    }

    func writeStdinNonblocking(_ data: Data) throws -> Int {
        guard !data.isEmpty else { return 0 }

        inputLock.lock()
        defer { inputLock.unlock() }
        guard let handle = terminal ? masterHandle : stdinHandle else {
            return data.count
        }

        let descriptor = handle.fileDescriptor
        let originalFlags = Darwin.fcntl(descriptor, F_GETFL)
        guard originalFlags >= 0 else {
            throw POSIXError.fromErrno()
        }
        let changedFlags = originalFlags & O_NONBLOCK == 0
        if changedFlags, Darwin.fcntl(descriptor, F_SETFL, originalFlags | O_NONBLOCK) != 0 {
            throw POSIXError.fromErrno()
        }
        defer {
            if changedFlags {
                _ = Darwin.fcntl(descriptor, F_SETFL, originalFlags)
            }
        }

        let written = data.withUnsafeBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            return Darwin.write(descriptor, baseAddress, rawBuffer.count)
        }
        if written >= 0 {
            return written
        }

        let code = errno
        if code == EAGAIN || code == EWOULDBLOCK {
            return 0
        }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))]
        )
    }

    func closeStdin() {
        inputLock.lock()
        defer { inputLock.unlock() }
        if terminal {
            sendTerminalEOF(masterHandle)
            return
        }
        try? stdinHandle?.close()
    }

    func sendSignal(_ signal: Int32) throws {
        outputLock.lock()
        defer { outputLock.unlock() }
        guard !exitObservedBeforeReap, !cleanedUp else { return }
        try sendSignalToProcessTree(pid: pid, signal: signal)
    }

    func resize(width: UInt16, height: UInt16) throws {
        guard terminal, let masterHandle else { return }
        var ws = winsize(ws_row: height, ws_col: width, ws_xpixel: 0, ws_ypixel: 0)
        guard ioctl(masterHandle.fileDescriptor, TIOCSWINSZ, &ws) == 0 else {
            throw POSIXError.fromErrno()
        }
    }

    func cleanup() {
        outputLock.lock()
        guard !cleanedUp else {
            outputLock.unlock()
            return
        }
        cleanedUp = true
        exitSent = true
        if !exitObservedBeforeReap {
            try? sendSignalToProcessTree(pid: pid, signal: SIGKILL)
        }
        outputLock.unlock()

        output?.cancel()
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil
        masterHandle?.readabilityHandler = nil
        inputLock.lock()
        try? masterHandle?.close()
        try? stdinHandle?.close()
        inputLock.unlock()
        try? stdoutHandle?.close()
        try? stderrHandle?.close()
    }

    private func waitForExit() {
        var information = siginfo_t()
        var observedExit = false
        while true {
            if waitid(P_PID, id_t(pid), &information, WEXITED | WNOWAIT) == 0 {
                observedExit = true
                break
            }
            if errno != EINTR {
                break
            }
        }

        if observedExit {
            // WNOWAIT keeps the session leader as a zombie, reserving its PID
            // and process-group identity until all remaining descendants have
            // been terminated. Cleanup and signal paths are fenced before reap.
            outputLock.lock()
            exitObservedBeforeReap = true
            try? sendSignalToProcessGroup(pid: pid, signal: SIGKILL)
            outputLock.unlock()
        }

        if !observedExit {
            outputLock.lock()
            exitObservedBeforeReap = true
            outputLock.unlock()
        }

        var status: Int32 = 0
        let result: pid_t
        while true {
            let candidate = waitpid(pid, &status, 0)
            if candidate == -1, errno == EINTR {
                continue
            }
            result = candidate
            break
        }

        let exitCode: Int32
        if result == pid {
            if wifexited(status) {
                exitCode = wexitstatus(status)
            } else if wifsignaled(status) {
                exitCode = 128 + wtermsig(status)
            } else {
                exitCode = 1
            }
        } else {
            exitCode = 1
        }
        flushOutputAndSendExit(exitCode)
    }

    private func forwardAvailableData(from handle: FileHandle, channel: GuestProcessOutputChannel) {
        outputLock.lock()
        defer { outputLock.unlock() }

        guard !exitSent else {
            handle.readabilityHandler = nil
            return
        }

        if readAvailableOutput(from: handle, channel: channel) {
            handle.readabilityHandler = nil
        }
    }

    private func flushOutputAndSendExit(_ status: Int32) {
        outputLock.lock()
        defer { outputLock.unlock() }

        guard !exitSent else {
            return
        }

        masterHandle?.readabilityHandler = nil
        stdoutHandle?.readabilityHandler = nil
        stderrHandle?.readabilityHandler = nil

        var remaining: [(FileHandle, GuestProcessOutputChannel)] = []
        if let masterHandle { remaining.append((masterHandle, .stdout)) }
        if let stdoutHandle { remaining.append((stdoutHandle, .stdout)) }
        if let stderrHandle { remaining.append((stderrHandle, .stderr)) }
        let deadline = DispatchTime.now() + outputDrainTimeout
        while !remaining.isEmpty, DispatchTime.now() < deadline {
            remaining.removeAll { handle, channel in
                readAvailableOutput(from: handle, channel: channel)
            }
            if !remaining.isEmpty {
                usleep(1_000)
            }
        }
        if !remaining.isEmpty {
            send(
                Data("\n[container: output truncated; pipe drain timed out after process exit]\n".utf8),
                channel: .stderr
            )
        }

        exitSent = true
        if let eventSink {
            eventSink.processSession(self, didExitWithCode: status)
        } else {
            output?.finish(with: .exit(status))
        }
    }

    /// Called under outputLock. Poll plus one bounded read avoids waiting for
    /// EOF from a descendant that inherited the process pipe.
    private func readAvailableOutput(from handle: FileHandle, channel: GuestProcessOutputChannel) -> Bool {
        var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&descriptor, 1, 0)
        if ready == 0 || (ready < 0 && errno == EINTR) { return false }
        if ready < 0 || descriptor.revents & Int16(POLLNVAL) != 0 { return true }

        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let count = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
        if count > 0 {
            send(Data(bytes.prefix(count)), channel: channel)
            return false
        }
        if count < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
            return false
        }
        return true
    }

    private func send(_ data: Data, channel: GuestProcessOutputChannel) {
        if let eventSink {
            eventSink.processSession(self, didOutput: channel, data: data)
            return
        }
        switch channel {
        case .stdout:
            output?.append(.stdout(data), bytes: data.count)
        case .stderr:
            output?.append(.stderr(data), bytes: data.count)
        }
    }
}

private struct RawPipe {
    let readEnd: Int32
    let writeEnd: Int32
}

@_silgen_name("fork")
private func sysFork() -> pid_t

private final class PreparedCString {
    let pointer: UnsafeMutablePointer<CChar>

    init(_ value: String) {
        guard let pointer = strdup(value) else {
            fatalError("failed to allocate C string")
        }
        self.pointer = pointer
    }

    deinit {
        free(pointer)
    }
}

private final class PreparedCStringArray {
    let pointer: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    private let count: Int

    init(_ values: [String]) {
        let storage = values.map { value -> UnsafeMutablePointer<CChar>? in
            guard let pointer = strdup(value) else {
                fatalError("failed to allocate C string")
            }
            return pointer
        }
        self.count = storage.count + 1
        self.pointer = .allocate(capacity: count)
        for (index, value) in storage.enumerated() {
            pointer.advanced(by: index).initialize(to: value)
        }
        pointer.advanced(by: storage.count).initialize(to: nil)
    }

    deinit {
        for index in 0..<(count - 1) {
            free(pointer.advanced(by: index).pointee)
            pointer.advanced(by: index).deinitialize(count: 1)
        }
        pointer.advanced(by: count - 1).deinitialize(count: 1)
        pointer.deallocate()
    }
}

private func makePipe() throws -> RawPipe {
    var fds = [Int32](repeating: -1, count: 2)
    guard pipe(&fds) == 0 else {
        throw POSIXError.fromErrno()
    }
    return .init(readEnd: fds[0], writeEnd: fds[1])
}

private func closePipe(_ pipe: RawPipe?) {
    closeIfValid(pipe?.readEnd)
    closeIfValid(pipe?.writeEnd)
}

private func closeIfValid(_ fd: Int32?) {
    guard let fd, fd >= 0 else { return }
    _ = Darwin.close(fd)
}

private func clearCloseOnExec(_ fd: Int32) throws {
    let flags = fcntl(fd, F_GETFD)
    guard flags != -1 else {
        throw POSIXError.fromErrno()
    }
    guard fcntl(fd, F_SETFD, flags & ~FD_CLOEXEC) == 0 else {
        throw POSIXError.fromErrno()
    }
}

private func setCloseOnExec(_ fd: Int32) throws {
    let flags = fcntl(fd, F_GETFD)
    guard flags != -1 else {
        throw POSIXError.fromErrno()
    }
    guard fcntl(fd, F_SETFD, flags | FD_CLOEXEC) == 0 else {
        throw POSIXError.fromErrno()
    }
}

private let execHelperReadyStatus: Int32 = -1

func readExecStatus(
    _ fd: Int32,
    requireHelperReady: Bool = false,
    timeoutSeconds: TimeInterval = MacOSGuestProcessProtocol.processStartTimeoutSeconds,
    deadlineUptimeNanoseconds: UInt64? = nil,
    cancelled: (() -> Bool)? = nil,
    trace: MacOSProcessStartTrace? = nil
) throws -> Int32? {
    defer { closeIfValid(fd) }
    guard timeoutSeconds.isFinite, timeoutSeconds > 0, timeoutSeconds <= MacOSGuestProcessProtocol.processStartTimeoutSeconds else {
        throw POSIXError(.EINVAL)
    }
    let deadline =
        deadlineUptimeNanoseconds
        ?? (DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds * 1_000_000_000))
    if requireHelperReady {
        guard let firstStatus = try readExecStatusCode(fd, deadline: deadline, cancelled: cancelled) else {
            throw POSIXError(.EIO)
        }
        if firstStatus != execHelperReadyStatus {
            return firstStatus
        }
        trace?.record(.helperReady)
    }
    let status = try readExecStatusCode(fd, deadline: deadline, cancelled: cancelled)
    if status == nil {
        trace?.record(.execConfirmed)
    }
    return status
}

private func readExecStatusCode(_ fd: Int32, deadline: UInt64, cancelled: (() -> Bool)?) throws -> Int32? {
    while true {
        if cancelled?() == true { throw POSIXError(.ECANCELED) }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { throw POSIXError(.ETIMEDOUT) }
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let milliseconds = Int32(min(100, max(1, (deadline - now) / 1_000_000)))
        let result = Darwin.poll(&descriptor, 1, milliseconds)
        if result < 0 {
            if errno == EINTR { continue }
            throw POSIXError.fromErrno()
        }
        if result == 0 { continue }
        if descriptor.revents & Int16(POLLNVAL) != 0 { throw POSIXError(.EBADF) }
        break
    }
    var code: Int32 = 0
    let bytes = withUnsafeMutablePointer(to: &code) {
        Darwin.read(fd, $0, MemoryLayout<Int32>.size)
    }
    if bytes == 0 {
        return nil
    }
    guard bytes == MemoryLayout<Int32>.size else {
        throw POSIXError(.EIO)
    }
    return code
}

private func writeExecStatus(_ code: Int32, to fd: Int32) -> Bool {
    var status = code
    let bytes = withUnsafePointer(to: &status) {
        Darwin.write(fd, $0, MemoryLayout<Int32>.size)
    }
    return bytes == MemoryLayout<Int32>.size
}

private let defaultExecutableSearchPath = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

private func executableSearchCandidates(executable: String, environment: [String]) -> [String] {
    guard !executable.contains("/") else {
        return [executable]
    }

    let searchPath =
        environment.first { $0.hasPrefix("PATH=") }.map { String($0.dropFirst(5)) }
        ?? defaultExecutableSearchPath
    if searchPath.isEmpty {
        return ["./\(executable)"]
    }

    return searchPath.split(separator: ":", omittingEmptySubsequences: false).map { component in
        let directory = component.isEmpty ? "." : String(component)
        if directory.hasSuffix("/") {
            return "\(directory)\(executable)"
        }
        return "\(directory)/\(executable)"
    }
}

private func execWithPathSearch(
    _ executableSearch: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
    arguments: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
    environment: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
) -> Int32 {
    var index = 0
    var permissionErrno: Int32?
    while let candidate = executableSearch.advanced(by: index).pointee {
        execve(candidate, arguments, environment)
        let code = Int32(errno)
        switch code {
        case Int32(ENOENT), Int32(ENOTDIR):
            break
        case Int32(EACCES):
            permissionErrno = code
        default:
            return code
        }
        index += 1
    }
    return permissionErrno ?? Int32(ENOENT)
}

private func makeUserBootstrapLaunchIfNeeded(
    executable: String,
    arguments: [String],
    environment: [String],
    rootDirectory: String?,
    workingDirectory: String?,
    identity: GuestAgentExecIdentity,
    statusFD: Int32
) throws -> UserBootstrapLaunch? {
    guard identity.requiresUserBootstrapSession() else {
        return nil
    }

    let agentPath = try currentGuestAgentExecutablePath()
    let payload = GuestAgentExecBootstrapPayload(
        executable: executable,
        arguments: arguments,
        environment: environment,
        rootDirectory: rootDirectory,
        workingDirectory: workingDirectory,
        identity: identity
    )
    let payloadFD = try makeTemporaryPayloadFile(payload)
    do {
        try clearCloseOnExec(payloadFD)
        try clearCloseOnExec(statusFD)
    } catch {
        closeIfValid(payloadFD)
        throw error
    }

    return UserBootstrapLaunch(
        executable: "/bin/launchctl",
        arguments: [
            "asuser",
            "\(identity.uid)",
            agentPath,
            "exec-helper",
            "--payload-fd",
            "\(payloadFD)",
            "--status-fd",
            "\(statusFD)",
        ],
        environment: ["PATH=\(defaultExecutableSearchPath)"],
        payloadFD: payloadFD
    )
}

private func currentGuestAgentExecutablePath() throws -> String {
    let candidates: [String?] = [
        Bundle.main.executableURL?.path,
        CommandLine.arguments.first,
        "/usr/local/bin/container-macos-guest-agent",
    ]
    for candidate in candidates.compactMap({ $0 }) {
        guard candidate.contains("/") else {
            continue
        }
        if FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
    }
    throw POSIXError(.ENOENT)
}

private func makeTemporaryPayloadFile(_ payload: GuestAgentExecBootstrapPayload) throws -> Int32 {
    let data = try JSONEncoder().encode(payload)
    var template = Array("/tmp/container-macos-guest-agent-exec.XXXXXX".utf8CString)
    let fd = template.withUnsafeMutableBufferPointer { buffer -> Int32 in
        guard let baseAddress = buffer.baseAddress else {
            return -1
        }
        return mkstemp(baseAddress)
    }
    guard fd >= 0 else {
        throw POSIXError.fromErrno()
    }
    let path = template.withUnsafeBufferPointer { buffer -> String in
        String(cString: buffer.baseAddress!)
    }
    _ = unlink(path)
    do {
        try writeAll(data, to: fd)
        guard lseek(fd, 0, SEEK_SET) == 0 else {
            throw POSIXError.fromErrno()
        }
        return fd
    } catch {
        closeIfValid(fd)
        throw error
    }
}

private func readAll(from fd: Int32) throws -> Data {
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            return Darwin.read(fd, baseAddress, rawBuffer.count)
        }
        if bytesRead > 0 {
            result.append(contentsOf: buffer.prefix(bytesRead))
            continue
        }
        if bytesRead == 0 {
            return result
        }
        let code = errno
        if code == EINTR {
            continue
        }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

private func writeAll(_ data: Data, to fd: Int32) throws {
    try data.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var totalWritten = 0
        while totalWritten < rawBuffer.count {
            let written = Darwin.write(
                fd,
                baseAddress.advanced(by: totalWritten),
                rawBuffer.count - totalWritten
            )
            if written > 0 {
                totalWritten += written
                continue
            }
            if written == 0 {
                throw POSIXError(.EPIPE)
            }
            let code = errno
            if code == EINTR {
                continue
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}

private func runExecHelper(payloadFD: Int32, statusFD: Int32) -> Never {
    func fail(_ code: Int32) -> Never {
        _ = writeExecStatus(code, to: statusFD)
        _exit(127)
    }

    var openPayloadFD: Int32? = payloadFD
    do {
        let payloadData = try readAll(from: payloadFD)
        closeIfValid(openPayloadFD)
        openPayloadFD = nil
        let payload = try JSONDecoder().decode(GuestAgentExecBootstrapPayload.self, from: payloadData)
        let preparedExec = PreparedCStringArray([payload.executable] + payload.arguments)
        let preparedExecutableSearch = PreparedCStringArray(
            executableSearchCandidates(executable: payload.executable, environment: payload.environment)
        )
        let preparedEnv = PreparedCStringArray(payload.environment)

        guard writeExecStatus(execHelperReadyStatus, to: statusFD) else {
            _exit(127)
        }
        clearBlockedSignals(fail: fail)
        enterRootDirectory(payload.rootDirectory, fail: fail)
        applyProcessIdentity(payload.identity, fail: fail)
        if let workingDirectory = payload.workingDirectory, chdir(workingDirectory) != 0 {
            fail(Int32(errno))
        }
        do {
            try setCloseOnExec(statusFD)
        } catch {
            fail(posixErrorCode(error))
        }
        fail(
            execWithPathSearch(
                preparedExecutableSearch.pointer,
                arguments: preparedExec.pointer,
                environment: preparedEnv.pointer
            )
        )
    } catch {
        closeIfValid(openPayloadFD)
        fail(posixErrorCode(error))
    }
}

private func posixErrorCode(_ error: Error) -> Int32 {
    if let error = error as? POSIXError {
        return error.code.rawValue
    }
    let nsError = error as NSError
    if nsError.domain == NSPOSIXErrorDomain {
        return Int32(nsError.code)
    }
    return Int32(EINVAL)
}

private func wifexited(_ status: Int32) -> Bool {
    (status & 0x7f) == 0
}

private func wexitstatus(_ status: Int32) -> Int32 {
    (status >> 8) & 0xff
}

private func wifsignaled(_ status: Int32) -> Bool {
    let signal = status & 0x7f
    return signal != 0 && signal != 0x7f
}

private func wtermsig(_ status: Int32) -> Int32 {
    status & 0x7f
}

private func runChild(
    execStatusFD: Int32,
    executableSearch: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
    arguments: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
    environment: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>,
    rootDirectory: UnsafeMutablePointer<CChar>?,
    workingDirectory: UnsafeMutablePointer<CChar>?,
    identity: GuestAgentExecIdentity,
    stdinFD: Int32,
    stdoutFD: Int32,
    stderrFD: Int32,
    terminal: Bool
) -> Never {
    func fail(_ code: Int32) -> Never {
        var errorCode = code
        _ = withUnsafePointer(to: &errorCode) {
            Darwin.write(execStatusFD, $0, MemoryLayout<Int32>.size)
        }
        _exit(127)
    }

    clearBlockedSignals(fail: fail)

    if setsid() == -1 {
        fail(Int32(errno))
    }

    if terminal {
        _ = ioctl(stdinFD, TIOCSCTTY, 0)
    }

    if dup2(stdinFD, STDIN_FILENO) == -1 {
        fail(Int32(errno))
    }
    if dup2(stdoutFD, STDOUT_FILENO) == -1 {
        fail(Int32(errno))
    }
    if dup2(stderrFD, STDERR_FILENO) == -1 {
        fail(Int32(errno))
    }

    if stdinFD > STDERR_FILENO {
        _ = Darwin.close(stdinFD)
    }
    if stdoutFD > STDERR_FILENO, stdoutFD != stdinFD {
        _ = Darwin.close(stdoutFD)
    }
    if stderrFD > STDERR_FILENO, stderrFD != stdinFD, stderrFD != stdoutFD {
        _ = Darwin.close(stderrFD)
    }

    enterRootDirectory(rootDirectory, fail: fail)
    applyProcessIdentity(identity, fail: fail)

    if let workingDirectory, chdir(workingDirectory) != 0 {
        fail(Int32(errno))
    }
    fail(execWithPathSearch(executableSearch, arguments: arguments, environment: environment))
}

private func clearBlockedSignals(fail: (Int32) -> Never) {
    var emptyMask = sigset_t()
    guard sigemptyset(&emptyMask) == 0 else {
        fail(Int32(errno))
    }
    guard sigprocmask(SIG_SETMASK, &emptyMask, nil) == 0 else {
        fail(Int32(errno))
    }
}

private func enterRootDirectory(_ rootDirectory: String?, fail: (Int32) -> Never) {
    guard let rootDirectory else { return }
    rootDirectory.withCString { path in
        enterRootDirectory(path, fail: fail)
    }
}

private func enterRootDirectory(_ rootDirectory: UnsafePointer<CChar>?, fail: (Int32) -> Never) {
    guard let rootDirectory else { return }
    guard chroot(rootDirectory) == 0 else {
        fail(Int32(errno))
    }
    guard chdir("/") == 0 else {
        fail(Int32(errno))
    }
}

private func applyProcessIdentity(_ identity: GuestAgentExecIdentity, fail: (Int32) -> Never) {
    let currentUID = geteuid()
    let currentGID = getegid()

    if !identity.supplementalGroups.isEmpty {
        var groups = identity.supplementalGroups
        let result = groups.withUnsafeMutableBufferPointer { buffer in
            setgroups(Int32(buffer.count), buffer.baseAddress)
        }
        if result != 0 {
            fail(Int32(errno))
        }
    }
    if identity.gid != currentGID, setgid(identity.gid) != 0 {
        fail(Int32(errno))
    }
    if identity.uid != currentUID, setuid(identity.uid) != 0 {
        fail(Int32(errno))
    }
}

private func sendSignalToProcessTree(pid: pid_t, signal: Int32) throws {
    if Darwin.kill(-pid, signal) == 0 {
        return
    }
    let processGroupErrno = errno
    if processGroupErrno == ESRCH {
        guard Darwin.kill(pid, 0) == 0 else {
            return
        }
        guard Darwin.kill(pid, signal) == 0 else {
            throw POSIXError.fromErrno()
        }
        return
    }
    throw POSIXError(POSIXErrorCode(rawValue: processGroupErrno) ?? .EIO)
}

private func sendSignalToProcessGroup(pid: pid_t, signal: Int32) throws {
    guard Darwin.kill(-pid, signal) == 0 || errno == ESRCH else {
        throw POSIXError.fromErrno()
    }
}

struct GuestAgentFrame: Codable, Sendable {
    enum FrameType: String, Codable {
        case exec
        case processInspect
        case processAttach
        case processEventAck
        case processStop
        case processDelete
        case stdin
        case signal
        case resize
        case close
        case tcpConnect
        case networkConfigure
        case networkResult
        case filesystemSync
        case filesystemSyncResult
        case clockSync
        case clockResult
        case fsBegin
        case fsChunk
        case fsEnd
        case fsReadBegin
        case fsReadChunk
        case fsReadEnd
        case fsListDir
        case ack
        case stdout
        case stderr
        case exit
        case error
        case ready
    }

    let type: FrameType
    let id: String?
    let port: UInt32?
    let capabilities: [String]?
    let executable: String?
    let arguments: [String]?
    let environment: [String]?
    let rootDirectory: String?
    let workingDirectory: String?
    let terminal: Bool?
    let durable: Bool?
    let cursor: UInt64?
    let sequence: UInt64?
    let expectedLaunchFingerprint: String?
    let trustedLaunchFingerprint: String?
    let incarnation: String?
    let storageGeneration: UInt64?
    let previousStorageGeneration: UInt64?
    let user: String?
    let signal: Int32?
    let width: UInt16?
    let height: UInt16?
    let data: Data?
    let exitCode: Int32?
    let message: String?
    let errorCode: Int32?
    let op: MacOSSidecarFSOperation?
    let path: String?
    let mode: UInt32?
    let uid: UInt32?
    let gid: UInt32?
    let supplementalGroups: [UInt32]?
    let mtime: Int64?
    let linkTarget: String?
    let overwrite: Bool?
    let autoCommit: Bool?
    let offset: UInt64?
    let action: MacOSSidecarFSEndAction?
    let digest: String?
    let maxLength: Int?

    init(
        type: FrameType,
        id: String? = nil,
        port: UInt32? = nil,
        capabilities: [String]? = nil,
        executable: String? = nil,
        arguments: [String]? = nil,
        environment: [String]? = nil,
        rootDirectory: String? = nil,
        workingDirectory: String? = nil,
        terminal: Bool? = nil,
        durable: Bool? = nil,
        cursor: UInt64? = nil,
        sequence: UInt64? = nil,
        expectedLaunchFingerprint: String? = nil,
        trustedLaunchFingerprint: String? = nil,
        incarnation: String? = nil,
        storageGeneration: UInt64? = nil,
        previousStorageGeneration: UInt64? = nil,
        user: String? = nil,
        signal: Int32? = nil,
        width: UInt16? = nil,
        height: UInt16? = nil,
        data: Data? = nil,
        exitCode: Int32? = nil,
        message: String? = nil,
        errorCode: Int32? = nil,
        op: MacOSSidecarFSOperation? = nil,
        path: String? = nil,
        mode: UInt32? = nil,
        uid: UInt32? = nil,
        gid: UInt32? = nil,
        supplementalGroups: [UInt32]? = nil,
        mtime: Int64? = nil,
        linkTarget: String? = nil,
        overwrite: Bool? = nil,
        autoCommit: Bool? = nil,
        offset: UInt64? = nil,
        action: MacOSSidecarFSEndAction? = nil,
        digest: String? = nil,
        maxLength: Int? = nil
    ) {
        self.type = type
        self.id = id
        self.port = port
        self.capabilities = capabilities
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.rootDirectory = rootDirectory
        self.workingDirectory = workingDirectory
        self.terminal = terminal
        self.durable = durable
        self.cursor = cursor
        self.sequence = sequence
        self.expectedLaunchFingerprint = expectedLaunchFingerprint
        self.trustedLaunchFingerprint = trustedLaunchFingerprint
        self.incarnation = incarnation
        self.storageGeneration = storageGeneration
        self.previousStorageGeneration = previousStorageGeneration
        self.user = user
        self.signal = signal
        self.width = width
        self.height = height
        self.data = data
        self.exitCode = exitCode
        self.message = message
        self.errorCode = errorCode
        self.op = op
        self.path = path
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.supplementalGroups = supplementalGroups
        self.mtime = mtime
        self.linkTarget = linkTarget
        self.overwrite = overwrite
        self.autoCommit = autoCommit
        self.offset = offset
        self.action = action
        self.digest = digest
        self.maxLength = maxLength
    }

    static func ready(capabilities: [String]) -> Self {
        .init(type: .ready, capabilities: capabilities)
    }

    static func stdout(_ data: Data) -> Self {
        .init(type: .stdout, data: data)
    }

    static func stdout(id: String, sequence: UInt64, data: Data) -> Self {
        .init(type: .stdout, id: id, sequence: sequence, data: data)
    }

    static func stderr(_ data: Data) -> Self {
        .init(type: .stderr, data: data)
    }

    static func stderr(id: String, sequence: UInt64, data: Data) -> Self {
        .init(type: .stderr, id: id, sequence: sequence, data: data)
    }

    static func exit(_ code: Int32) -> Self {
        .init(type: .exit, exitCode: code)
    }

    static func exit(id: String, sequence: UInt64, code: Int32) -> Self {
        .init(type: .exit, id: id, sequence: sequence, exitCode: code)
    }

    static func error(_ message: String, errorCode: Int32? = nil) -> Self {
        .init(type: .error, message: message, errorCode: errorCode)
    }

    static func error(id: String?, message: String, errorCode: Int32? = nil) -> Self {
        .init(type: .error, id: id, message: message, errorCode: errorCode)
    }

    static func ack(id: String, data: Data? = nil) -> Self {
        .init(type: .ack, id: id, data: data)
    }

    static func networkResult(_ payload: MacOSGuestNetworkConfigurationResult) throws -> Self {
        .init(type: .networkResult, data: try JSONEncoder().encode(payload))
    }

    static func clockResult(_ payload: MacOSGuestClockSyncResult) throws -> Self {
        .init(type: .clockResult, data: try JSONEncoder().encode(payload))
    }
}

private func sendTerminalEOF(_ masterHandle: FileHandle?) {
    guard let masterHandle else {
        return
    }

    // PTY stdin/stdout/stderr share the same master FD. Inject the terminal EOF
    // control character so host-side stdin close does not tear down output.
    try? masterHandle.write(contentsOf: Data([0x04]))
}

private func configureGuestAgentSignals() {
    signal(SIGPIPE, SIG_IGN)
}

private func describeError(_ error: Error) -> String {
    let nsError = error as NSError
    return "\(nsError.domain) Code=\(nsError.code) \"\(nsError.localizedDescription)\""
}

private func structuredPOSIXErrorCode(_ error: Error) -> Int32? {
    if let posixError = error as? POSIXError {
        return posixError.code.rawValue
    }

    let nsError = error as NSError
    if nsError.domain == NSPOSIXErrorDomain
        || nsError.domain == "container.macos.guest-agent.durable-process"
        || nsError.domain == "container.macos.guest-agent.exec"
    {
        guard nsError.code > 0, nsError.code <= Int(Int32.max) else { return nil }
        return Int32(nsError.code)
    }
    if let underlyingError = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
        return structuredPOSIXErrorCode(underlyingError)
    }
    return nil
}

private func readSymbolicLinkTarget(atPath path: String) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = readlink(path, &buffer, buffer.count)
    guard length >= 0 else {
        return nil
    }
    return buffer.withUnsafeBytes { rawBuffer in
        String(decoding: rawBuffer.prefix(Int(length)), as: UTF8.self)
    }
}

private func logAgentStartupContext() {
    let uid = getuid()
    let euid = geteuid()
    let gid = getgid()
    let egid = getegid()
    let pid = getpid()
    let ppid = getppid()
    let stdinTTY = isatty(STDIN_FILENO) == 1
    let stdoutTTY = isatty(STDOUT_FILENO) == 1
    let stderrTTY = isatty(STDERR_FILENO) == 1
    let cwd = FileManager.default.currentDirectoryPath
    let launchLabel = ProcessInfo.processInfo.environment["LAUNCH_JOB_LABEL"] ?? "<nil>"
    let xpcService = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] ?? "<nil>"
    let home = ProcessInfo.processInfo.environment["HOME"] ?? "<nil>"
    let path = ProcessInfo.processInfo.environment["PATH"] ?? "<nil>"
    let tmpdir = ProcessInfo.processInfo.environment["TMPDIR"] ?? "<nil>"
    let consoleOwner = currentConsoleOwner()

    logAgentInfo(
        """
        startup context pid=\(pid) ppid=\(ppid) uid=\(uid)/\(euid) gid=\(gid)/\(egid) \
        tty(stdin/stdout/stderr)=\(stdinTTY)/\(stdoutTTY)/\(stderrTTY) cwd=\(cwd)
        """
    )
    logAgentInfo("startup env LAUNCH_JOB_LABEL=\(launchLabel) XPC_SERVICE_NAME=\(xpcService) HOME=\(home) TMPDIR=\(tmpdir)")
    logAgentInfo("startup env PATH=\(path)")
    logAgentInfo("startup console owner=\(consoleOwner)")
}

private func currentConsoleOwner() -> String {
    var st = stat()
    if stat("/dev/console", &st) != 0 {
        let code = errno
        return "unavailable (\(code): \(String(cString: strerror(code))))"
    }
    let uid = st.st_uid
    let gid = st.st_gid
    if let pw = getpwuid(uid), let name = pw.pointee.pw_name {
        let user = String(cString: name)
        return "\(user) uid=\(uid) gid=\(gid)"
    }
    return "uid=\(uid) gid=\(gid)"
}

private func logAgentError(_ message: String) {
    fputs("container-macos-guest-agent: \(message)\n", stderr)
    fflush(stderr)
}

private func logAgentInfo(_ message: String) {
    fputs("container-macos-guest-agent: \(message)\n", stderr)
    fflush(stderr)
}

extension POSIXError {
    static func fromErrno() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
