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

import ContainerImagesServiceClient
import ContainerPersistence
import ContainerResource
import ContainerXPC
import Containerization
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import TerminalProgress

/// Scoped to one image manager and its content store. Only immutable OCI metadata
/// paths are reusable. Reopen on every read so a collected file forces a new lookup.
package actor ImageMetadataPaths {
    private let paths = NSCache<NSString, NSURL>()

    package init() {
        paths.countLimit = 512
    }

    func content(for digest: String, in store: ContentStore) async throws -> Content? {
        let key = digest as NSString
        if let path = paths.object(forKey: key) {
            if let content = try? LocalContent(path: path as URL) {
                return content
            }
            paths.removeObject(forKey: key)
        }
        let content: Content? = try await store.get(digest: digest)
        if let content {
            paths.setObject(content.path as NSURL, forKey: key)
        }
        return content
    }
}

// MARK: ClientImage structure

public struct ClientImage: Sendable {
    private let contentStore: ContentStore
    package var metadataPaths: ImageMetadataPaths?
    public let description: ImageDescription

    public var digest: String { description.digest }
    public var descriptor: Descriptor { description.descriptor }
    public var reference: String { description.reference }

    public init(description: ImageDescription) {
        self.init(description: description, contentStore: RemoteContentStoreClient())
    }

    package init(description: ImageDescription, contentStore: ContentStore) {
        self.description = description
        self.contentStore = contentStore
    }

    private func metadata(digest: String) async throws -> Content? {
        if let metadataPaths {
            return try await metadataPaths.content(for: digest, in: contentStore)
        }
        return try await contentStore.get(digest: digest)
    }

    /// Returns the underlying OCI index for the image.
    public func index() async throws -> Index {
        guard let content = try await metadata(digest: description.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(description.digest)")
        }
        return try content.decode()
    }

    /// Returns the manifest for the specified platform.
    public func manifest(for platform: Platform) async throws -> Manifest {
        try await manifest(for: manifestDescriptor(for: platform))
    }

    private func manifest(for desc: Descriptor) async throws -> Manifest {
        guard let content = try await metadata(digest: desc.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(desc.digest)")
        }
        return try content.decode()
    }

    /// Returns the OCI config for the specified platform.
    public func config(for platform: Platform) async throws -> ContainerizationOCI.Image {
        let manifest = try await self.manifest(for: platform)
        let desc = manifest.config
        guard let content: Content = try await contentStore.get(digest: desc.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(desc.digest)")
        }
        return try content.decode()
    }

    /// Returns annotations resolved from the image descriptor and the selected platform manifest.
    package func resolvedAnnotations(for platform: Platform) async throws -> [String: String] {
        try await platformDetails(for: platform, in: index()).annotations
    }

    private func platformDetails(for platform: Platform, in index: Index) async throws -> (annotations: [String: String], loaded: (digest: String, manifest: Manifest)?) {
        var annotations = descriptor.annotations ?? [:]
        guard let selected = matchingManifestDescriptor(for: platform, in: index) else {
            return (annotations, nil)
        }
        let manifest = try await manifest(for: selected)
        annotations.merge(manifest.annotations ?? [:]) { _, value in value }
        annotations.merge(selected.annotations ?? [:]) { _, value in value }
        return (annotations, (selected.digest, manifest))
    }

    /// Resolve a listing from one index read. The first available platform for size
    /// accounting may differ from the platform requested for annotations.
    package func resolvedDetails(for platform: Platform, in index: Index) async throws -> (size: Int64, annotations: [String: String], manifest: Manifest?) {
        let details = try await platformDetails(for: platform, in: index)
        let size = await fullImageSize(in: index, using: details.loaded)
        return (size, details.annotations, details.loaded?.manifest)
    }

