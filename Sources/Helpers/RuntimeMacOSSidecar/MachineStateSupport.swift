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

import ContainerResource
import CryptoKit
import Darwin
import Foundation
import IOKit
import Logging
import RuntimeMacOSSidecarShared
@preconcurrency import Virtualization

struct SidecarRPCError: Error, Sendable {
    let code: String
    let message: String
    let details: String?
    let metadata: [String: String]?

    init(code: String, message: String, details: String? = nil, metadata: [String: String]? = nil) {
        self.code = code
        self.message = message
        self.details = details
        self.metadata = metadata
    }
}

struct MacOSVMLifecycleCoordinator: Sendable {
    enum Operation: String, Sendable {
        case start
        case pause
        case resume
        case save
        case restore
        case stop
    }

    private(set) var state: MacOSVMRuntimeState = .created
    private(set) var activeStateID: String?
    private var inFlight: (operation: Operation, previous: MacOSVMRuntimeState, stateID: String?)?
    private var processStartAdmissions: Set<UUID> = []
    private var filesystemCheckpoint: (id: String, prepared: Bool)?
    private var finishedFilesystemCheckpoint: MacOSFilesystemCheckpointFinishRequest?

    /// Reserve the entire sync/pause/seal interval, including actor suspension points.
    /// A failed prepare remains owned: a lost sync acknowledgement must not be replayed.
    mutating func beginFilesystemCheckpoint(_ request: MacOSFilesystemCheckpointRequest) throws -> Bool {
        guard request.syncRequest.isValid else {
            throw SidecarRPCError(code: "invalidArgument", message: "invalid filesystem checkpoint request")
        }
        if let checkpoint = filesystemCheckpoint {
            try ensureNoOperationInProgress(checkpointID: request.checkpointID)
            guard checkpoint.prepared, state == .paused else {
                throw SidecarRPCError(code: "checkpointUncertain", message: "finish the failed checkpoint before starting a new attempt")
            }
            return false
        }
        guard finishedFilesystemCheckpoint?.checkpointID != request.checkpointID else {
            throw SidecarRPCError(code: "checkpointAlreadyFinished", message: "checkpoint IDs cannot be reused")
        }
        guard state == .running else {
            throw SidecarRPCError(code: "invalidLifecycleState", message: "filesystem checkpoint requires a running VM")
        }
        _ = try begin(.pause)
        filesystemCheckpoint = (request.checkpointID, false)
        return true
    }

    mutating func completeFilesystemCheckpoint(succeeded: Bool, observedFailureState: MacOSVMRuntimeState = .failed) {
        complete(.pause, succeeded: succeeded)
        if !succeeded {
            // A failed VZ pause may mean that the VM stopped, not that it kept running.
            state = observedFailureState
        }
        filesystemCheckpoint?.prepared = succeeded
    }

    func validateFilesystemCheckpointFinish(_ request: MacOSFilesystemCheckpointFinishRequest) throws -> Bool {
        if filesystemCheckpoint == nil {
            guard finishedFilesystemCheckpoint == request else {
                throw SidecarRPCError(code: "checkpointConflict", message: "finish does not own an active checkpoint")
            }
            return false
        }
        try ensureNoOperationInProgress(checkpointID: request.checkpointID)
        return true
    }

    mutating func completeFilesystemCheckpointFinish(_ request: MacOSFilesystemCheckpointFinishRequest) throws {
        guard filesystemCheckpoint?.id == request.checkpointID else {
            if filesystemCheckpoint == nil, finishedFilesystemCheckpoint == request { return }
            throw SidecarRPCError(code: "checkpointConflict", message: "finish completion no longer owns the checkpoint")
        }
        filesystemCheckpoint = nil
        finishedFilesystemCheckpoint = request
    }

    /// Returns false when the requested operation is already satisfied.
    mutating func begin(_ operation: Operation, stateID: String? = nil, checkpointID: String? = nil) throws -> Bool {
        try ensureNoOperationInProgress(checkpointID: checkpointID)
        guard processStartAdmissions.isEmpty else {
            throw SidecarRPCError(
                code: "operationInProgress",
                message: "cannot \(operation.rawValue) VM while a process start is in progress",
                metadata: ["lifecycleState": state.rawValue, "operation": "process.start"]
            )
        }

        let next: MacOSVMRuntimeState
        switch (operation, state) {
        case (.start, .running), (.pause, .paused), (.resume, .running), (.stop, .stopped):
            return false
        case (.restore, .paused) where activeStateID == stateID:
            return false
        case (.start, .created), (.start, .stopped):
            next = .starting
        case (.pause, .running):
            next = .pausing
        case (.resume, .paused):
            next = .resuming
        case (.save, .paused):
            next = .saving
        case (.restore, .created), (.restore, .stopped):
            next = .restoring
        case (.stop, .created):
            state = .stopped
            return false
        case (.stop, .running), (.stop, .paused), (.stop, .failed):
            next = .stopping
        default:
            throw SidecarRPCError(
                code: "invalidLifecycleState",
                message: "cannot \(operation.rawValue) VM while lifecycle state is \(state.rawValue)",
                metadata: ["lifecycleState": state.rawValue, "operation": operation.rawValue]
            )
        }

        inFlight = (operation, state, stateID)
        state = next
        return true
    }

