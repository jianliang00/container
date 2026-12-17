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

import ContainerAPIClient
import ContainerCRI
import ContainerKit
import ContainerResource
import ContainerizationOCI
import Foundation

public struct CRIShimImageRecord: Equatable, Sendable {
    public var reference: String
    public var digest: String
    public var mediaType: String
    public var size: UInt64
    public var annotations: [String: String]
    public var pinned: Bool
    var bootOS: ContainerConfiguration.MacOSGuestOptions.BootOS = .darwin
    var nativeASIFParentCount: Int?

    public init(
        reference: String,
        digest: String,
        mediaType: String = MediaTypes.index,
        size: UInt64,
        annotations: [String: String] = [:],
        pinned: Bool = false
    ) {
        self.reference = reference
        self.digest = digest
        self.mediaType = mediaType
        self.size = size
        self.annotations = annotations
        self.pinned = pinned
    }
}

public struct CRIShimImageFilesystemUsage: Equatable, Sendable {
    public var mountpoint: String
    public var usedBytes: UInt64
    public var inodesUsed: UInt64?
    public var timestampNanoseconds: Int64

    public init(
        mountpoint: String,
        usedBytes: UInt64,
        inodesUsed: UInt64? = nil,
        timestampNanoseconds: Int64
    ) {
        self.mountpoint = mountpoint
        self.usedBytes = usedBytes
        self.inodesUsed = inodesUsed
        self.timestampNanoseconds = timestampNanoseconds
    }
}

public protocol CRIShimImageManaging: Sendable {
    func listImages() async throws -> [CRIShimImageRecord]
    func listImages(matching reference: String?, protectedReferences: Set<String>) async throws -> [CRIShimImageRecord]
    func pullImage(reference: String, authentication: CRIShimImagePullAuthentication?) async throws -> CRIShimImageRecord
    func removeImages(references: [String]) async throws
    func imageFilesystemUsage() async throws -> CRIShimImageFilesystemUsage
}

extension CRIShimImageManaging {
    public func listImages(matching reference: String?, protectedReferences: Set<String>) async throws -> [CRIShimImageRecord] {
        let records = try await pinCRIInfrastructureImages(listImages(), protectedReferences: protectedReferences)
        guard let reference else { return records }
        return records.filter { $0.matches(reference: reference) }
    }
}

public struct ContainerKitCRIShimImageManager: CRIShimImageManaging {
    public var kit: ContainerKit
    private let metadataPaths = ImageMetadataPaths()

    public init(kit: ContainerKit = ContainerKit()) {
        self.kit = kit
    }

    public func listImages() async throws -> [CRIShimImageRecord] {
        try await listImages(matching: nil, protectedReferences: [])
    }

    public func listImages(matching reference: String?, protectedReferences: Set<String>) async throws -> [CRIShimImageRecord] {
        try await Self.resolve(kit.listImages(), matching: reference, protectedReferences: protectedReferences, metadataPaths: metadataPaths)
    }

    static func resolve(
        _ images: [ClientImage], matching reference: String?, protectedReferences: Set<String>,
        metadataPaths: ImageMetadataPaths = ImageMetadataPaths()
    ) async throws -> [CRIShimImageRecord] {
        // Pin across aliases before narrowing the inventory. Only matching images need OCI content reads.
        let inventory = pinCRIInfrastructureImages(images.map(CRIShimImageRecord.init(image:)), protectedReferences: protectedReferences)
        let indices = inventory.indices.filter { i in
            guard let reference else { return true }
            return inventory[i].matches(reference: reference)
        }
        var records = indices.map { inventory[$0] }
        // Bound concurrent content-service requests and keep the inventory's order for digest lookups.
        try await withThrowingTaskGroup(of: (Int, CRIShimImageRecord).self) { group in
            for (position, i) in indices.enumerated() {
                if position >= 4, let (index, record) = try await group.next() {
                    records[index] = record
                }
                try Task.checkCancellation()
                group.addTask {
                    var image = images[i]
                    image.metadataPaths = metadataPaths
                    var record = try await CRIShimImageRecord.resolve(image: image)
                    record.pinned = inventory[i].pinned
                    return (position, record)
                }
            }
            for try await (index, record) in group {
                records[index] = record
            }
        }
        return records
    }