    /// Exports a macOS sandbox image into a runnable local VM image directory.
    public func exportMacOSImageDirectory(
        to outputDirectory: URL,
        platform: Platform = Platform(arch: "arm64", os: "darwin"),
        overwriteExisting: Bool = false
    ) async throws {
        let fm = FileManager.default
        let destination = outputDirectory.standardizedFileURL

        let manifestDescriptor = try await manifestDescriptor(for: platform)
        guard let manifestContent: Content = try await contentStore.get(digest: manifestDescriptor.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(manifestDescriptor.digest)")
        }
        let manifest: Manifest = try manifestContent.decode()
        try MacOSImageContract.validateSandboxImage(
            descriptorAnnotations: manifestDescriptor.annotations,
            manifest: manifest
        )
        let imageLayers = try MacOSImageLayers(manifest: manifest)

        if case .derived = imageLayers {
            throw ContainerizationError(.unsupported, message: "ASIF derived images require the native macOS runtime")
        }

        if fm.fileExists(atPath: destination.path) {
            guard overwriteExisting else {
                throw ContainerizationError(.exists, message: "output directory already exists: \(destination.path)")
            }
            try fm.removeItem(at: destination)
        }

        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        var completed = false
        defer {
            if !completed {
                try? fm.removeItem(at: destination)
            }
        }

        let sandboxLayout = MacOSSandboxLayout(root: destination)
        let hardwareModelContent = try await requiredContent(digest: imageLayers.hardwareModel.digest)
        let auxiliaryStorageContent = try await requiredContent(digest: imageLayers.auxiliaryStorage.digest)

        try FilesystemClone.cloneOrCopyItem(
            at: hardwareModelContent.path,
            to: sandboxLayout.hardwareModelURL
        )
        try FilesystemClone.cloneOrCopyItem(
            at: auxiliaryStorageContent.path,
            to: sandboxLayout.auxiliaryStorageURL
        )

        let diskImageSource: URL
        switch imageLayers {
        case .v0(_, _, let diskImageDescriptor):
            diskImageSource = try await requiredContent(digest: diskImageDescriptor.digest).path
        case .v1:
            guard let chunkedDiskSource = try await self.macOSChunkedDiskSource(for: platform) else {
                throw ContainerizationError(
                    .internalError,
                    message: "failed to resolve rebuilt Disk.img for macOS image \(reference)"
                )
            }
            guard let resolvedDiskImagePath = chunkedDiskSource.diskImagePath else {
                throw ContainerizationError(
                    .internalError,
                    message: "resolved macOS image \(reference) does not include a rebuilt Disk.img path"
                )
            }
            diskImageSource = resolvedDiskImagePath
        case .derived:
            throw ContainerizationError(.unsupported, message: "ASIF derived images require the native macOS runtime")
        }

        try FilesystemClone.cloneOrCopyItem(
            at: diskImageSource,
            to: sandboxLayout.diskImageURL
        )

        completed = true
    }

    /// Returns the resolved v1 chunked macOS disk source for the specified platform.
    /// Returns nil when the image uses the legacy single-disk layout.
    public func macOSChunkedDiskSource(for platform: Platform, progressUpdate: ProgressUpdateHandler? = nil) async throws -> MacOSChunkedDiskSource? {
        let manifestDescriptor = try await manifestDescriptor(for: platform)
        guard let manifestContent: Content = try await contentStore.get(digest: manifestDescriptor.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(manifestDescriptor.digest)")
        }
        let manifest: Manifest = try manifestContent.decode()
        let layers = try MacOSImageLayers(manifest: manifest)
        guard case .v1(_, _, let diskLayoutDescriptor, let diskChunks) = layers else {
            return nil
        }

        guard let layoutContent: Content = try await contentStore.get(digest: diskLayoutDescriptor.digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(diskLayoutDescriptor.digest)")
        }
        let layout: DiskLayout = try layoutContent.decode()

        var chunkBlobPaths: [String: URL] = [:]
        for chunk in diskChunks {
            guard let content: Content = try await contentStore.get(digest: chunk.digest) else {
                throw ContainerizationError(.notFound, message: "content with digest \(chunk.digest)")
            }
            chunkBlobPaths[chunk.digest] = content.path
        }

        let diskImagePath = try await resolveMacOSChunkedDiskImage(
            manifestDigest: manifestDescriptor.digest,
            layout: layout,
            chunkBlobPaths: chunkBlobPaths,
            progressUpdate: progressUpdate
        )
        return MacOSChunkedDiskSource(layout: layout, chunkBlobPaths: chunkBlobPaths, diskImagePath: diskImagePath)
    }

    /// Returns the resolved OCI descriptor for the image.
    package func resolved() async throws -> Descriptor {
        let index = try await self.index()
        let indirect = index.annotations?[AnnotationKeys.containerizationIndexIndirect]
        // If this is not an indirect index, return its own descriptor
        guard let indirect, ["1", "true"].contains(indirect.lowercased()) else {
            return self.descriptor
        }
        // For indirect indices, return the first (and only) manifest
        guard let manifest = index.manifests.first else {
            throw ContainerizationError(
                .internalError,
                message: "failed to resolve indirect index \(self.digest): no manifests found"
            )
        }
        return manifest
    }