    func ensureNoOperationInProgress(checkpointID: String? = nil) throws {
        if let checkpoint = filesystemCheckpoint, checkpoint.id != checkpointID {
            throw SidecarRPCError(code: "checkpointConflict", message: "filesystem checkpoint owns the VM lifecycle")
        }
        if let inFlight {
            throw SidecarRPCError(
                code: "operationInProgress",
                message: "VM operation \(inFlight.operation.rawValue) is in progress",
                metadata: ["lifecycleState": state.rawValue, "operation": inFlight.operation.rawValue]
            )
        }
    }

    mutating func acquireProcessStartAdmission() throws -> UUID {
        try ensureNoOperationInProgress()
        guard state == .running else {
            throw SidecarRPCError(
                code: "invalidLifecycleState",
                message: "cannot start a process while lifecycle state is \(state.rawValue)",
                metadata: ["lifecycleState": state.rawValue, "operation": "process.start"]
            )
        }
        let token = UUID()
        processStartAdmissions.insert(token)
        return token
    }

    mutating func releaseProcessStartAdmission(_ token: UUID) {
        processStartAdmissions.remove(token)
    }

    func ensureStateCanBeDeleted(_ stateID: String) throws {
        if state == .paused || state == .resuming, activeStateID == stateID {
            throw SidecarRPCError(
                code: "machineStateInUse",
                message: "cannot delete machine state \(stateID) before its restored VM has resumed",
                metadata: ["lifecycleState": state.rawValue, "stateID": stateID]
            )
        }
        if let inFlight,
            inFlight.stateID == stateID,
            inFlight.operation == .save || inFlight.operation == .restore
        {
            throw SidecarRPCError(
                code: "operationInProgress",
                message: "cannot delete machine state \(stateID) while VM operation \(inFlight.operation.rawValue) is in progress",
                metadata: [
                    "lifecycleState": state.rawValue,
                    "operation": inFlight.operation.rawValue,
                    "stateID": stateID,
                ]
            )
        }
    }

    mutating func complete(_ operation: Operation, succeeded: Bool) {
        guard let inFlight, inFlight.operation == operation else {
            state = .failed
            self.inFlight = nil
            return
        }
        defer { self.inFlight = nil }

        guard succeeded else {
            state = inFlight.previous
            return
        }
        switch operation {
        case .start, .resume:
            state = .running
            if operation == .start { activeStateID = nil }
        case .pause, .save:
            state = .paused
        case .restore:
            state = .paused
            activeStateID = inFlight.stateID
        case .stop:
            state = .stopped
            activeStateID = nil
        }
    }

}

struct MacOSMachineStateStore: Sendable {
    struct Reservation: Sendable {
        let directoryURL: URL
        let stateURL: URL
    }

    struct StoredState: Sendable {
        let directoryURL: URL
        let stateURL: URL
        let compatibility: MacOSMachineStateCompatibilityDescription
        let receipt: MacOSMachineStateReceipt?
    }

    private let rootURL: URL
    private let statesURL: URL

    init(runtimeRootURL: URL) {
        rootURL = Self.lexicalDirectoryURL(runtimeRootURL)
        statesURL = rootURL.appendingPathComponent("MachineStates", isDirectory: true)
    }

