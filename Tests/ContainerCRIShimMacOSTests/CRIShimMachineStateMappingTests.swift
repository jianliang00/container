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

import Darwin
import Foundation
import RuntimeMacOSSidecarShared
import Testing

@testable import ContainerCRIShimMacOS

@Suite(.serialized)
struct CRIShimMachineStateMappingTests {
    @Test(arguments: [false, true])
    func nbdAllowlistAndManagedRootsAcceptEitherSystemSpelling(aliasSocket: Bool) throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        let physical = roots.nbdSocket.path
        let alias = String(physical.dropFirst("/private".count))
        let socketPath = aliasSocket ? alias : physical
        var policy = roots.config
        policy.nbdSocketAllowedRoots = [aliasSocket ? roots.nbdRoot.path : String(roots.nbdRoot.path.dropFirst("/private".count))]
        policy.storageRoot = String(roots.storageRoot.path.dropFirst("/private".count))
        policy.controlSocketRoot = String(roots.controlRoot.path.dropFirst("/private".count))
        let annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "alias-test",
            CRIShimMachineStateAnnotation.storageGeneration: "1",
            CRIShimMachineStateAnnotation.blockDevices: "[{\"identifier\":\"root\",\"unixSocket\":\"\(socketPath)\"}]",
        ]
        do {
            _ = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy)
            Issue.record("missing NBD socket was accepted")
        } catch {
            #expect(CRIShimErrorMapper.disposition(for: error).kind == .unavailable)
        }
        do {
            let listener = try MachineStateUnixListener(path: physical, expectedConnections: 1)
            defer { listener.close() }
            let mapping = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy)
            #expect(listener.wait() == .success)
            #expect(mapping.blockDevices.first?.path == physical)
            #expect(mapping.machineState?.storageDirectory == roots.storageRoot.appendingPathComponent("alias-test").path)
            #expect(mapping.machineState?.controlSocketPath == roots.controlRoot.appendingPathComponent("alias-test.sock").path)
        }
        do {
            _ = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy)
            Issue.record("disconnected NBD socket was accepted")
        } catch {
            #expect(CRIShimErrorMapper.disposition(for: error).kind == .unavailable)
        }
    }

    @Test
    func lexicalPathNormalizationDoesNotConsultFilesystem() {
        #expect(criLexicallyNormalizedAbsolutePath("/var/run/container/../nbd/root.sock") == "/var/run/nbd/root.sock")
        #expect(criLexicallyNormalizedAbsolutePath("/private//var/./run/container") == "/private/var/run/container")
        #expect(criLexicallyNormalizedAbsolutePath("../../relative") == nil)
        #expect(criLexicallyNormalizedAbsolutePath("/../../escape") == nil)
        #expect(criLexicallyNormalizedAbsolutePath("/safe\0unsafe") == nil)
    }

    @Test
    func absentOrExplicitlyDisabledAnnotationsPreserveLegacyConfiguration() throws {
        #expect(try makeCRIShimMachineStateMapping(annotations: [:], nodeConfig: nil) == .disabled)
        #expect(
            try makeCRIShimMachineStateMapping(
                annotations: [CRIShimMachineStateAnnotation.enabled: "false"],
                nodeConfig: nil
            ) == .disabled
        )
    }

    @Test
    func mapsStablePersistentPathsAndFullSynchronizationNBDDevices() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        let listener = try MachineStateUnixListener(path: roots.nbdSocket.path, expectedConnections: 1)
        defer { listener.close() }

        let mapping = try makeCRIShimMachineStateMapping(
            annotations: [
                CRIShimMachineStateAnnotation.enabled: "true",
                CRIShimMachineStateAnnotation.persistenceID: "pod-uid-1",
                CRIShimMachineStateAnnotation.storageGeneration: "1",
                CRIShimMachineStateAnnotation.blockDevices: """
                [{"identifier":"root","unixSocket":"\(roots.nbdSocket.path)","exportName":"root-disk","timeoutSeconds":8}]
                """,
            ],
            nodeConfig: roots.config
        )

        #expect(listener.wait() == .success)
        #expect(mapping.machineState?.protocolVersion == 2)
        #expect(mapping.machineState?.persistenceID == "pod-uid-1")
        #expect(mapping.machineState?.restoreStateID == nil)
        #expect(mapping.machineState?.restoreStateGeneration == nil)
        #expect(mapping.machineState?.storageGeneration == 1)
        #expect(mapping.machineState?.storageDirectory == roots.storageRoot.appendingPathComponent("pod-uid-1").path)
        #expect(mapping.machineState?.controlSocketPath == roots.controlRoot.appendingPathComponent("pod-uid-1.sock").path)
        #expect(mapping.blockDevices.map(\.identifier) == ["root"])
        #expect(mapping.blockDevices[0].kind == .nbdUnixSocket)
        #expect(mapping.blockDevices[0].synchronizationMode == .full)
    }

    @Test
    func recreatedSandboxReusesPersistentDirectoryAndStableSocket() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        let annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "stable-pod",
            CRIShimMachineStateAnnotation.storageGeneration: "1",
        ]

        let first = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: roots.config)
        let firstStorage = URL(fileURLWithPath: try #require(first.machineState?.storageDirectory))
        let marker = firstStorage.appendingPathComponent("saved-state-marker")
        try Data("preserved".utf8).write(to: marker)

        let recreated = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: roots.config)
        #expect(recreated.machineState?.storageDirectory == first.machineState?.storageDirectory)
        #expect(recreated.machineState?.controlSocketPath == first.machineState?.controlSocketPath)
        #expect(try Data(contentsOf: marker) == Data("preserved".utf8))
        #expect(try permissions(firstStorage) == 0o700)
        #expect(try permissions(roots.controlRoot) == 0o700)
        #expect(try owner(firstStorage) == geteuid())
        #expect(try owner(roots.controlRoot) == geteuid())
    }

    @Test
    func missingIntermediateDirectoriesArePrivateAndOwnedByRuntimeUser() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        let storageNamespace = roots.root.appendingPathComponent("storage-namespace", isDirectory: true)
        let controlNamespace = roots.root.appendingPathComponent("control-namespace", isDirectory: true)
        let storageRoot = storageNamespace.appendingPathComponent("v1", isDirectory: true)
        let controlRoot = controlNamespace.appendingPathComponent("v1", isDirectory: true)
        let config = MachineStateConfig(
            enabled: true,
            storageRoot: storageRoot.path,
            controlSocketRoot: controlRoot.path,
            runtimeOwnerUID: UInt32(geteuid())
        )

        _ = try makeCRIShimMachineStateMapping(
            annotations: [
                CRIShimMachineStateAnnotation.enabled: "true",
                CRIShimMachineStateAnnotation.persistenceID: "pod-a",
                CRIShimMachineStateAnnotation.storageGeneration: "1",
            ],
            nodeConfig: config
        )

        for directory in [storageNamespace, storageRoot, controlNamespace, controlRoot] {
            #expect(try permissions(directory) == 0o700)
            #expect(try owner(directory) == geteuid())
        }
    }

    @Test(.enabled(if: geteuid() == 0, "Requires distinct CRI and runtime UIDs"), arguments: [false, true])
    func mappingKeepsParentsTrustedForRestart(preexistingPrivateParents: Bool) throws {
        let root = URL(fileURLWithPath: "/private/tmp/cms-owner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o711])
        defer { try? FileManager.default.removeItem(at: root) }
        let storageParent = root.appendingPathComponent("storage", isDirectory: true)
        let controlParent = root.appendingPathComponent("control", isDirectory: true)
        let runtimeUID: UInt32 = 65534
        let policy = MachineStateConfig(
            enabled: true,
            storageRoot: storageParent.appendingPathComponent("v1", isDirectory: true).path,
            controlSocketRoot: controlParent.appendingPathComponent("v1", isDirectory: true).path,
            runtimeOwnerUID: runtimeUID,
            leaseRoot: root.appendingPathComponent("leases/v1", isDirectory: true).path
        )
        if preexistingPrivateParents {
            for parent in [storageParent, controlParent] {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try CRIShimMachineStateDirectories.prepare(policy: policy)
        }
        let mapping = try makeCRIShimMachineStateMapping(
            annotations: [
                CRIShimMachineStateAnnotation.enabled: "true",
                CRIShimMachineStateAnnotation.persistenceID: "retained-workload",
                CRIShimMachineStateAnnotation.storageGeneration: "1",
            ],
            nodeConfig: policy
        )
        for parent in [storageParent, controlParent] {
            #expect(try owner(parent) == 0)
            #expect(try permissions(parent) == 0o711)
        }
        let state = URL(fileURLWithPath: try #require(mapping.machineState?.storageDirectory))
        #expect(try owner(state) == runtimeUID)
        #expect(try permissions(state) == 0o700)
        let marker = state.appendingPathComponent("saved-state-marker")
        try Data("preserved".utf8).write(to: marker)
        try CRIShimMachineStateDirectories.prepare(policy: policy)
        #expect(try Data(contentsOf: marker) == Data("preserved".utf8))
    }

    @Test
    func rejectsInvalidEnablementAndMapsRestoreGenerations() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }

        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(
                annotations: [CRIShimMachineStateAnnotation.enabled: "TRUE"],
                nodeConfig: roots.config
            )
        }
        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(
                annotations: [CRIShimMachineStateAnnotation.persistenceID: "pod-a"],
                nodeConfig: roots.config
            )
        }
        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(
                annotations: [
                    CRIShimMachineStateAnnotation.enabled: "true",
                    CRIShimMachineStateAnnotation.persistenceID: "../escape",
                    CRIShimMachineStateAnnotation.storageGeneration: "1",
                ],
                nodeConfig: roots.config
            )
        }
        let restored = try makeCRIShimMachineStateMapping(
            annotations: [
                CRIShimMachineStateAnnotation.enabled: "true",
                CRIShimMachineStateAnnotation.persistenceID: "pod-a",
                CRIShimMachineStateAnnotation.restoreStateID: "state-a",
                CRIShimMachineStateAnnotation.restoreStateGeneration: "7",
                CRIShimMachineStateAnnotation.restorePairID: String(repeating: "a", count: 64),
                CRIShimMachineStateAnnotation.restoreManifestDigest: String(repeating: "b", count: 64),
                CRIShimMachineStateAnnotation.restoreRequestID: "restore-a",
                CRIShimMachineStateAnnotation.storageGeneration: "8",
            ],
            nodeConfig: roots.config
        )
        #expect(restored.machineState?.restoreStateID == "state-a")
        #expect(restored.machineState?.restoreStateGeneration == 7)
        #expect(restored.machineState?.pairID == String(repeating: "a", count: 64))
        #expect(restored.machineState?.adoptionManifestDigest == String(repeating: "b", count: 64))
        #expect(restored.machineState?.restoreRequestID == "restore-a")
        #expect(restored.machineState?.storageGeneration == 8)

        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(
                annotations: [
                    CRIShimMachineStateAnnotation.enabled: "true",
                    CRIShimMachineStateAnnotation.persistenceID: "pod-a",
                    CRIShimMachineStateAnnotation.restoreStateID: "state-a",
                    CRIShimMachineStateAnnotation.storageGeneration: "8",
                ],
                nodeConfig: roots.config
            )
        }
    }

    @Test
    func rejectsNBDOutsideAllowlistWrongRootOrderAndDisconnectedSocket() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        let outsideSocket = roots.root.appendingPathComponent("outside.sock")
        let outsideListener = try MachineStateUnixListener(path: outsideSocket.path, expectedConnections: 0)
        defer { outsideListener.close() }

        #expect(throws: CRIShimError.self) {
            try mappingWithBlockDevices(
                "[{\"identifier\":\"root\",\"unixSocket\":\"\(outsideSocket.path)\"}]",
                roots: roots
            )
        }
        #expect(throws: CRIShimError.self) {
            try mappingWithBlockDevices(
                "[{\"identifier\":\"data\",\"unixSocket\":\"\(roots.nbdSocket.path)\"}]",
                roots: roots
            )
        }
        #expect(throws: CRIShimError.self) {
            try mappingWithBlockDevices(
                "[{\"identifier\":\"root\",\"unixSocket\":\"\(roots.nbdSocket.path)\"}]",
                roots: roots
            )
        }
        #expect(throws: CRIShimError.self) {
            try mappingWithBlockDevices(
                "[{\"identifier\":\"root\",\"unixSocket\":\"\(roots.nbdSocket.path)\",\"vendor\":\"unsupported\"}]",
                roots: roots
            )
        }
    }

    @Test
    func rejectsSymlinksInPersistentAndNBDPaths() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        let realStorage = roots.root.appendingPathComponent("real-storage", isDirectory: true)
        try FileManager.default.createDirectory(at: realStorage, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: roots.storageRoot, withDestinationURL: realStorage)
        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(
                annotations: [
                    CRIShimMachineStateAnnotation.enabled: "true",
                    CRIShimMachineStateAnnotation.persistenceID: "pod-a",
                    CRIShimMachineStateAnnotation.storageGeneration: "1",
                ],
                nodeConfig: roots.config
            )
        }

        let nbdRoots = try MachineStateTestRoots()
        defer { nbdRoots.remove() }
        let actualSocket = nbdRoots.root.appendingPathComponent("actual.sock")
        let listener = try MachineStateUnixListener(path: actualSocket.path, expectedConnections: 0)
        defer { listener.close() }
        try FileManager.default.createSymbolicLink(at: nbdRoots.nbdSocket, withDestinationURL: actualSocket)
        #expect(throws: CRIShimError.self) {
            try mappingWithBlockDevices(
                "[{\"identifier\":\"root\",\"unixSocket\":\"\(nbdRoots.nbdSocket.path)\"}]",
                roots: nbdRoots
            )
        }

        let intermediateRoots = try MachineStateTestRoots()
        defer { intermediateRoots.remove() }
        let realParent = intermediateRoots.root.appendingPathComponent("real-parent", isDirectory: true)
        let linkedParent = intermediateRoots.root.appendingPathComponent("linked-parent", isDirectory: true)
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: realParent)
        var linkedConfig = intermediateRoots.config
        linkedConfig.storageRoot = linkedParent.appendingPathComponent("state", isDirectory: true).path
        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(
                annotations: [
                    CRIShimMachineStateAnnotation.enabled: "true",
                    CRIShimMachineStateAnnotation.persistenceID: "pod-a",
                    CRIShimMachineStateAnnotation.storageGeneration: "1",
                ],
                nodeConfig: linkedConfig
            )
        }
    }
}