    private func manifestDescriptor(for platform: Platform) async throws -> Descriptor {
        guard let descriptor = try await matchingManifestDescriptor(for: platform, in: index()) else {
            throw ContainerizationError(.unsupported, message: "platform \(platform.description)")
        }
        return descriptor
    }

    private func matchingManifestDescriptor(for platform: Platform, in index: Index) -> Descriptor? {
        index.manifests.first { descriptor in
            // The arm64 variant comparison can match before checking the OS.
            descriptor.platform?.os == platform.os && descriptor.platform == platform
        }
    }

    private func requiredContent(digest: String) async throws -> Content {
        guard let content: Content = try await contentStore.get(digest: digest) else {
            throw ContainerizationError(.notFound, message: "content with digest \(digest)")
        }
        return content
    }

    private func resolveMacOSChunkedDiskImage(
        manifestDigest: String,
        layout: DiskLayout,
        chunkBlobPaths: [String: URL],
        progressUpdate: ProgressUpdateHandler? = nil
    ) async throws -> URL {
        let cacheDir = MacOSGuestCache.rebuildCacheDirectory()
        let cachedPath = MacOSDiskRebuilder.rebuildCachePath(cacheDir: cacheDir, manifestDigest: manifestDigest)
        if MacOSDiskRebuilder.cacheExists(at: cachedPath, expectedSize: layout.logicalSize) {
            try MacOSGuestCache.cleanInterruptedRebuilds(in: cachedPath.deletingLastPathComponent())
            return cachedPath
        }

        let progressReporter = await makeMacOSDiskRebuildProgressReporter(
            totalChunks: layout.chunkCount,
            progressUpdate: progressUpdate
        )
        do {
            try MacOSDiskRebuilder.rebuild(
                layout: layout,
                chunkBlobPaths: chunkBlobPaths,
                outputPath: cachedPath,
                progressHandler: progressReporter.handler
            )
        } catch {
            await progressReporter.finish()
            throw error
        }
        await progressReporter.finish()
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
}

// MARK: ClientImage constants

extension ClientImage {
    private static let serviceIdentifier = "com.apple.container.core.container-core-images"

    private static func newXPCClient() -> XPCClient {
        XPCClient(service: Self.serviceIdentifier)
    }

    private static func newRequest(_ route: ImagesServiceXPCRoute) -> XPCMessage {
        XPCMessage(route: route)
    }

}

// MARK: Static methods

extension ClientImage {
    private static let legacyDockerRegistryHost = "docker.io"
    private static let dockerRegistryHost = "registry-1.docker.io"
    private static let defaultDockerRegistryRepo = "library"

    public static func normalizeReference(_ ref: String, containerSystemConfig: ContainerSystemConfig) throws -> String {
        guard ref != containerSystemConfig.vminit.image else {
            // Don't modify the default init image reference.
            // This is to allow for easier local development against
            // an updated containerization.
            return ref
        }
        // Check if the input reference has a domain specified
        var updatedRawReference: String = ref
        let r = try Reference.parse(ref)
        if r.domain == nil {
            updatedRawReference = "\(containerSystemConfig.registry.domain)/\(ref)"
        }

        let updatedReference = try Reference.parse(updatedRawReference)

        // Handle adding the :latest tag if it isn't specified,
        // as well as adding the "library/" repository if it isn't set only if the host is docker.io
        updatedReference.normalize()
        return updatedReference.description
    }

    public static func denormalizeReference(_ ref: String, containerSystemConfig: ContainerSystemConfig) throws -> String {
        var updatedRawReference: String = ref
        let r = try Reference.parse(ref)
        let defaultRegistry = containerSystemConfig.registry.domain
        if r.domain == defaultRegistry {
            updatedRawReference = "\(r.path)"
            if let tag = r.tag {
                updatedRawReference += ":\(tag)"
            } else if let digest = r.digest {
                updatedRawReference += "@\(digest)"
            }
            if defaultRegistry == dockerRegistryHost || defaultRegistry == legacyDockerRegistryHost {
                updatedRawReference.trimPrefix("\(defaultDockerRegistryRepo)/")
            }
        }
        return updatedRawReference
    }

