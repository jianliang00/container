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
import Testing

@testable import ContainerCRIShimMacOS
@testable import ContainerKit
@testable import ContainerResource

struct CRIShimReconcileTests {
    @Test
    func providerDiscoveryAndResourceBudgets() throws {
        let config = CRIShimConfig(runtimeHandlers: ["macos": .init()])
        #expect(runtimeHandlers(from: config, additional: nil).map(\.name) == ["", "macos"])
        #expect(runtimeHandlers(from: config, additional: "external").map(\.name) == ["", "external", "macos"])
        var annotations = [
            CRIShimPodResourceAnnotation.version: "v1alpha2",
            CRIShimPodResourceAnnotation.cpuMillis: "1250",
            CRIShimPodResourceAnnotation.memoryBytes: "4294967296",
        ]
        let request = try CRIShimPodResourceRequest(annotations: annotations)
        #expect(request.cpuMillis == 1250)
        #expect(request.memoryBytes == 4_294_967_296)
        #expect(try CRIShimPodResourceRequest(annotations: [:]).cpuMillis == nil)
        for key in [CRIShimPodResourceAnnotation.cpuMillis, CRIShimPodResourceAnnotation.memoryBytes] {
            var invalid = annotations
            invalid[key] = "0"
            #expect(throws: CRIShimError.self) { try CRIShimPodResourceRequest(annotations: invalid) }
        }
        annotations.removeValue(forKey: CRIShimPodResourceAnnotation.version)
        #expect(throws: CRIShimError.self) { try CRIShimPodResourceRequest(annotations: annotations) }
    }

