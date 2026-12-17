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

import Containerization
import Foundation
import Testing

@testable import ContainerAPIClient
@testable import ContainerCRI
@testable import ContainerCRIShimMacOS
@testable import ContainerResource
@testable import ContainerizationOCI

struct CRIShimImageServiceTests {
    @Test
    func sandboxImagesAndDigestAliasesAreProtectedFromGarbageCollection() throws {
        let sandbox = CRIShimImageRecord(
            reference: "localhost/sandbox:r111", digest: "sha256:base", size: 123,
            annotations: MacOSImageContract.annotations(for: .sandbox))
        let alias = CRIShimImageRecord(reference: "localhost/sandbox:latest", digest: sandbox.digest, size: 123)
        let workload = CRIShimImageRecord(
            reference: "localhost/workload:latest", digest: "sha256:workload", size: 42,
            annotations: MacOSImageContract.annotations(for: .workload))
        let images = [sandbox, alias, workload]
        #expect(pinCRIInfrastructureImages(images, protectedReferences: ["other.registry/sandbox:tag@sha256:base"]).map(\.pinned) == [true, true, false])
        let advertised = pinCRIInfrastructureImages(images, protectedReferences: [sandbox.reference])
        #expect(advertised.map(\.pinned) == [true, true, false])
        #expect(pinCRIInfrastructureImages(images).allSatisfy { !$0.pinned })
        #expect(try removableCRIImageReferences(images, reference: sandbox.digest) == [sandbox.reference, alias.reference].sorted())
        for reference in [sandbox.reference, sandbox.digest, alias.reference, "localhost/sandbox@sha256:base"] {
            #expect(throws: CRIShimError.self) {
                try removableCRIImageReferences(images, reference: reference, protectedReferences: [sandbox.reference])
            }
        }
        #expect(try removableCRIImageReferences(images, reference: workload.digest) == [workload.reference])
        #expect(try removableCRIImageReferences(images, reference: "missing") == [])
    }

    @Test
    func mapsUsernamePasswordAuthConfigToBasicAuthentication() throws {
        var auth = Runtime_V1_AuthConfig()
        auth.username = "user"
        auth.password = "password"

        #expect(try CRIShimImagePullAuthentication.resolve(auth) == .basic(username: "user", password: "password"))
    }

    @Test
    func mapsDockerAuthFieldToBasicAuthentication() throws {
        var auth = Runtime_V1_AuthConfig()
        auth.auth = Data("docker-user:docker-password".utf8).base64EncodedString()

        #expect(try CRIShimImagePullAuthentication.resolve(auth) == .basic(username: "docker-user", password: "docker-password"))
    }

    @Test
    func mapsRegistryTokensToBearerAuthentication() throws {
        var registryTokenAuth = Runtime_V1_AuthConfig()
        registryTokenAuth.registryToken = "registry-token"
        #expect(try CRIShimImagePullAuthentication.resolve(registryTokenAuth) == .bearer(token: "registry-token"))

        var identityTokenAuth = Runtime_V1_AuthConfig()
        identityTokenAuth.identityToken = "identity-token"
        #expect(try CRIShimImagePullAuthentication.resolve(identityTokenAuth) == .bearer(token: "identity-token"))
    }

    @Test
    func rejectsMalformedAuthField() {
        var invalidBase64 = Runtime_V1_AuthConfig()
        invalidBase64.auth = "not base64"
        #expect {
            _ = try CRIShimImagePullAuthentication.resolve(invalidBase64)
        } throws: { error in
            error as? CRIShimError == .invalidArgument("image auth field is not valid base64")
        }

        var missingSeparator = Runtime_V1_AuthConfig()
        missingSeparator.auth = Data("missing-separator".utf8).base64EncodedString()
        #expect {
            _ = try CRIShimImagePullAuthentication.resolve(missingSeparator)
        } throws: { error in
            error as? CRIShimError == .invalidArgument("image auth field must decode to username:password")
        }
    }

    @Test
    func validatesMacOSImageRolesAndLegacySandboxImages() throws {
        let sandboxImage = CRIShimImageRecord(
            reference: "localhost/macos-sandbox:latest",
            digest: "sha256:sandbox",
            size: 1024,
            annotations: MacOSImageContract.annotations(for: .sandbox)
        )
        try validateCRIShimImage(
            sandboxImage,
            expectedRole: .sandbox,
            requestedReference: sandboxImage.reference
        )

        let workloadImage = CRIShimImageRecord(
            reference: "localhost/macos-workload:latest",
            digest: "sha256:workload",
            size: 2048,
            annotations: MacOSImageContract.annotations(for: .workload)
        )
        try validateCRIShimImage(
            workloadImage,
            expectedRole: .workload,
            requestedReference: workloadImage.reference
        )

        #expect {
            try validateCRIShimImage(
                sandboxImage,
                expectedRole: .workload,
                requestedReference: sandboxImage.reference
            )
        } throws: { error in
            guard case .invalidArgument(let message) = error as? CRIShimError else {
                return false
            }
            return message.contains("expected a macOS workload image")
        }

        let unannotated = CRIShimImageRecord(
            reference: "localhost/unannotated:latest",
            digest: "sha256:unannotated",
            size: 1024
        )
        try validateCRIShimImage(
            unannotated,
            expectedRole: .sandbox,
            requestedReference: unannotated.reference
        )

        #expect {
            try validateCRIShimImage(
                unannotated,
                expectedRole: .workload,
                requestedReference: unannotated.reference
            )
        } throws: { error in
            guard case .invalidArgument(let message) = error as? CRIShimError else {
                return false
            }
            return message.contains("missing macOS image role annotation")
        }
    }

    @Test
    func imageRecordUsesResolvedDetailAnnotations() throws {
        let image = ClientImage(
            description: ImageDescription(
                reference: "localhost/macos-sandbox:latest",
                descriptor: Descriptor(
                    mediaType: MediaTypes.index,
                    digest: "sha256:sandbox-index",
                    size: 1234,
                    annotations: MacOSImageContract.annotations(for: .sandbox)
                )
            )
        )

        let record = CRIShimImageRecord(image: image)

        #expect(record.reference == image.reference)
        #expect(record.digest == image.digest)
        #expect(record.size == 1234)
        #expect(record.annotations == MacOSImageContract.annotations(for: .sandbox))
        try validateCRIShimImage(
            record,
            expectedRole: .sandbox,
            requestedReference: record.reference
        )
    }

    @Test
    func imageRecordResolvesWorkloadAnnotationsFromDarwinManifest() async throws {
        let tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "cri-shim-image-record-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let platform = Platform(arch: "arm64", os: "darwin")
        let indexDigest = "sha256:index-\(UUID().uuidString)"
        let manifestDigest = "sha256:manifest-\(UUID().uuidString)"
        let workloadAnnotations = MacOSImageContract.annotations(for: .workload)
        let manifest = Manifest(
            config: Descriptor(
                mediaType: MediaTypes.imageConfig,
                digest: "sha256:config-\(UUID().uuidString)",
                size: 4096
            ),
            layers: [
                Descriptor(
                    mediaType: MediaTypes.imageLayer,
                    digest: "sha256:layer-\(UUID().uuidString)",
                    size: 8192
                )
            ],
            annotations: workloadAnnotations
        )
        let index = Index(
            manifests: [
                Descriptor(
                    mediaType: MediaTypes.imageManifest,
                    digest: "sha256:uncached-linux-manifest",
                    size: 512,
                    platform: Platform(arch: "arm64", os: "linux", variant: "v8")
                ),
                Descriptor(
                    mediaType: MediaTypes.imageManifest,
                    digest: manifestDigest,
                    size: 1024,
                    annotations: workloadAnnotations,
                    platform: platform
                ),
            ]
        )
        let store = MockContentStore(
            entries: [
                indexDigest: try Self.writeJSON(index, named: "index.json", in: tempDirectory),
                manifestDigest: try Self.writeJSON(manifest, named: "manifest.json", in: tempDirectory),
            ]
        )
        let image = ClientImage(
            description: ImageDescription(
                reference: "localhost/macos-workload:nested-annotations",
                descriptor: Descriptor(
                    mediaType: MediaTypes.index,
                    digest: indexDigest,
                    size: 1234,
                    annotations: ["org.opencontainers.image.ref.name": "macos-workload:nested-annotations"]
                )
            ),
            contentStore: store
        )

        let record = try await CRIShimImageRecord.resolve(image: image)

        #expect(await store.reads.count(for: indexDigest) == 1)
        #expect(await store.reads.count(for: manifestDigest) == 1)
        #expect(try await image.manifest(for: platform).annotations == workloadAnnotations)
        #expect(record.size == 13_312)
        #expect(record.annotations[MacOSImageContract.roleAnnotation] == MacOSImageRole.workload.rawValue)
        #expect(
            record.annotations[MacOSImageContract.workloadFormatAnnotation]
                == MacOSWorkloadImageFormat.v1.rawValue
        )
        try validateCRIShimImage(
            record,
            expectedRole: .workload,
            requestedReference: record.reference
        )
    }

    @Test
    func imageFilesystemUsageIncludesAllRuntimeManagedStorage() {
        let usage = DiskUsageStats(
            images: ResourceUsage(total: 1, active: 1, sizeInBytes: 100, reclaimable: 0),
            rebuildCache: ResourceUsage(total: 1, active: 1, sizeInBytes: 200, reclaimable: 0),
            guestDiskCache: ResourceUsage(total: 1, active: 0, sizeInBytes: 300, reclaimable: 300),
            containers: ResourceUsage(total: 1, active: 0, sizeInBytes: 400, reclaimable: 400),
            volumes: ResourceUsage(total: 1, active: 0, sizeInBytes: 500, reclaimable: 500)
        )

        #expect(runtimeManagedFilesystemUsedBytes(usage) == 1500)
    }

    @Test
    func filteredInventoryPinsAliasesWithoutReadingUnrelatedContent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let index = try Self.writeJSON(Index(manifests: []), named: "index", in: directory)
        let store = MockContentStore(entries: ["sha256:shared": index])
        func image(_ name: String, digest: String = "sha256:shared") -> ClientImage {
            let descriptor = Descriptor(mediaType: MediaTypes.index, digest: digest, size: 80, annotations: ["name": name])
            return ClientImage(description: ImageDescription(reference: name, descriptor: descriptor), contentStore: store)
        }
        let images = [image("unrelated", digest: "sha256:missing"), image("protected"), image("wanted")]
        let match = try await ContainerKitCRIShimImageManager.resolve(images, matching: "wanted", protectedReferences: ["protected"])
        #expect(match.map(\.reference) == ["wanted"])
        #expect(match.first?.pinned == true)
        #expect(match.first?.annotations == ["name": "wanted"])
        #expect(await store.reads.count(for: "sha256:missing") == 0)
        #expect(await store.reads.count(for: "sha256:shared") == 1)

        let miss = try await ContainerKitCRIShimImageManager.resolve(images, matching: "absent", protectedReferences: [])
        #expect(miss.isEmpty)
        #expect(await store.reads.count(for: "sha256:shared") == 1)
        await #expect(throws: (any Error).self) {
            try await ContainerKitCRIShimImageManager.resolve(images, matching: "unrelated", protectedReferences: [])
        }

        let aliases = (0..<10).map { image("alias-\($0)") }
        let all = try await ContainerKitCRIShimImageManager.resolve(aliases, matching: nil, protectedReferences: [])
        #expect(all.map(\.reference) == aliases.map(\.reference))
        #expect(all.allSatisfy { !$0.pinned && $0.annotations["name"] == $0.reference })
    }

    @Test
    func imageDetailsKeepSizeFromFirstAvailablePlatformAndAnnotationsFromDarwin() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let linux = Descriptor(mediaType: MediaTypes.imageManifest, digest: "linux", size: 100, platform: Platform(arch: "arm64", os: "linux"))
        let darwin = Descriptor(
            mediaType: MediaTypes.imageManifest, digest: "darwin", size: 200,
            annotations: ["precedence": "descriptor"], platform: Platform(arch: "arm64", os: "darwin"))
        let config = Descriptor(mediaType: MediaTypes.imageConfig, digest: "config", size: 15)
        let store = MockContentStore(entries: [
            "index": try Self.writeJSON(Index(manifests: [linux, darwin]), named: "index", in: directory),
            "linux": try Self.writeJSON(Manifest(config: config, layers: []), named: "linux", in: directory),
            "darwin": try Self.writeJSON(
                Manifest(config: config, layers: [], annotations: ["os": "darwin", "precedence": "manifest"]), named: "darwin", in: directory),
        ])
        let descriptor = Descriptor(mediaType: MediaTypes.index, digest: "index", size: 20, annotations: ["os": "index"])
        let image = ClientImage(description: ImageDescription(reference: "multi", descriptor: descriptor), contentStore: store)
        let record = try await CRIShimImageRecord.resolve(image: image)
        #expect(record.size == 115)
        #expect(record.annotations == ["os": "darwin", "precedence": "descriptor"])
        for digest in ["index", "darwin", "linux"] {
            #expect(await store.reads.count(for: digest) == 1)
        }
    }

    @Test
    func listingReusesMetadataPathsButRefreshesAliasesPinsAndCollectedContent() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let platform = Platform(arch: "arm64", os: "darwin")
        let descriptor = Descriptor(mediaType: MediaTypes.imageManifest, digest: "manifest", size: 200, platform: platform)
        let config = Descriptor(mediaType: MediaTypes.imageConfig, digest: "config", size: 15)
        let manifest = Manifest(config: config, layers: [])
        let path = try Self.writeJSON(manifest, named: "manifest", in: directory)
        let store = MockContentStore(entries: [
            "index": try Self.writeJSON(Index(manifests: [descriptor]), named: "index", in: directory),
            "manifest": path,
        ])
        let paths = ImageMetadataPaths()
        func list(_ name: String) async throws -> [CRIShimImageRecord] {
            let index = Descriptor(mediaType: MediaTypes.index, digest: "index", size: 20, annotations: ["name": name])
            let image = ClientImage(description: ImageDescription(reference: name, descriptor: index), contentStore: store)
            return try await ContainerKitCRIShimImageManager.resolve(
                [image], matching: nil, protectedReferences: ["protected"], metadataPaths: paths)
        }
        let first = try await list("protected")
        #expect(first.first?.pinned == true)
        let second = try await list("new")
        #expect(second.first?.pinned == false)
        #expect(second.first?.annotations["name"] == "new")
        #expect(second.first?.size == 215)
        #expect(await store.reads.count(for: "index") == 1)
        #expect(await store.reads.count(for: "manifest") == 1)

        try FileManager.default.removeItem(at: path)
        await #expect(throws: (any Error).self) { try await list("new") }
        #expect(await store.reads.count(for: "manifest") == 2)
        _ = try Self.writeJSON(manifest, named: "manifest", in: directory)
        let restored = try await list("new")
        #expect(restored.first?.size == 215)
        #expect(await store.reads.count(for: "manifest") == 3)
    }

    private static func writeJSON<T: Encodable>(
        _ value: T,
        named name: String,
        in directory: URL
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try JSONEncoder().encode(value).write(to: url)
        return url
    }

    private actor Reads {
        private var counts: [String: Int] = [:]

        func record(_ digest: String) { counts[digest, default: 0] += 1 }
        func count(for digest: String) -> Int { counts[digest, default: 0] }
    }

    private struct MockContentStore: ContentStore {
        let reads = Reads()
        let entries: [String: URL]

        func get(digest: String) async throws -> Content? {
            await reads.record(digest)
            guard let path = entries[digest] else {
                return nil
            }
            return try LocalContent(path: path)
        }

        func get<T: Decodable>(digest: String) async throws -> T? {
            guard let content = try await self.get(digest: digest) else {
                return nil
            }
            return try content.decode()
        }

        @discardableResult
        func delete(digests: [String]) async throws -> ([String], UInt64) {
            throw Unimplemented()
        }

        @discardableResult
        func delete(keeping: [String]) async throws -> ([String], UInt64) {
            throw Unimplemented()
        }

        @discardableResult
        func ingest(_ body: @Sendable @escaping (URL) async throws -> Void) async throws -> [String] {
            throw Unimplemented()
        }

        func newIngestSession() async throws -> (id: String, ingestDir: URL) {
            throw Unimplemented()
        }

        @discardableResult
        func completeIngestSession(_ id: String) async throws -> [String] {
            throw Unimplemented()
        }

        func cancelIngestSession(_ id: String) async throws {
            throw Unimplemented()
        }

        func totalAllocatedSize() async throws -> UInt64 {
            throw Unimplemented()
        }
    }

    private struct Unimplemented: Error {}
}