private func mappingWithBlockDevices(
    _ blockDevices: String,
    roots: MachineStateTestRoots
) throws -> CRIShimMachineStateMapping {
    try makeCRIShimMachineStateMapping(
        annotations: [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "pod-a",
            CRIShimMachineStateAnnotation.storageGeneration: "1",
            CRIShimMachineStateAnnotation.blockDevices: blockDevices,
        ],
        nodeConfig: roots.config
    )
}

private struct MachineStateTestRoots {
    let root: URL
    let storageRoot: URL
    let controlRoot: URL
    let nbdRoot: URL
    let nbdSocket: URL

    init() throws {
        let root = URL(fileURLWithPath: "/private/tmp/cms-\(UUID().uuidString)", isDirectory: true)
        let nbdRoot = root.appendingPathComponent("nbd", isDirectory: true)
        self.root = root
        self.storageRoot = root.appendingPathComponent("state", isDirectory: true)
        self.controlRoot = root.appendingPathComponent("control", isDirectory: true)
        self.nbdRoot = nbdRoot
        self.nbdSocket = nbdRoot.appendingPathComponent("root.sock")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: nbdRoot, withIntermediateDirectories: false)
    }

    var config: MachineStateConfig {
        .init(
            enabled: true,
            storageRoot: storageRoot.path,
            controlSocketRoot: controlRoot.path,
            runtimeOwnerUID: UInt32(geteuid()),
            nbdSocketAllowedRoots: [nbdRoot.path],
            leaseRoot: root.appendingPathComponent("leases", isDirectory: true).path
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class MachineStateUnixListener: @unchecked Sendable {
    private let path: String
    private let listenFD: Int32
    private let done = DispatchSemaphore(value: 0)

    init(path: String, expectedConnections: Int) throws {
        self.path = path
        listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(listenFD)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() { buffer[index] = byte }
        }
        let length = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, length)
            }
        }
        guard result == 0, Darwin.listen(listenFD, 4) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(listenFD)
            throw error
        }
        if expectedConnections == 0 {
            done.signal()
        } else {
            Thread.detachNewThread { [listenFD, done] in
                for _ in 0..<expectedConnections {
                    let client = Darwin.accept(listenFD, nil, nil)
                    if client >= 0 { Darwin.close(client) }
                }
                done.signal()
            }
        }
    }

    func wait() -> DispatchTimeoutResult {
        done.wait(timeout: .now() + 2)
    }

    func close() {
        _ = Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
        _ = unlink(path)
    }
}