    @Test
    func executorLeavesProviderResourcesToTheirOwner() throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CRIShimMetadataStore(rootURL: root)
        let now = Date()
        for handler in ["macos", "external"] {
            try store.upsertSandbox(
                CRIShimSandboxMetadata(
                    id: handler, runtimeHandler: handler, sandboxImage: "example.com/image:1",
                    state: .released, createdAt: now, updatedAt: now))
            try store.upsertContainer(
                CRIShimContainerMetadata(
                    id: handler + "-workload", sandboxID: handler, name: "guest",
                    image: "example.com/image:1", runtimeHandler: handler, state: .removed, createdAt: now))
        }
        _ = try CRIShimReconcileExecutor().execute(
            metadataStore: store, runtimeSnapshots: CRIShimRuntimeSnapshotInventory(), excludingHandler: "external")
        #expect(try store.listSandboxes().map(\.id) == ["external"])
        #expect(try store.listContainers().map(\.id) == ["external-workload"])
    }

    @Test
    func portOpenerDoesNotFallBackToDefaultRuntime() async throws {
        let expected = FileHandle.nullDevice
        let invocation = CRIShimPortForwardInvocation(
            opener: { port in
                guard port == 8080 else { throw CRIShimError.unsupported("unbound port") }
                return expected
            },
            sandboxID: "sandbox", ports: [8080])
        let runtime = ContainerKitCRIShimRuntimeManager()
        let handle = try await invocation.open(port: 8080, using: runtime)
        #expect(handle === expected)
        await #expect(throws: CRIShimError.unsupported("unbound port")) {
            try await invocation.open(port: 8081, using: runtime)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func stableRuntimeIdentityKeepsCanonicalMetadataAndLeaseAcrossReconcile(mismatchedRuntimeIdentity: Bool, persistedMetadata: Bool) throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try CRIShimMetadataStore(rootURL: root)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let metadata = CRIShimSandboxMetadata(
            id: "cri-sandbox", runtimeSandboxID: "persistent-runtime", podUID: "pod-1",
            runtimeHandler: "macos", sandboxImage: "image:v1",
            annotations: [
                CRIShimMachineStateAnnotation.enabled: "true",
                CRIShimMachineStateAnnotation.persistenceID: "persistent-runtime",
                CRIShimMachineStateAnnotation.storageGeneration: "1",
            ], state: .stopped, createdAt: now, updatedAt: now
        )
        if persistedMetadata { try store.upsertSandbox(metadata) }
        let configuration = try makeSandboxConfiguration(
            id: mismatchedRuntimeIdentity ? "unrelated-runtime" : metadata.runtimeSandboxID,
            labels: [CRIShimCoreLabel.sandboxMetadata: makeCRIShimCoreMetadataLabel(metadata)]
        )
        let snapshot = SandboxSnapshot(configuration: configuration, status: .stopped, networks: [], containers: [], workloads: [])
        let lease = CRIShimMachineStateLease(
            persistenceID: metadata.runtimeSandboxID, podUID: "pod-1", sandboxID: metadata.id,
            runtimeSandboxID: metadata.runtimeSandboxID, storageGeneration: 1
        )
        if mismatchedRuntimeIdentity {
            #expect(snapshot.criShimSandboxID == nil)
            #expect(throws: CRIShimError.self) {
                try validateMachineStateLeaseCoverage(metadataStore: store, runtimeSnapshots: [snapshot], leases: [lease])
            }
            return
        }
        for _ in 0..<2 {
            try validateMachineStateLeaseCoverage(metadataStore: store, runtimeSnapshots: [snapshot], leases: [lease])
            try CRIShimReconcileExecutor().execute(metadataStore: store, runtimeSnapshots: .init(sandboxes: [snapshot]), now: now)
            #expect(try store.listSandboxes().map(\.id) == [metadata.id])
            #expect(try store.sandbox(id: metadata.id)?.runtimeSandboxID == metadata.runtimeSandboxID)
        }
    }

    @Test
    func planIncludesCreateUpdateDeleteAndReleaseOperations() {
        let storedSandbox = CRIShimSandboxMetadata(
            id: "sandbox-1",
            runtimeHandler: "macos",
            sandboxImage: "image:v1",
            network: "default",
            labels: ["app": "demo"],
            state: .running,
            createdAt: .init(),
            updatedAt: .init()
        )
        let storedContainer = CRIShimContainerMetadata(
            id: "container-1",
            sandboxID: "sandbox-1",
            name: "workload",
            image: "image:v1",
            runtimeHandler: "macos",
            state: .running,
            createdAt: .init(),
            startedAt: nil,
            exitedAt: nil
        )
        let snapshot = CRIShimMetadataSnapshot(
            sandboxes: [
                storedSandbox,
                CRIShimSandboxMetadata(
                    id: "sandbox-2",
                    runtimeHandler: "macos",
                    sandboxImage: "image:v1",
                    state: .running,
                    createdAt: .init(),
                    updatedAt: .init()
                ),
                CRIShimSandboxMetadata(
                    id: "sandbox-5",
                    runtimeHandler: "macos",
                    sandboxImage: "image:v1",
                    state: .released,
                    createdAt: .init(),
                    updatedAt: .init()
                ),
            ],
            containers: [
                storedContainer,
                CRIShimContainerMetadata(
                    id: "container-2",
                    sandboxID: "sandbox-1",
                    name: "sidecar",
                    image: "image:v1",
                    runtimeHandler: "macos",
                    state: .running,
                    createdAt: .init(),
                    startedAt: nil,
                    exitedAt: nil
                ),
                CRIShimContainerMetadata(
                    id: "container-5",
                    sandboxID: "sandbox-5",
                    name: "released",
                    image: "image:v1",
                    runtimeHandler: "macos",
                    state: .removed,
                    createdAt: .init(),
                    startedAt: nil,
                    exitedAt: .init()
                ),
            ]
        )

        let inventory = CRIShimRuntimeInventory(
            sandboxes: [
                CRIShimRuntimeSandboxInventory(
                    id: "sandbox-1",
                    state: .live,
                    fingerprint: storedSandbox.reconcileFingerprint + "-changed"
                ),
                CRIShimRuntimeSandboxInventory(
                    id: "sandbox-3",
                    state: .live,
                    fingerprint: "runtime-only"
                ),
                CRIShimRuntimeSandboxInventory(
                    id: "sandbox-4",
                    state: .released,
                    fingerprint: "released"
                ),
            ],
            containers: [
                CRIShimRuntimeContainerInventory(
                    id: "container-1",
                    state: .live,
                    fingerprint: storedContainer.reconcileFingerprint + "-changed"
                ),
                CRIShimRuntimeContainerInventory(
                    id: "container-3",
                    state: .live,
                    fingerprint: "runtime-only"
                ),
                CRIShimRuntimeContainerInventory(
                    id: "container-4",
                    state: .released,
                    fingerprint: "released"
                ),
            ]
        )

        let plan = CRIShimReconciler().makePlan(store: snapshot, inventory: inventory)

        #expect(plan.sandboxSteps.contains(where: { $0.id == "sandbox-1" && $0.action == .update }))
        #expect(!plan.sandboxSteps.contains(where: { $0.id == "sandbox-2" }))
        #expect(plan.sandboxSteps.contains(where: { $0.id == "sandbox-3" && $0.action == .create }))
        #expect(plan.sandboxSteps.contains(where: { $0.id == "sandbox-4" && $0.action == .release }))
        #expect(plan.sandboxSteps.contains(where: { $0.id == "sandbox-5" && $0.action == .delete }))

        #expect(plan.containerSteps.contains(where: { $0.id == "container-1" && $0.action == .update }))
        #expect(!plan.containerSteps.contains(where: { $0.id == "container-2" }))
        #expect(plan.containerSteps.contains(where: { $0.id == "container-3" && $0.action == .create }))
        #expect(plan.containerSteps.contains(where: { $0.id == "container-4" && $0.action == .release }))
        #expect(plan.containerSteps.contains(where: { $0.id == "container-5" && $0.action == .delete }))
    }

    @Test
    func planIsEmptyWhenInventoryMatchesStore() {
        let sandbox = CRIShimSandboxMetadata(
            id: "sandbox-1",
            runtimeHandler: "macos",
            sandboxImage: "image:v1",
            state: .running,
            createdAt: .init(),
            updatedAt: .init()
        )
        let container = CRIShimContainerMetadata(
            id: "container-1",
            sandboxID: "sandbox-1",
            name: "workload",
            image: "image:v1",
            runtimeHandler: "macos",
            state: .running,
            createdAt: .init(),
            startedAt: nil,
            exitedAt: nil
        )
        let plan = CRIShimReconciler().makePlan(
            store: CRIShimMetadataSnapshot(sandboxes: [sandbox], containers: [container]),
            inventory: CRIShimRuntimeInventory(
                sandboxes: [.init(id: sandbox.id, state: .live, fingerprint: sandbox.reconcileFingerprint)],
                containers: [.init(id: container.id, state: .live, fingerprint: container.reconcileFingerprint)]
            )
        )

        #expect(plan.isEmpty)
    }

    @Test
    func executorUpdatesMetadataFromRuntimeSnapshots() throws {
        let storeURL = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = try CRIShimMetadataStore(rootURL: storeURL)
        let oldStart = Date(timeIntervalSince1970: 1_700_000_010)
        let newStart = Date(timeIntervalSince1970: 1_700_000_020)
        let exitedAt = Date(timeIntervalSince1970: 1_700_000_030)
        let now = Date(timeIntervalSince1970: 1_700_000_040)

        try store.upsertSandbox(
            CRIShimSandboxMetadata(
                id: "sandbox-1",
                runtimeHandler: "macos",
                sandboxImage: "example.com/macos/sandbox:latest",
                network: "default",
                state: .running,
                createdAt: oldStart,
                updatedAt: oldStart
            ))
        try store.upsertContainer(
            CRIShimContainerMetadata(
                id: "container-1",
                sandboxID: "sandbox-1",
                name: "workload",
                image: "example.com/macos/workload:latest",
                runtimeHandler: "macos",
                state: .running,
                createdAt: oldStart,
                startedAt: oldStart
            ))

        let workloadSnapshot = WorkloadSnapshot(
            configuration: WorkloadConfiguration(
                id: "container-1",
                processConfiguration: ProcessConfiguration(executable: "/bin/echo", arguments: [], environment: []),
                workloadImageReference: "example.com/macos/workload:latest"
            ),
            status: .stopped,
            exitCode: 0,
            startedDate: newStart,
            exitedAt: exitedAt
        )
        let sandboxSnapshot = SandboxSnapshot(
            configuration: try makeSandboxConfiguration(id: "sandbox-1"),
            status: .stopped,
            networks: [],
            containers: [],
            workloads: [workloadSnapshot]
        )

        let result = try CRIShimReconcileExecutor().execute(
            metadataStore: store,
            runtimeSnapshots: CRIShimRuntimeSnapshotInventory(sandboxes: [sandboxSnapshot]),
            now: now
        )

        #expect(containsStep(result.appliedSteps, kind: .sandbox, action: .update, id: "sandbox-1"))
        #expect(containsStep(result.appliedSteps, kind: .container, action: .update, id: "container-1"))
        let sandboxMetadata = try store.sandbox(id: "sandbox-1")
        let sandbox = try #require(sandboxMetadata)
        #expect(sandbox.state == .stopped)
        #expect(sandbox.updatedAt == now)
        let containerMetadata = try store.container(id: "container-1")
        let container = try #require(containerMetadata)
        #expect(container.state == .exited)
        #expect(container.startedAt == newStart)
        #expect(container.exitedAt == exitedAt)
        #expect(container.exitCode == 0)
        #expect(container.reason == "Completed")
        #expect(container.exitStatusSource == .runtime)
        #expect(
            container.logPath
                == "/var/log/pods/.container-cri-shim-macos-reconciled/container-1/0.log"
        )
    }

    @Test
    func executorFallsBackToSandboxImageForLegacyWorkloadSnapshots() throws {
        let storeURL = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = try CRIShimMetadataStore(rootURL: storeURL)
        let now = Date(timeIntervalSince1970: 1_700_000_040)
        let workloadSnapshot = WorkloadSnapshot(
            configuration: WorkloadConfiguration(
                id: "container-1",
                processConfiguration: ProcessConfiguration(executable: "/bin/echo", arguments: [], environment: [])
            ),
            status: .stopped,
            exitCode: 0,
            startedDate: now,
            exitedAt: now
        )
        let sandboxSnapshot = SandboxSnapshot(
            configuration: try makeSandboxConfiguration(id: "sandbox-1"),
            status: .stopped,
            networks: [],
            containers: [],
            workloads: [workloadSnapshot]
        )

        _ = try CRIShimReconcileExecutor().execute(
            metadataStore: store,
            runtimeSnapshots: CRIShimRuntimeSnapshotInventory(sandboxes: [sandboxSnapshot]),
            now: now
        )

        let storedMetadata = try store.container(id: "container-1")
        let metadata = try #require(storedMetadata)
        #expect(metadata.image == "example.com/macos/sandbox:latest")
        #expect(
            metadata.logPath
                == "/var/log/pods/.container-cri-shim-macos-reconciled/container-1/0.log"
        )
        let status = makeCRIContainerStatus(metadata)
        #expect(status.image.image == "example.com/macos/sandbox:latest")
        #expect(status.logPath == metadata.logPath)
    }

    @Test
    func executorPreservesPendingAdmissionRecoveredFromRuntimeConfiguration() throws {
        let storeURL = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = try CRIShimMetadataStore(rootURL: storeURL)
        let now = Date(timeIntervalSince1970: 1_700_000_040)
        let pending = CRIShimSandboxMetadata(
            id: "sandbox-pending",
            podUID: "pod-pending",
            runtimeHandler: "macos",
            sandboxImage: "example.com/macos/sandbox:latest",
            annotations: [
                CRIShimMachineStateAnnotation.enabled: "true",
                CRIShimMachineStateAnnotation.persistenceID: "workload-pending",
                CRIShimMachineStateAnnotation.storageGeneration: "8",
            ],
            state: .pending,
            createdAt: now,
            updatedAt: now
        )
        let sandboxSnapshot = SandboxSnapshot(
            configuration: try makeSandboxConfiguration(
                id: pending.id,
                labels: [CRIShimCoreLabel.sandboxMetadata: try makeCRIShimCoreMetadataLabel(pending)]
            ),
            status: .stopped,
            networks: [],
            containers: [],
            workloads: []
        )

        _ = try CRIShimReconcileExecutor().execute(
            metadataStore: store,
            runtimeSnapshots: CRIShimRuntimeSnapshotInventory(sandboxes: [sandboxSnapshot]),
            now: now
        )

        let recovered = try #require(try store.sandbox(id: pending.id))
        #expect(recovered.podUID == pending.podUID)
        #expect(recovered.annotations == pending.annotations)
        #expect(recovered.state == .pending)
    }

    @Test
    func executorPreservesActiveMetadataMissingFromSingleRuntimeInventory() throws {
        let storeURL = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = try CRIShimMetadataStore(rootURL: storeURL)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try store.upsertSandbox(
            CRIShimSandboxMetadata(
                id: "sandbox-1",
                runtimeHandler: "macos",
                sandboxImage: "example.com/macos/sandbox:latest",
                state: .running,
                createdAt: now,
                updatedAt: now
            ))
        try store.upsertContainer(
            CRIShimContainerMetadata(
                id: "container-1",
                sandboxID: "sandbox-1",
                name: "workload",
                image: "example.com/macos/workload:latest",
                runtimeHandler: "macos",
                state: .running,
                createdAt: now
            ))

        let result = try CRIShimReconcileExecutor().execute(
            metadataStore: store,
            runtimeSnapshots: CRIShimRuntimeSnapshotInventory()
        )

        #expect(result.plan.isEmpty)
        #expect(result.appliedSteps.isEmpty)
        #expect(try store.sandbox(id: "sandbox-1")?.state == .running)
        #expect(try store.container(id: "container-1")?.state == .running)
    }

    @Test
    func executorDoesNotCascadeDeleteActiveContainerFromReleasedSandbox() throws {
        let storeURL = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = try CRIShimMetadataStore(rootURL: storeURL)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try store.upsertSandbox(
            CRIShimSandboxMetadata(
                id: "sandbox-released",
                runtimeHandler: "macos",
                sandboxImage: "example.com/macos/sandbox:latest",
                state: .released,
                createdAt: now,
                updatedAt: now
            ))
        try store.upsertContainer(
            CRIShimContainerMetadata(
                id: "container-running",
                sandboxID: "sandbox-released",
                name: "workload",
                image: "example.com/macos/workload:latest",
                runtimeHandler: "macos",
                state: .running,
                createdAt: now,
                startedAt: now
            ))

        let result = try CRIShimReconcileExecutor().execute(
            metadataStore: store,
            runtimeSnapshots: CRIShimRuntimeSnapshotInventory(),
            now: now
        )

        #expect(containsStep(result.skippedSteps, kind: .sandbox, action: .delete, id: "sandbox-released"))
        #expect(try store.sandbox(id: "sandbox-released") != nil)
        #expect(try store.container(id: "container-running")?.state == .running)
    }

    @Test
    func executorDeletesOnlyMetadataAlreadyMarkedRemoved() throws {
        let storeURL = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: storeURL) }
        let store = try CRIShimMetadataStore(rootURL: storeURL)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try store.upsertSandbox(
            CRIShimSandboxMetadata(
                id: "sandbox-removed",
                runtimeHandler: "macos",
                sandboxImage: "example.com/macos/sandbox:latest",
                state: .released,
                createdAt: now,
                updatedAt: now
            ))
        try store.upsertContainer(
            CRIShimContainerMetadata(
                id: "container-removed",
                sandboxID: "sandbox-removed",
                name: "workload",
                image: "example.com/macos/workload:latest",
                runtimeHandler: "macos",
                state: .removed,
                createdAt: now,
                exitedAt: now
            ))

        let result = try CRIShimReconcileExecutor().execute(
            metadataStore: store,
            runtimeSnapshots: CRIShimRuntimeSnapshotInventory(),
            now: now
        )

        #expect(containsStep(result.appliedSteps, kind: .sandbox, action: .delete, id: "sandbox-removed"))
        #expect(containsStep(result.appliedSteps, kind: .container, action: .delete, id: "container-removed"))
        #expect(try store.sandbox(id: "sandbox-removed") == nil)
        #expect(try store.container(id: "container-removed") == nil)
    }
}

