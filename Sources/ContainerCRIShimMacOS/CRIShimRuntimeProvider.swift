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

import ContainerCRI
import Foundation

/// A transport opened after the streaming server validates the request.
/// Capture the workload identity at registration and revalidate it on each open.
public typealias CRIShimPortOpener = @Sendable (UInt32) async throws -> FileHandle

/// A trusted, in-process handler for workloads managed outside ContainerKit.
/// The provider owns state transitions in the shared metadata store, including
/// recovery on startup. The shim continues to serve listing, status and streams.
public protocol CRIShimRuntimeProvider: Sendable {
    var handler: String { get }
    var images: (any CRIShimImageProvider)? { get }
    func reconcile() async throws
    func run(_ request: Runtime_V1_RunPodSandboxRequest, resources: CRIShimPodResourceRequest) async throws -> Runtime_V1_RunPodSandboxResponse
    func create(_ request: Runtime_V1_CreateContainerRequest, in sandbox: CRIShimSandboxMetadata) async throws -> Runtime_V1_CreateContainerResponse
    func start(_ metadata: CRIShimContainerMetadata) async throws
    func stop(_ id: String, remove: Bool) async throws
    func stopSandbox(_ id: String, remove: Bool) async throws
    func execSync(_ request: Runtime_V1_ExecSyncRequest, in container: CRIShimContainerMetadata) async throws -> Runtime_V1_ExecSyncResponse
    func preparePortForward(_ ports: [UInt32], sandboxID: String) async throws -> CRIShimPortOpener
}

/// Image RPCs may arrive before a sandbox exists. Only explicitly claimed
/// references are dispatched to this provider, including cache misses.
public protocol CRIShimImageProvider: Sendable {
    func handles(_ reference: String) -> Bool
    func list() async throws -> [CRIShimImageRecord]
    func status(_ reference: String) async throws -> CRIShimImageRecord?
    func pull(_ reference: String, request: Runtime_V1_PullImageRequest) async throws -> CRIShimImageRecord
    func remove(_ reference: String) async throws
}