private func permissions(_ url: URL) throws -> UInt16 {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return UInt16((attributes[.posixPermissions] as? NSNumber)?.uint16Value ?? 0)
}

private func owner(_ url: URL) throws -> uid_t {
    var value = stat()
    guard lstat(url.path, &value) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return value.st_uid
}

extension CRIShimMachineStateMappingTests {
    @Test(arguments: ["local-disk", "native-asif"])
    func localRootWithManagedDataVolume(kind: String) throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        var policy = roots.config
        policy.localDiskEnabled = true
        policy.nativeASIFEnabled = true
        var annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "workload-42",
            CRIShimMachineStateAnnotation.storageGeneration: "1",
            CRIShimMachineStateAnnotation.storageKind: kind,
            CRIShimMachineStateAnnotation.dataMount: "/Users/Shared/workspace",
        ]
        let path = roots.nbdRoot.appendingPathComponent("workload-42-data.sock").path
        let listener = try MachineStateUnixListener(path: path, expectedConnections: 1)
        defer { listener.close() }
        let mapping = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        #expect(listener.wait() == .success)
        #expect(mapping.blockDevices.map(\.identifier) == ["root", "data"])
        #expect(mapping.blockDevices[0].kind == (kind == "native-asif" ? .nativeASIFOverlay : .runtimeDiskImage))
        #expect(mapping.blockDevices[1].path == path)
        #expect(mapping.blockDevices[1].isManagedDataDisk)
        for invalid in ["/etc", "/Users/Shared/..", "/Users/Shared/x/y", "/Users/Shared/"] {
            annotations[CRIShimMachineStateAnnotation.dataMount] = invalid
            #expect(throws: (any Error).self) {
                try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
            }
        }
    }

    @Test
    func localDiskRequiresNodePolicyAndRestoresWithoutNBD() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        var policy = roots.config
        var annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "stable-local",
            CRIShimMachineStateAnnotation.storageGeneration: "1",
            CRIShimMachineStateAnnotation.storageKind: "local-disk",
        ]
        #expect(throws: (any Error).self) { try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy) }
        policy.localDiskEnabled = true
        let initial = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy)
        #expect(initial.blockDevices.isEmpty)
        #expect(initial.machineState?.diskBundleDigest == nil)
        annotations[CRIShimMachineStateAnnotation.storageGeneration] = "2"
        #expect(try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy).machineState?.diskBundleDigest == nil)
        annotations[CRIShimMachineStateAnnotation.diskBundleDigest] = String(repeating: "a", count: 64)
        let restored = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy)
        #expect(restored.blockDevices.isEmpty)
        #expect(restored.machineState?.diskBundleDigest == String(repeating: "a", count: 64))
        annotations[CRIShimMachineStateAnnotation.blockDevices] = "[]"
        #expect(throws: (any Error).self) { try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy) }
    }
}

