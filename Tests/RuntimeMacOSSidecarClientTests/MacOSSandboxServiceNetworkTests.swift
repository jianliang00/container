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

#if os(macOS)
import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationExtras
import Foundation
import Logging
import Testing

@testable import container_runtime_macos

private typealias NetworkAttachment = ContainerResource.Attachment
private typealias NetworkDNSConfiguration = ContainerResource.Attachment.DNSConfiguration

@Suite(.serialized)
struct MacOSSandboxServiceNetworkTests {
    @Test
    func terminatedBootstrapRequiresSandboxRecreation() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-bootstrap-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = makeService(root: root, recorder: RecordingSandboxNetworkControl())
        try await service.testingPrepareSandbox(makeConfiguration(), state: "created")

        await service.recordTerminatedBootstrapFailure()

        let snapshot = try await service.testingStateSnapshot()
        #expect(snapshot.status == .stopped)
        #expect(snapshot.failureReason == .bootstrapFailed)
    }

    @Test
    func retainedSidecarPreventsTerminalBootstrapFailure() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-bootstrap-retained")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = makeService(root: root, recorder: RecordingSandboxNetworkControl())
        try await service.testingPrepareSandbox(makeConfiguration(), state: "created")
        await service.testingInstallSidecarClient(socketPath: root.appendingPathComponent("retained.sock").path)

        await service.recordTerminatedBootstrapFailure()

        let snapshot = try await service.testingStateSnapshot()
        #expect(snapshot.failureReason == nil)
    }

    @Test(arguments: ["booted", "running"])
    func bootstrapFailureCannotInvalidateAnAlreadyStartedSandbox(state: String) async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-bootstrap-running")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = makeService(root: root, recorder: RecordingSandboxNetworkControl())
        try await service.testingPrepareSandbox(makeConfiguration(), state: state)

        await service.recordTerminatedBootstrapFailure()

        let snapshot = try await service.testingStateSnapshot()
        #expect(snapshot.status == .running)
        #expect(snapshot.failureReason == nil)
    }

    @Test(arguments: ["created", "booted", "running"])
    func stopSandboxRecoveryPersistsTerminalFailureAndStopsSandbox(initialState: String) async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-invalidation-\(initialState)")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration(
            id: root.lastPathComponent,
            vmnetDisconnectRecovery: .stopSandbox
        )
        try await service.testingPrepareSandbox(config, state: initialState)

        await service.handleSandboxNetworkInvalidation(
            SandboxNetworkInvalidation(network: "default", hostname: "sandbox-host")
        )

        let snapshot = try await service.testingStateSnapshot()
        let storedFailure = try MacOSGuestNetworkFailureStore.load(from: root)
        let failure = try #require(storedFailure)
        #expect(snapshot.status == .stopped)
        #expect(snapshot.failureReason == .networkInvalidated)
        #expect(failure.reason == .networkInvalidated)
        #expect(failure.network == "default")
        #expect(failure.hostname == "sandbox-host")
    }

    @Test(arguments: ["stopping", "stopped", "shuttingDown"])
    func stopSandboxRecoveryDoesNotRepeatTeardownForTerminalStates(initialState: String) async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-terminal-\(initialState)")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration(vmnetDisconnectRecovery: .stopSandbox)
        try await service.testingPrepareSandbox(config, state: initialState)

        let invalidation = SandboxNetworkInvalidation(network: "default", hostname: "sandbox-host")
        await service.handleSandboxNetworkInvalidation(invalidation)
        await service.handleSandboxNetworkInvalidation(invalidation)

        let snapshot = try await service.testingStateSnapshot()
        #expect(snapshot.failureReason == .networkInvalidated)
        #expect(await recorder.deallocateCalls().isEmpty)
    }

    @Test
    func rebootNodeRecoveryPersistsFenceRequestAndStopsSandbox() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-reboot-node")
        defer { try? FileManager.default.removeItem(at: root) }
        let recoveryStatePath = root.appendingPathComponent("node-state/vmnet-recovery.json").path
        let recoveryRequestPath = root.appendingPathComponent("node-state/requests/fence.json").path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: recoveryRequestPath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        _ = try VMNetRecoveryStateStore(path: recoveryStatePath).recordHealthyObservation(
            networkName: "default",
            networkInstanceID: "instance-a",
            bootSessionID: "boot-a"
        )

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration(
            id: root.lastPathComponent,
            vmnetDisconnectRecovery: .rebootNode,
            vmnetRecoveryStatePath: recoveryStatePath,
            vmnetRecoveryRequestPath: recoveryRequestPath,
            vmnetRecoveryBootSessionID: "boot-a"
        )
        try await service.testingPrepareSandbox(config)

        await service.handleSandboxNetworkInvalidation(
            SandboxNetworkInvalidation(
                network: "default",
                hostname: "sandbox-host",
                networkInstanceID: "instance-a"
            )
        )

        let request = try #require(
            try VMNetRecoveryRequestStore(path: recoveryRequestPath).load(
                expectedWriterUID: Int(geteuid())
            )
        )
        let state = try #require(try VMNetRecoveryStateStore(path: recoveryStatePath).load())
        let snapshot = try await service.testingStateSnapshot()
        #expect(request.networkInstanceID == "instance-a")
        #expect(request.bootSessionID == "boot-a")
        #expect(state.phase == .healthy)
        #expect(snapshot.status == .stopped)
        #expect(snapshot.failureReason == .networkInvalidated)
    }

    @Test
    func networkInstanceChangeFencesAdmissionAndReleasesNewAllocation() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-instance-change")
        defer { try? FileManager.default.removeItem(at: root) }
        let recoveryStatePath = root.appendingPathComponent("node-state/vmnet-recovery.json").path
        let recoveryRequestPath = root.appendingPathComponent("node-state/requests/fence.json").path
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: recoveryRequestPath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let store = VMNetRecoveryStateStore(path: recoveryStatePath)
        _ = try store.recordHealthyObservation(
            networkName: "default",
            networkInstanceID: "instance-a",
            bootSessionID: "boot-a"
        )

        let key = RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")
        let attachment = try makeAttachment(
            network: key.network,
            networkInstanceID: "instance-b",
            hostname: key.hostname,
            address: "192.168.64.2",
            gateway: "192.168.64.1"
        )
        let recorder = RecordingSandboxNetworkControl(seededAttachments: [key: attachment])
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration(
            vmnetDisconnectRecovery: .rebootNode,
            vmnetRecoveryStatePath: recoveryStatePath,
            vmnetRecoveryRequestPath: recoveryRequestPath,
            vmnetRecoveryBootSessionID: "boot-a"
        )

        await #expect(throws: VMNetRecoveryStateError.self) {
            _ = try await service.prepareSandboxNetworkState(containerConfig: config)
        }

        let state = try #require(try store.load())
        let request = try #require(
            try VMNetRecoveryRequestStore(path: recoveryRequestPath).load(
                expectedWriterUID: Int(geteuid())
            )
        )
        #expect(state.phase == .healthy)
        #expect(state.networkInstanceID == "instance-a")
        #expect(request.networkInstanceID == "instance-b")
        #expect(await recorder.deallocateCalls() == [key])
        #expect(try MacOSGuestNetworkLeaseStore.load(from: root) == nil)
    }

    @Test
    func monitorRecoveryRecordsDisconnectWithoutStoppingSandbox() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-monitor")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration(vmnetDisconnectRecovery: .monitor)
        try await service.testingPrepareSandbox(config)

        await service.handleSandboxNetworkInvalidation(
            SandboxNetworkInvalidation(network: "default", hostname: "sandbox-host")
        )

        let snapshot = try await service.testingStateSnapshot()
        #expect(snapshot.status == .running)
        #expect(snapshot.failureReason == nil)
        #expect(try MacOSGuestNetworkFailureStore.load(from: root) == nil)
    }

    @Test
    func prepareInspectReleaseLifecyclePersistsLeaseAndRecoversAcrossServiceRestart() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()

        let prepared = try await service.prepareSandboxNetworkState(containerConfig: config)
        let attachment = try #require(prepared.attachments.first)
        #expect(prepared.attachments.count == 1)
        #expect(attachment.network == "default")
        #expect(attachment.hostname == "sandbox-host")
        #expect(attachment.ipv4Address.address.description == "192.168.64.2")
        #expect(attachment.ipv4Gateway.description == "192.168.64.1")
        #expect(attachment.mtu == 1_450)
        #expect(attachment.dns?.nameservers == ["9.9.9.9"])
        #expect(attachment.dns?.domain == "example.internal")
        #expect(attachment.dns?.searchDomains == ["svc.example.internal"])
        #expect(attachment.dns?.options == ["ndots:5"])

        let maybeLease = try MacOSGuestNetworkLeaseStore.load(from: root)
        let lease = try #require(maybeLease)
        #expect(lease.attachments == prepared.attachments)
        #expect(await recorder.allocateCalls() == [RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")])
        #expect(await recorder.lookupCalls() == [RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")])

        let recoveredService = makeService(root: root, recorder: recorder)
        let recovered = await recoveredService.inspectSandboxNetworkState(containerConfig: config)
        #expect(recovered == prepared)
        #expect(await recorder.lookupCalls() == [RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")])

        try await recoveredService.releaseSandboxNetworkState(containerConfig: config)
        #expect(try MacOSGuestNetworkLeaseStore.load(from: root) == nil)
        #expect(await recorder.deallocateCalls() == [RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")])

        let afterRelease = await recoveredService.inspectSandboxNetworkState(containerConfig: config)
        #expect(afterRelease.attachments.isEmpty)
        #expect(
            await recorder.lookupCalls() == [
                RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host"),
                RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host"),
            ])
    }

    @Test
    func prepareValidatesAndAdoptsPersistedLease() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-reuse")
        defer { try? FileManager.default.removeItem(at: root) }

        let persistedAttachment = try makeAttachment(
            network: "default",
            hostname: "sandbox-host",
            address: "192.168.64.42",
            gateway: "192.168.64.1",
            dns: NetworkDNSConfiguration(
                nameservers: ["9.9.9.9"],
                domain: "example.internal",
                searchDomains: ["svc.example.internal"],
                options: ["ndots:5"]
            )
        )
        let recorder = RecordingSandboxNetworkControl(
            seededAttachments: [
                RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host"): persistedAttachment
            ]
        )
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        try MacOSGuestNetworkLeaseStore.save(
            MacOSGuestNetworkLease(
                interfaces: [
                    .init(backend: .vmnetShared, attachment: persistedAttachment)
                ]
            ),
            in: root
        )

        let prepared = try await service.prepareSandboxNetworkState(containerConfig: config)

        #expect(prepared.attachments == [persistedAttachment.withMTU(1_450)])
        #expect(await recorder.allocateCalls() == [RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")])
        #expect(await recorder.lookupCalls() == [RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")])
        #expect(await recorder.deallocateCalls().isEmpty)
    }

    @Test
    func mountedWorkloadBeforeBootPreservesPreparedNetworkAttachment() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-mounted-workload")
        defer { try? FileManager.default.removeItem(at: root) }

        let hostDirectory = root.appendingPathComponent("host-data", isDirectory: true)
        try FileManager.default.createDirectory(at: hostDirectory, withIntermediateDirectories: true)

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        try await service.testingPrepareSandbox(config, state: "created")

        let before = try await service.prepareSandboxNetworkState(containerConfig: config)
        try await service.testingCreateWorkload(
            WorkloadConfiguration(
                id: "mounted-workload",
                processConfiguration: ProcessConfiguration(
                    executable: "/usr/bin/true",
                    arguments: [],
                    environment: []
                ),
                mounts: [
                    .virtiofs(
                        source: hostDirectory.path,
                        destination: "/Users/demo/data",
                        options: ["ro"]
                    )
                ]
            )
        )
        let after = await service.inspectSandboxNetworkState(containerConfig: config)

        let key = RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")
        #expect(after.attachments == before.attachments)
        #expect(await recorder.allocateCalls() == [key])
        #expect(await recorder.deallocateCalls().isEmpty)
    }

    @Test
    func prepareRefreshesPersistedLeaseAfterSessionDisconnect() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-session-recovery")
        defer { try? FileManager.default.removeItem(at: root) }

        let key = RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")
        let recorder = RecordingSandboxNetworkControl()
        let config = try makeConfiguration()
        let initialService = makeService(root: root, recorder: recorder)
        let initial = try await initialService.prepareSandboxNetworkState(containerConfig: config)
        let initialAttachment = try #require(initial.attachments.first)

        await recorder.simulateSessionDisconnect(key)

        let recoveredService = makeService(root: root, recorder: recorder)
        let recovered = try await recoveredService.prepareSandboxNetworkState(containerConfig: config)
        let recoveredAttachment = try #require(recovered.attachments.first)

        #expect(initialAttachment.ipv4Address.address.description == "192.168.64.2")
        #expect(recoveredAttachment.ipv4Address.address == initialAttachment.ipv4Address.address)
        #expect(recoveredAttachment.macAddress == initialAttachment.macAddress)
        #expect(try MacOSGuestNetworkLeaseStore.load(from: root)?.attachments == recovered.attachments)
        #expect(await recorder.allocateCalls() == [key, key])
        #expect(await recorder.lookupCalls() == [key, key])
        #expect(await recorder.requestedMACAddresses() == [nil, initialAttachment.macAddress])
        #expect(await recorder.requestedIPv4Addresses() == [nil, initialAttachment.ipv4Address.address])

        try await recoveredService.releaseSandboxNetworkState(containerConfig: config)
        #expect(await recorder.deallocateCalls() == [key])
    }

    @Test
    func inspectFallsBackToLiveLookupWhenLeaseIsAbsent() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-lookup")
        defer { try? FileManager.default.removeItem(at: root) }

        let liveAttachment = try makeAttachment(
            network: "default",
            hostname: "sandbox-host",
            address: "192.168.64.7",
            gateway: "192.168.64.1"
        )
        let recorder = RecordingSandboxNetworkControl(
            seededAttachments: [
                RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host"): liveAttachment
            ]
        )
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()

        let inspected = await service.inspectSandboxNetworkState(containerConfig: config)
        let attachment = try #require(inspected.attachments.first)

        #expect(inspected.attachments.count == 1)
        #expect(attachment.network == "default")
        #expect(attachment.hostname == "sandbox-host")
        #expect(attachment.ipv4Address.address.description == "192.168.64.7")
        #expect(attachment.dns?.nameservers == ["9.9.9.9"])
        #expect(attachment.dns?.options == ["ndots:5"])
        #expect(await recorder.lookupCalls() == [RecordingSandboxNetworkControl.Key(network: "default", hostname: "sandbox-host")])
    }

    @Test
    func virtualizationNATClearsPersistedLeaseState() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-nat")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let attachment = try makeAttachment(
            network: "default",
            hostname: "sandbox-host",
            address: "192.168.64.10",
            gateway: "192.168.64.1"
        )
        try MacOSGuestNetworkLeaseStore.save(
            MacOSGuestNetworkLease(
                interfaces: [
                    .init(backend: .vmnetShared, attachment: attachment)
                ]
            ),
            in: root
        )

        let config = try makeConfiguration(backend: .virtualizationNAT)
        let prepared = try await service.prepareSandboxNetworkState(containerConfig: config)
        let inspected = await service.inspectSandboxNetworkState(containerConfig: config)
        try await service.releaseSandboxNetworkState(containerConfig: config)

        #expect(prepared.attachments.isEmpty)
        #expect(inspected.attachments.isEmpty)
        #expect(try MacOSGuestNetworkLeaseStore.load(from: root) == nil)
        #expect(await recorder.allocateCalls().isEmpty)
        #expect(await recorder.lookupCalls().isEmpty)
        #expect(await recorder.deallocateCalls().isEmpty)
    }

    @Test
    func applySandboxPolicyPersistsPolicyState() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-policy")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        _ = try await service.prepareSandboxNetworkState(containerConfig: config)

        let policy = try makePolicy(sandboxID: config.id, generation: 1)
        let state = try await service.testingApplySandboxPolicyState(policy, containerConfig: config)

        #expect(state.sandboxID == config.id)
        #expect(state.networkID == "default")
        #expect(state.ipv4Address.description == "192.168.64.2")
        #expect(state.macAddress?.description == "02:42:ac:11:00:02")
        #expect(state.generation == 1)
        #expect(state.policy == policy)
        #expect(state.renderedHostRuleIdentifiers.count == 6)
        #expect(state.lastApplyResult == .stored)
        #expect(try MacOSGuestNetworkPolicyStore.load(from: root) == state)

        let maybeHostRuleSet = try MacOSGuestHostNetworkPolicyStore.load(from: root)
        let hostRuleSet = try #require(maybeHostRuleSet)
        #expect(hostRuleSet.rules.map(\.id) == state.renderedHostRuleIdentifiers)
    }

    @Test
    func applySandboxPolicyRejectsStaleGeneration() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-policy-stale")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        _ = try await service.prepareSandboxNetworkState(containerConfig: config)

        _ = try await service.testingApplySandboxPolicyState(
            try makePolicy(sandboxID: config.id, generation: 2),
            containerConfig: config
        )

        await #expect(throws: ContainerizationError.self) {
            _ = try await service.testingApplySandboxPolicyState(
                try makePolicy(sandboxID: config.id, generation: 1),
                containerConfig: config
            )
        }
    }

    @Test
    func applySandboxPolicyRejectsVirtualizationNAT() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-policy-nat")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration(backend: .virtualizationNAT)

        await #expect(throws: ContainerizationError.self) {
            _ = try await service.testingApplySandboxPolicyState(
                try makePolicy(sandboxID: config.id, generation: 1),
                containerConfig: config
            )
        }
    }

    @Test
    func releaseSandboxNetworkRemovesPolicyState() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-policy-release")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        _ = try await service.prepareSandboxNetworkState(containerConfig: config)
        _ = try await service.testingApplySandboxPolicyState(
            try makePolicy(sandboxID: config.id, generation: 1),
            containerConfig: config
        )

        try await service.releaseSandboxNetworkState(containerConfig: config)

        #expect(try MacOSGuestNetworkPolicyStore.load(from: root) == nil)
        #expect(try MacOSGuestHostNetworkPolicyStore.load(from: root) == nil)
    }

    @Test
    func publishedPortPolicyEvaluatesGuestPortAndWritesAuditEvents() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-policy-audit")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        _ = try await service.prepareSandboxNetworkState(containerConfig: config)
        _ = try await service.testingApplySandboxPolicyState(
            try makePolicy(sandboxID: config.id, generation: 7),
            containerConfig: config
        )

        let allowed = try await service.testingEvaluatePublishedPortPolicy(
            proto: .tcp,
            sourceIP: "10.0.0.25",
            sourcePort: 50000,
            destinationIP: "192.168.64.2",
            destinationPort: 443
        )
        let denied = try await service.testingEvaluatePublishedPortPolicy(
            proto: .udp,
            sourceIP: "10.0.1.25",
            sourcePort: 50001,
            destinationIP: "192.168.64.2",
            destinationPort: 443
        )

        #expect(allowed == .allow)
        #expect(denied == .deny)

        let logURL = MacOSSandboxLayout(root: root).networkAuditLogURL
        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(lines.count == 2)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let firstEvent = try decoder.decode(SandboxNetworkAuditEvent.self, from: Data(lines[0].utf8))
        let secondEvent = try decoder.decode(SandboxNetworkAuditEvent.self, from: Data(lines[1].utf8))

        #expect(firstEvent.sandboxID == config.id)
        #expect(firstEvent.networkID == "default")
        #expect(firstEvent.policyGeneration == 7)
        #expect(firstEvent.direction == .ingress)
        #expect(firstEvent.proto == .tcp)
        #expect(firstEvent.sourceIP.description == "10.0.0.25")
        #expect(firstEvent.sourcePort == 50000)
        #expect(firstEvent.destinationIP.description == "192.168.64.2")
        #expect(firstEvent.destinationPort == 443)
        #expect(firstEvent.action == .allow)
        #expect(firstEvent.ruleID == "ingress-web")
        #expect(firstEvent.enforcementSource == .publishedPort)

        #expect(secondEvent.proto == .udp)
        #expect(secondEvent.action == .deny)
        #expect(secondEvent.ruleID == nil)
    }

    @Test
    func sandboxStateSnapshotIncludesAppliedPolicyGeneration() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-policy-snapshot")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        try await service.testingPrepareSandbox(config)
        _ = try await service.prepareSandboxNetworkState(containerConfig: config)
        _ = try await service.testingApplySandboxPolicyState(
            try makePolicy(sandboxID: config.id, generation: 3),
            containerConfig: config
        )

        let snapshot = try await service.testingStateSnapshot()

        #expect(snapshot.networkPolicy?.sandboxID == config.id)
        #expect(snapshot.networkPolicy?.generation == 3)
    }

    @Test
    func publishedPortPolicyReloadsPersistedStateAcrossServiceRestart() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-network-policy-recovery")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let config = try makeConfiguration()
        _ = try await service.prepareSandboxNetworkState(containerConfig: config)
        _ = try await service.testingApplySandboxPolicyState(
            try makePolicy(sandboxID: config.id, generation: 5),
            containerConfig: config
        )

        let recoveredService = makeService(root: root, recorder: recorder)
        let action = try await recoveredService.testingEvaluatePublishedPortPolicy(
            proto: .tcp,
            sourceIP: "10.0.0.25",
            sourcePort: 50000,
            destinationIP: "192.168.64.2",
            destinationPort: 443
        )

        #expect(action == .allow)
    }

    @Test
    func socketForwarderLifecycleCreatesAndReleasesEventLoopGroup() async throws {
        let root = try makeTemporaryDirectory(prefix: "macos-sandbox-forwarder-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }

        let recorder = RecordingSandboxNetworkControl()
        let service = makeService(root: root, recorder: recorder)
        let attachment = try makeAttachment(
            network: "default",
            hostname: "sandbox-host",
            address: "192.168.64.2",
            gateway: "192.168.64.1"
        )
        let publishedPort = try PublishPort(
            hostAddress: try IPAddress("127.0.0.1"),
            hostPort: 0,
            containerPort: 8080,
            proto: .tcp,
            count: 1
        )

        #expect(await service.testingHasSocketForwarderEventLoopGroup() == false)

        try await service.testingStartSocketForwarders(
            attachments: [attachment],
            publishedPorts: [publishedPort]
        )

        #expect(await service.testingHasSocketForwarderEventLoopGroup() == true)

        await service.testingStopSocketForwarders()

        #expect(await service.testingHasSocketForwarderEventLoopGroup() == false)
    }
}

