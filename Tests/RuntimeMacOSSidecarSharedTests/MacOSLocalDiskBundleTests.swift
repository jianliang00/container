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

import CryptoKit
import Darwin
import Foundation
import Testing

@testable import RuntimeMacOSSidecarShared

struct MacOSLocalDiskBundleTests {
    @Test
    func coldImportClonesAllPlatformFilesAndSurvivesStagingGC() async throws {
        let f = try Fixture()
        defer { f.remove() }
        try await f.install()
        for name in MacOSLocalDiskBundle.fileNames {
            #expect(try Data(contentsOf: f.destination.appendingPathComponent(name)) == Data(name.utf8))
        }
        for name in ["MachineIdentifier.bin", "AuxiliaryStorage"] {
            #expect(try Data(contentsOf: f.identity.appendingPathComponent(name)) == Data(name.utf8))
        }
        try Data("guest-modification".utf8).write(to: f.destination.appendingPathComponent("Disk.img"))
        try Data("live-firmware".utf8).write(to: f.identity.appendingPathComponent("AuxiliaryStorage"))
        #expect(try Data(contentsOf: f.source.appendingPathComponent("Disk.img")) == Data("Disk.img".utf8))
        try FileManager.default.removeItem(at: f.source)
        try await f.install()
        #expect(try Data(contentsOf: f.destination.appendingPathComponent("Disk.img")) == Data("guest-modification".utf8))
        #expect(try Data(contentsOf: f.identity.appendingPathComponent("AuxiliaryStorage")) == Data("live-firmware".utf8))
    }

    @Test(arguments: [false, true])
    func restoresFirmwareForMatchingIdentityIncludingPendingRetry(retry: Bool) async throws {
        let f = try Fixture()
        defer { f.remove() }
        try FileManager.default.createDirectory(at: f.identity, withIntermediateDirectories: false)
        try Data("MachineIdentifier.bin".utf8).write(to: f.identity.appendingPathComponent("MachineIdentifier.bin"))
        try Data("stale-firmware".utf8).write(to: f.identity.appendingPathComponent("AuxiliaryStorage"))
        if retry {
            try Data(f.digest.utf8).write(to: f.destination.appendingPathComponent("disk-bundle-importing"))
            // A crash can leave a subset of the runtime files installed.
            try FileManager.default.copyItem(at: f.source.appendingPathComponent("Disk.img"), to: f.destination.appendingPathComponent("Disk.img"))
        }
        try await f.install()
        #expect(try Data(contentsOf: f.identity.appendingPathComponent("AuxiliaryStorage")) == Data("AuxiliaryStorage".utf8))
    }

    @Test(arguments: ["foreign", "orphan", "symlink", "committed-missing"])
    func rejectsUnsafeActiveIdentity(mode: String) async throws {
        let f = try Fixture()
        defer { f.remove() }
        if mode == "committed-missing" {
            try await f.install()
            try FileManager.default.removeItem(at: f.identity.appendingPathComponent("MachineIdentifier.bin"))
        } else {
            try FileManager.default.createDirectory(at: f.identity, withIntermediateDirectories: false)
            if mode == "symlink" {
                try FileManager.default.createSymbolicLink(
                    at: f.identity.appendingPathComponent("MachineIdentifier.bin"), withDestinationURL: f.source.appendingPathComponent("MachineIdentifier.bin"))
            } else if mode == "foreign" {
                try Data("different-machine".utf8).write(to: f.identity.appendingPathComponent("MachineIdentifier.bin"))
            }
            try Data("preserve-firmware".utf8).write(to: f.identity.appendingPathComponent("AuxiliaryStorage"))
        }
        await #expect(throws: (any Error).self) { try await f.install() }
        if mode != "committed-missing" {
            #expect(try Data(contentsOf: f.identity.appendingPathComponent("AuxiliaryStorage")) == Data("preserve-firmware".utf8))
            #expect(!FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("disk-bundle-imported").path))
        }
    }

