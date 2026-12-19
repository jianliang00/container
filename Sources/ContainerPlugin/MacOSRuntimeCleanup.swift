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

import ContainerizationError
import Darwin
import Foundation

/// Reclaims the launchd instances and VM files belonging to one stateless
/// macOS sandbox. The bundle is the durable retry record and must outlive this
/// operation.
public struct MacOSRuntimeCleanup {
    public static let pendingFilename = "runtime-cleanup-pending"
    private static let pendingLockFilename = ".runtime-cleanup.lock"

    struct ProcessIdentity: Codable, Equatable {
        let pid: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private struct PendingProcess: Codable, Equatable {
        let label: String
        let identity: ProcessIdentity
    }

    enum Command: String {
        case launchctl = "/bin/launchctl"
        case fileScan = "/usr/sbin/lsof"
    }

    struct CommandResult {
        var status: Int32
        var output: String
        var error: String = ""
    }

    var run: (Command, [String]) throws -> CommandResult = Self.runCommand
    var processIdentity: (Int32) throws -> ProcessIdentity? = Self.inspectProcessIdentity
    var sleep: () -> Void = { Thread.sleep(forTimeInterval: 0.1) }
    var attempts = 50

    public init() {}

    public static func markPending(root: URL) throws {
        try withPendingLock(root: root) {
            if !isPending(root: root) {
                try Data().write(to: root.appendingPathComponent(pendingFilename), options: .atomic)
            }
        }
    }

    public static func isPending(root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(pendingFilename).path)
    }

    public static func clearPending(root: URL) throws {
        guard isPending(root: root) else { return }
        try withPendingLock(root: root) {
            do {
                try FileManager.default.removeItem(at: root.appendingPathComponent(pendingFilename))
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            }
        }
    }

    private static func withPendingLock<Value>(root: URL, _ body: () throws -> Value) throws -> Value {
        let path = root.appendingPathComponent(pendingLockFilename).path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        return try body()
    }

    private static func readProcesses(root: URL) throws -> [PendingProcess] {
        do {
            let data = try Data(contentsOf: root.appendingPathComponent(pendingFilename))
            return data.isEmpty ? [] : try JSONDecoder().decode([PendingProcess].self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private static func recordProcess(_ process: PendingProcess, root: URL) throws {
        try withPendingLock(root: root) {
            var processes = try readProcesses(root: root)
            guard !processes.contains(process) else { return }
            processes.append(process)
            try JSONEncoder().encode(processes).write(
                to: root.appendingPathComponent(pendingFilename), options: .atomic
            )
        }
    }

    private static func inspectProcessIdentity(_ pid: Int32) throws -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            if kill(pid, 0) != 0, errno == ESRCH { return nil }
            throw ContainerizationError(.internalError, message: "cannot inspect process identity for PID \(pid)")
        }
        return .init(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }

    /// Run bounded host probes off the runtime/API actor so inventory requests
    /// for other sandboxes remain responsive while cleanup is pending.
    public static func stop(
        id: String,
        root: URL,
        parentLabel: String? = nil,
        sidecarLabel: String
    ) async throws {
        try await Task.detached {
            try Self().stop(
                id: id,
                root: root,
                parentLabel: parentLabel,
                sidecarLabel: sidecarLabel
            )
        }.value
    }

    public static func confirmStopped(
        id: String,
        root: URL,
        parentLabel: String,
        sidecarLabel: String
    ) async throws {
        try await Task.detached {
            try Self().confirmStopped(
                id: id,
                root: root,
                parentLabel: parentLabel,
                sidecarLabel: sidecarLabel
            )
        }.value
    }

    func stop(
        id: String,
        root: URL,
        parentLabel: String? = nil,
        sidecarLabel: String
    ) throws {
        try validate(id: id, root: root)
        try Self.markPending(root: root)
        // Stop the parent first so it cannot bootstrap a replacement sidecar.
        let labels = [parentLabel, sidecarLabel].compactMap { $0 }
        for label in labels {
            try removeService(label: label, root: root)
        }
        let deadline = Date().addingTimeInterval(10)
        for _ in 0..<attempts {
            guard Date() < deadline else { break }
            if try recordedProcessesHaveExited(root: root), try !hasOpenVMFiles(root: root),
                try labels.allSatisfy({ try servicePID(label: $0) == nil })
            {
                return
            }
            sleep()
        }
        throw ContainerizationError(
            .timeout,
            message: "sandbox processes or VM files remain for \(id); retaining cleanup state"
        )
    }

    /// Read-only check used before returning NotFound for missing API metadata.
    func confirmStopped(
        id: String,
        root: URL,
        parentLabel: String,
        sidecarLabel: String
    ) throws {
        try validate(id: id, root: root)
        guard try serviceHasExited(label: parentLabel),
            try serviceHasExited(label: sidecarLabel),
            try recordedProcessesHaveExited(root: root),
            try !hasOpenVMFiles(root: root)
        else {
            throw ContainerizationError(
                .invalidState,
                message: "sandbox \(id) still has runtime resources; retaining metadata"
            )
        }
    }

    public func serviceHasExited(label: String) throws -> Bool {
        guard let pid = try servicePID(label: label), pid != 0 else { return true }
        return try processIdentity(pid) == nil
    }

    private func recordedProcessesHaveExited(root: URL, label: String? = nil) throws -> Bool {
        for process in try Self.readProcesses(root: root) where label == nil || label == process.label {
            if try processIdentity(process.identity.pid) == process.identity { return false }
        }
        return true
    }

    private func validate(id: String, root: URL) throws {
        guard !id.isEmpty, id != ".", id != "..",
            id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }),
            root.lastPathComponent == id
        else {
            throw ContainerizationError(
                .invalidArgument,
                message: "invalid sandbox cleanup identity"
            )
        }
    }