    public func pullImage(
        reference: String,
        authentication: CRIShimImagePullAuthentication?
    ) async throws -> CRIShimImageRecord {
        let image = try await kit.pullImage(reference: reference, authentication: authentication?.clientAuthentication)
        return try await CRIShimImageRecord.resolve(image: image)
    }

    public func removeImages(references: [String]) async throws {
        guard !references.isEmpty else {
            return
        }

        for reference in references {
            try await kit.deleteImage(reference: reference, garbageCollect: false)
        }
        _ = try await ClientImage.cleanUpOrphanedBlobs()
    }

    public func imageFilesystemUsage() async throws -> CRIShimImageFilesystemUsage {
        async let diskUsage = kit.diskUsage()
        async let health = kit.health()
        let (usage, healthSnapshot) = try await (diskUsage, health)
        return CRIShimImageFilesystemUsage(
            mountpoint: healthSnapshot.appRoot.path,
            usedBytes: runtimeManagedFilesystemUsedBytes(usage),
            timestampNanoseconds: currentUnixTimeNanoseconds()
        )
    }
}

public enum CRIShimImagePullAuthentication: Equatable, Sendable {
    case basic(username: String, password: String)
    case bearer(token: String)

    public static func resolve(_ request: Runtime_V1_PullImageRequest) throws -> CRIShimImagePullAuthentication? {
        guard request.hasAuth else {
            return nil
        }
        return try resolve(request.auth)
    }

    public static func resolve(_ authConfig: Runtime_V1_AuthConfig) throws -> CRIShimImagePullAuthentication? {
        let registryToken = authConfig.registryToken.trimmed
        if !registryToken.isEmpty {
            return .bearer(token: registryToken)
        }

        let identityToken = authConfig.identityToken.trimmed
        if !identityToken.isEmpty {
            return .bearer(token: identityToken)
        }

        let username = authConfig.username
        let password = authConfig.password
        if !username.isEmpty || !password.isEmpty {
            return .basic(username: username, password: password)
        }

        let encodedAuth = authConfig.auth.trimmed
        guard !encodedAuth.isEmpty else {
            return nil
        }
        guard let decodedData = Data(base64Encoded: encodedAuth),
            let decoded = String(data: decodedData, encoding: .utf8)
        else {
            throw CRIShimError.invalidArgument("image auth field is not valid base64")
        }
        let parts = decoded.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw CRIShimError.invalidArgument("image auth field must decode to username:password")
        }
        return .basic(username: String(parts[0]), password: String(parts[1]))
    }

    var clientAuthentication: ClientImagePullAuthentication {
        switch self {
        case .basic(let username, let password):
            return .basic(username: username, password: password)
        case .bearer(let token):
            return .bearer(token: token)
        }
    }
}

extension CRIShimImageRecord {
    init(image: ContainerAPIClient.ClientImage) {
        let descriptorSize = image.descriptor.size
        self.init(
            reference: image.reference,
            digest: image.digest,
            mediaType: image.descriptor.mediaType,
            size: UInt64(max(0, descriptorSize)),
            annotations: image.descriptor.annotations ?? [:],
            pinned: false
        )
    }

    static func resolve(image: ContainerAPIClient.ClientImage) async throws -> CRIShimImageRecord {
        var record = CRIShimImageRecord(image: image)
        let index = try await image.index()
        record.bootOS = MacOSImageContract.sandboxBootOS(in: index) ?? .darwin
        let details = try await image.resolvedDetails(for: Platform(arch: "arm64", os: record.bootOS.rawValue), in: index)
        record.size = UInt64(max(0, details.size))
        record.annotations = details.annotations
        if record.bootOS == .darwin, let manifest = details.manifest,
            manifest.annotations?[MacOSDiskChain.versionAnnotation] != nil,
            case .derived(_, _, let chain) = try MacOSImageLayers(manifest: manifest)
        {
            record.nativeASIFParentCount = chain.overlays.count
        }
        return record
    }

    func matches(reference: String) -> Bool {
        self.reference == reference || digest == reference || repoDigests.contains(reference)
            || (reference.contains("@") && reference.split(separator: "@").last.map(String.init) == digest)
    }