    @Test(arguments: ["digest", "generation", "symlink", "existing", "member"])
    func rejectsInvalidImportsWithoutBootablePublication(mode: String) async throws {
        let f = try Fixture()
        defer { f.remove() }
        switch mode {
        case "symlink":
            let file = f.source.appendingPathComponent("Disk.img")
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: f.source.appendingPathComponent("AuxiliaryStorage"))
        case "existing": try Data("unrelated".utf8).write(to: f.destination.appendingPathComponent("Disk.img"))
        case "member": try FileManager.default.removeItem(at: f.source.appendingPathComponent("MachineIdentifier.bin"))
        default: break
        }
        await #expect(throws: (any Error).self) {
            try await f.install(digest: mode == "digest" ? String(repeating: "0", count: 64) : nil, generation: mode == "generation" ? 3 : 2)
        }
        #expect(!FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("disk-bundle-imported").path))
    }

    @Test(arguments: [MacOSLocalDiskBundle.Format.nativeASIF, .nativeASIFOCIChain(parentCount: 2)])
    func importsImageBaseOnDemandAndReusesCommittedDisk(format: MacOSLocalDiskBundle.Format) async throws {
        let image = "registry.example/mac/base@sha256:" + String(repeating: "a", count: 64)
        let f = try Fixture(format: format, image: image)
        defer { f.remove() }
        let base = f.root.appendingPathComponent("resolved.img")
        await #expect(throws: (any Error).self) {
            try await f.install(resolveImageBase: { throw CocoaError(.fileReadNoSuchFile) })
        }
        #expect(!FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("disk-bundle-imported").path))
        try Data("original base".utf8).write(to: base)
        try await f.install(resolveImageBase: { base })
        let restored = f.destination.appendingPathComponent("base.img")
        #expect(try Data(contentsOf: restored) == Data("original base".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: restored.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o400)
        try FileManager.default.removeItem(at: base)
        try FileManager.default.removeItem(at: f.source)
        await #expect(throws: (any Error).self) {
            try await f.install(sandboxImageDigest: "sha256:" + String(repeating: "b", count: 64))
        }
        try await f.install()
    }

    @Test
    func nativeImportKeepsTwoLayersAndDoesNotRewindAfterStagingGC() async throws {
        let f = try Fixture(format: .nativeASIF)
        defer { f.remove() }
        let sourceBase = f.source.appendingPathComponent("base.img")
        let manifest = try JSONDecoder().decode(MacOSLocalDiskBundle.Manifest.self, from: Data(contentsOf: f.source.appendingPathComponent("disk-bundle.json")))
        let expected = try #require(manifest.nativeBase)
        try writeLegacyBaseReceipt(sourceBase, reference: expected.reference)
        try await f.install()
        let overlay = f.destination.appendingPathComponent("active.asif")
        let base = f.destination.appendingPathComponent("base.img")
        let receipt = try MacOSNativeBaseReceipt.read(base)
        #expect(receipt.base == expected)
        #expect(receipt.stamp.inode != (try MacOSNativeBaseReceipt.read(sourceBase)).stamp.inode)
        #expect(try Data(contentsOf: base) == Data("immutable-base".utf8))
        #expect(!FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("Disk.img").path))
        var st = stat()
        #expect(lstat(base.path, &st) == 0 && st.st_mode & 0o222 == 0)
        #expect(lstat(overlay.path, &st) == 0 && st.st_mode & 0o200 != 0)
        try Data("guest-writes-grow-the-overlay".utf8).write(to: overlay)
        try Data("live-firmware".utf8).write(to: f.identity.appendingPathComponent("AuxiliaryStorage"))
        try FileManager.default.removeItem(at: f.source)
        try await f.install()
        #expect(try Data(contentsOf: overlay) == Data("guest-writes-grow-the-overlay".utf8))
        #expect(try Data(contentsOf: f.identity.appendingPathComponent("AuxiliaryStorage")) == Data("live-firmware".utf8))
        #expect(try Data(contentsOf: base) == Data("immutable-base".utf8))
    }

    @Test
    func derivedImportCreatesFreshOverlayOverOrderedImmutableParents() async throws {
        let f = try Fixture(format: .nativeASIFChain(parentCount: 2))
        defer { f.remove() }
        let names = MacOSLocalDiskBundle.parentNames(count: 2)
        var creations = 0
        func createOverlay(base: URL, parents: [URL], output: URL) throws {
            creations += 1
            #expect(base.lastPathComponent == "base.img")
            #expect(parents.map(\.lastPathComponent) == names)
            for parent in parents {
                var value = stat()
                #expect(lstat(parent.path, &value) == 0 && value.st_mode & 0o222 == 0)
            }
            try Data("blank-overlay".utf8).write(to: output)
        }
        await #expect(throws: (any Error).self) {
            try await f.install(as: .nativeASIFOCIChain(parentCount: 2), createOverlay: createOverlay)
        }
        try await f.install(as: .nativeASIFOCIChain(parentCount: 2), allowLegacyASIFChain: true, createOverlay: createOverlay)
        let active = f.destination.appendingPathComponent("active.asif")
        try Data("guest-write".utf8).write(to: active)
        try FileManager.default.removeItem(at: f.source)
        try await f.install(as: .nativeASIFOCIChain(parentCount: 2), allowLegacyASIFChain: true, createOverlay: createOverlay)
        #expect(creations == 1)
        #expect(try Data(contentsOf: active) == Data("guest-write".utf8))
        try FileManager.default.removeItem(at: f.destination.appendingPathComponent(names[0]))
        await #expect(throws: (any Error).self) { try await f.install(createOverlay: createOverlay) }
    }

    @Test
    func ociChainImportPreservesArchivedWritableOverlay() async throws {
        let f = try Fixture(format: .nativeASIFOCIChain(parentCount: 2))
        defer { f.remove() }
        try await f.install()
        let active = f.destination.appendingPathComponent("active.asif")
        #expect(try Data(contentsOf: active) == Data("active.asif".utf8))
        try Data("guest-write".utf8).write(to: active)
        try FileManager.default.removeItem(at: f.source)
        try await f.install()
        #expect(try Data(contentsOf: active) == Data("guest-write".utf8))
    }

    @Test(arguments: ["format", "checksum", "writable-base", "partial", "manifest"])
    func nativeImportRejectsMismatchWithoutPublishing(mode: String) async throws {
        let f = try Fixture(format: .nativeASIF)
        defer { f.remove() }
        let fm = FileManager.default
        if mode == "format" {
            await #expect(throws: (any Error).self) {
                try await MacOSLocalDiskBundle.install(
                    storageDirectory: f.root.appendingPathComponent("state").path,
                    persistenceID: "vm-test", generation: 2, digest: f.digest, destination: f.destination)
            }
            return
        }
        if mode == "writable-base" { try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.source.appendingPathComponent("base.img").path) }
        if mode == "checksum" || mode == "partial" {
            let whereToWrite = mode == "checksum" ? f.source : f.destination
            if mode == "partial" { try Data(f.digest.utf8).write(to: f.destination.appendingPathComponent("disk-bundle-importing")) }
            try Data(repeating: 0, count: "active.asif".utf8.count).write(to: whereToWrite.appendingPathComponent("active.asif"))
        }
        if mode == "manifest" {
            try await f.install()
            try Data("tampered".utf8).write(to: f.destination.appendingPathComponent("disk-bundle-manifest.json"))
        }
        await #expect(throws: (any Error).self) { try await f.install() }
        if mode != "manifest" { #expect(!fm.fileExists(atPath: f.destination.appendingPathComponent("disk-bundle-imported").path)) }
    }

    private struct Fixture {
        let root: URL
        let source: URL
        let destination: URL
        let identity: URL
        let digest: String
        let format: MacOSLocalDiskBundle.Format
        init(format: MacOSLocalDiskBundle.Format = .raw, image: String? = nil) throws {
            self.format = format
            root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            source = root.appendingPathComponent("state/disks/g2")
            destination = root.appendingPathComponent("runtime")
            identity = root.appendingPathComponent("state/Identity")
            let fm = FileManager.default
            try fm.createDirectory(at: source, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let names: [String]
            let version: Int
            switch format {
            case .raw:
                names = MacOSLocalDiskBundle.fileNames
                version = 1
            case .nativeASIF:
                names = ["active.asif", "AuxiliaryStorage", "HardwareModel.bin", "MachineIdentifier.bin"]
                version = image == nil ? 3 : 6
            case .nativeASIFChain(let count):
                names = MacOSLocalDiskBundle.parentNames(count: count) + Array(MacOSLocalDiskBundle.fileNames.dropFirst())
                version = 4
            case .nativeASIFOCIChain(let count):
                names = MacOSLocalDiskBundle.parentNames(count: count) + ["active.asif"] + Array(MacOSLocalDiskBundle.fileNames.dropFirst())
                version = image == nil ? 5 : 7
            }
            let files = names.map { name -> [String: Any] in
                var entry: [String: Any] = ["name": name, "size": name.utf8.count]
                if format != .raw { entry["sha256"] = SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() }
                return entry
            }
            var manifest: [String: Any] = ["version": version, "persistenceID": "vm-test", "storageGeneration": 2, "files": files]
            if let image {
                manifest["baseImage"] = image
            } else if format != .raw {
                let bytes = Data("immutable-base".utf8)
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                manifest["nativeBase"] = ["reference": "fixture.invalid/base@sha256:" + hash, "sha256": hash, "size": bytes.count]
                let base = source.appendingPathComponent("base.img")
                try bytes.write(to: base)
                try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: base.path)
            }
            let data = try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys)
            digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            try data.write(to: source.appendingPathComponent("disk-bundle.json"))
            for name in names { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
        }
        func install(
            digest: String? = nil, generation: UInt64 = 2, as requested: MacOSLocalDiskBundle.Format? = nil,
            allowLegacyASIFChain: Bool = false, sandboxImageDigest: String = "sha256:" + String(repeating: "a", count: 64),
            resolveImageBase: (@Sendable () async throws -> URL)? = nil, createOverlay: ((URL, [URL], URL) throws -> Void)? = nil
        ) async throws {
            try await MacOSLocalDiskBundle.install(
                storageDirectory: root.appendingPathComponent("state").path, persistenceID: "vm-test", generation: generation, digest: digest ?? self.digest,
                destination: destination, format: requested ?? format, allowLegacyASIFChain: allowLegacyASIFChain, sandboxImageDigest: sandboxImageDigest,
                resolveImageBase: resolveImageBase, createOverlay: createOverlay)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