    public static func list() async throws -> [ClientImage] {
        let client = newXPCClient()
        let request = newRequest(.imageList)
        let response = try await client.send(request)

        let imageDescriptions = try response.imageDescriptions()
        return imageDescriptions.map { desc in
            ClientImage(description: desc)
        }
    }

    public static func get(names: [String], containerSystemConfig: ContainerSystemConfig) async throws -> (images: [ClientImage], error: [String]) {
        let all = try await self.list()
        var errors: [String] = []
        var found: [ClientImage] = []
        for name in names {
            do {
                guard let img = try Self._search(reference: name, in: all, containerSystemConfig: containerSystemConfig) else {
                    errors.append(name)
                    continue
                }
                found.append(img)
            } catch {
                errors.append(name)
            }
        }
        return (found, errors)
    }

    public static func get(reference: String, containerSystemConfig: ContainerSystemConfig) async throws -> ClientImage {
        let all = try await self.list()
        guard let found = try self._search(reference: reference, in: all, containerSystemConfig: containerSystemConfig) else {
            throw ContainerizationError(.notFound, message: "image with reference \(reference)")
        }
        return found
    }

    /// Returns the total size of an image in bytes.
    /// - Parameter image: The image to get the size for.
    /// - Returns: The full image size in bytes.
    /// - Throws: An error if the image cannot be retrieved.
    public static func getFullImageSize(image: ClientImage) async throws -> Int64 {
        try await image.fullImageSize(in: image.index())
    }

    private func fullImageSize(in index: Index, using loaded: (digest: String, manifest: Manifest)? = nil) async -> Int64 {
        for descriptor in index.manifests {
            guard descriptor.annotations?["vnd.docker.reference.type"] != "attestation-manifest",
                let platform = descriptor.platform,
                let selected = matchingManifestDescriptor(for: platform, in: index)
            else { continue }

            let manifest: Manifest
            if let loaded, selected.digest == loaded.digest {
                manifest = loaded.manifest
            } else if let available = try? await self.manifest(for: selected) {
                manifest = available
            } else {
                continue
            }
            return descriptor.size + manifest.config.size + manifest.layers.reduce(0) { $0 + $1.size }
        }
        return 0
    }

    private static func _search(reference: String, in all: [ClientImage], containerSystemConfig: ContainerSystemConfig) throws -> ClientImage? {
        let locallyBuiltImage = try {
            // Check if we have an image whose index descriptor contains the image name
            // as an annotation. Prefer this in all cases, since these are locally built images.
            let r = try Reference.parse(reference)
            r.normalize()
            let withDefaultTag = r.description

            let localImageMatches = all.filter { $0.description.nameFromAnnotation() == withDefaultTag }
            guard localImageMatches.count > 1 else {
                return localImageMatches.first
            }
            // More than one image matched. Check against the tagged reference
            return localImageMatches.first { $0.reference == withDefaultTag }
        }()
        if let locallyBuiltImage {
            return locallyBuiltImage
        }
        // If we don't find a match, try matching `ImageDescription.name` against the given
        // input string, while also checking against its normalized form.
        // Return the first match.
        let normalizedReference = try Self.normalizeReference(reference, containerSystemConfig: containerSystemConfig)
        return all.first(where: { image in
            image.reference == reference || image.reference == normalizedReference
        })
    }

    public static func pull(
        reference: String,
        platform: Platform? = nil,
        scheme: RequestScheme = .auto,
        authentication: ClientImagePullAuthentication? = nil,
        containerSystemConfig: ContainerSystemConfig = .init(),
        progressUpdate: ProgressUpdateHandler? = nil,
        maxConcurrentDownloads: Int = 3
    ) async throws -> ClientImage {
        guard maxConcurrentDownloads > 0 else {
            throw ContainerizationError(.invalidArgument, message: "maximum number of concurrent downloads must be greater than 0, got \(maxConcurrentDownloads)")
        }

        let client = newXPCClient()
        let request = newRequest(.imagePull)

        let reference = try self.normalizeReference(reference, containerSystemConfig: containerSystemConfig)
        guard let host = try Reference.parse(reference).domain else {
            throw ContainerizationError(.invalidArgument, message: "could not extract host from reference \(reference)")
        }

        request.set(key: .imageReference, value: reference)
        try request.set(platform: platform)
        if let authentication {
            let authenticationData = try JSONEncoder().encode(authentication)
            request.set(key: .imagePullAuthentication, value: authenticationData)
        }

        let insecure = try scheme.schemeFor(host: host, internalDnsDomain: containerSystemConfig.dns.domain) == .http
        request.set(key: .insecureFlag, value: insecure)
        request.set(key: .maxConcurrentDownloads, value: Int64(maxConcurrentDownloads))

        var progressUpdateClient: ProgressUpdateClient?
        if let progressUpdate {
            progressUpdateClient = await ProgressUpdateClient(for: progressUpdate, request: request)
        }

        do {
            let response = try await client.send(request, cancelConnectionOnCancellation: true)
            let description = try response.imageDescription()
            await progressUpdateClient?.finish()
            return ClientImage(description: description)
        } catch {
            await progressUpdateClient?.finish()
            throw error
        }
    }