    private func servicePID(label: String) throws -> Int32? {
        let result = try run(.launchctl, ["print", label])
        if result.status == 0 {
            for line in result.output.split(separator: "\n") {
                let fields = line.split(whereSeparator: { $0.isWhitespace })
                if fields.count == 3,
                    fields[0] == "pid",
                    fields[1] == "=",
                    let pid = Int32(fields[2]),
                    pid > 0
                {
                    return pid
                }
            }
            if result.output.split(separator: "\n").contains(where: {
                $0.trimmingCharacters(in: .whitespaces) == "state = not running"
            }) {
                return 0
            }
            throw ContainerizationError(
                .internalError,
                message: "launchd did not report a recognized process state for \(label)"
            )
        }
        if result.status == 113 || result.status == 3,
            result.error.contains("Could not find service")
                || result.error.contains("No such process")
        {
            return nil
        }
        throw ContainerizationError(
            .internalError,
            message: "cannot inspect launchd service \(label): \(result.error)"
        )
    }

    private func removeService(label: String, root: URL) throws {
        var bootout: CommandResult?
        if let pid = try servicePID(label: label) {
            // Preserve ownership before bootout can remove the job and its PID.
            if pid > 0, let identity = try processIdentity(pid) {
                try Self.recordProcess(.init(label: label, identity: identity), root: root)
            }
            if let currentPID = try servicePID(label: label) {
                // A graceful quit can leave the same job registered without a
                // process. Keep the original exit proof and reject a replacement.
                guard currentPID == pid || currentPID == 0 else {
                    throw ContainerizationError(.invalidState, message: "launchd service changed before removing \(label)")
                }
                bootout = try run(.launchctl, ["bootout", label])
            }
        }
        // A failed bootout can race a successful stop by another caller.
        // Success still requires independent absence and process-exit proof.
        let deadline = Date().addingTimeInterval(10)
        for _ in 0..<attempts {
            guard Date() < deadline else { break }
            if try servicePID(label: label) == nil, try recordedProcessesHaveExited(root: root, label: label) {
                return
            }
            sleep()
        }
        throw ContainerizationError(
            .timeout,
            message:
                "launchd service \(label) or its recorded process has not exited (bootout status \(bootout?.status.description ?? "not attempted"))"
        )
    }

