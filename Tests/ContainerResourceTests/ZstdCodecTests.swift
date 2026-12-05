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

import Foundation
import Synchronization
import Testing
import libzstd

@testable import ContainerResource

struct ZstdCodecTests {
    @Test
    func decompressesFrameWithoutExternalBinary() throws {
        let tempDirectory = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let payload = Data("builtin zstd decoder".utf8)
        let compressed = try Self.compressZstd(payload)
        let compressedURL = tempDirectory.appendingPathComponent("payload.zst")
        let outputURL = tempDirectory.appendingPathComponent("payload")
        try compressed.write(to: compressedURL)

        try ZstdCodec.decompress(input: compressedURL, output: outputURL)

        #expect(try Data(contentsOf: outputURL) == payload)
    }

    @Test
    func decompressesIntoUnlinkedTemporaryTar() throws {
        let tempDirectory = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDirectory) }
        let payload = Data("anonymous rebuild tar".utf8)
        let compressedURL = tempDirectory.appendingPathComponent("payload.zst")
        try Self.compressZstd(payload).write(to: compressedURL)

        let fd = try MacOSDiskRebuilder.createTemporaryTar()
        defer { close(fd) }
        var metadata = stat()
        #expect(fstat(fd, &metadata) == 0)
        #expect(metadata.st_nlink == 0)
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC != 0)

        try ZstdCodec.decompress(input: compressedURL, outputFD: fd)
        #expect(lseek(fd, 0, SEEK_SET) == 0)
        var actual = [UInt8](repeating: 0, count: payload.count)
        #expect(read(fd, &actual, actual.count) == payload.count)
        #expect(Data(actual) == payload)
    }

    @Test
    func compressesFrameWithoutExternalBinary() throws {
        let tempDirectory = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let payload = Data("builtin zstd encoder".utf8)
        let inputURL = tempDirectory.appendingPathComponent("payload")
        let compressedURL = tempDirectory.appendingPathComponent("payload.zst")
        let outputURL = tempDirectory.appendingPathComponent("payload.out")
        try payload.write(to: inputURL)

        try ZstdCodec.compress(input: inputURL, output: compressedURL, level: 3, includeChecksum: false)
        try ZstdCodec.decompress(input: compressedURL, output: outputURL)

        #expect(try Data(contentsOf: outputURL) == payload)
    }

    @Test
    func concurrentRebuildsReuseOneDiskAndRecoverAfterFailure() throws {
        let tempDirectory = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let extents = [
            (offset: Int64(1), length: Int64(3), data: Data("abc".utf8)),
            (offset: Int64(8), length: Int64(2), data: Data("YZ".utf8)),
        ]
        let chunkLength: Int64 = 12
        let tarData = try Self.makeSparseChunkTar(chunkLength: chunkLength, extents: extents)
        let compressedData = try Self.compressZstd(tarData)
        let blobDigest = "sha256:test-chunk"
        let blobURL = tempDirectory.appendingPathComponent("chunk.tar.zst")
        let outputURL = tempDirectory.appendingPathComponent("Disk.img")
        try compressedData.write(to: blobURL)

        let layout = DiskLayout(
            logicalSize: chunkLength,
            chunkSize: chunkLength,
            chunks: [
                .init(
                    index: 0,
                    offset: 0,
                    length: chunkLength,
                    layerDigest: blobDigest,
                    layerSize: Int64(compressedData.count),
                    rawDigest: "sha256:unused",
                    rawLength: chunkLength
                )
            ]
        )

        #expect(throws: MacOSDiskRebuilder.RebuildError.self) {
            try MacOSDiskRebuilder.rebuild(layout: layout, chunkBlobPaths: [:], outputPath: outputURL)
        }
        #expect(!FileManager.default.fileExists(atPath: outputURL.path))
        let stale = outputURL.deletingLastPathComponent().appendingPathComponent(".rebuild-\(UUID().uuidString).tmp")
        try Data("interrupted output".utf8).write(to: stale)
        let result = Mutex((rebuildCount: 0, errors: [String]()))
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                try MacOSDiskRebuilder.rebuild(
                    layout: layout,
                    chunkBlobPaths: [blobDigest: blobURL],
                    outputPath: outputURL,
                    progressHandler: { _, _ in
                        result.withLock { $0.rebuildCount += 1 }
                    }
                )
            } catch {
                result.withLock { $0.errors.append(String(describing: error)) }
            }
        }
        #expect(result.withLock { $0.errors.isEmpty })
        #expect(result.withLock { $0.rebuildCount } == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(MacOSDiskRebuilder.cacheExists(at: outputURL, expectedSize: chunkLength, requireCompletedCache: true))
        #expect(!MacOSDiskRebuilder.cacheExists(at: outputURL, expectedSize: chunkLength + 1, requireCompletedCache: true))
        // Cache reuse must not reopen a chunk that image maintenance has removed.
        try FileManager.default.removeItem(at: blobURL)
        try MacOSDiskRebuilder.rebuild(layout: layout, chunkBlobPaths: [:], outputPath: outputURL)

        let rebuilt = try Data(contentsOf: outputURL)
        #expect(rebuilt.count == Int(chunkLength))
        #expect(Array(rebuilt) == [0, 97, 98, 99, 0, 0, 0, 0, 89, 90, 0, 0])
        // A replacement with the same length does not inherit the completed rebuild's identity.
        try Data(repeating: 0, count: Int(chunkLength)).write(to: outputURL, options: .atomic)
        #expect(!MacOSDiskRebuilder.cacheExists(at: outputURL, expectedSize: chunkLength, requireCompletedCache: true))
        #expect(throws: MacOSDiskRebuilder.RebuildError.self) {
            try MacOSDiskRebuilder.rebuild(layout: layout, chunkBlobPaths: [:], outputPath: outputURL, requireCompletedCache: true)
        }
    }

    @Test
    func rebuildsMultipleChunksInParallelWithoutExternalBinary() throws {
        let tempDirectory = try Self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let chunkLength: Int64 = 16
        let chunkPayloads: [[UInt8]] = [
            [65, 0, 0, 66, 67, 0, 0, 0, 68, 0, 0, 0, 69, 70, 0, 0],
            [0, 49, 50, 0, 0, 51, 0, 0, 52, 53, 0, 0, 0, 54, 0, 55],
            [90, 0, 89, 0, 88, 0, 87, 0, 86, 0, 85, 0, 84, 0, 83, 0],
        ]
        let outputURL = tempDirectory.appendingPathComponent("Disk.img")
        let progressLock = NSLock()
        var progressUpdates: [(completed: Int, total: Int)] = []

        var chunks: [DiskLayout.ChunkInfo] = []
        var blobPaths: [String: URL] = [:]
        for (index, payload) in chunkPayloads.enumerated() {
            let extents = Self.sparseExtents(for: payload)
            let tarData = try Self.makeSparseChunkTar(chunkLength: chunkLength, extents: extents)
            let compressedData = try Self.compressZstd(tarData)
            let digest = "sha256:test-chunk-\(index)"
            let blobURL = tempDirectory.appendingPathComponent("chunk-\(index).tar.zst")
            try compressedData.write(to: blobURL)

            chunks.append(
                .init(
                    index: index,
                    offset: Int64(index) * chunkLength,
                    length: chunkLength,
                    layerDigest: digest,
                    layerSize: Int64(compressedData.count),
                    rawDigest: "sha256:unused-\(index)",
                    rawLength: chunkLength
                )
            )
            blobPaths[digest] = blobURL
        }

        let layout = DiskLayout(
            logicalSize: chunkLength * Int64(chunkPayloads.count),
            chunkSize: chunkLength,
            chunks: chunks
        )

        try MacOSDiskRebuilder.rebuild(
            layout: layout,
            chunkBlobPaths: blobPaths,
            outputPath: outputURL,
            progressHandler: { completed, total in
                progressLock.withLock {
                    progressUpdates.append((completed, total))
                }
            },
            maxConcurrentChunks: 2
        )

        let rebuilt = try Data(contentsOf: outputURL)
        let expected = Data(chunkPayloads.flatMap { $0 })
        #expect(rebuilt == expected)
        #expect(progressUpdates.map(\.completed) == [1, 2, 3])
        #expect(progressUpdates.map(\.total) == [3, 3, 3])
    }

    private static func compressZstd(_ data: Data, level: Int32 = 3) throws -> Data {
        guard let context = ZSTD_createCCtx() else {
            throw CompressionError(message: "failed to create zstd compression context")
        }
        defer { ZSTD_freeCCtx(context) }

        let bound = ZSTD_compressBound(data.count)
        var output = [UInt8](repeating: 0, count: bound)
        let compressedSize = try data.withUnsafeBytes { bytes -> Int in
            try output.withUnsafeMutableBytes { outputBytes -> Int in
                let result = ZSTD_compressCCtx(
                    context,
                    outputBytes.baseAddress,
                    outputBytes.count,
                    bytes.baseAddress,
                    bytes.count,
                    level
                )
                guard ZSTD_isError(result) == 0 else {
                    throw CompressionError(message: String(cString: ZSTD_getErrorName(result)))
                }
                return result
            }
        }

        return Data(output.prefix(compressedSize))
    }

    private static func makeSparseChunkTar(
        chunkLength: Int64,
        extents: [(offset: Int64, length: Int64, data: Data)]
    ) throws -> Data {
        let actualDataSize = extents.reduce(Int64(0)) { $0 + $1.length }
        let paxRecords = [
            paxRecord(
                key: "GNU.sparse.map",
                value: extents.map { "\($0.offset),\($0.length)" }.joined(separator: ",")
            ),
            paxRecord(key: "GNU.sparse.name", value: "disk.chunk"),
            paxRecord(key: "GNU.sparse.realsize", value: "\(chunkLength)"),
        ]
        let paxData = Data(paxRecords.joined().utf8)

        var tarData = Data()
        tarData.append(Data(buildUstarHeader(name: "PaxHeader/disk.chunk", size: Int64(paxData.count), typeflag: "x")))
        tarData.append(paxData)
        appendPadding(to: &tarData, size: Int64(paxData.count))
        tarData.append(Data(buildUstarHeader(name: "GNUSparseFile.0/disk.chunk", size: actualDataSize, typeflag: "0")))
        for extent in extents {
            #expect(extent.data.count == Int(extent.length))
            tarData.append(extent.data)
        }
        appendPadding(to: &tarData, size: actualDataSize)
        tarData.append(Data(repeating: 0, count: 1024))
        return tarData
    }

    private static func paxRecord(key: String, value: String) -> String {
        let body = " \(key)=\(value)\n"
        for digits in 1...20 {
            let length = digits + body.utf8.count
            let prefix = "\(length)"
            if prefix.count == digits {
                return "\(prefix)\(body)"
            }
        }
        fatalError("unreachable")
    }

    private static func buildUstarHeader(name: String, size: Int64, typeflag: Character) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: 512)
        writeString(&header, offset: 0, value: name, maxLength: 100)
        writeOctal(&header, offset: 100, value: 0o644, width: 8)
        writeOctal(&header, offset: 108, value: 0, width: 8)
        writeOctal(&header, offset: 116, value: 0, width: 8)
        writeOctal(&header, offset: 124, value: UInt64(size), width: 12)
        writeOctal(&header, offset: 136, value: 0, width: 12)
        header[156] = UInt8(typeflag.asciiValue!)
        writeString(&header, offset: 257, value: "ustar", maxLength: 6)
        header[263] = UInt8(Character("0").asciiValue!)
        header[264] = UInt8(Character("0").asciiValue!)
        for index in 148..<156 {
            header[index] = 0x20
        }
        let checksum = header.reduce(0) { $0 + UInt32($1) }
        writeOctal(&header, offset: 148, value: UInt64(checksum), width: 7)
        header[155] = 0x20
        return header
    }

    private static func writeString(_ header: inout [UInt8], offset: Int, value: String, maxLength: Int) {
        let bytes = [UInt8](value.utf8)
        let count = min(bytes.count, maxLength - 1)
        for index in 0..<count {
            header[offset + index] = bytes[index]
        }
    }

    private static func writeOctal(_ header: inout [UInt8], offset: Int, value: UInt64, width: Int) {
        let octal = String(value, radix: 8)
        let padded = String(repeating: "0", count: max(0, width - 1 - octal.count)) + octal
        let bytes = [UInt8](padded.utf8)
        let count = min(bytes.count, width - 1)
        for index in 0..<count {
            header[offset + index] = bytes[index]
        }
        header[offset + count] = 0
    }

    private static func appendPadding(to data: inout Data, size: Int64) {
        let remainder = Int(size % 512)
        if remainder > 0 {
            data.append(Data(repeating: 0, count: 512 - remainder))
        }
    }

    private static func sparseExtents(for bytes: [UInt8]) -> [(offset: Int64, length: Int64, data: Data)] {
        var extents: [(offset: Int64, length: Int64, data: Data)] = []
        var startIndex: Int?

        for (index, byte) in bytes.enumerated() {
            if byte != 0 {
                if startIndex == nil {
                    startIndex = index
                }
                continue
            }
            if startIndex != nil {
                let currentStartIndex = startIndex!
                extents.append(
                    (
                        offset: Int64(currentStartIndex),
                        length: Int64(index - currentStartIndex),
                        data: Data(bytes[currentStartIndex..<index])
                    )
                )
                startIndex = nil
            }
        }

        if startIndex != nil {
            let currentStartIndex = startIndex!
            extents.append(
                (
                    offset: Int64(currentStartIndex),
                    length: Int64(bytes.count - currentStartIndex),
                    data: Data(bytes[currentStartIndex..<bytes.count])
                )
            )
        }

        return extents
    }

    private static func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zstd-decompressor-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private struct CompressionError: Error, CustomStringConvertible {
        let message: String

        var description: String {
            message
        }
    }
}