private actor RecordingSandboxNetworkControl {
    struct Key: Hashable, Sendable {
        let network: String
        let hostname: String
    }

    private var seededAttachments: [Key: NetworkAttachment]
    private var nextAddressOctet: UInt8
    private var allocateHistory: [Key] = []
    private var requestedMACAddressHistory: [MACAddress?] = []
    private var requestedIPv4AddressHistory: [IPv4Address?] = []
    private var lookupHistory: [Key] = []
    private var deallocateHistory: [Key] = []

    init(
        seededAttachments: [Key: NetworkAttachment] = [:],
        nextAddressOctet: UInt8 = 2
    ) {
        self.seededAttachments = seededAttachments
        self.nextAddressOctet = nextAddressOctet
    }

    func allocate(
        network: String,
        hostname: String,
        macAddress: MACAddress?,
        preferredIPv4Address: IPv4Address?
    ) async throws -> NetworkAttachment {
        let key = Key(network: network, hostname: hostname)
        allocateHistory.append(key)
        requestedMACAddressHistory.append(macAddress)
        requestedIPv4AddressHistory.append(preferredIPv4Address)
        if let existing = seededAttachments[key] {
            return existing
        }

        let address: String
        if let preferredIPv4Address {
            address = preferredIPv4Address.description
        } else {
            address = "192.168.64.\(nextAddressOctet)"
            nextAddressOctet += 1
        }
        let attachment = try makeAttachment(
            network: network,
            hostname: hostname,
            address: address,
            gateway: "192.168.64.1",
            macAddress: macAddress
        )
        seededAttachments[key] = attachment
        return attachment
    }

    func lookup(network: String, hostname: String) async -> NetworkAttachment? {
        let key = Key(network: network, hostname: hostname)
        lookupHistory.append(key)
        return seededAttachments[key]
    }

    func deallocate(network: String, hostname: String) async {
        let key = Key(network: network, hostname: hostname)
        deallocateHistory.append(key)
        seededAttachments.removeValue(forKey: key)
    }

    func simulateSessionDisconnect(_ key: Key) {
        seededAttachments.removeValue(forKey: key)
    }

    func allocateCalls() -> [Key] {
        allocateHistory
    }

    func lookupCalls() -> [Key] {
        lookupHistory
    }

    func requestedMACAddresses() -> [MACAddress?] {
        requestedMACAddressHistory
    }

    func requestedIPv4Addresses() -> [IPv4Address?] {
        requestedIPv4AddressHistory
    }

    func deallocateCalls() -> [Key] {
        deallocateHistory
    }
}

