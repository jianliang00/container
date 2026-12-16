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

import Darwin
import Foundation
import Testing

@testable import ContainerCRI
@testable import ContainerCRIShimMacOS
@testable import ContainerResource

struct CRIShimCoreMappingTests {
    @Test
    func selectsOnlyDeclaredReadOnlyProjectionMounts() throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("pods/uid/volumes/kubernetes.io~projected/custom")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        var request = Runtime_V1_CreateContainerRequest()
        request.config.metadata.name = "builder"
        request.config.image.image = "registry.example/build:one"
        var mount = Runtime_V1_Mount()
        mount.hostPath = source.path
        mount.containerPath = "/opt/settings"
        mount.readonly = true
        request.config.mounts = [mount]
        var sandbox = sandboxMetadata
        let key = "container-macos.io/read-only-projection-shares"
        func selected() throws -> Bool {
            let workload = try makeCRIShimWorkloadConfiguration(id: "test", request: request, sandbox: sandbox)
            return workload.mounts[0].options.contains(MacOSGuestMountMapping.shareProjectionOption)
        }
        #expect(try !selected())
        sandbox.annotations[key] = #"{"builder":["/opt/settings"]}"#
        #expect(try selected())
        request.config.mounts[0].readonly = false
        #expect(throws: CRIShimError.self) { try selected() }
        request.config.mounts[0].readonly = true
        request.config.mounts.append(mount)
        #expect(throws: CRIShimError.self) { try selected() }
        request.config.mounts = [mount]
        request.config.mounts[0].hostPath = root.path
        #expect(throws: CRIShimError.self) { try selected() }
        request.config.mounts = []
        #expect(throws: CRIShimError.self) { try selected() }
    }

    @Test
    func stoppingSandboxIsReportedAsNotReady() {
        let metadata = CRIShimSandboxMetadata(
            id: "sandbox",
            runtimeHandler: "macos",
            sandboxImage: "example.com/macos/sandbox:latest",
            state: .running,
            createdAt: Date(),
            updatedAt: Date()
        )
        let snapshot = SandboxSnapshot(
            status: .stopping,
            networks: [],
            containers: []
        )

        let updated = metadata.applying(sandboxSnapshot: snapshot)

        #expect(updated.state == .pending)
        #expect(makeCRIPodSandbox(updated).state == .sandboxNotready)
    }

    @Test
    func mapsSandboxRequestToMetadata() throws {
        var request = Runtime_V1_RunPodSandboxRequest()
        request.runtimeHandler = "macos"
        request.config.metadata.uid = "pod-uid"
        request.config.metadata.namespace = "default"
        request.config.metadata.name = "demo"
        request.config.metadata.attempt = 2
        request.config.labels = ["app": "demo"]
        request.config.annotations = ["annotation": "value"]

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let metadata = try makeCRIShimSandboxMetadata(
            id: "sandbox-1",
            request: request,
            handler: resolvedRuntimeHandler,
            now: now
        )

        #expect(metadata.id == "sandbox-1")
        #expect(metadata.runtimeSandboxID == "sandbox-1")
        #expect(metadata.podUID == "pod-uid")
        #expect(metadata.namespace == "default")
        #expect(metadata.name == "demo")
        #expect(metadata.attempt == 2)
        #expect(metadata.runtimeHandler == "macos")
        #expect(metadata.sandboxImage == "example.com/macos/sandbox:latest")
        #expect(metadata.network == "default")
        #expect(metadata.labels == ["app": "demo"])
        #expect(metadata.annotations == ["annotation": "value"])
        #expect(metadata.state == .pending)
        #expect(metadata.createdAt == now)
        #expect(metadata.updatedAt == now)
    }

    @Test
    func mapsContainerRequestToMetadataAndWorkloadConfiguration() throws {
        var request = Runtime_V1_CreateContainerRequest()
        request.podSandboxID = "sandbox-1"
        request.sandboxConfig.logDirectory = "/var/log/pods/default_demo_uid"
        request.config.metadata.name = "workload"
        request.config.metadata.attempt = 3
        request.config.image.image = "example.com/macos/workload:latest"
        request.config.command = ["/bin/echo"]
        request.config.args = ["hello", "world"]
        request.config.workingDir = "/workspace"
        request.config.envs = [
            keyValue("GREETING", "hello"),
            keyValue("TARGET", "world"),
        ]
        request.config.labels = ["app": "demo"]
        request.config.annotations = ["container": "annotation"]
        request.config.logPath = "workload/0.log"
        request.config.tty = true
        let mountRoot = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: mountRoot) }
        let workspace = mountRoot.appendingPathComponent("workspace")
        let hosts = mountRoot.appendingPathComponent("etc-hosts")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try "127.0.0.1 localhost\n".write(to: hosts, atomically: true, encoding: .utf8)
        var mount = Runtime_V1_Mount()
        mount.hostPath = workspace.path
        mount.containerPath = "/Users/demo/workspace"
        var hostsMount = Runtime_V1_Mount()
        hostsMount.hostPath = hosts.path
        hostsMount.containerPath = "/etc/hosts"
        request.config.mounts = [mount, hostsMount]

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let metadata = try makeCRIShimContainerMetadata(
            id: "container-1",
            request: request,
            sandbox: sandboxMetadata,
            now: now
        )
        let workload = try makeCRIShimWorkloadConfiguration(id: "container-1", request: request)

        #expect(metadata.id == "container-1")
        #expect(metadata.sandboxID == "sandbox-1")
        #expect(metadata.name == "workload")
        #expect(metadata.attempt == 3)
        #expect(metadata.image == "example.com/macos/workload:latest")
        #expect(metadata.runtimeHandler == "macos")
        #expect(metadata.labels == ["app": "demo"])
        #expect(metadata.annotations == ["container": "annotation"])
        #expect(metadata.command == ["/bin/echo"])
        #expect(metadata.args == ["hello", "world"])
        #expect(metadata.workingDirectory == "/workspace")
        #expect(metadata.logPath == "/var/log/pods/default_demo_uid/workload/0.log")
        #expect(metadata.state == .created)
        #expect(metadata.createdAt == now)

        #expect(workload.id == "container-1")
        #expect(workload.workloadImageReference == "example.com/macos/workload:latest")
        #expect(workload.processConfiguration.executable == "/bin/echo")
        #expect(workload.processConfiguration.arguments == ["hello", "world"])
        #expect(workload.processConfiguration.environment == ["GREETING=hello", "TARGET=world"])
        #expect(workload.processConfiguration.workingDirectory == "/workspace")
        #expect(workload.processConfiguration.terminal)
        #expect(workload.mounts.count == 1)
        #expect(workload.mounts[0].source == normalizedDirectoryPath(workspace))
        #expect(workload.mounts[0].destination == "/Users/demo/workspace")
        #expect(workload.readOnlyFiles.count == 1)
        #expect(workload.readOnlyFiles[0].source == hosts.path)
        #expect(workload.readOnlyFiles[0].destination == "/etc/hosts")
    }

    @Test
    func sandboxConfigurationPreservesBootOSAndRuntimeMetadata() throws {
        for bootOS in [ContainerConfiguration.MacOSGuestOptions.BootOS.darwin, .linux] {
            var image = CRIShimImageRecord(reference: "example.com/env", digest: "sha256:sandbox", size: 1)
            image.bootOS = bootOS
            let configuration = try makeCRIShimSandboxConfiguration(
                id: "sandbox", request: .init(), handler: resolvedRuntimeHandler, sandboxImage: image)
            let persisted = try JSONDecoder().decode(ContainerConfiguration.self, from: JSONEncoder().encode(configuration))
            #expect(persisted.macosGuest?.bootOS == bootOS)
            #expect(persisted.runtimeHandler == "container-runtime-macos")
            #expect(persisted.platform.os == "darwin")
        }
    }

    @Test
    func embedsSandboxMetadataInCoreLabelsForStartupReconcile() throws {
        var request = Runtime_V1_RunPodSandboxRequest()
        request.config.labels = ["app": "demo"]
        let configuration = try makeCRIShimSandboxConfiguration(
            id: "sandbox-1",
            request: request,
            handler: resolvedRuntimeHandler,
            sandboxImage: CRIShimImageRecord(
                reference: "example.com/macos/sandbox:latest",
                digest: "sha256:sandbox",
                size: 1
            ),
            metadata: sandboxMetadata,
            vmnetDisconnectRecovery: .stopSandbox
        )

        #expect(configuration.labels["app"] == "demo")
        #expect(configuration.resources.cpus == 6)
        #expect(configuration.resources.memoryInBytes == 1024 * 1024 * 1024)
        #expect(configuration.macosGuest?.networkBackend == .vmnetShared)
        #expect(configuration.macosGuest?.vmnetDisconnectRecovery == .stopSandbox)
        #expect(configuration.macosGuest?.snapshotEnabled == false)
        #expect(configuration.macosGuest?.machineState == nil)
        #expect(configuration.networks.map(\.network) == ["default"])
        #expect(configuration.networks.first?.options.mtu == 1_450)
        let decodedMetadata = try #require(decodeCRIShimCoreSandboxMetadataLabel(configuration.labels))
        #expect(decodedMetadata.id == "sandbox-1")
        #expect(decodedMetadata.runtimeHandler == "macos")
        #expect(removeCRIShimCoreLabels(configuration.labels) == ["app": "demo"])
    }

    @Test
    func mapsMachineStateAnnotationsIntoSandboxConfiguration() throws {
        let root = URL(fileURLWithPath: "/tmp/cri-map-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let storageRoot = root.appendingPathComponent("machine-state", isDirectory: true)
        let socketRoot = root.appendingPathComponent("control", isDirectory: true)
        var request = Runtime_V1_RunPodSandboxRequest()
        request.config.annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "pod-uid-a",
            CRIShimMachineStateAnnotation.storageGeneration: "1",
        ]
        let metadata = try makeCRIShimSandboxMetadata(
            id: "sandbox-1",
            request: request,
            handler: resolvedRuntimeHandler
        )

        let configuration = try makeCRIShimSandboxConfiguration(
            id: "sandbox-1",
            request: request,
            handler: resolvedRuntimeHandler,
            sandboxImage: CRIShimImageRecord(
                reference: "example.com/macos/sandbox:latest",
                digest: "sha256:sandbox",
                size: 1
            ),
            metadata: metadata,
            machineStateConfig: MachineStateConfig(
                enabled: true,
                storageRoot: storageRoot.path,
                controlSocketRoot: socketRoot.path,
                runtimeOwnerUID: UInt32(geteuid())
            )
        )

        let options = try #require(configuration.macosGuest)
        #expect(options.snapshotEnabled)
        #expect(options.machineState?.protocolVersion == 2)
        #expect(options.machineState?.persistenceID == "pod-uid-a")
        #expect(metadata.runtimeSandboxID == "pod-uid-a")
        #expect(configuration.id == "pod-uid-a")
        #expect(options.machineState?.storageDirectory == criCanonicalizedManagedDirectoryPath(storageRoot.appendingPathComponent("pod-uid-a").path))
        #expect(options.machineState?.controlSocketPath == criCanonicalizedManagedDirectoryPath(socketRoot.appendingPathComponent("pod-uid-a.sock").path))
        #expect(options.machineState?.storageGeneration == 1)
        #expect(options.blockDevices.isEmpty)
        #expect(configuration.networks.first?.options.hostname == "pod-uid-a")
    }

    @Test
    func mapsRestoreGenerationIntoDurableWorkloadExecutionIdentity() throws {
        var sandbox = sandboxMetadata
        sandbox.annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "workload-42",
            CRIShimMachineStateAnnotation.restoreStateID: "snapshot-7",
            CRIShimMachineStateAnnotation.restoreStateGeneration: "7",
            CRIShimMachineStateAnnotation.restorePairID: String(repeating: "a", count: 64),
            CRIShimMachineStateAnnotation.restoreManifestDigest: String(repeating: "b", count: 64),
            CRIShimMachineStateAnnotation.restoreRequestID: "restore-7",
            CRIShimMachineStateAnnotation.storageGeneration: "8",
        ]
        var request = Runtime_V1_CreateContainerRequest()
        request.config.metadata.name = "builder"
        request.config.metadata.attempt = 2
        request.config.image.image = "example.com/macos/workload:latest"
        request.config.command = ["/bin/sh"]
        request.config.args = ["-c", "echo ready"]

        let metadata = try makeCRIShimContainerMetadata(
            id: "container-1",
            request: request,
            sandbox: sandbox
        )
        let workload = try makeCRIShimWorkloadConfiguration(
            id: metadata.runtimeWorkloadID,
            request: request,
            workloadImageDigest: "sha256:workload",
            sandbox: sandbox
        )

        let identity = try #require(workload.executionIdentity)
        #expect(identity.executionID.hasPrefix("workload-42:container:"))
        #expect(identity.restoreBinding?.executionID == identity.executionID)
        #expect(identity.restoreBinding?.generation == 7)
        #expect(identity.launchFingerprint.hasPrefix("sha256:"))
        #expect(metadata.id == "container-1")
        #expect(metadata.runtimeWorkloadID == identity.executionID)
        #expect(workload.id == metadata.runtimeWorkloadID)
    }

    @Test
    func workloadExecutionIdentitySurvivesAttemptResetAcrossPodRestore() throws {
        var initialSandbox = sandboxMetadata
        initialSandbox.annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "workload-42",
            CRIShimMachineStateAnnotation.storageGeneration: "7",
        ]
        var restoredSandbox = initialSandbox
        restoredSandbox.annotations[CRIShimMachineStateAnnotation.restoreStateID] = "snapshot-7"
        restoredSandbox.annotations[CRIShimMachineStateAnnotation.restoreStateGeneration] = "7"
        restoredSandbox.annotations[CRIShimMachineStateAnnotation.restorePairID] = String(repeating: "a", count: 64)
        restoredSandbox.annotations[CRIShimMachineStateAnnotation.restoreManifestDigest] = String(repeating: "b", count: 64)
        restoredSandbox.annotations[CRIShimMachineStateAnnotation.restoreRequestID] = "restore-7"
        restoredSandbox.annotations[CRIShimMachineStateAnnotation.storageGeneration] = "8"

        var request = Runtime_V1_CreateContainerRequest()
        request.config.metadata.name = "builder"
        request.config.metadata.attempt = 3
        request.config.image.image = "example.com/macos/workload:latest"
        request.config.command = ["/bin/sh", "-lc", "sleep 3600"]
        let captured = try makeCRIShimWorkloadConfiguration(
            id: "container-before-snapshot",
            request: request,
            workloadImageDigest: "sha256:workload",
            sandbox: initialSandbox
        )
        let capturedRetry = try makeCRIShimWorkloadConfiguration(
            id: "container-before-snapshot-retry",
            request: request,
            workloadImageDigest: "sha256:workload",
            sandbox: initialSandbox
        )

        request.config.metadata.attempt = 0
        let restored = try makeCRIShimWorkloadConfiguration(
            id: "container-after-restore",
            request: request,
            workloadImageDigest: "sha256:workload",
            sandbox: restoredSandbox
        )

        let capturedIdentity = try #require(captured.executionIdentity)
        let restoredIdentity = try #require(restored.executionIdentity)
        #expect(capturedIdentity.executionID == restoredIdentity.executionID)
        #expect(capturedIdentity.launchFingerprint == restoredIdentity.launchFingerprint)
        #expect(capturedIdentity.incarnation == capturedRetry.executionIdentity?.incarnation)
        #expect(capturedIdentity.incarnation != nil)
        #expect(capturedIdentity.incarnation != restoredIdentity.incarnation)
        #expect(capturedIdentity.restoreBinding == nil)
        #expect(restoredIdentity.restoreBinding?.executionID == capturedIdentity.executionID)
        #expect(restoredIdentity.restoreBinding?.generation == 7)
    }

    @Test
    func workloadAdoptionFingerprintIncludesMountSource() throws {
        let root = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceA = root.appendingPathComponent("source-a", isDirectory: true)
        let sourceB = root.appendingPathComponent("source-b", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sourceB, withIntermediateDirectories: true)

        var sandbox = sandboxMetadata
        sandbox.annotations = [
            CRIShimMachineStateAnnotation.enabled: "true",
            CRIShimMachineStateAnnotation.persistenceID: "workload-42",
            CRIShimMachineStateAnnotation.storageGeneration: "1",
        ]
        var request = Runtime_V1_CreateContainerRequest()
        request.config.metadata.name = "builder"
        request.config.image.image = "example.com/macos/workload:latest"
        request.config.command = ["/bin/sh", "-lc", "sleep 3600"]

        var mount = Runtime_V1_Mount()
        mount.containerPath = "/Users/demo/workspace"
        mount.hostPath = sourceA.path
        request.config.mounts = [mount]
        let first = try makeCRIShimWorkloadConfiguration(
            id: "container-a",
            request: request,
            workloadImageDigest: "sha256:workload",
            sandbox: sandbox
        )

        mount.hostPath = sourceB.path
        request.config.mounts = [mount]
        let second = try makeCRIShimWorkloadConfiguration(
            id: "container-b",
            request: request,
            workloadImageDigest: "sha256:workload",
            sandbox: sandbox
        )

        #expect(first.executionIdentity?.executionID == second.executionIdentity?.executionID)
        #expect(first.executionIdentity?.launchFingerprint != second.executionIdentity?.launchFingerprint)
    }

    @Test
    func mapsVMNetRecoveryContractIntoRuntimeConfiguration() throws {
        let configuration = try makeCRIShimSandboxConfiguration(
            id: "sandbox-1",
            request: Runtime_V1_RunPodSandboxRequest(),
            handler: resolvedRuntimeHandler,
            sandboxImage: CRIShimImageRecord(
                reference: "example.com/macos/sandbox:latest",
                digest: "sha256:sandbox",
                size: 1
            ),
            vmnetDisconnectRecovery: .rebootNode,
            vmnetRecoveryStatePath: "/var/lib/container/vmnet-recovery/state.json",
            vmnetRecoveryRequestPath: "/var/lib/container/vmnet-recovery/requests/fence.json",
            vmnetRecoveryBootSessionID: "boot-a"
        )

        let options = try #require(configuration.macosGuest)
        #expect(options.vmnetDisconnectRecovery == .rebootNode)
        #expect(options.vmnetRecoveryStatePath == "/var/lib/container/vmnet-recovery/state.json")
        #expect(options.vmnetRecoveryRequestPath == "/var/lib/container/vmnet-recovery/requests/fence.json")
        #expect(options.vmnetRecoveryBootSessionID == "boot-a")
    }

    @Test
    func mapsSandboxDNSConfigurationToMacOSGuest() throws {
        var request = Runtime_V1_RunPodSandboxRequest()
        request.config.dnsConfig.servers = ["10.96.0.10"]
        request.config.dnsConfig.searches = ["default.svc.cluster.local", "svc.cluster.local", "cluster.local"]
        request.config.dnsConfig.options = ["ndots:5"]

        let configuration = try makeCRIShimSandboxConfiguration(
            id: "sandbox-1",
            request: request,
            handler: resolvedRuntimeHandler,
            sandboxImage: CRIShimImageRecord(
                reference: "example.com/macos/sandbox:latest",
                digest: "sha256:sandbox",
                size: 1
            )
        )

        let dns = try #require(configuration.dns)
        #expect(dns.nameservers == ["10.96.0.10"])
        #expect(dns.domain == nil)
        #expect(dns.searchDomains == ["default.svc.cluster.local", "svc.cluster.local", "cluster.local"])
        #expect(dns.options == ["ndots:5"])
    }

    @Test
    func virtualizationNATSandboxConfigurationDoesNotAttachContainerNetwork() throws {
        let request = Runtime_V1_RunPodSandboxRequest()
        let configuration = try makeCRIShimSandboxConfiguration(
            id: "sandbox-1",
            request: request,
            handler: ResolvedRuntimeHandler(
                name: "macos-compat",
                sandboxImage: "example.com/macos/sandbox:latest",
                workloadPlatform: WorkloadPlatform(os: "darwin", architecture: "arm64"),
                network: "default",
                networkBackend: "virtualizationNAT",
                guiEnabled: false,
                resources: RuntimeResources(cpus: 4, memoryInBytes: 1024 * 1024 * 1024)
            ),
            sandboxImage: CRIShimImageRecord(
                reference: "example.com/macos/sandbox:latest",
                digest: "sha256:sandbox",
                size: 1
            )
        )

        #expect(configuration.macosGuest?.networkBackend == .virtualizationNAT)
        #expect(configuration.networks.isEmpty)
    }

    @Test
    func preservesImageDefaultCommandWhenCommandIsUnset() throws {
        var request = Runtime_V1_CreateContainerRequest()
        request.config.metadata.name = "image-default"
        request.config.image.image = "example.com/macos/workload:latest"
        request.config.args = ["override-arg"]

        let workload = try makeCRIShimWorkloadConfiguration(id: "container-1", request: request)

        #expect(workload.processConfiguration.executable == "")
        #expect(workload.processConfiguration.arguments == ["override-arg"])
        #expect(workload.processConfiguration.workingDirectory == "/")
        #expect(!workload.processConfiguration.terminal)
    }

    @Test
    func mapsPrivateHostPathMountsToVirtiofs() throws {
        let tempRoot = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let workspace = tempRoot.appendingPathComponent("host-workspace")
        let config = tempRoot.appendingPathComponent("host-config")
        let hosts = tempRoot.appendingPathComponent("etc-hosts")
        let terminationLog = tempRoot.appendingPathComponent("termination-log")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try "127.0.0.1 localhost\n".write(to: hosts, atomically: true, encoding: .utf8)
        try Data().write(to: terminationLog)

        var writable = Runtime_V1_Mount()
        writable.hostPath = workspace.path
        writable.containerPath = "/Users/demo/workspace"

        var readonly = Runtime_V1_Mount()
        readonly.hostPath = config.path
        readonly.containerPath = "/opt/config"
        readonly.readonly = true

        var hostsMount = Runtime_V1_Mount()
        hostsMount.hostPath = hosts.path
        hostsMount.containerPath = "/etc/hosts"

        var terminationLogMount = Runtime_V1_Mount()
        terminationLogMount.hostPath = terminationLog.path
        terminationLogMount.containerPath = "/dev/termination-log"

        let mounts = try makeCRIShimMounts([writable, readonly, hostsMount, terminationLogMount])
        let readOnlyFiles = try makeCRIShimReadOnlyFileInjections([writable, readonly, hostsMount, terminationLogMount])

        #expect(mounts.count == 2)
        #expect(mounts[0].isVirtiofs)
        #expect(mounts[0].source == normalizedDirectoryPath(workspace))
        #expect(mounts[0].destination == "/Users/demo/workspace")
        #expect(mounts[0].options.isEmpty)
        #expect(mounts[1].isVirtiofs)
        #expect(mounts[1].source == normalizedDirectoryPath(config))
        #expect(mounts[1].destination == "/opt/config")
        #expect(mounts[1].options == ["ro"])
        #expect(readOnlyFiles.count == 1)
        #expect(readOnlyFiles[0].source == hosts.path)
        #expect(readOnlyFiles[0].destination == "/etc/hosts")
    }

    @Test
    func rejectsUnsupportedMountOptions() {
        let tempRoot = makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let host = tempRoot.appendingPathComponent("host")
        try? FileManager.default.createDirectory(at: host, withIntermediateDirectories: true)

        var propagation = Runtime_V1_Mount()
        propagation.hostPath = host.path
        propagation.containerPath = "/Users/demo/host"
        propagation.propagation = .propagationBidirectional
        #expect(throws: CRIShimError.unsupported("CRI mount propagation must be private for macOS guest workloads")) {
            try makeCRIShimMounts([propagation])
        }

        var image = Runtime_V1_Mount()
        image.containerPath = "/opt/image"
        image.image.image = "example.com/config:latest"
        #expect(throws: CRIShimError.unsupported("CRI image mounts are not supported for macOS guest workloads")) {
            try makeCRIShimMounts([image])
        }
    }
}

private let resolvedRuntimeHandler = ResolvedRuntimeHandler(
    name: "macos",
    sandboxImage: "example.com/macos/sandbox:latest",
    workloadPlatform: WorkloadPlatform(os: "darwin", architecture: "arm64"),
    network: "default",
    networkBackend: "vmnetShared",
    networkMTU: 1_450,
    guiEnabled: false,
    resources: RuntimeResources(cpus: 6, memoryInBytes: 1024 * 1024 * 1024)
)

private let sandboxMetadata = CRIShimSandboxMetadata(
    id: "sandbox-1",
    podUID: "pod-uid",
    namespace: "default",
    name: "demo",
    runtimeHandler: "macos",
    sandboxImage: "example.com/macos/sandbox:latest",
    network: "default",
    state: .running,
    createdAt: Date(timeIntervalSince1970: 1_700_000_000),
    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
)

private func keyValue(_ key: String, _ value: String) -> Runtime_V1_KeyValue {
    var pair = Runtime_V1_KeyValue()
    pair.key = key
    pair.value = value
    return pair
}

private func makeTemporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("CRIShimCoreMappingTests-\(UUID().uuidString)")
}

private func normalizedDirectoryPath(_ url: URL) -> String {
    url.standardizedFileURL.path
}
