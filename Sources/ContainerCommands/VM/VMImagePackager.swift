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
import ContainerResource
import ContainerizationOCI
import CryptoKit
import Foundation

/// OCI disk layout shared by VM boot disks and native macOS image archives.
enum VMImagePackager {
    typealias ProgressHandler = @Sendable (String) -> Void

    /// Write an EFI sandbox as an OCI layout ready for distribution. Preserve the
    /// linux/arm64 index and role independently of the shared disk representation.
    static func packageLinuxEFI(disk: URL, output: URL, reference: String) throws -> String {
        let ref = try Reference.parse(reference)
        guard ref.digest == nil else { throw ValidationError("Use a name or tag for --reference. The output digest is computed during packaging.") }
        let fm = FileManager.default
        let size = try MacOSDiskChunker.logicalFileSize(disk)
        guard size > 0, size % 512 == 0, size <= MacOSDiskChain.maximumLogicalSize,
            try disk.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw ValidationError("Expected a nonempty raw disk file with a sector-aligned size of at most 1 TiB.") }
        // Ubuntu cloud images may use the .img extension for both raw and QCOW disks.
        let file = try FileHandle(forReadingFrom: disk)
        defer { try? file.close() }
        if try file.read(upToCount: 4) == Data([0x51, 0x46, 0x49, 0xfb]) {
            throw ValidationError("Convert the QCOW disk to a raw EFI disk before packaging.")
        }

        let staging = output.deletingLastPathComponent().appendingPathComponent(".efi-layout-\(UUID().uuidString)")
        guard !fm.fileExists(atPath: output.path) else { throw CocoaError(.fileWriteFileExists) }
        let blobs = staging.appendingPathComponent("blobs/sha256")
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let (layers, _) = try chunkedDiskLayers(disk: disk, blobsDir: blobs, parentDiskSource: nil, progress: nil)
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

    static func chunkedDiskLayers(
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
                guard shouldReportProgressStep(completed: update.completedChunks, total: update.totalChunks) else {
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

    static func shouldReportProgressStep(completed: Int, total: Int) -> Bool {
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

    static func writeJSONBlob(_ data: Data, blobsDir: URL, mediaType: String) throws -> OCIDescriptor {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let path = blobsDir.appendingPathComponent(digest)
        if !FileManager.default.fileExists(atPath: path.path) {
            try data.write(to: path)
        }
        return OCIDescriptor(mediaType: mediaType, digest: "sha256:\(digest)", size: Int64(data.count), platform: nil, annotations: nil)
    }
}

struct OCIPlatform: Codable {
    let architecture: String
    let os: String
}

struct OCIDescriptor: Codable {
    let mediaType: String
    let digest: String
    let size: Int64
    let platform: OCIPlatform?
    let annotations: [String: String]?
}

struct OCIManifest: Codable {
    let schemaVersion: Int
    let mediaType: String
    let config: OCIDescriptor
    let layers: [OCIDescriptor]
    let annotations: [String: String]?
}

struct OCIIndex: Codable {
    let schemaVersion: Int
    let mediaType: String
    let manifests: [OCIDescriptor]
}