    public static func delete(reference: String, garbageCollect: Bool = false) async throws {
        let client = newXPCClient()
        let request = newRequest(.imageDelete)
        request.set(key: .imageReference, value: reference)
        request.set(key: .garbageCollect, value: garbageCollect)
        let _ = try await client.send(request)
    }

    public static func save(references: [String], out: String, platform: Platform? = nil, containerSystemConfig: ContainerSystemConfig) async throws {
        let (clientImages, errors) = try await get(names: references, containerSystemConfig: containerSystemConfig)
        guard errors.isEmpty else {
            // TODO: Improve error handling here
            throw ContainerizationError(.invalidArgument, message: "one or more image references are invalid: \(errors.joined(separator: ", "))")
        }

        let descriptions = clientImages.map { $0.description }
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imageSave)
        try request.set(descriptions: descriptions)
        request.set(key: .filePath, value: out)
        try request.set(platform: platform)
        let _ = try await client.send(request)
    }

    public static func load(from tarFile: String, force: Bool = false) async throws -> ImageLoadResult {
        let client = newXPCClient()
        let request = newRequest(.imageLoad)
        request.set(key: .filePath, value: tarFile)
        request.set(key: .forceLoad, value: force)
        let reply = try await client.send(request)

        let (descriptions, rejectedMembers) = try reply.loadResults()
        let images = descriptions.map { desc in
            ClientImage(description: desc)
        }
        return ImageLoadResult(images: images, rejectedMembers: rejectedMembers)
    }

    public static func cleanUpOrphanedBlobs() async throws -> ([String], UInt64) {
        let client = newXPCClient()
        let request = newRequest(.imageCleanupOrphanedBlobs)
        let response = try await client.send(request)
        let digests = try response.digests()
        let size = response.uint64(key: .imageSize)
        return (digests, size)
    }

    /// Calculate disk usage for images
    /// - Parameter activeReferences: Set of image references currently in use by containers
    /// - Returns: Tuple of (total count, active count, total size, reclaimable size)
    public static func calculateDiskUsage(activeReferences: Set<String>) async throws -> (totalCount: Int, activeCount: Int, totalSize: UInt64, reclaimableSize: UInt64) {
        let client = newXPCClient()
        let request = newRequest(.imageDiskUsage)

        // Encode active references
        let activeRefsData = try JSONEncoder().encode(activeReferences)
        request.set(key: .activeImageReferences, value: activeRefsData)

        let response = try await client.send(request)
        let total = Int(response.int64(key: .totalCount))
        let active = Int(response.int64(key: .activeCount))
        let size = response.uint64(key: .imageSize)
        let reclaimable = response.uint64(key: .reclaimableSize)

        return (totalCount: total, activeCount: active, totalSize: size, reclaimableSize: reclaimable)
    }

    public static func fetch(
        reference: String,
        platform: Platform? = nil,
        scheme: RequestScheme = .auto,
        containerSystemConfig: ContainerSystemConfig,
        progressUpdate: ProgressUpdateHandler? = nil,
        maxConcurrentDownloads: Int = 3
    ) async throws -> ClientImage {
        do {
            let match = try await self.get(reference: reference, containerSystemConfig: containerSystemConfig)
            if let platform {
                // The image exists, but we dont know if we have the right platform pulled
                // Check if we do, if not pull the requested platform
                _ = try await match.config(for: platform)
            }
            return match
        } catch let err as ContainerizationError {
            guard err.isCode(.notFound) else {
                throw err
            }
            return try await Self.pull(
                reference: reference, platform: platform, scheme: scheme, containerSystemConfig: containerSystemConfig, progressUpdate: progressUpdate,
                maxConcurrentDownloads: maxConcurrentDownloads)
        }
    }
}

