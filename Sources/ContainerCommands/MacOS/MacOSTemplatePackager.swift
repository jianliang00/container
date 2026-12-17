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
import ContainerizationOCI
import CryptoKit
import Foundation

enum MacOSImagePackager {
    static let diskImageFilename = "Disk.img"
    static let auxiliaryStorageFilename = "AuxiliaryStorage"
    static let hardwareModelFilename = "HardwareModel.bin"
    typealias ProgressHandler = @Sendable (String) -> Void

    struct ImagePaths {
        let root: URL
        let diskImage: URL
        let auxiliaryStorage: URL
        let hardwareModel: URL
    }

    static func validateImageDirectory(_ path: URL) throws -> ImagePaths {
        let root = path.standardizedFileURL
        let diskImage = root.appendingPathComponent(diskImageFilename)
        let auxiliaryStorage = root.appendingPathComponent(auxiliaryStorageFilename)
        let hardwareModel = root.appendingPathComponent(hardwareModelFilename)

        for required in [diskImage, auxiliaryStorage, hardwareModel] {
            guard FileManager.default.fileExists(atPath: required.path) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: required.path])
            }
        }
        return .init(root: root, diskImage: diskImage, auxiliaryStorage: auxiliaryStorage, hardwareModel: hardwareModel)
    }

    static func package(
        imageDirectory: URL,
        outputTar: URL,
        reference: String?,
        role: MacOSImageRole = .sandbox,
        imageConfig: ContainerizationOCI.Image? = nil,
        parentDiskSource: MacOSChunkedDiskSource? = nil,
        temporaryRootDirectory: URL? = nil,
        progress: ProgressHandler? = nil
    ) throws {
        let packageStartedAt = Date()
        progress?("Packaging macOS image bundle")
        let image = try validateImageDirectory(imageDirectory)
        let layout = try createLayoutDirectory(
            from: image,
            reference: reference,
            role: role,
            imageConfig: imageConfig,
            parentDiskSource: parentDiskSource,
            temporaryRootDirectory: temporaryRootDirectory,
            progress: progress
        )
        defer {
            try? FileManager.default.removeItem(at: layout.layoutDirectory)
        }
        try createTar(fromLayout: layout.layoutDirectory, outputTar: outputTar, progress: progress)
        progress?("Finished macOS image packaging")
        MacOSExportProfiler.log(
            "package.total: \(MacOSExportProfiler.format(Date().timeIntervalSince(packageStartedAt))) "
                + "(chunks=\(layout.chunkResults.count), reused=\(layout.chunkResults.filter(\.reusedFromParent).count), rebuilt=\(layout.chunkResults.filter { !$0.reusedFromParent }.count))"
        )
    }

    /// Build an OCI import archive with the sealed VM artifacts. The unchanged
    /// disk blobs are resolved from the source image in the local store.
    static func packageDerived(
        source: MacOSImageLayers, logicalSize: Int64, sealed: URL, parentNames: [String],
        imageConfig: ContainerizationOCI.Image, reference: String, outputTar: URL, progress: ProgressHandler?
    ) throws {
        let layout = outputTar.deletingLastPathComponent().appendingPathComponent("derived-layout")
        let blobs = layout.appendingPathComponent("blobs/sha256")
        let fm = FileManager.default
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        let sizeAnnotation = [MacOSDiskChain.sizeAnnotation: String(logicalSize)]
        let base: Descriptor
        let chunks: [Descriptor]
        var reusableParents: [Descriptor] = []
        switch source {
        case .v0(_, _, let disk):
            base = .init(mediaType: MacOSImageOCIMediaTypes.chainRawBase, digest: disk.digest, size: disk.size, annotations: sizeAnnotation)
            chunks = []
        case .v1(_, _, let recipe, let descriptors):
            base = .init(mediaType: MacOSImageOCIMediaTypes.chainChunkedBase, digest: recipe.digest, size: recipe.size, annotations: sizeAnnotation)
            chunks = descriptors
        case .derived(_, _, let chain):
            guard logicalSize == chain.logicalSize else {
                throw MacOSImageFormatError.invalidDiskChain("sealed disk size differs from its OCI base")
            }
            base = chain.base
            chunks = chain.chunks
            if parentNames.count == chain.overlays.count {
                reusableParents = chain.overlays
            }
        }
        var overlays: [Descriptor] = []
        var parent = base.digest
        for (index, name) in (parentNames + ["active.asif"]).enumerated() {
            let file = sealed.appendingPathComponent(name)
            if index < reusableParents.count {
                let descriptor = reusableParents[index]
                let (digest, size) = try sha256AndSize(of: file)
                guard descriptor.digest == "sha256:" + digest, descriptor.size == size else {
                    throw MacOSImageFormatError.invalidDiskChain("sealed parent differs from its OCI descriptor")
                }
                overlays.append(descriptor)
                parent = descriptor.digest
                continue
            }
            let member = try addFileBlob(source: file, blobsDir: blobs, mediaType: MacOSImageOCIMediaTypes.chainOverlay)
            overlays.append(
                .init(
                    mediaType: member.mediaType, digest: member.digest, size: member.size,
                    annotations: sizeAnnotation.merging([MacOSDiskChain.parentAnnotation: parent]) { _, value in value }))
            parent = member.digest
        }
        _ = try MacOSDiskChain(base: base, chunks: chunks, overlays: overlays)
        let auxiliary = try addFileBlob(
            source: sealed.appendingPathComponent(auxiliaryStorageFilename),
            blobsDir: blobs, mediaType: MacOSImageOCIMediaTypes.auxiliaryStorage)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let config = try writeJSONBlob(encoder.encode(imageConfig), blobsDir: blobs, mediaType: MediaTypes.imageConfig)
        let layers = [source.hardwareModel, .init(mediaType: auxiliary.mediaType, digest: auxiliary.digest, size: auxiliary.size), base] + chunks + overlays
        var annotations = MacOSImageContract.annotations(for: .sandbox)
        annotations[MacOSDiskChain.versionAnnotation] = "1"
        let manifest = Manifest(
            config: .init(mediaType: config.mediaType, digest: config.digest, size: config.size),
            layers: layers, annotations: annotations)
        let descriptor = try writeJSONBlob(encoder.encode(manifest), blobsDir: blobs, mediaType: MediaTypes.imageManifest)
        annotations["org.opencontainers.image.ref.name"] = reference
        let index = OCIIndex(
            schemaVersion: 2, mediaType: MediaTypes.index,
            manifests: [
                .init(
                    mediaType: descriptor.mediaType, digest: descriptor.digest, size: descriptor.size,
                    platform: .init(architecture: "arm64", os: "darwin"), annotations: annotations)
            ])
        try Data("{\"imageLayoutVersion\":\"1.0.0\"}\n".utf8).write(to: layout.appendingPathComponent("oci-layout"))
        try encoder.encode(index).write(to: layout.appendingPathComponent("index.json"))
        try createTar(fromLayout: layout, outputTar: outputTar, progress: progress)
    }

    /// Write an EFI sandbox as an OCI layout ready for distribution. Preserve the
    /// linux/arm64 index and role independently of the shared disk representation.
    static func packageLinuxEFI(disk: URL, output: URL, reference: String, progress: ProgressHandler? = nil) throws -> String {
        let fm = FileManager.default
        let size = try MacOSDiskChunker.logicalFileSize(disk)
        guard size > 0, size % 512 == 0, size <= MacOSDiskChain.maximumLogicalSize,
            try disk.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw MacOSImageContractError.invalidLinuxBootDisk }

        let staging = output.deletingLastPathComponent().appendingPathComponent(".efi-layout-\(UUID().uuidString)")
        guard !fm.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists) }
        let blobs = staging.appendingPathComponent("blobs/sha256")
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let (layers, _) = try chunkedDiskLayers(disk: disk, blobsDir: blobs, parentDiskSource: nil, progress: progress)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let config = ContainerizationOCI.Image(
            architecture: "arm64", os: "linux", config: .init(workingDir: "/"), rootfs: .init(type: "layers", diffIDs: []))
        let role = MacOSImageContract.annotations(for: .sandbox)
        let manifest = OCIManifest(
            schemaVersion: 2, mediaType: MediaTypes.imageManifest,
            config: try writeJSONBlob(encoder.encode(config), blobsDir: blobs, mediaType: MediaTypes.imageConfig),
            layers: layers, annotations: role)
        let descriptor = try writeJSONBlob(encoder.encode(manifest), blobsDir: blobs, mediaType: manifest.mediaType)
        let index = OCIIndex(
            schemaVersion: 2, mediaType: MediaTypes.index,
            manifests: [
                .init(
                    mediaType: descriptor.mediaType, digest: descriptor.digest, size: descriptor.size,
                    platform: .init(architecture: "arm64", os: "linux"), annotations: role)
            ])
        let root = try writeJSONBlob(encoder.encode(index), blobsDir: blobs, mediaType: MediaTypes.index)
        let tagged = OCIIndex(
            schemaVersion: 2, mediaType: MediaTypes.index,
            manifests: [
                .init(
                    mediaType: root.mediaType, digest: root.digest, size: root.size,
                    platform: nil, annotations: ["org.opencontainers.image.ref.name": reference])
            ])
        try Data(#"{"imageLayoutVersion":"1.0.0"}"#.utf8).write(to: staging.appendingPathComponent("oci-layout"))
        try encoder.encode(tagged).write(to: staging.appendingPathComponent("index.json"))
        try fm.moveItem(at: staging, to: output)
        return root.digest
    }

    private static func chunkedDiskLayers(
        disk: URL, blobsDir: URL, parentDiskSource: MacOSChunkedDiskSource?, progress: ProgressHandler?
    ) throws -> ([OCIDescriptor], [ChunkResult]) {
        // v1 chunked disk format
        let logicalSize = try MacOSDiskChunker.logicalFileSize(disk)
        let chunkingStartedAt = Date()
        let expectedChunkCount = Int((logicalSize + DiskLayout.defaultChunkSize - 1) / DiskLayout.defaultChunkSize)
        progress?("Chunking macOS disk image (\(expectedChunkCount) chunk(s))")
        let chunkResults = try MacOSDiskChunker.chunkDiskImage(
            diskImage: disk,
            blobsDir: blobsDir,
            parentDiskSource: parentDiskSource,
            progress: { update in
                guard shouldReportChunkProgress(update) else {
                    return
                }
                progress?(
                    "Chunked \(update.completedChunks)/\(update.totalChunks) disk chunk(s) "
                        + "(reused=\(update.reusedChunks), rebuilt=\(update.rebuiltChunks))"
                )
            }
        )
        let reusedChunkCount = chunkResults.filter(\.reusedFromParent).count
        let fastReusedChunkCount = chunkResults.filter(\.reusedWithoutRawDigest).count
        let rebuiltChunkCount = chunkResults.count - reusedChunkCount
        progress?("Finished disk chunking (reused=\(reusedChunkCount), rebuilt=\(rebuiltChunkCount))")
        MacOSExportProfiler.log(
            "chunkDiskImage: \(MacOSExportProfiler.format(Date().timeIntervalSince(chunkingStartedAt))) "
                + "(chunks=\(chunkResults.count), reused=\(reusedChunkCount), fastReused=\(fastReusedChunkCount), rebuilt=\(rebuiltChunkCount), uniqueBlobs=\(Set(chunkResults.map(\.blobDigest)).count))"
        )

        // Build DiskLayout
        let chunkInfos = chunkResults.map { result in
            DiskLayout.ChunkInfo(
                index: result.index,
                offset: result.chunkOffset,
                length: result.chunkLength,
                layerDigest: result.blobDigest,
                layerSize: result.blobSize,
                rawDigest: result.rawDigest,
                rawLength: result.rawLength
            )
        }
        let diskLayout = DiskLayout(
            logicalSize: logicalSize,
            chunks: chunkInfos
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let diskLayoutData = try encoder.encode(diskLayout)
        let diskLayoutDescriptor = try writeJSONBlob(
            diskLayoutData,
            blobsDir: blobsDir,
            mediaType: MacOSImageOCIMediaTypes.diskLayout
        )

        // Build chunk layer descriptors with annotations
        let chunkDescriptors: [OCIDescriptor] = chunkResults.map { result in
            OCIDescriptor(
                mediaType: MacOSImageOCIMediaTypes.diskChunk,
                digest: result.blobDigest,
                size: result.blobSize,
                platform: nil,
                annotations: [
                    "org.apple.container.macos.chunk.index": "\(result.index)",
                    "org.apple.container.macos.chunk.offset": "\(result.chunkOffset)",
                    "org.apple.container.macos.chunk.length": "\(result.chunkLength)",
                    "org.apple.container.macos.chunk.raw.digest": result.rawDigest,
                    "org.apple.container.macos.chunk.raw.length": "\(result.rawLength)",
                ]
            )
        }

        return ([diskLayoutDescriptor] + chunkDescriptors, chunkResults)
    }

    private static func createLayoutDirectory(
        from image: ImagePaths,
        reference: String?,
        role: MacOSImageRole,
        imageConfig: ContainerizationOCI.Image?,
        parentDiskSource: MacOSChunkedDiskSource?,
        temporaryRootDirectory: URL?,
        progress: ProgressHandler?
    ) throws -> LayoutDirectoryResult {
        let layoutStartedAt = Date()
        let fm = FileManager.default
        let layoutRoot = temporaryRootDirectory ?? fm.temporaryDirectory
        let layoutDir = layoutRoot.appendingPathComponent("macos-oci-layout-\(UUID().uuidString)")
        var shouldRemoveLayoutDirectory = true
        defer {
            if shouldRemoveLayoutDirectory {
                try? fm.removeItem(at: layoutDir)
            }
        }
        let blobsDir = layoutDir.appendingPathComponent("blobs/sha256")
        try fm.createDirectory(at: blobsDir, withIntermediateDirectories: true)

        // Use fixed timestamp for deterministic config digest
        let configValue =
            imageConfig
            ?? ContainerizationOCI.Image(
                created: "1970-01-01T00:00:00Z",
                architecture: "arm64",
                os: "darwin",
                config: nil,
                rootfs: .init(type: "layers", diffIDs: [])
            )
        let configData = try JSONEncoder().encode(configValue)
        let config = try writeJSONBlob(configData, blobsDir: blobsDir, mediaType: "application/vnd.oci.image.config.v1+json")

        let hardware = try addFileBlob(
            source: image.hardwareModel,
            blobsDir: blobsDir,
            mediaType: MacOSImageOCIMediaTypes.hardwareModel
        )
        let auxiliary = try addFileBlob(
            source: image.auxiliaryStorage,
            blobsDir: blobsDir,
            mediaType: MacOSImageOCIMediaTypes.auxiliaryStorage
        )

        let (diskLayers, chunkResults) = try chunkedDiskLayers(
            disk: image.diskImage, blobsDir: blobsDir, parentDiskSource: parentDiskSource, progress: progress
        )
        let layers = [hardware, auxiliary] + diskLayers

        let roleAnnotations = MacOSImageContract.annotations(for: role)

        let manifestValue = OCIManifest(
            schemaVersion: 2,
            mediaType: "application/vnd.oci.image.manifest.v1+json",
            config: config,
            layers: layers,
            annotations: roleAnnotations
        )
        let manifestData = try JSONEncoder().encode(manifestValue)
        let manifest = try writeJSONBlob(manifestData, blobsDir: blobsDir, mediaType: manifestValue.mediaType)

        var descriptorAnnotations = roleAnnotations
        if let reference {
            descriptorAnnotations["org.opencontainers.image.ref.name"] = reference
        }

        let index = OCIIndex(
            schemaVersion: 2,
            mediaType: "application/vnd.oci.image.index.v1+json",
            manifests: [
                .init(
                    mediaType: manifest.mediaType,
                    digest: manifest.digest,
                    size: manifest.size,
                    platform: .init(architecture: "arm64", os: "darwin"),
                    annotations: descriptorAnnotations
                )
            ]
        )
        let indexData = try JSONEncoder().encode(index)

        try Data("{\"imageLayoutVersion\":\"1.0.0\"}\n".utf8).write(to: layoutDir.appendingPathComponent("oci-layout"))
        try indexData.write(to: layoutDir.appendingPathComponent("index.json"))

        MacOSExportProfiler.log(
            "createLayoutDirectory.total: \(MacOSExportProfiler.format(Date().timeIntervalSince(layoutStartedAt)))"
        )
        shouldRemoveLayoutDirectory = false
        return LayoutDirectoryResult(layoutDirectory: layoutDir, chunkResults: chunkResults)
    }

    private static func createTar(fromLayout layoutDir: URL, outputTar: URL, progress: ProgressHandler?) throws {
        let totalStartedAt = Date()
        let fm = FileManager.default
        try fm.createDirectory(at: outputTar.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: outputTar.path) {
            try fm.removeItem(at: outputTar)
        }

        // Use tar with --remove-files equivalent: write each blob, then delete it
        // to avoid keeping the full layout directory and tar simultaneously.
        // BSD tar doesn't support --remove-files, so we enumerate files ourselves,
        // add them one at a time using tar -rf (append), and delete after appending.

        // First write the small metadata files (oci-layout, index.json)
        let smallFiles = ["oci-layout", "index.json"]
        let metadataTarStartedAt = Date()
        progress?("Writing OCI tar metadata")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-cf", outputTar.path, "-C", layoutDir.path] + smallFiles
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let err = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "unknown tar error"
            throw NSError(domain: "container.macos.package", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: err])
        }
        MacOSExportProfiler.log(
            "createTar.metadata: \(MacOSExportProfiler.format(Date().timeIntervalSince(metadataTarStartedAt)))"
        )

        // Append blob files one by one, deleting each after appending to free space
        let blobsDir = layoutDir.appendingPathComponent("blobs/sha256")
        let blobFiles = try fm.contentsOfDirectory(atPath: blobsDir.path)
        let blobAppendStartedAt = Date()
        progress?("Appending \(blobFiles.count) OCI blob(s) to tar")
        for (index, blob) in blobFiles.enumerated() {
            let appendProcess = Process()
            appendProcess.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            appendProcess.arguments = ["-rf", outputTar.path, "-C", layoutDir.path, "blobs/sha256/\(blob)"]
            let appendStderr = Pipe()
            appendProcess.standardError = appendStderr
            try appendProcess.run()
            appendProcess.waitUntilExit()
            guard appendProcess.terminationStatus == 0 else {
                let err = String(data: appendStderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "unknown tar error"
                throw NSError(domain: "container.macos.package", code: Int(appendProcess.terminationStatus), userInfo: [NSLocalizedDescriptionKey: err])
            }
            // Delete the blob to free disk space immediately
            try? fm.removeItem(at: blobsDir.appendingPathComponent(blob))
            let completedBlobCount = index + 1
            if shouldReportBlobAppendProgress(completed: completedBlobCount, total: blobFiles.count) {
                progress?("Appended \(completedBlobCount)/\(blobFiles.count) OCI blob(s) to tar")
            }
        }
        progress?("Finished OCI tar export")
        MacOSExportProfiler.log(
            "createTar.appendBlobs: \(MacOSExportProfiler.format(Date().timeIntervalSince(blobAppendStartedAt))) " + "(blobFiles=\(blobFiles.count))"
        )
        MacOSExportProfiler.log(
            "createTar.total: \(MacOSExportProfiler.format(Date().timeIntervalSince(totalStartedAt)))"
        )
    }

    private static func shouldReportChunkProgress(_ progress: MacOSDiskChunker.Progress) -> Bool {
        shouldReportProgressStep(completed: progress.completedChunks, total: progress.totalChunks)
    }

    private static func shouldReportBlobAppendProgress(completed: Int, total: Int) -> Bool {
        shouldReportProgressStep(completed: completed, total: total)
    }

    private static func shouldReportProgressStep(completed: Int, total: Int) -> Bool {
        guard total > 0 else {
            return false
        }
        if total <= 8 {
            return true
        }
        if completed == 1 || completed == total {
            return true
        }
        let interval = max(1, total / 8)
        return completed % interval == 0
    }

    private static func addFileBlob(source: URL, blobsDir: URL, mediaType: String) throws -> OCIDescriptor {
        let (digest, size) = try sha256AndSize(of: source)
        let dst = blobsDir.appendingPathComponent(digest)
        if !FileManager.default.fileExists(atPath: dst.path) {
            _ = try FilesystemClone.cloneOrCopyItem(at: source, to: dst)
        }
        return OCIDescriptor(mediaType: mediaType, digest: "sha256:\(digest)", size: size, platform: nil, annotations: nil)
    }

    private static func writeJSONBlob(_ data: Data, blobsDir: URL, mediaType: String) throws -> OCIDescriptor {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let path = blobsDir.appendingPathComponent(digest)
        if !FileManager.default.fileExists(atPath: path.path) {
            try data.write(to: path)
        }
        return OCIDescriptor(mediaType: mediaType, digest: "sha256:\(digest)", size: Int64(data.count), platform: nil, annotations: nil)
    }

    private static func sha256AndSize(of fileURL: URL) throws -> (String, Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer {
            try? handle.close()
        }

        var hasher = SHA256()
        var size: Int64 = 0
        while true {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else {
                break
            }
            size += Int64(data.count)
            hasher.update(data: data)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (digest, size)
    }
}

private struct OCIPlatform: Codable {
    let architecture: String
    let os: String
}

private struct LayoutDirectoryResult {
    let layoutDirectory: URL
    let chunkResults: [ChunkResult]
}

private struct OCIDescriptor: Codable {
    let mediaType: String
    let digest: String
    let size: Int64
    let platform: OCIPlatform?
    let annotations: [String: String]?
}

private struct OCIManifest: Codable {
    let schemaVersion: Int
    let mediaType: String
    let config: OCIDescriptor
    let layers: [OCIDescriptor]
    let annotations: [String: String]?
}

private struct OCIIndex: Codable {
    let schemaVersion: Int
    let mediaType: String
    let manifests: [OCIDescriptor]
}