private func makeService(root: URL, recorder: RecordingSandboxNetworkControl) -> MacOSSandboxService {
    MacOSSandboxService(
        root: root,
        connection: nil,
        log: Logger(label: "MacOSSandboxServiceNetworkTests"),
        networkControl: .init(
            allocate: { network, hostname, macAddress, preferredIPv4Address in
                try await recorder.allocate(
                    network: network,
                    hostname: hostname,
                    macAddress: macAddress,
                    preferredIPv4Address: preferredIPv4Address
                )
            },
            lookup: { network, hostname in
                await recorder.lookup(network: network, hostname: hostname)
            },
            deallocate: { network, hostname in
                await recorder.deallocate(network: network, hostname: hostname)
            }
        )
    )
}

private func makeConfiguration(
    id: String = "sandbox-network-test",
    backend: ContainerConfiguration.MacOSGuestOptions.NetworkBackend = .vmnetShared,
    vmnetDisconnectRecovery: ContainerConfiguration.MacOSGuestOptions.VMNetDisconnectRecovery = .disabled,
    vmnetRecoveryStatePath: String? = nil,
    vmnetRecoveryRequestPath: String? = nil,
    vmnetRecoveryBootSessionID: String? = nil
) throws -> ContainerConfiguration {
    let image = ImageDescription(
        reference: "example/macos:latest",
        descriptor: .init(
            mediaType: "application/vnd.oci.image.index.v1+json",
            digest: "sha256:test",
            size: 1
        )
    )
    let process = ProcessConfiguration(
        executable: "/usr/bin/true",
        arguments: [],
        environment: [],
        workingDirectory: "/",
        terminal: false,
        user: .id(uid: 0, gid: 0)
    )

    var config = ContainerConfiguration(
        id: id,
        image: image,
        process: process
    )
    config.platform = .init(arch: "arm64", os: "darwin")
    config.runtimeHandler = "container-runtime-macos"
    config.networks = [
        .init(
            network: "default",
            options: .init(
                hostname: "sandbox-host",
                macAddress: nil,
                mtu: 1_450
            )
        )
    ]
    config.dns = .init(
        nameservers: ["9.9.9.9"],
        domain: "example.internal",
        searchDomains: ["svc.example.internal"],
        options: ["ndots:5"]
    )
    config.macosGuest = .init(
        snapshotEnabled: false,
        guiEnabled: false,
        agentPort: 27000,
        networkBackend: backend,
        vmnetDisconnectRecovery: vmnetDisconnectRecovery,
        vmnetRecoveryStatePath: vmnetRecoveryStatePath,
        vmnetRecoveryRequestPath: vmnetRecoveryRequestPath,
        vmnetRecoveryBootSessionID: vmnetRecoveryBootSessionID
    )
    return config
}

