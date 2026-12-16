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

import ContainerImagesService
import ContainerResource
import Containerization
import ContainerizationOCI
import Foundation
import Testing

struct LinuxEFISnapshotTests {
    @Test
    func diskImageSkipsRootFilesystemUnpack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }

        let content = try LocalContentStore(path: directory.appendingPathComponent("content"))
        let config = Descriptor(mediaType: MediaTypes.imageConfig, digest: "sha256:config", size: 1)
        let disk = Descriptor(mediaType: MacOSImageContract.linuxBootDiskMediaType, digest: "sha256:disk", size: 4096)
        let manifest = Manifest(config: config, layers: [disk], annotations: MacOSImageContract.annotations(for: .sandbox))
        let manifestBytes = try JSONEncoder().encode(manifest)
        let platform = Platform(arch: "arm64", os: "linux")
        let descriptor = Descriptor(mediaType: MediaTypes.imageManifest, digest: "sha256:manifest", size: Int64(manifestBytes.count), platform: platform)
        let indexBytes = try JSONEncoder().encode(Index(manifests: [descriptor]))
        try await content.ingest { root in
            try indexBytes.write(to: root.appendingPathComponent("index"))
            try manifestBytes.write(to: root.appendingPathComponent("manifest"))
        }
        let image = Containerization.Image(
            description: .init(reference: "localhost/efi:test", descriptor: .init(mediaType: MediaTypes.index, digest: "sha256:index", size: Int64(indexBytes.count))),
            contentStore: content)
        let snapshots = try SnapshotStore(
            path: directory,
            unpackStrategy: { _, _ in
                Issue.record("EFI boot disks must bypass the root filesystem unpacker")
                return nil
            }, log: nil)
        try await snapshots.unpack(image: image, progressUpdate: nil)
    }
}