    func reserve(stateID: String) throws -> Reservation {
        try Self.validateStateID(stateID)
        try validateRuntimeRoot()
        try createPrivateDirectory(statesURL)

        let finalURL = statesURL.appendingPathComponent(stateID, isDirectory: true)
        var finalValue = stat()
        if lstat(finalURL.path, &finalValue) == 0 {
            throw SidecarRPCError(code: "machineStateAlreadyExists", message: "machine state \(stateID) already exists")
        }
        guard errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        try FileManager.default.createDirectory(at: finalURL, withIntermediateDirectories: false)
        guard chmod(finalURL.path, mode_t(S_IRWXU)) == 0 else {
            try? FileManager.default.removeItem(at: finalURL)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Reservation(
            directoryURL: finalURL,
            stateURL: finalURL.appendingPathComponent("machine-state.vzstate")
        )
    }

    func commit(_ reservation: Reservation, compatibility: MacOSMachineStateCompatibilityDescription) throws {
        try requireDirectory(statesURL)
        try requireDirectory(reservation.directoryURL)
        try requireRegularFile(reservation.stateURL)
        guard chmod(reservation.stateURL.path, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        // Virtualization.framework binds a saved machine state to the URL used by
        // saveMachineState. Keep that URL stable and publish the manifest last as
        // the atomic commit marker for readers.
        let manifestURL = reservation.directoryURL.appendingPathComponent("compatibility.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(compatibility).write(to: manifestURL, options: .atomic)
        guard chmod(manifestURL.path, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func commit(
        _ reservation: Reservation,
        compatibility: MacOSMachineStateCompatibilityDescription,
        adoption: MacOSMachineStateAdoptionManifest,
        pair: MacOSMachineStateDurablePair
    ) throws -> MacOSMachineStateReceipt {
        try requireDirectory(statesURL)
        try requireDirectory(reservation.directoryURL)
        try requireRegularFile(reservation.stateURL)
        guard chmod(reservation.stateURL.path, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let compatibilityData = try encoder.encode(compatibility)
        let adoptionData = try encoder.encode(adoption)
        let adoptionDigest = Self.sha256Hex(adoptionData)
        guard adoptionDigest == pair.adoptionManifestDigest else {
            throw SidecarRPCError(
                code: "durablePairMismatch",
                message: "adoption manifest digest does not match the durable pair"
            )
        }
        let expectedPairID = Self.durablePairID(
            persistenceID: pair.persistenceID,
            stateID: pair.stateID,
            diskSnapshotRef: pair.diskSnapshot.snapshotRef,
            sourceStorageGeneration: pair.stateGeneration,
            compatibilityClass: pair.compatibilityClass,
            adoptionManifestDigest: adoptionDigest
        )
        guard expectedPairID == pair.pairID else {
            throw SidecarRPCError(
                code: "durablePairMismatch",
                message: "durable pair id does not match its canonical fields"
            )
        }

        let compatibilityURL = reservation.directoryURL.appendingPathComponent("compatibility.json")
        let adoptionURL = reservation.directoryURL.appendingPathComponent("adoption.json")
        try Self.writePayload(compatibilityData, to: compatibilityURL)
        try Self.writePayload(adoptionData, to: adoptionURL)
        try Self.fsyncFile(reservation.stateURL)
        try Self.fsyncDirectory(reservation.directoryURL)

        let stateAttributes = try FileManager.default.attributesOfItem(atPath: reservation.stateURL.path)
        let stateSizeBytes = (stateAttributes[.size] as? NSNumber)?.uint64Value ?? 0
        guard stateSizeBytes > 0 else {
            throw SidecarRPCError(code: "machineStateIncomplete", message: "saved machine state is empty")
        }
        let receipt = MacOSMachineStateReceipt(
            pair: pair,
            adoption: adoption,
            stateSizeBytes: stateSizeBytes,
            committedAt: Date()
        )
        let manifestURL = reservation.directoryURL.appendingPathComponent("manifest.json")
        try Self.writePayload(try encoder.encode(receipt), to: manifestURL)
        try Self.fsyncDirectory(reservation.directoryURL)
        return receipt
    }

    func abort(_ reservation: Reservation) {
        try? FileManager.default.removeItem(at: reservation.directoryURL)
    }

    func delete(stateID: String) throws -> Bool {
        try Self.validateStateID(stateID)
        try validateRuntimeRoot()
        do {
            try requireDirectory(statesURL)
        } catch let error as POSIXError where error.code == .ENOENT {
            return false
        }

        let directoryURL = statesURL.appendingPathComponent(stateID, isDirectory: true)
        do {
            try requireDirectory(directoryURL)
        } catch let error as POSIXError where error.code == .ENOENT {
            return false
        }
        try Self.rejectSymbolicLinks(below: statesURL, through: directoryURL)
        do {
            try FileManager.default.removeItem(at: directoryURL)
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return false
        }
    }

    func load(stateID: String) throws -> StoredState {
        try Self.validateStateID(stateID)
        try validateRuntimeRoot()
        do {
            try requireDirectory(statesURL)
        } catch let error as POSIXError where error.code == .ENOENT {
            throw SidecarRPCError(code: "machineStateNotFound", message: "machine state \(stateID) does not exist")
        }
        let directoryURL = statesURL.appendingPathComponent(stateID, isDirectory: true)
        do {
            try requireDirectory(directoryURL)
        } catch let error as POSIXError where error.code == .ENOENT {
            throw SidecarRPCError(code: "machineStateNotFound", message: "machine state \(stateID) does not exist")
        }
        let stateURL = directoryURL.appendingPathComponent("machine-state.vzstate")
        let manifestURL = directoryURL.appendingPathComponent("compatibility.json")
        do {
            try requireRegularFile(stateURL)
            try requireRegularFile(manifestURL)
        } catch let error as POSIXError where error.code == .ENOENT {
            throw SidecarRPCError(code: "machineStateIncomplete", message: "machine state \(stateID) is incomplete")
        }
        let compatibility = try JSONDecoder().decode(
            MacOSMachineStateCompatibilityDescription.self,
            from: Data(contentsOf: manifestURL, options: .uncached)
        )
        let receiptURL = directoryURL.appendingPathComponent("manifest.json")
        let receipt: MacOSMachineStateReceipt?
        if FileManager.default.fileExists(atPath: receiptURL.path) {
            let adoptionURL = directoryURL.appendingPathComponent("adoption.json")
            try requireRegularFile(adoptionURL)
            try requireRegularFile(receiptURL)
            let adoptionData = try Data(contentsOf: adoptionURL, options: .uncached)
            let decoded = try JSONDecoder().decode(
                MacOSMachineStateReceipt.self,
                from: Data(contentsOf: receiptURL, options: .uncached)
            )
            let adoption = try JSONDecoder().decode(
                MacOSMachineStateAdoptionManifest.self,
                from: adoptionData
            )
            guard decoded.committed,
                decoded.pair.stateID == stateID,
                decoded.adoption == adoption,
                decoded.pair.adoptionManifestDigest == Self.sha256Hex(adoptionData),
                decoded.pair.pairID
                    == Self.durablePairID(
                        persistenceID: decoded.pair.persistenceID,
                        stateID: decoded.pair.stateID,
                        diskSnapshotRef: decoded.pair.diskSnapshot.snapshotRef,
                        sourceStorageGeneration: decoded.pair.stateGeneration,
                        compatibilityClass: decoded.pair.compatibilityClass,
                        adoptionManifestDigest: decoded.pair.adoptionManifestDigest
                    )
            else {
                throw SidecarRPCError(
                    code: "machineStateIncomplete",
                    message: "machine state \(stateID) has an invalid durable-pair manifest"
                )
            }
            receipt = decoded
        } else {
            receipt = nil
        }
        return StoredState(
            directoryURL: directoryURL,
            stateURL: stateURL,
            compatibility: compatibility,
            receipt: receipt
        )
    }

    func receipt(stateID: String) throws -> MacOSMachineStateReceipt {
        guard let receipt = try load(stateID: stateID).receipt else {
            throw SidecarRPCError(
                code: "machineStateIncomplete",
                message: "machine state \(stateID) has no durable-pair manifest"
            )
        }
        return receipt
    }

    static func durablePairID(
        persistenceID: String,
        stateID: String,
        diskSnapshotRef: String,
        sourceStorageGeneration: UInt64,
        compatibilityClass: String,
        adoptionManifestDigest: String
    ) -> String {
        var data = Data()
        for value in [
            "kross.macos.durable-pair.v1",
            persistenceID,
            stateID,
            diskSnapshotRef,
            String(sourceStorageGeneration),
            compatibilityClass,
            adoptionManifestDigest,
        ] {
            let bytes = Data(value.utf8)
            var length = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(bytes)
        }
        return sha256Hex(data)
    }

    /// Creates the per-binding persistent root without creating any missing
    /// ancestor. The CRI integration owns and protects the parent directory;
    /// the sidecar only owns its binding-specific child.
    static func preparePersistentRoot(at rootURL: URL, effectiveUserID: uid_t = geteuid()) throws {
        guard rootURL.isFileURL, let path = MacOSManagedPath.canonicalPath(rootURL.path), path != "/" else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "machine-state root must be an absolute canonical file path")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let parent = root.deletingLastPathComponent()
        try requirePersistentDirectory(parent, effectiveUserID: effectiveUserID, requirePrivateMode: true)
        try rejectAllSymbolicLinkComponents(through: parent)

        var information = stat()
        if lstat(root.path, &information) != 0 {
            guard errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if mkdir(root.path, mode_t(0o700)) != 0 {
                if errno != EEXIST {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                // A concurrent sidecar may have created the same binding root;
                // validate it below instead of treating EEXIST as success.
            }
        }
        try requirePersistentDirectory(root, effectiveUserID: effectiveUserID, requirePrivateMode: true)
        try rejectAllSymbolicLinkComponents(through: root)
    }

    static func validateStateID(_ value: String) throws {
        guard !value.isEmpty, value.count <= 128 else {
            throw SidecarRPCError(code: "invalidMachineStateID", message: "machine state id must contain 1 to 128 characters")
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard value != ".", value != "..", value.unicodeScalars.allSatisfy(allowed.contains) else {
            throw SidecarRPCError(
                code: "invalidMachineStateID",
                message: "machine state id may contain only letters, digits, dot, underscore, and hyphen"
            )
        }
    }

    private func validateRuntimeRoot() throws {
        guard rootURL.isFileURL, rootURL.path.hasPrefix("/") else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "runtime root must be an absolute file path")
        }
        try Self.rejectSymbolicLinks(below: rootURL, through: rootURL)
        try requireDirectory(rootURL)
    }

    private func createPrivateDirectory(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try requireDirectory(url)
        } else {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        guard chmod(url.path, mode_t(S_IRWXU)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func writePayload(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        guard chmod(url.path, mode_t(S_IRUSR | S_IWUSR)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try fsyncFile(url)
    }

    private static func fsyncFile(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private static func fsyncDirectory(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func requireDirectory(_ url: URL) throws {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard (value.st_mode & S_IFMT) == S_IFDIR else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "expected directory at \(url.path)")
        }
    }

    private func requireRegularFile(_ url: URL) throws {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard (value.st_mode & S_IFMT) == S_IFREG else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "expected regular file at \(url.path)")
        }
    }

    static func rejectSymbolicLinks(below rootURL: URL, through url: URL) throws {
        let root = lexicalDirectoryURL(rootURL)
        let candidate = lexicalDirectoryURL(url)
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path == root.path || candidate.path.hasPrefix(prefix) else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "managed path escapes the runtime root")
        }
        try rejectSymbolicLinksInAbsolutePath(root)
        try rejectSymbolicLinksInAbsolutePath(candidate)
        var rootValue = stat()
        guard lstat(root.path, &rootValue) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        if (rootValue.st_mode & S_IFMT) == S_IFLNK {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "runtime root cannot be a symbolic link")
        }
        var current = root
        for component in candidate.pathComponents.dropFirst(root.pathComponents.count) {
            current.appendPathComponent(component)
            var value = stat()
            if lstat(current.path, &value) != 0 {
                if errno == ENOENT { return }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if (value.st_mode & S_IFMT) == S_IFLNK {
                throw SidecarRPCError(code: "unsafeMachineStatePath", message: "symbolic links are not allowed in managed paths")
            }
        }
    }

    static func rejectSymbolicLinksInAbsolutePath(_ url: URL) throws {
        guard let path = MacOSManagedPath.canonicalPath(url.path) else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "managed path must be canonical with only trusted system aliases")
        }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        for component in URL(fileURLWithPath: path).pathComponents.dropFirst() {
            current.appendPathComponent(component)
            var value = stat()
            if lstat(current.path, &value) != 0 {
                if errno == ENOENT { return }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if value.st_mode & S_IFMT == S_IFLNK {
                throw SidecarRPCError(
                    code: "unsafeMachineStatePath",
                    message: "symbolic links are not allowed in managed paths"
                )
            }
        }
    }

    private static func requirePersistentDirectory(
        _ url: URL,
        effectiveUserID: uid_t,
        requirePrivateMode: Bool
    ) throws {
        var information = stat()
        guard lstat(url.path, &information) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        guard information.st_mode & S_IFMT == S_IFDIR else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "machine-state path is not a directory")
        }
        guard information.st_uid == effectiveUserID else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "machine-state directory has an unexpected owner")
        }
        let unsafeMode: mode_t = requirePrivateMode ? 0o077 : 0o022
        guard information.st_mode & unsafeMode == 0 else {
            throw SidecarRPCError(code: "unsafeMachineStatePath", message: "machine-state directory has unsafe permissions")
        }
    }

    private static func rejectAllSymbolicLinkComponents(through url: URL) throws {
        var current = "/"
        for component in NSString(string: url.path).pathComponents where component != "/" {
            current = URL(fileURLWithPath: current, isDirectory: true).appendingPathComponent(component).path
            var information = stat()
            guard lstat(current, &information) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
            }
            guard information.st_mode & S_IFMT != S_IFLNK else {
                throw SidecarRPCError(code: "unsafeMachineStatePath", message: "machine-state paths cannot use symbolic links")
            }
        }
    }

    private static func lexicalDirectoryURL(_ url: URL) -> URL {
        let path = MacOSManagedPath.canonicalPath(url.path) ?? url.path
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}

