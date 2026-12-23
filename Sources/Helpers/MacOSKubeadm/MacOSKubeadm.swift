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
import ContainerMacOSKubeadm
import Foundation

@main
struct MacOSKubeadm: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "container-macos-kubeadm",
        abstract: "Bootstrap a macOS Kubernetes worker node for container.",
        subcommands: [
            Join.self,
            Reset.self,
            Status.self,
            StartContainerSystem.self,
            StopContainerSystem.self,
            ExecuteContainerSystem.self,
        ]
    )
}

extension MacOSKubeadm {
    struct Join: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "join",
            abstract: "Configure and start a macOS Kubernetes worker node."
        )

        @Argument(help: "Kubernetes API server endpoint, for example 10.0.0.10:6443.")
        var apiServerEndpoint: String

        @Option(help: "Node name used by kubelet and kube-proxy.")
        var nodeName: String = "macos-node-1"

        @Option(help: "Kubelet TLS bootstrap token from kubeadm token create.")
        var token: String

        @Option(help: "Kubernetes discovery CA public key hash, for example sha256:<hex>.")
        var discoveryTokenCACertHash: [String] = []

        @Option(help: "macOS sandbox image used by CRI shim and kubelet.")
        var sandboxImage: String = "localhost/macos-sandbox:latest"

        @Option(help: "Additional RuntimeClass in name=sandbox-image format. May be repeated; each entry uses the selected --network-mode.")
        var runtimeClass: [String] = []

        @Option(help: "Additional GUI-enabled RuntimeClass in name=sandbox-image format. May be repeated; each entry uses the selected --network-mode.")
        var guiRuntimeClass: [String] = []

        @Option(help: "Node network mode: full or compat.")
        var networkMode: String = MacOSKubeadmNetworkMode.full.rawValue

        @Flag(help: "Enable dual-stack Pod networking. Supported only with --network-mode full.")
        var enableDualStack: Bool = false

        @Flag(name: .customLong("interactive-cri"), help: "Use interactive scheduling for kubelet and the CRI shim on dedicated desktop nodes.")
        var interactiveCRI: Bool = false

        @Option(
            name: .customLong("vmnet-disconnect-recovery"),
            help: "Action after the vmnet helper disconnects: disabled, monitor, stop-sandbox, or reboot-node."
        )
        var vmnetDisconnectRecovery: String = MacOSKubeadmVMNetDisconnectRecovery.disabled.rawValue

        @Flag(
            name: .customLong("disable-ipv6-masquerade"),
            help: "Use routed IPv6 Pod source addresses instead of IPv6 source NAT. Requires --enable-dual-stack."
        )
        var disableIPv6Masquerade: Bool = false

        @Option(
            name: .customLong("ipv6-egress-interface"),
            help: "IPv6 source-NAT egress interface. Requires --enable-dual-stack and IPv6 masquerade."
        )
        var ipv6EgressInterface: String?

        @Option(
            name: .customLong("ipv6-egress-source-address"),
            help: "IPv6 source-NAT address. Required when the selected egress interface has multiple usable IPv6 addresses."
        )
        var ipv6EgressSourceAddress: String?

        @Option(
            name: .customLong("node-ip"),
            help: "Node IP address advertised by kubelet. May be repeated as IPv4 then IPv6 with --enable-dual-stack."
        )
        var nodeIPAddresses: [String] = []

        @Option(
            name: .customLong("flannel-config-map-namespace"),
            help: "Namespace containing the Flannel network configuration ConfigMap."
        )
        var flannelConfigMapNamespace: String = "kube-flannel"

        @Option(
            name: .customLong("flannel-config-map-name"),
            help: "Name of the Flannel network configuration ConfigMap."
        )
        var flannelConfigMapName: String = "kube-flannel-cfg"

        @Option(
            name: .customLong("flannel-underlay-interface"),
            help: "Host interface used for Flannel VXLAN underlay traffic."
        )
        var flannelUnderlayInterface: String?

        @Option(help: "UID whose bootstrap domain runs container core services. Defaults to SUDO_UID when available, otherwise 0.")
        var containerServiceUser: Int?

        @Option(help: "Alternate filesystem root for tests and image assembly. Normal deployments use '/'.")
        var installRoot: String = "/"

        @Flag(help: "Write no files and start no services; print the planned actions.")
        var dryRun: Bool = false

        @Flag(help: "Only render files; do not start container, CRI shim, kube-proxy, or kubelet services.")
        var skipStart: Bool = false

        @Flag(help: "Enable debug logs, including command output and planned actions.")
        var debug: Bool = false

        func run() throws {
            let apiServer = try parseAPIServerEndpoint(apiServerEndpoint)
            let resolvedNetworkMode = try parseNetworkMode(networkMode)
            let resolvedVMNetDisconnectRecovery = try parseVMNetDisconnectRecovery(vmnetDisconnectRecovery)
            guard !enableDualStack || resolvedNetworkMode == .full else {
                throw ValidationError("--enable-dual-stack requires --network-mode full")
            }
            guard resolvedVMNetDisconnectRecovery == .disabled || resolvedNetworkMode == .full else {
                throw ValidationError("--vmnet-disconnect-recovery requires --network-mode full")
            }
            let resolvedContainerServiceUser = try resolveContainerServiceUser()
            let resolvedRuntimeClasses = try runtimeClass.map {
                try parseRuntimeClass($0, networkMode: resolvedNetworkMode)
            }
            let resolvedGUIRuntimeClasses = try guiRuntimeClass.map {
                try parseRuntimeClass($0, networkMode: resolvedNetworkMode, guiEnabled: true)
            }

            let options = MacOSKubeadmJoinOptions(
                apiServer: apiServer,
                nodeName: nodeName,
                token: token,
                discoveryTokenCACertHashes: discoveryTokenCACertHash,
                sandboxImage: sandboxImage,
                runtimeClasses: resolvedRuntimeClasses + resolvedGUIRuntimeClasses,
                networkMode: resolvedNetworkMode,
                enableDualStack: enableDualStack,
                interactiveCRI: interactiveCRI,
                vmnetDisconnectRecovery: resolvedVMNetDisconnectRecovery,
                masqueradeIPv6PodTraffic: disableIPv6Masquerade ? false : nil,
                ipv6EgressInterface: ipv6EgressInterface,
                ipv6EgressSourceAddress: ipv6EgressSourceAddress,
                nodeIPAddresses: nodeIPAddresses,
                flannelConfigMapNamespace: flannelConfigMapNamespace,
                flannelConfigMapName: flannelConfigMapName,
                flannelUnderlayInterface: flannelUnderlayInterface,
                containerServiceUserID: resolvedContainerServiceUser,
                installRoot: installRoot,
                startServices: !skipStart,
                dryRun: dryRun,
                debug: debug
            )
            try options.validateIPv6EgressConfiguration()
            try options.validateNodeNetworkConfiguration()

            let log = MacOSKubeadmLog(debugEnabled: debug)
            let runner = MacOSKubeadmJoinRunner()
            try runner.run(options: options, log: log)
        }

        private func parseAPIServerEndpoint(_ value: String) throws -> URL {
            let candidate = value.contains("://") ? value : "https://\(value)"
            guard let url = URL(string: candidate),
                url.scheme?.lowercased() == "https",
                url.host != nil
            else {
                throw ValidationError("api-server-endpoint must be a valid HTTPS host:port or URL")
            }
            return url
        }

        private func parseNetworkMode(_ value: String) throws -> MacOSKubeadmNetworkMode {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mode = MacOSKubeadmNetworkMode(rawValue: normalized) else {
                let allowed = MacOSKubeadmNetworkMode.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("--network-mode must be one of: \(allowed)")
            }
            return mode
        }

        private func parseVMNetDisconnectRecovery(_ value: String) throws -> MacOSKubeadmVMNetDisconnectRecovery {
            let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let mode = MacOSKubeadmVMNetDisconnectRecovery(rawValue: normalized) else {
                let allowed = MacOSKubeadmVMNetDisconnectRecovery.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("--vmnet-disconnect-recovery must be one of: \(allowed)")
            }
            return mode
        }

        private func parseRuntimeClass(
            _ value: String,
            networkMode: MacOSKubeadmNetworkMode,
            guiEnabled: Bool = false
        ) throws -> MacOSKubeadmRuntimeClassProfile {
            let parts = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw ValidationError("--runtime-class must use name=sandbox-image")
            }
            let name = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let image = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else {
                throw ValidationError("--runtime-class name is required")
            }
            guard !image.isEmpty else {
                throw ValidationError("--runtime-class sandbox image is required")
            }
            return MacOSKubeadmRuntimeClassProfile(
                name: name,
                sandboxImage: image,
                networkMode: networkMode,
                guiEnabled: guiEnabled
            )
        }

        private func resolveContainerServiceUser() throws -> Int {
            if let containerServiceUser {
                guard containerServiceUser >= 0 else {
                    throw ValidationError("--container-service-user must be a non-negative uid")
                }
                return containerServiceUser
            }
            guard let sudoUID = ProcessInfo.processInfo.environment["SUDO_UID"],
                let uid = Int(sudoUID),
                uid > 0
            else {
                return 0
            }
            return uid
        }
    }

    struct Reset: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "reset",
            abstract: "Stop Kubernetes node services and remove generated node configuration."
        )

        @Option(help: "Alternate filesystem root for tests and image assembly. Real resets only support '/'.")
        var installRoot: String = "/"

        @Flag(help: "Also remove kubelet, CRI/CNI state, and node logs.")
        var purgeState: Bool = false

        @Flag(help: "Required for a real reset. Not required with --dry-run.")
        var force: Bool = false

        @Flag(help: "Remove no files and stop no services; print the planned actions.")
        var dryRun: Bool = false

        @Flag(help: "Enable debug logs, including command output and planned actions.")
        var debug: Bool = false

        func run() throws {
            let options = MacOSKubeadmResetOptions(
                installRoot: installRoot,
                purgeState: purgeState,
                force: force,
                dryRun: dryRun,
                debug: debug
            )

            let log = MacOSKubeadmLog(debugEnabled: debug)
            let runner = MacOSKubeadmResetRunner()
            try runner.run(options: options, log: log)
        }
    }

    struct Status: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Check macOS Kubernetes node files, socket, and launchd services."
        )

        @Option(help: "Alternate filesystem root for tests and image assembly. Launchd checks are skipped outside '/'.")
        var installRoot: String = "/"

        @Flag(help: "Enable debug logs, including launchctl errors.")
        var debug: Bool = false

        func run() throws {
            let options = MacOSKubeadmStatusOptions(
                installRoot: installRoot,
                debug: debug
            )

            let log = MacOSKubeadmLog(debugEnabled: debug)
            let runner = MacOSKubeadmStatusRunner()
            try runner.run(options: options, log: log)
        }
    }

    struct StartContainerSystem: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "start-container-system",
            abstract: "Start container core services in the configured user context.",
            shouldDisplay: false
        )

        @Option(help: "UID whose bootstrap domain runs container core services.")
        var containerServiceUser: Int

        @Flag(help: "Enable debug logs, including command output.")
        var debug: Bool = false

        func run() throws {
            guard containerServiceUser >= 0 else {
                throw ValidationError("--container-service-user must be a non-negative uid")
            }

            let log = MacOSKubeadmLog(debugEnabled: debug)
            let runner = MacOSKubeadmContainerSystemOperationRunner()
            try runner.run(userID: containerServiceUser, operation: .start, log: log)
        }
    }

    struct StopContainerSystem: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "stop-container-system",
            abstract: "Stop container core services in the configured user context.",
            shouldDisplay: false
        )

        @Option(help: "UID whose bootstrap domain runs container core services.")
        var containerServiceUser: Int

        @Flag(help: "Enable debug logs, including command output.")
        var debug: Bool = false

        func run() throws {
            guard containerServiceUser >= 0 else {
                throw ValidationError("--container-service-user must be a non-negative uid")
            }

            let log = MacOSKubeadmLog(debugEnabled: debug)
            let runner = MacOSKubeadmContainerSystemOperationRunner()
            try runner.run(userID: containerServiceUser, operation: .stop, log: log)
        }
    }

    struct ExecuteContainerSystem: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "execute-container-system",
            abstract: "Execute a container core service operation inside its launchd domain.",
            shouldDisplay: false
        )

        @Option(help: "UID expected to execute the operation.")
        var containerServiceUser: Int

        @Option(help: "Container core service operation.")
        var operation: String

        @Option(help: "Unique identifier for this operation.")
        var operationID: String

        @Option(help: "Pre-created path that receives the structured operation result.")
        var completionPath: String

        @Option(help: "Expected launchd session type for the operation.")
        var expectedSessionType: String = "Background"

        @Flag(help: "Enable debug logs, including command output.")
        var debug: Bool = false

        func run() throws {
            guard containerServiceUser >= 0 else {
                throw ValidationError("--container-service-user must be a non-negative uid")
            }
            guard let resolvedOperation = MacOSKubeadmContainerSystemOperation(rawValue: operation) else {
                throw ValidationError("--operation must be start or stop")
            }
            guard !operationID.isEmpty else {
                throw ValidationError("--operation-id must not be empty")
            }
            guard completionPath.hasPrefix("/") else {
                throw ValidationError("--completion-path must be absolute")
            }
            guard ["System", "Background", "Aqua"].contains(expectedSessionType) else {
                throw ValidationError("--expected-session-type must be System, Background, or Aqua")
            }
            if expectedSessionType == "Aqua", resolvedOperation != .stop {
                throw ValidationError("the Aqua migration executor only supports stop")
            }
            if (expectedSessionType == "System") != (containerServiceUser == 0) {
                throw ValidationError("System session requires uid 0 and non-root users require a user session")
            }

            let log = MacOSKubeadmLog(debugEnabled: debug)
            let executor = MacOSKubeadmContainerSystemExecutor()
            try executor.run(
                userID: containerServiceUser,
                operation: resolvedOperation,
                operationID: operationID,
                completionPath: completionPath,
                expectedManagerName: expectedSessionType,
                log: log
            )
        }
    }
}