    var repoDigests: [String] {
        guard !reference.contains("@"), !digest.isEmpty else {
            return reference.contains("@") ? [reference] : []
        }

        let tagSeparator = tagSeparator(in: reference)
        let baseReference =
            if let tagSeparator {
                String(reference[..<tagSeparator])
            } else {
                reference
            }
        return ["\(baseReference)@\(digest)"]
    }
}

func pinCRIInfrastructureImages(_ images: [CRIShimImageRecord], protectedReferences: Set<String> = []) -> [CRIShimImageRecord] {
    let pinnedDigests = Set(
        images.filter { image in
            image.pinned || protectedReferences.contains { image.matches(reference: $0) }
        }.map(\.digest))
    return images.map { image in
        var result = image
        result.pinned = pinnedDigests.contains(image.digest)
        return result
    }
}

func removableCRIImageReferences(_ images: [CRIShimImageRecord], reference: String, protectedReferences: Set<String> = []) throws -> [String] {
    let matches = images.filter { $0.matches(reference: reference) }
    let digests = Set(matches.map(\.digest))
    guard !pinCRIInfrastructureImages(images, protectedReferences: protectedReferences).contains(where: { digests.contains($0.digest) && $0.pinned }) else {
        throw CRIShimError.invalidArgument("image \(reference) is pinned by the runtime and cannot be garbage collected")
    }
    return Array(Set(matches.map(\.reference))).sorted()
}

func runtimeManagedFilesystemUsedBytes(_ usage: DiskUsageStats) -> UInt64 {
    [
        usage.images,
        usage.rebuildCache,
        usage.guestDiskCache,
        usage.containers,
        usage.volumes,
    ].reduce(0) { $0 + $1.sizeInBytes }
}

func validateCRIShimImage(
    _ image: CRIShimImageRecord,
    expectedRole: MacOSImageRole,
    requestedReference: String
) throws {
    guard !image.digest.trimmed.isEmpty else {
        throw CRIShimError.invalidArgument("image \(requestedReference) is missing a resolved digest")
    }
    guard !image.mediaType.trimmed.isEmpty else {
        throw CRIShimError.invalidArgument("image \(requestedReference) is missing a descriptor media type")
    }

    do {
        guard let role = try MacOSImageContract.role(descriptorAnnotations: image.annotations) else {
            if expectedRole == .sandbox && image.bootOS == .darwin {
                return
            }
            throw MacOSImageContractError.missingRoleAnnotation
        }
        guard role == expectedRole else {
            throw expectedRole == .sandbox
                ? MacOSImageContractError.sandboxImageRequired
                : MacOSImageContractError.workloadImageRequired
        }
        if expectedRole == .workload {
            guard let format = try MacOSImageContract.workloadFormat(descriptorAnnotations: image.annotations) else {
                throw MacOSImageContractError.missingWorkloadFormatAnnotation
            }
            guard format == .v1 else {
                throw MacOSImageContractError.invalidWorkloadFormatAnnotation(format.rawValue)
            }
        }
    } catch let error as MacOSImageContractError {
        throw CRIShimError.invalidArgument(
            "image \(requestedReference) cannot be used as a macOS \(expectedRole.rawValue) image: \(error.localizedDescription)"
        )
    }
}

private func tagSeparator(in reference: String) -> String.Index? {
    guard let colon = reference.lastIndex(of: ":") else {
        return nil
    }
    guard let slash = reference.lastIndex(of: "/") else {
        return colon
    }
    return colon > slash ? colon : nil
}

private func currentUnixTimeNanoseconds() -> Int64 {
    Int64((Date().timeIntervalSince1970 * 1_000_000_000).rounded())
}

public enum CRIShimImageReference {
    public static func resolve(_ spec: Runtime_V1_ImageSpec) throws -> String {
        let image = spec.image.trimmed
        if !image.isEmpty {
            return image
        }

        let userSpecifiedImage = spec.userSpecifiedImage.trimmed
        if !userSpecifiedImage.isEmpty {
            return userSpecifiedImage
        }

        throw CRIShimError.invalidArgument("image reference is required")
    }
}