enum MacOSMachineStateCompatibility {
    static func compare(
        saved: MacOSMachineStateCompatibilityDescription,
        current: MacOSMachineStateCompatibilityDescription
    ) -> [MacOSMachineStateUnsupportedReason] {
        var reasons: [MacOSMachineStateUnsupportedReason] = []
        if saved.schemaVersion != current.schemaVersion {
            reasons.append(.init(code: "schemaVersionMismatch", message: "compatibility schema version differs"))
        }
        if saved.runtimeProtocolVersion != current.runtimeProtocolVersion {
            reasons.append(.init(code: "runtimeProtocolVersionMismatch", message: "runtime protocol version differs"))
        }
        if saved.hostIdentifier != current.hostIdentifier {
            reasons.append(.init(code: "differentPhysicalHost", message: "machine state is bound to a different physical Mac"))
        }
        if saved.hostModel != current.hostModel {
            reasons.append(.init(code: "hostModelMismatch", message: "Mac model differs"))
        }
        if saved.hostBuild != current.hostBuild {
            reasons.append(.init(code: "hostBuildMismatch", message: "host macOS build differs"))
        }
        if saved.hardwareModelFingerprint != current.hardwareModelFingerprint {
            reasons.append(.init(code: "hardwareModelMismatch", message: "VM hardware model differs", configurationComponent: "platform.hardwareModel"))
        }
        if saved.machineIdentifierFingerprint != current.machineIdentifierFingerprint {
            reasons.append(.init(code: "machineIdentifierMismatch", message: "VM machine identifier differs", configurationComponent: "platform.machineIdentifier"))
        }
        // A restore attaches a new writable clone, so its storage generation
        // differs from the generation captured in the saved manifest. The
        // selected saved generation is validated separately before restore.
        if saved.configuration.fingerprint != current.configuration.fingerprint {
            reasons.append(.init(code: "configurationMismatch", message: "VM configuration differs", configurationComponent: "virtualMachineConfiguration"))
        }
        return reasons
    }
}