    private func hasOpenVMFiles(root: URL) throws -> Bool {
        // Enumerate names instead of querying an inode so open, unlinked files
        // remain visible. Never signal processes found by this read-only scan.
        // Darwin supplies vnode paths through libproc. Skip blocking mount
        // lookups (-b), but keep mapped files even after the last fd closes.
        let result = try run(.fileScan, ["-b", "-nP", "-w", "-Fn", "-u", String(getuid())])
        guard result.status == 0, result.error.isEmpty else {
            throw ContainerizationError(
                .internalError,
                message: "cannot confirm VM file closure: \(result.error)"
            )
        }
        let roots = Set([root.standardizedFileURL.path, Self.canonicalPath(root)])
        return result.output.split(separator: "\n").contains { line in
            guard line.first == "n" else { return false }
            let name = line.dropFirst()
            let deletedSuffix = " (deleted)"
            let path = name.hasSuffix(deletedSuffix) ? name.dropLast(deletedSuffix.count) : name
            guard roots.contains(where: { path.hasPrefix($0 + "/") }) else { return false }
            return path.hasSuffix("/AuxiliaryStorage") || path.hasSuffix(".img") || path.hasSuffix(".asif")
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        var ancestor = url.standardizedFileURL
        var suffix: [String] = []
        while true {
            if let resolved = realpath(ancestor.path, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + suffix.reversed())
                    .joined(separator: "/")
            }
            guard ancestor.path != "/" else {
                return url.standardizedFileURL.path
            }
            suffix.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
    }

    // A throttled scanner can spend most of its wall time waiting for CPU.
    // Sample only slow scans. Grant another interval only if the same scan
    // is still making system calls. A counter is never proof of file closure.
    struct FileScanWait {
        private var nextCheck: Duration = .seconds(2)
        private var previousCalls: Int32?

        mutating func shouldWait(elapsed: Duration, systemCalls: () -> Int32?) -> Bool {
            guard elapsed >= nextCheck else { return true }
            guard elapsed < .seconds(15) else { return false }

            if nextCheck == .seconds(2) {
                guard elapsed < .seconds(5) else { return false }
                previousCalls = systemCalls()
                nextCheck = .seconds(5)
            } else {
                guard let previousCalls, let current = systemCalls(), current > previousCalls else { return false }
                self.previousCalls = current
                nextCheck += .seconds(5)
            }
            return elapsed < nextCheck
        }
    }

    private static func systemCalls(pid: Int32) -> Int32? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        return info.pti_syscalls_unix
    }

    private static func runCommand(
        _ command: Command,
        _ arguments: [String]
    ) throws -> CommandResult {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let outURL = directory.appendingPathComponent("stdout")
        let errURL = directory.appendingPathComponent("stderr")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: outURL)
        let err = try FileHandle(forWritingTo: errURL)
        defer {
            try? out.close()
            try? err.close()
        }
        let process = Process()
        if command == .fileScan {
            // Darwin lsof calls close() up to its descriptor limit at startup.
            // Limit only the scanner, never the runtime or the processes it
            // inspects. If the limit cannot be changed, still run the scan.
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            let scan = #"ulimit -n 1024 2>/dev/null || true; exec "$@""#
            process.arguments = ["-c", scan, "lsof", command.rawValue] + arguments
        } else {
            process.executableURL = URL(fileURLWithPath: command.rawValue)
            process.arguments = arguments
        }
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let clock = ContinuousClock()
        let start = clock.now
        var scan = FileScanWait()
        while process.isRunning {
            let elapsed = start.duration(to: clock.now)
            if command == .fileScan {
                guard scan.shouldWait(elapsed: elapsed, systemCalls: { Self.systemCalls(pid: process.processIdentifier) }) else { break }
            } else if elapsed >= .seconds(5) {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            throw ContainerizationError(
                .timeout,
                message: "timed out executing \(command.rawValue)"
            )
        }
        process.waitUntilExit()
        return CommandResult(
            status: process.terminationStatus,
            output: String(decoding: try Data(contentsOf: outURL), as: UTF8.self),
            error: String(decoding: try Data(contentsOf: errURL), as: UTF8.self)
        )
    }
}