extension CRIShimMachineStateMappingTests {
    @Test
    func nativeASIFAdmissionRejectsBeforeCreatingStateDirectories() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        var policy = roots.config
        policy.localDiskEnabled = true
        var annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "native-restore",
            CRIShimMachineStateAnnotation.storageGeneration: "2",
            CRIShimMachineStateAnnotation.storageKind: "native-asif",
            CRIShimMachineStateAnnotation.diskBundleDigest: String(repeating: "a", count: 64),
        ]
        // RAW admission never opts a node into native storage.
        #expect(throws: (any Error).self) {
            try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        }
        policy.nativeASIFEnabled = true
        #expect(throws: (any Error).self) {
            try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: false)
        }
        annotations[CRIShimMachineStateAnnotation.diskBundleDigest] = "invalid"
        #expect(throws: (any Error).self) {
            try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        }
        #expect(!FileManager.default.fileExists(atPath: roots.storageRoot.path))
        #expect(!FileManager.default.fileExists(atPath: roots.controlRoot.path))
    }

    @Test
    func nativeASIFRestoreDerivesPathsAndRejectsExternalDevices() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        var policy = roots.config
        policy.localDiskEnabled = true
        policy.nativeASIFEnabled = true
        var annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "native-restore",
            CRIShimMachineStateAnnotation.storageGeneration: "2",
            CRIShimMachineStateAnnotation.storageKind: "native-asif",
            CRIShimMachineStateAnnotation.diskBundleDigest: String(repeating: "a", count: 64),
        ]
        let mapping = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        #expect(mapping.machineState?.protocolVersion == MacOSSidecarProtocolVersion.durableCheckpointAdoption)
        #expect(mapping.machineState?.diskBundleDigest == annotations[CRIShimMachineStateAnnotation.diskBundleDigest])
        #expect(mapping.blockDevices.count == 1)
        let device = try #require(mapping.blockDevices.first)
        #expect(device.kind == .nativeASIFOverlay)
        #expect(device.path == "active.asif")
        #expect(device.nativeBasePath == "base.img")
        #expect(!device.readOnly)
        #expect(device.synchronizationMode == .full)
        var initialAnnotations = annotations
        initialAnnotations.removeValue(forKey: CRIShimMachineStateAnnotation.diskBundleDigest)
        let initial = try makeCRIShimMachineStateMapping(annotations: initialAnnotations, nodeConfig: policy, nativeASIFAvailable: true)
        #expect(initial.machineState?.diskBundleDigest == nil)
        #expect(initial.blockDevices == mapping.blockDevices)
        annotations[CRIShimMachineStateAnnotation.blockDevices] = "[]"
        #expect(throws: (any Error).self) {
            try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        }
        annotations.removeValue(forKey: CRIShimMachineStateAnnotation.blockDevices)
        var warm = annotations
        warm[CRIShimMachineStateAnnotation.restoreStateID] = "saved-state"
        warm[CRIShimMachineStateAnnotation.restoreStateGeneration] = "1"
        warm[CRIShimMachineStateAnnotation.restorePairID] = String(repeating: "b", count: 64)
        warm[CRIShimMachineStateAnnotation.restoreManifestDigest] = String(repeating: "c", count: 64)
        warm[CRIShimMachineStateAnnotation.restoreRequestID] = "restore-request"
        #expect(throws: (any Error).self) {
            try makeCRIShimMachineStateMapping(annotations: warm, nodeConfig: policy, nativeASIFAvailable: true)
        }
        annotations[CRIShimMachineStateAnnotation.diskBundleDigest] = "invalid"
        #expect(throws: (any Error).self) {
            try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        }
    }

    @Test
    func disabledChainAdmissionStillAllowsAuthenticatedColdRestore() throws {
        let roots = try MachineStateTestRoots()
        defer { roots.remove() }
        var policy = roots.config
        policy.localDiskEnabled = true
        policy.nativeASIFEnabled = true
        var annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "chain",
            CRIShimMachineStateAnnotation.storageGeneration: "2",
            CRIShimMachineStateAnnotation.storageKind: "native-asif",
        ]
        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, imageParentCount: 2, nativeASIFAvailable: true)
        }
        policy.nativeASIFChainEnabled = true
        let fresh = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, imageParentCount: 2, nativeASIFAvailable: true)
        #expect(fresh.blockDevices.first?.nativeParentPaths == ["parent-01.asif", "parent-02.asif"])
        policy.nativeASIFChainEnabled = false
        annotations[CRIShimMachineStateAnnotation.diskBundleDigest] = String(repeating: "a", count: 64)
        annotations[CRIShimMachineStateAnnotation.nativeParentCount] = "1"
        let restored = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, imageParentCount: 2, nativeASIFAvailable: true)
        #expect(restored.blockDevices.first?.kind == .nativeASIFChain)
        #expect(restored.blockDevices.first?.nativeParentPaths == ["parent-01.asif"])
        #expect(restored.machineState?.legacyASIFChainAllowed == false)
        policy.nativeASIFChainEnabled = true
        let legacy = try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        #expect(legacy.machineState?.legacyASIFChainAllowed == true)
        annotations[CRIShimMachineStateAnnotation.nativeParentCount] = "4"
        #expect(throws: CRIShimError.self) {
            try makeCRIShimMachineStateMapping(annotations: annotations, nodeConfig: policy, nativeASIFAvailable: true)
        }
    }

    @Test
    func nativeASIFCapabilityRequiresEveryAdmissionCondition() throws {
        var policy = MachineStateConfig(enabled: true, localDiskEnabled: true, nativeASIFEnabled: true)
        #expect(CRIShimNativeASIFCapabilities(policy: policy, hostSupported: true).enabled)
        #expect(!CRIShimNativeASIFCapabilities(policy: policy, hostSupported: false).enabled)
        #expect(!CRIShimNativeASIFCapabilities(policy: nil, hostSupported: true).enabled)
        policy.nativeASIFEnabled = false
        #expect(!CRIShimNativeASIFCapabilities(policy: policy, hostSupported: true).enabled)
        policy.nativeASIFEnabled = true
        policy.localDiskEnabled = false
        #expect(!CRIShimNativeASIFCapabilities(policy: policy, hostSupported: true).enabled)
        policy.localDiskEnabled = true
        policy.enabled = false
        #expect(!CRIShimNativeASIFCapabilities(policy: policy, hostSupported: true).enabled)
        let advertised = CRIShimNativeASIFCapabilities(policy: policy)
        #expect(advertised.initialCreation)
        #expect(!advertised.memoryRestore)
        #expect(advertised.hostSupported == CRIShimNativeASIFCapabilities.hostSupported)
    }
}