enum MacOSMachineStateStorageGeneration {
    static func validateIdempotentSave(
        saved: MacOSMachineStateCompatibilityDescription,
        current: MacOSMachineStateCompatibilityDescription
    ) throws {
        if saved.storageGeneration == nil, current.storageGeneration == nil {
            return
        }
        guard let savedGeneration = saved.storageGeneration,
            savedGeneration > 0,
            savedGeneration == current.storageGeneration
        else {
            throw SidecarRPCError(
                code: "machineStateStorageGenerationMismatch",
                message: "existing machine state was saved against a different writable disk generation"
            )
        }
    }

    static func validateRestore(
        saved: MacOSMachineStateCompatibilityDescription,
        selectedSavedGeneration: UInt64?
    ) throws {
        if saved.storageGeneration == nil, selectedSavedGeneration == nil {
            return
        }
        guard let selectedSavedGeneration,
            selectedSavedGeneration > 0,
            saved.storageGeneration == selectedSavedGeneration
        else {
            throw SidecarRPCError(
                code: "machineStateStorageGenerationMismatch",
                message: "machine state does not match the selected saved disk generation"
            )
        }
    }
}

enum MacOSHostIdentity {
    static func value(forSysctl name: String) throws -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let content = bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: content, as: UTF8.self)
    }

    static func hardwareUUID() throws -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != IO_OBJECT_NULL else {
            throw SidecarRPCError(code: "hostIdentityUnavailable", message: "IOPlatformExpertDevice is unavailable")
        }
        defer { IOObjectRelease(service) }
        guard
            let property = IORegistryEntryCreateCFProperty(
                service,
                "IOPlatformUUID" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String,
            !property.isEmpty
        else {
            throw SidecarRPCError(code: "hostIdentityUnavailable", message: "IOPlatformUUID is unavailable")
        }
        return property
    }
}