private func containsStep(
    _ steps: [CRIShimReconcileStep],
    kind: CRIShimReconcileStep.Kind,
    action: CRIShimReconcileStep.Action,
    id: String
) -> Bool {
    steps.contains { step in
        step.kind == kind && step.action == action && step.id == id
    }
}

private func makeSandboxConfiguration(
    id: String,
    labels: [String: String] = [:]
) throws -> SandboxConfiguration {
    let imageJSON = """
        {
          "reference": "example.com/macos/sandbox:latest",
          "descriptor": {
            "mediaType": "application/vnd.oci.image.index.v1+json",
            "digest": "sha256:sandbox",
            "size": 1
          }
        }
        """
    let image = try JSONDecoder().decode(ImageDescription.self, from: Data(imageJSON.utf8))
    let process = ProcessConfiguration(
        executable: "/usr/bin/true",
        arguments: [],
        environment: [],
        workingDirectory: "/",
        terminal: false,
        user: .id(uid: 0, gid: 0)
    )
    var configuration = ContainerConfiguration(id: id, image: image, process: process)
    configuration.runtimeHandler = "container-runtime-macos"
    configuration.labels = labels
    return SandboxConfiguration(containerConfiguration: configuration)
}

private func makeTemporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("CRIShimReconcileTests-\(UUID().uuidString)", isDirectory: true)
}