// MARK: Instance methods

extension ClientImage {
    private static let dockerReferenceTypeAnnotation = "vnd.docker.reference.type"
    private static let attestationManifestReferenceType = "attestation-manifest"

    public func push(
        platform: Platform? = nil,
        scheme: RequestScheme,
        containerSystemConfig: ContainerSystemConfig = .init(),
        progressUpdate: ProgressUpdateHandler?
    ) async throws {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imagePush)

        guard let host = try Reference.parse(reference).domain else {
            throw ContainerizationError(.invalidArgument, message: "could not extract host from reference \(reference)")
        }
        request.set(key: .imageReference, value: reference)

        let insecure = try scheme.schemeFor(host: host, internalDnsDomain: containerSystemConfig.dns.domain) == .http
        request.set(key: .insecureFlag, value: insecure)

        try request.set(platform: platform)

        var progressUpdateClient: ProgressUpdateClient?
        if let progressUpdate {
            progressUpdateClient = await ProgressUpdateClient(for: progressUpdate, request: request)
        }
        _ = try await client.send(request)
        await progressUpdateClient?.finish()
    }

    @discardableResult
    public func tag(new: String) async throws -> ClientImage {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imageTag)
        request.set(key: .imageReference, value: self.description.reference)
        request.set(key: .imageNewReference, value: new)
        let reply = try await client.send(request)
        let description = try reply.imageDescription()
        return ClientImage(description: description)
    }

    // MARK: Snapshot Methods

    public func unpack(platform: Platform?, progressUpdate: ProgressUpdateHandler? = nil) async throws {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.imageUnpack)

        try request.set(description: description)
        try request.set(platform: platform)

        var progressUpdateClient: ProgressUpdateClient?
        if let progressUpdate {
            progressUpdateClient = await ProgressUpdateClient(for: progressUpdate, request: request)
        }

        try await client.send(request)
        try await self.prewarmMacOSChunkedDisks(platform: platform, progressUpdate: progressUpdate)

        await progressUpdateClient?.finish()
    }

    package func prewarmMacOSChunkedDisks(
        platform: Platform?,
        progressUpdate: ProgressUpdateHandler? = nil
    ) async throws {
        let platforms = try await self.macOSPlatformsToPrewarm(requestedPlatform: platform)
        guard !platforms.isEmpty else {
            return
        }

        for platform in platforms {
            if let progressUpdate {
                await progressUpdate([
                    .setSubDescription("for platform \(platform.description) (rebuilding macOS disk cache)")
                ])
            }
            let manifest = try await self.manifest(for: platform)
            if case .derived(_, _, let chain) = try MacOSImageLayers(manifest: manifest) {
                _ = try await chain.resolve(in: contentStore)
            } else {
                _ = try await self.macOSChunkedDiskSource(for: platform, progressUpdate: progressUpdate)
            }
        }
    }

    public func deleteSnapshot(platform: Platform?) async throws {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.snapshotDelete)

        try request.set(description: description)
        try request.set(platform: platform)

        try await client.send(request)
    }

    public func getSnapshot(platform: Platform) async throws -> Filesystem {
        let client = Self.newXPCClient()
        let request = Self.newRequest(.snapshotGet)

        try request.set(description: description)
        try request.set(platform: platform)

        let response = try await client.send(request)
        let fs = try response.filesystem()
        return fs
    }

    @discardableResult
    public func getCreateSnapshot(platform: Platform, progressUpdate: ProgressUpdateHandler? = nil) async throws -> Filesystem {
        do {
            return try await self.getSnapshot(platform: platform)
        } catch let err as ContainerizationError {
            guard err.code == .notFound else {
                throw err
            }
            try await self.unpack(platform: platform, progressUpdate: progressUpdate)
            return try await self.getSnapshot(platform: platform)
        }
    }

    /// Best-effort list of image platforms for runtime auto-detection.
    /// Falls back to reading manifest config when the index descriptor omits `platform`.
    func availablePlatformsForRuntimeAutoDetect() async throws -> [Platform] {
        let index = try await self.index()
        var seen = Set<Platform>()
        var platforms: [Platform] = []

        for descriptor in index.manifests {
            if descriptor.annotations?[Self.dockerReferenceTypeAnnotation] == Self.attestationManifestReferenceType {
                continue
            }

            if let platform = descriptor.platform {
                if seen.insert(platform).inserted {
                    platforms.append(platform)
                }
                continue
            }

            guard let platform = try await self.platformFromManifestDescriptor(descriptor) else {
                continue
            }
            if seen.insert(platform).inserted {
                platforms.append(platform)
            }
        }

        return platforms
    }

    private func platformFromManifestDescriptor(_ descriptor: Descriptor) async throws -> Platform? {
        guard let content: Content = try await contentStore.get(digest: descriptor.digest) else {
            return nil
        }
        let manifest: Manifest = try content.decode()

        guard let configContent: Content = try await contentStore.get(digest: manifest.config.digest) else {
            return nil
        }
        let config: ContainerizationOCI.Image = try configContent.decode()
        return .init(
            arch: config.architecture,
            os: config.os,
            osVersion: config.osVersion,
            osFeatures: config.osFeatures,
            variant: config.variant
        )
    }

    private func macOSPlatformsToPrewarm(requestedPlatform: Platform?) async throws -> [Platform] {
        let platforms: [Platform]
        if let requestedPlatform {
            platforms = requestedPlatform.os == "darwin" ? [requestedPlatform] : []
        } else {
            platforms = try await self.availablePlatformsForRuntimeAutoDetect().filter { $0.os == "darwin" }
        }

        var sandboxPlatforms = [Platform]()
        for platform in platforms {
            let annotations = try await self.resolvedAnnotations(for: platform)
            let role = try MacOSImageContract.role(descriptorAnnotations: annotations)
            if role != .workload {
                sandboxPlatforms.append(platform)
            }
        }
        return sandboxPlatforms
    }
}