func sha256Fingerprint(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

enum MacOSCompatibilityDescriptionBuilder {
    private struct FingerprintInput: Codable {
        let cpuCount: Int
        let memorySize: UInt64
        let networkBackend: String
        let networkDeviceMACAddresses: [String]
        let blockDevices: [ContainerConfiguration.MacOSGuestOptions.BlockDevice]
        let mounts: [Filesystem]
        let guiEnabled: Bool
        let agentPort: UInt32
    }

    static func make(
        containerConfig: ContainerConfiguration,
        hardwareModelData: Data,
        machineIdentifierData: Data,
        networkDeviceMACAddresses: [String],
        storageDescriptions: [MacOSMachineStateStorageDescription]
    ) throws -> MacOSMachineStateCompatibilityDescription {
        let resources = try MacOSVirtualMachineResources(
            cpus: containerConfig.resources.cpus, memoryInBytes: containerConfig.resources.memoryInBytes)
        let cpuCount = resources.cpus
        let memorySize = resources.memoryInBytes
        let options = containerConfig.macosGuest
        let input = FingerprintInput(
            cpuCount: cpuCount,
            memorySize: memorySize,
            networkBackend: (options?.networkBackend ?? .virtualizationNAT).rawValue,
            networkDeviceMACAddresses: networkDeviceMACAddresses,
            blockDevices: options?.blockDevices ?? [],
            mounts: containerConfig.mounts,
            guiEnabled: options?.guiEnabled ?? false,
            agentPort: options?.agentPort ?? 27_000
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let configurationFingerprint = sha256Fingerprint(try encoder.encode(input))
        let directoryShareCount = try MacOSGuestMountMapping.hostPathShares(from: containerConfig.mounts).count
        return .init(
            createdAt: Date(),
            hostBuild: try MacOSHostIdentity.value(forSysctl: "kern.osversion"),
            hostModel: try MacOSHostIdentity.value(forSysctl: "hw.model"),
            hostIdentifier: try MacOSHostIdentity.hardwareUUID(),
            hardwareModelFingerprint: sha256Fingerprint(hardwareModelData),
            machineIdentifierFingerprint: sha256Fingerprint(machineIdentifierData),
            storageGeneration: options?.machineState?.storageGeneration,
            configuration: .init(
                cpuCount: cpuCount,
                memorySize: memorySize,
                bootLoader: "macOS",
                networkBackend: input.networkBackend,
                networkDeviceMACAddresses: input.networkDeviceMACAddresses,
                storageDevices: storageDescriptions,
                directoryShareCount: directoryShareCount,
                hasGraphics: true,
                hasVirtioSocket: true,
                fingerprint: configurationFingerprint
            )
        )
    }
}

final class MacOSNBDConnectionObserver: NSObject, VZNetworkBlockDeviceStorageDeviceAttachmentDelegate, @unchecked Sendable {
    private let identifier: String
    private let readOnly: Bool
    private let synchronizationMode: String
    private let log: Logger
    private let lock = NSLock()
    private var connectionCount = 0
    private var terminalError: String?

    init(
        identifier: String,
        readOnly: Bool = false,
        synchronizationMode: String = "full",
        log: Logger
    ) {
        self.identifier = identifier
        self.readOnly = readOnly
        self.synchronizationMode = synchronizationMode
        self.log = log
    }

    func attachmentWasConnected(_ attachment: VZNetworkBlockDeviceStorageDeviceAttachment) {
        lock.lock()
        connectionCount += 1
        terminalError = nil
        let count = connectionCount
        lock.unlock()
        log.info(
            count == 1 ? "NBD attachment connected" : "NBD attachment reconnected",
            metadata: ["identifier": "\(identifier)", "connection_count": "\(count)"]
        )
    }

    func attachment(_ attachment: VZNetworkBlockDeviceStorageDeviceAttachment, didEncounterError error: any Error) {
        lock.lock()
        terminalError = String(describing: error)
        lock.unlock()
        log.error("NBD attachment entered terminal error state", metadata: ["identifier": "\(identifier)", "error": "\(error)"])
    }

    func snapshot() -> (connectionCount: Int, terminalError: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (connectionCount, terminalError)
    }

    func status() -> MacOSStorageAttachmentStatus {
        let snapshot = snapshot()
        return .init(
            identifier: identifier,
            readOnly: readOnly,
            synchronizationMode: synchronizationMode,
            connectionCount: snapshot.connectionCount,
            terminalError: snapshot.terminalError
        )
    }
}

struct MacOSBlockDeviceBuildResult {
    let devices: [VZStorageDeviceConfiguration]
    let descriptions: [MacOSMachineStateStorageDescription]
    let observers: [MacOSNBDConnectionObserver]
}

enum MacOSBlockDeviceBuilder {
    static func validateMachineStateSupport(options: ContainerConfiguration.MacOSGuestOptions?) throws {
        guard options?.blockDevices.contains(where: { $0.kind.isNativeASIF }) != true else {
            throw SidecarRPCError(code: "nativeMachineStateUnsupported", message: "native ASIF supports cold disk checkpoints only")
        }
    }

    static func validateConfiguration(
        rootURL: URL,
        options: ContainerConfiguration.MacOSGuestOptions?
    ) throws {
        var identifiers = Set<String>()
        for device in options?.blockDevices ?? [] {
            guard !device.identifier.isEmpty, identifiers.insert(device.identifier).inserted else {
                throw SidecarRPCError(code: "invalidStorageConfiguration", message: "block device identifiers must be non-empty and unique")
            }
            if !device.kind.isNativeASIF, device.nativeBasePath != nil || device.nativeParentPaths != nil {
                throw SidecarRPCError(code: "invalidStorageConfiguration", message: "nativeBasePath requires a native ASIF device")
            }
            switch device.kind {
            case .nativeASIFOverlay, .nativeASIFChain:
                let disks = options?.blockDevices ?? []
                guard disks.first == device, disks.count == 1 || (disks.count == 2 && disks[1].isManagedDataDisk) else {
                    throw SidecarRPCError(code: "invalidStorageConfiguration", message: "native ASIF only supports one additional managed data disk")
                }
                if let state = options?.machineState {
                    guard state.restoreStateID == nil, state.restoreStateGeneration == nil,
                        state.pairID == nil, state.adoptionManifestDigest == nil, state.restoreRequestID == nil
                    else {
                        throw SidecarRPCError(code: "invalidStorageConfiguration", message: "native ASIF supports persistent cold lifecycle, not machine-state restore")
                    }
                }
                _ = try nativeASIFPaths(rootURL: rootURL, device: device)
            case .runtimeDiskImage:
                _ = try managedDiskURL(rootURL: rootURL, relativePath: device.path)
            case .nbdUnixSocket:
                guard device.timeoutSeconds.isFinite, (0.1...300).contains(device.timeoutSeconds) else {
                    throw SidecarRPCError(code: "invalidStorageConfiguration", message: "NBD timeout must be between 0.1 and 300 seconds")
                }
                try waitForUnixSocket(path: device.path, timeoutSeconds: device.timeoutSeconds)
            }
        }
    }

    static func build(
        rootURL: URL,
        options: ContainerConfiguration.MacOSGuestOptions?,
        log: Logger
    ) throws -> MacOSBlockDeviceBuildResult {
        let configured = options?.blockDevices ?? []
        try validateConfiguration(rootURL: rootURL, options: options)
        if configured.isEmpty {
            let diskURL = rootURL.appendingPathComponent("Disk.img")
            let attachment = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
            return .init(
                devices: [VZVirtioBlockDeviceConfiguration(attachment: attachment)],
                descriptions: [.init(kind: "runtimeDiskImage", identifier: "Disk.img", readOnly: false)],
                observers: []
            )
        }

        var devices: [VZStorageDeviceConfiguration] = []
        var descriptions: [MacOSMachineStateStorageDescription] = []
        var observers: [MacOSNBDConnectionObserver] = []
        for device in configured {
            switch device.kind {
            case .nativeASIFOverlay, .nativeASIFChain:
                let attachment = try nativeASIFAttachment(rootURL: rootURL, device: device)
                devices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
                descriptions.append(.init(kind: device.kind.rawValue, identifier: device.identifier, readOnly: false))
            case .runtimeDiskImage:
                let url = try managedDiskURL(rootURL: rootURL, relativePath: device.path)
                let attachment = try VZDiskImageStorageDeviceAttachment(url: url, readOnly: device.readOnly)
                devices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
                descriptions.append(.init(kind: device.kind.rawValue, identifier: device.identifier, readOnly: device.readOnly))
            case .nbdUnixSocket:
                let url = try makeNBDURL(socketPath: device.path, exportName: device.exportName)
                try VZNetworkBlockDeviceStorageDeviceAttachment.validate(url)
                let synchronizationMode: VZDiskSynchronizationMode =
                    device.synchronizationMode == .full ? .full : .none
                let attachment = try VZNetworkBlockDeviceStorageDeviceAttachment(
                    url: url,
                    timeout: device.timeoutSeconds,
                    isForcedReadOnly: device.readOnly,
                    synchronizationMode: synchronizationMode
                )
                let observer = MacOSNBDConnectionObserver(
                    identifier: device.identifier,
                    readOnly: device.readOnly,
                    synchronizationMode: device.synchronizationMode.rawValue,
                    log: log
                )
                attachment.delegate = observer
                observers.append(observer)
                devices.append(VZVirtioBlockDeviceConfiguration(attachment: attachment))
                descriptions.append(
                    .init(
                        kind: device.kind.rawValue,
                        identifier: device.identifier,
                        readOnly: device.readOnly,
                        synchronizationMode: device.synchronizationMode.rawValue
                    )
                )
            }
        }
        return .init(devices: devices, descriptions: descriptions, observers: observers)
    }

    static func managedDiskURL(rootURL: URL, relativePath: String) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "runtime disk image path must be relative")
        }
        guard let rootPath = MacOSManagedPath.canonicalPath(rootURL.path),
            let candidatePath = MacOSManagedPath.lexicallyNormalizedAbsolutePath(rootPath + "/" + relativePath)
        else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "runtime disk image path must be canonical")
        }
        let root = URL(fileURLWithPath: rootPath)
        let candidate = URL(fileURLWithPath: candidatePath)
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path.hasPrefix(prefix) else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "runtime disk image path escapes the runtime directory")
        }
        try MacOSMachineStateStore.rejectSymbolicLinks(below: root, through: candidate)
        return candidate
    }

    static func makeNBDURL(socketPath: String, exportName: String?) throws -> URL {
        guard let physicalPath = MacOSManagedPath.canonicalPath(socketPath) else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "NBD Unix socket path must be absolute and canonical")
        }
        var components = URLComponents()
        components.scheme = "nbd+unix"
        components.path = "/" + (exportName ?? "")
        components.queryItems = [URLQueryItem(name: "socket", value: physicalPath)]
        guard let url = components.url else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "failed to construct NBD Unix socket URL")
        }
        return url
    }

    static func validateUnixSocket(path: String) throws {
        guard let physicalPath = MacOSManagedPath.canonicalPath(path) else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "NBD Unix socket path must be absolute and canonical")
        }
        do {
            try MacOSMachineStateStore.rejectSymbolicLinksInAbsolutePath(URL(fileURLWithPath: physicalPath))
        } catch {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "NBD socket path is unsafe", details: String(describing: error))
        }
        var value = stat()
        guard lstat(physicalPath, &value) == 0 else {
            throw SidecarRPCError(code: "storageUnavailable", message: "NBD Unix socket does not exist", details: path)
        }
        guard (value.st_mode & S_IFMT) == S_IFSOCK else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "NBD path is not a Unix socket", details: path)
        }
    }

    /// A scheduled Pod can reach the runtime before the node-local storage
    /// controller has finished publishing its Unix socket. Bound the startup
    /// wait by the attachment timeout so this race remains recoverable without
    /// allowing an unavailable root disk to block VM creation indefinitely.
    static func waitForUnixSocket(path: String, timeoutSeconds: Double) throws {
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeoutSeconds * 1_000_000_000)
        var lastUnavailableError: SidecarRPCError?
        while true {
            do {
                try validateUnixSocket(path: path)
                try probeUnixSocket(path: path)
                return
            } catch let error as SidecarRPCError where error.code == "storageUnavailable" {
                lastUnavailableError = error
            }

            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else {
                throw lastUnavailableError
                    ?? SidecarRPCError(code: "storageUnavailable", message: "NBD Unix socket did not become ready")
            }
            let remainingSeconds = Double(deadline - now) / 1_000_000_000
            Thread.sleep(forTimeInterval: min(0.05, remainingSeconds))
        }
    }

    static func probeUnixSocket(path: String) throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw SidecarRPCError(code: "invalidStorageConfiguration", message: "NBD Unix socket path is too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.initializeMemory(as: CChar.self, repeating: 0)
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, length)
            }
        }
        guard result == 0 else {
            throw SidecarRPCError(
                code: "storageUnavailable",
                message: "failed to connect to NBD Unix socket",
                details: String(cString: strerror(errno))
            )
        }
    }
}