private func makeAttachment(
    network: String,
    networkInstanceID: String? = nil,
    hostname: String,
    address: String,
    gateway: String,
    macAddress: MACAddress? = nil,
    dns: NetworkDNSConfiguration? = nil
) throws -> NetworkAttachment {
    let resolvedMACAddress: MACAddress
    if let macAddress {
        resolvedMACAddress = macAddress
    } else {
        resolvedMACAddress = try MACAddress("02:42:ac:11:00:02")
    }

    return NetworkAttachment(
        network: network,
        networkInstanceID: networkInstanceID,
        hostname: hostname,
        ipv4Address: try CIDRv4(
            IPv4Address(address),
            prefix: #require(Prefix(length: 24))
        ),
        ipv4Gateway: try IPv4Address(gateway),
        ipv6Address: nil,
        macAddress: resolvedMACAddress,
        dns: dns
    )
}

private func makePolicy(sandboxID: String, generation: UInt64) throws -> SandboxNetworkPolicy {
    SandboxNetworkPolicy(
        sandboxID: sandboxID,
        generation: generation,
        ingressACL: [
            SandboxNetworkPolicyRule(
                id: "ingress-web",
                action: .allow,
                protocols: [.tcp],
                endpoints: [
                    .ipv4CIDR(try CIDRv4("10.0.0.0/24"))
                ],
                ports: [
                    .single(443)
                ]
            )
        ],
        egressACL: [
            SandboxNetworkPolicyRule(
                id: "egress-dns",
                action: .allow,
                protocols: [.udp],
                endpoints: [
                    .ipv4Host(try IPAddress("9.9.9.9"))
                ],
                ports: [
                    .single(53)
                ]
            )
        ],
        defaultAction: .deny,
        auditMode: .all
    )
}

private func makeTemporaryDirectory(prefix: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}
#endif