extension XPCMessage {
    fileprivate func set(description: ImageDescription) throws {
        let descData = try JSONEncoder().encode(description)
        self.set(key: .imageDescription, value: descData)
    }

    fileprivate func set(descriptions: [ImageDescription]) throws {
        let descData = try JSONEncoder().encode(descriptions)
        self.set(key: .imageDescriptions, value: descData)
    }

    fileprivate func set(platform: Platform?) throws {
        guard let platform else {
            return
        }
        let platformData = try JSONEncoder().encode(platform)
        self.set(key: .ociPlatform, value: platformData)
    }

    fileprivate func imageDescription() throws -> ImageDescription {
        let responseData = self.dataNoCopy(key: .imageDescription)
        guard let responseData else {
            throw ContainerizationError(.empty, message: "imageDescription not received")
        }
        let description = try JSONDecoder().decode(ImageDescription.self, from: responseData)
        return description
    }

    fileprivate func imageDescriptions() throws -> [ImageDescription] {
        let imagesData = self.dataNoCopy(key: .imageDescriptions)
        guard let imagesData else {
            throw ContainerizationError(.empty, message: "imageDescriptions not received")
        }
        let descriptions = try JSONDecoder().decode([ImageDescription].self, from: imagesData)
        return descriptions
    }

    fileprivate func loadResults() throws -> ([ImageDescription], [String]) {
        let imagesData = self.dataNoCopy(key: .imageDescriptions)
        guard let imagesData else {
            throw ContainerizationError(.empty, message: "imageDescriptions not received")
        }
        let descriptions = try JSONDecoder().decode([ImageDescription].self, from: imagesData)
        let rejectedMembersData = self.dataNoCopy(key: .rejectedMembers)
        guard let rejectedMembersData else {
            throw ContainerizationError(.empty, message: "rejectedMembers not received")
        }
        let rejectedMembers = try JSONDecoder().decode([String].self, from: rejectedMembersData)
        return (descriptions, rejectedMembers)
    }

    fileprivate func filesystem() throws -> Filesystem {
        let responseData = self.dataNoCopy(key: .filesystem)
        guard let responseData else {
            throw ContainerizationError(.empty, message: "filesystem not received")
        }
        let fs = try JSONDecoder().decode(Filesystem.self, from: responseData)
        return fs
    }

    fileprivate func digests() throws -> [String] {
        let responseData = self.dataNoCopy(key: .digests)
        guard let responseData else {
            throw ContainerizationError(.empty, message: "digests not received")
        }
        let digests = try JSONDecoder().decode([String].self, from: responseData)
        return digests
    }
}

extension ImageDescription {
    fileprivate func nameFromAnnotation() -> String? {
        guard let annotations = self.descriptor.annotations else {
            return nil
        }
        guard let name = annotations[AnnotationKeys.containerizationImageName] else {
            return nil
        }
        return name
    }
}
