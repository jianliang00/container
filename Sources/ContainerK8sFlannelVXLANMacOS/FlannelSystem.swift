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

import ContainerKit
import ContainerizationExtras
import Foundation

public struct FlannelUnderlayInterface: Sendable, Equatable {
    public var name: String
    public var ipv4Address: String
    public var ipv6Address: String?
    public var mtu: Int

    public init(name: String, ipv4Address: String, ipv6Address: String? = nil, mtu: Int) {
        self.name = name
        self.ipv4Address = ipv4Address
        self.ipv6Address = ipv6Address
        self.mtu = mtu
    }
}

public protocol FlannelNetworkManaging: Sendable {
    func ensureHostOnlyNetwork(
        name: String,
        podCIDR: String,
        plugin: String,
        variant: String,
        knownOwnership: FlannelHostOnlyNetworkOwnership?
    ) async throws -> FlannelHostOnlyNetworkReconcileResult

    func ensureHostOnlyNetwork(
        name: String,
        podCIDR: String,
        ipv6PodCIDR: String?,
        plugin: String,
        variant: String,
        knownOwnership: FlannelHostOnlyNetworkOwnership?
    ) async throws -> FlannelHostOnlyNetworkReconcileResult

    func purgeHostOnlyNetwork(
        ownership: FlannelHostOnlyNetworkOwnership
    ) async throws -> FlannelHostOnlyNetworkPurgeResult

    func validateOwnedHostOnlyNetwork(
        ownership: FlannelHostOnlyNetworkOwnership
    ) async throws -> Bool
}

extension FlannelNetworkManaging {
    public func ensureHostOnlyNetwork(
        name: String,
        podCIDR: String,
        ipv6PodCIDR: String?,
        plugin: String,
        variant: String,
        knownOwnership: FlannelHostOnlyNetworkOwnership?
    ) async throws -> FlannelHostOnlyNetworkReconcileResult {
        guard ipv6PodCIDR == nil else {
            throw FlannelVXLANError.runtime("network manager does not support an explicit IPv6 PodCIDR")
        }
        return try await ensureHostOnlyNetwork(
            name: name,
            podCIDR: podCIDR,
            plugin: plugin,
            variant: variant,
            knownOwnership: knownOwnership
        )
    }
}

public struct FlannelHostOnlyNetworkReconcileResult: Sendable, Equatable {
    public var created: Bool
    public var ownership: FlannelHostOnlyNetworkOwnership?

    public init(created: Bool, ownership: FlannelHostOnlyNetworkOwnership?) {
        self.created = created
        self.ownership = ownership
    }
}

public struct FlannelHostOnlyNetworkPurgeResult: Sendable, Equatable {
    public var networkWasPresent: Bool
    public var removed: Bool

    public init(networkWasPresent: Bool, removed: Bool) {
        self.networkWasPresent = networkWasPresent
        self.removed = removed
    }
}

public protocol FlannelNetworkBackend: Sendable {
    func listNetworks() async throws -> [NetworkState]
    func createNetwork(configuration: NetworkConfiguration) async throws -> NetworkState
    func deleteNetwork(id: String) async throws
}

public struct ContainerKitFlannelNetworkBackend: FlannelNetworkBackend {
    public var kit: ContainerKit

    public init(kit: ContainerKit = ContainerKit()) {
        self.kit = kit
    }

    public func listNetworks() async throws -> [NetworkState] {
        try await kit.listNetworks()
    }

    public func createNetwork(configuration: NetworkConfiguration) async throws -> NetworkState {
        try await kit.createNetwork(configuration: configuration)
    }

    public func deleteNetwork(id: String) async throws {
        try await kit.deleteNetwork(id: id)
    }
}

public struct ContainerKitFlannelNetworkManager: FlannelNetworkManaging {
    public static let ownershipOptionKey = "com.apple.container.flannel-vxlan.owner-id"

    public var backend: any FlannelNetworkBackend

    public init(kit: ContainerKit = ContainerKit()) {
        self.backend = ContainerKitFlannelNetworkBackend(kit: kit)
    }

    public init(backend: any FlannelNetworkBackend) {
        self.backend = backend
    }

    public func ensureHostOnlyNetwork(
        name: String,
        podCIDR: String,
        plugin: String,
        variant: String,
        knownOwnership: FlannelHostOnlyNetworkOwnership?
    ) async throws -> FlannelHostOnlyNetworkReconcileResult {
        try await ensureHostOnlyNetwork(
            name: name,
            podCIDR: podCIDR,
            ipv6PodCIDR: nil,
            plugin: plugin,
            variant: variant,
            knownOwnership: knownOwnership
        )
    }

    public func ensureHostOnlyNetwork(
        name: String,
        podCIDR: String,
        ipv6PodCIDR: String?,
        plugin: String,
        variant: String,
        knownOwnership: FlannelHostOnlyNetworkOwnership?
    ) async throws -> FlannelHostOnlyNetworkReconcileResult {
        let canonicalIPv6PodCIDR: String?
        if let ipv6PodCIDR {
            guard let cidr = FlannelIPv6.parseCIDR(ipv6PodCIDR),
                cidr.prefixLength == 64,
                cidr.network.isUsableUnderlayAddress
            else {
                throw FlannelVXLANError.runtime(
                    "host-only IPv6 PodCIDR must be a canonical, usable /64 network"
                )
            }
            canonicalIPv6PodCIDR = cidr.string
        } else {
            canonicalIPv6PodCIDR = nil
        }
        let existing = try await backend.listNetworks().first(where: { $0.id == name })
        if let existing {
            try validate(
                existing: existing,
                name: name,
                podCIDR: podCIDR,
                ipv6PodCIDR: canonicalIPv6PodCIDR,
                plugin: plugin,
                variant: variant
            )
            return FlannelHostOnlyNetworkReconcileResult(
                created: false,
                ownership: matchingOwnership(existing: existing, knownOwnership: knownOwnership)
            )
        }

        let ownershipID = UUID().uuidString.lowercased()
        let configuration = try NetworkConfiguration(
            name: name,
            mode: .hostOnly,
            ipv4Subnet: try CIDRv4(podCIDR),
            ipv6Subnet: try canonicalIPv6PodCIDR.map { try CIDRv6($0) },
            plugin: plugin,
            options: [
                "variant": variant,
                Self.ownershipOptionKey: ownershipID,
            ]
        )
        let created: NetworkState
        do {
            created = try await backend.createNetwork(configuration: configuration)
        } catch {
            // Creation can race with a restarted daemon. Accept only an exact
            // network that is visible after the failed create.
            guard let raced = try await backend.listNetworks().first(where: { $0.id == name }) else {
                throw error
            }
            try validate(
                existing: raced,
                name: name,
                podCIDR: podCIDR,
                ipv6PodCIDR: canonicalIPv6PodCIDR,
                plugin: plugin,
                variant: variant
            )
            return FlannelHostOnlyNetworkReconcileResult(
                created: false,
                ownership: ownership(
                    existing: raced,
                    name: name,
                    podCIDR: podCIDR,
                    ipv6PodCIDR: canonicalIPv6PodCIDR,
                    plugin: plugin,
                    variant: variant,
                    ownershipID: ownershipID
                )
            )
        }
        try validate(
            existing: created,
            name: name,
            podCIDR: podCIDR,
            ipv6PodCIDR: canonicalIPv6PodCIDR,
            plugin: plugin,
            variant: variant
        )
        guard
            let ownership = ownership(
                existing: created,
                name: name,
                podCIDR: podCIDR,
                ipv6PodCIDR: canonicalIPv6PodCIDR,
                plugin: plugin,
                variant: variant,
                ownershipID: ownershipID
            )
        else {
            throw FlannelVXLANError.runtime("created network \(name) did not preserve its ownership marker")
        }
        return FlannelHostOnlyNetworkReconcileResult(created: true, ownership: ownership)
    }

    public func purgeHostOnlyNetwork(
        ownership: FlannelHostOnlyNetworkOwnership
    ) async throws -> FlannelHostOnlyNetworkPurgeResult {
        guard let existing = try await backend.listNetworks().first(where: { $0.id == ownership.name }) else {
            return FlannelHostOnlyNetworkPurgeResult(networkWasPresent: false, removed: false)
        }
        try validate(existing: existing, ownership: ownership)
        do {
            try await backend.deleteNetwork(id: ownership.name)
        } catch {
            throw FlannelVXLANError.runtime(
                "failed to purge owned network \(ownership.name); stop kubelet and CRI and remove all sandbox attachments first: \(error)"
            )
        }
        guard try await backend.listNetworks().allSatisfy({ $0.id != ownership.name }) else {
            throw FlannelVXLANError.runtime("owned network \(ownership.name) still exists after deletion")
        }
        return FlannelHostOnlyNetworkPurgeResult(networkWasPresent: true, removed: true)
    }

    public func validateOwnedHostOnlyNetwork(
        ownership: FlannelHostOnlyNetworkOwnership
    ) async throws -> Bool {
        guard let existing = try await backend.listNetworks().first(where: { $0.id == ownership.name }) else {
            return false
        }
        try validate(existing: existing, ownership: ownership)
        return true
    }

    private func validate(
        existing: NetworkState,
        name: String,
        podCIDR: String,
        ipv6PodCIDR: String?,
        plugin: String,
        variant: String
    ) throws {
        guard existing.configuration.mode == .hostOnly else {
            throw FlannelVXLANError.runtime("network \(name) exists but is not host-only")
        }
        guard existing.configuration.plugin == plugin else {
            throw FlannelVXLANError.runtime(
                "network \(name) uses plugin \(existing.configuration.plugin), expected \(plugin)"
            )
        }
        guard existing.configuration.options["variant"] == variant else {
            throw FlannelVXLANError.runtime("network \(name) does not use vmnet variant \(variant)")
        }
        guard let configuredCIDR = existing.configuration.ipv4Subnet?.description,
            let configured = FlannelIPv4.parseCIDR(configuredCIDR),
            let running = FlannelIPv4.parseCIDR(existing.status.ipv4Subnet.description),
            let expected = FlannelIPv4.parseCIDR(podCIDR),
            configured == expected,
            running == expected
        else {
            throw FlannelVXLANError.runtime("network \(name) does not match PodCIDR \(podCIDR)")
        }
        if let ipv6PodCIDR {
            guard ipv6NetworkMatches(existing: existing, expected: ipv6PodCIDR) else {
                throw FlannelVXLANError.runtime(
                    "network \(name) does not match IPv6 PodCIDR \(ipv6PodCIDR)"
                )
            }
        } else if existing.configuration.ipv6Subnet != nil {
            throw FlannelVXLANError.runtime(
                "network \(name) has an explicitly configured IPv6 subnet while dual-stack is disabled"
            )
        }
    }

    private func validate(
        existing: NetworkState,
        ownership: FlannelHostOnlyNetworkOwnership
    ) throws {
        try validate(
            existing: existing,
            name: ownership.name,
            podCIDR: ownership.podCIDR,
            ipv6PodCIDR: ownership.ipv6PodCIDR,
            plugin: ownership.plugin,
            variant: ownership.variant
        )
        guard existing.configuration.options[Self.ownershipOptionKey] == ownership.ownershipID else {
            throw FlannelVXLANError.runtime(
                "network \(ownership.name) ownership marker does not match persisted ownership"
            )
        }
    }

    private func matchingOwnership(
        existing: NetworkState,
        knownOwnership: FlannelHostOnlyNetworkOwnership?
    ) -> FlannelHostOnlyNetworkOwnership? {
        guard let knownOwnership,
            existing.configuration.options[Self.ownershipOptionKey] == knownOwnership.ownershipID,
            existing.id == knownOwnership.name,
            FlannelIPv4.parseCIDR(existing.status.ipv4Subnet.description)
                == FlannelIPv4.parseCIDR(knownOwnership.podCIDR),
            ipv6NetworkMatches(existing: existing, expected: knownOwnership.ipv6PodCIDR),
            existing.configuration.plugin == knownOwnership.plugin,
            existing.configuration.options["variant"] == knownOwnership.variant
        else {
            return nil
        }
        return knownOwnership
    }

    private func ownership(
        existing: NetworkState,
        name: String,
        podCIDR: String,
        ipv6PodCIDR: String?,
        plugin: String,
        variant: String,
        ownershipID: String
    ) -> FlannelHostOnlyNetworkOwnership? {
        guard existing.configuration.options[Self.ownershipOptionKey] == ownershipID,
            let canonicalCIDR = FlannelIPv4.parseCIDR(podCIDR)?.string
        else {
            return nil
        }
        let canonicalIPv6CIDR: String?
        if let ipv6PodCIDR {
            guard let cidr = FlannelIPv6.parseCIDR(ipv6PodCIDR), cidr.prefixLength > 0 else {
                return nil
            }
            canonicalIPv6CIDR = cidr.string
        } else {
            canonicalIPv6CIDR = nil
        }
        return FlannelHostOnlyNetworkOwnership(
            name: name,
            podCIDR: canonicalCIDR,
            ipv6PodCIDR: canonicalIPv6CIDR,
            plugin: plugin,
            variant: variant,
            ownershipID: ownershipID
        )
    }

    private func ipv6NetworkMatches(existing: NetworkState, expected: String?) -> Bool {
        guard let expected else {
            return existing.configuration.ipv6Subnet == nil
        }
        guard let configured = existing.configuration.ipv6Subnet,
            let running = existing.status.ipv6Subnet,
            let gateway = existing.status.ipv6Gateway,
            let expected = FlannelIPv6.parseCIDR(expected),
            expected.prefixLength == 64,
            expected.network.isUsableUnderlayAddress,
            configured.prefix.length == 64,
            running.prefix.length == 64,
            configured.address == configured.lower,
            running.address == running.lower,
            configured.description == expected.string,
            running.description == expected.string,
            configured.contains(gateway),
            running.contains(gateway),
            !gateway.isUnspecified,
            !gateway.isLoopback,
            !gateway.isMulticast,
            !gateway.isLinkLocal,
            gateway != running.lower,
            gateway.value == running.lower.value + 1
        else {
            return false
        }
        return true
    }
}

public protocol FlannelSystemManaging: Sendable {
    func routeChecks(for family: FlannelForwardingFamily) -> any FlannelSystemManaging
    func inspectUnderlayInterface(_ name: String) throws -> FlannelUnderlayInterface
    func resolveUnderlayInterface(nodeInternalIP: String?) throws -> FlannelUnderlayInterface
    func validateUnderlayRoute(destination: String, interface: String) throws
    func validateIPv6UnderlayRoute(destination: String, interface: String) throws
    func interfaceExists(_ name: String) throws -> Bool
    func configureTunnelInterface(_ name: String, localAddress: String, mtu: Int) throws
    func configureIPv6TunnelInterface(_ name: String, localAddress: String, mtu: Int) throws
    func ensureRoute(podCIDR: String, interface: String) throws
    func removeRoute(podCIDR: String, interface: String) throws
    func ensureIPv6Route(podCIDR: String, interface: String) throws
    func removeIPv6Route(podCIDR: String, interface: String) throws
}

extension FlannelSystemManaging {
    public func routeChecks(for family: FlannelForwardingFamily) -> any FlannelSystemManaging {
        self
    }

    public func validateIPv6UnderlayRoute(destination: String, interface: String) throws {
        throw FlannelVXLANError.runtime("system manager does not support IPv6 underlay routes")
    }

    public func configureIPv6TunnelInterface(_ name: String, localAddress: String, mtu: Int) throws {
        throw FlannelVXLANError.runtime("system manager does not support IPv6 tunnel interfaces")
    }

    public func ensureIPv6Route(podCIDR: String, interface: String) throws {
        throw FlannelVXLANError.runtime("system manager does not support IPv6 routes")
    }

    public func removeIPv6Route(podCIDR: String, interface: String) throws {
        throw FlannelVXLANError.runtime("system manager does not support IPv6 routes")
    }
}

public struct FlannelSystemManager: FlannelSystemManaging {
    typealias CommandRunner = @Sendable (_ executable: String, _ arguments: [String]) throws -> String

    private let commandRunner: CommandRunner
    private var ipv4Routes: FlannelRouteTable<FlannelIPv4.CIDR>?
    private var ipv6Routes: FlannelRouteTable<FlannelIPv6.CIDR>?

    // Only use a snapshot for the positive, read-only path of a single batch.
    // Missing or ambiguous entries and all mutation checks use live lookups.
    public func routeChecks(for family: FlannelForwardingFamily) -> any FlannelSystemManaging {
        let name = family == .ipv4 ? "inet" : "inet6"
        var checks = FlannelSystemManager(commandRunner: commandRunner)
        guard let output = try? run("/usr/sbin/netstat", ["-rn", "-W", "-f", name]) else { return checks }
        switch family {
        case .ipv4:
            checks.ipv4Routes = FlannelRouteTable(output, parse: FlannelIPv4.routePrefix)
        case .ipv6:
            checks.ipv6Routes = FlannelRouteTable(output, parse: FlannelIPv6.routePrefix)
        }
        return checks
    }

    public init() {
        self.commandRunner = Self.runProcess
    }

    init(commandRunner: @escaping CommandRunner) {
        self.commandRunner = commandRunner
    }

    public func inspectUnderlayInterface(_ name: String) throws -> FlannelUnderlayInterface {
        try inspectUnderlayInterface(name, requiredIPv4Address: nil)
    }

    public func resolveUnderlayInterface(nodeInternalIP: String?) throws -> FlannelUnderlayInterface {
        if let nodeInternalIP {
            guard FlannelIPv4.parseAddress(nodeInternalIP) != nil else {
                throw FlannelVXLANError.runtime("Node InternalIP is not a valid IPv4 address")
            }
            let interfaceNames = try run("/sbin/ifconfig", ["-l"])
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
            let matches = interfaceNames.compactMap { name in
                try? inspectUnderlayInterface(name, requiredIPv4Address: nodeInternalIP)
            }
            guard matches.count == 1, let match = matches.first else {
                throw FlannelVXLANError.runtime(
                    "Node InternalIP \(nodeInternalIP) must match exactly one local IPv4 interface; found \(matches.count)"
                )
            }
            return match
        }

        let output = try run("/sbin/route", ["-n", "get", "default"])
        let interfaces = Self.routeInterfaces(in: output)
        guard interfaces.count == 1, let interface = interfaces.first else {
            throw FlannelVXLANError.runtime("default IPv4 route did not identify exactly one egress interface")
        }
        return try inspectUnderlayInterface(interface)
    }

    public func validateUnderlayRoute(destination: String, interface: String) throws {
        guard let address = FlannelIPv4.parseAddress(destination) else {
            throw FlannelVXLANError.runtime("underlay route destination is not a valid IPv4 address")
        }
        guard interface.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw FlannelVXLANError.runtime("underlay route interface is invalid")
        }

        let host = FlannelIPv4.CIDR(network: address, prefixLength: 32)
        if ipv4Routes?.confirmsEgress(interface, matching: { $0.contains(host) }) == true { return }
        let output = try run("/sbin/route", ["-n", "get", destination])
        let interfaces = Self.routeInterfaces(in: output)
        guard interfaces.count == 1, let resolvedInterface = interfaces.first else {
            throw FlannelVXLANError.runtime(
                "underlay route to \(destination) did not identify exactly one egress interface"
            )
        }
        guard resolvedInterface == interface else {
            throw FlannelVXLANError.runtime(
                "underlay route to \(destination) uses \(resolvedInterface), expected \(interface)"
            )
        }
    }

    public func validateIPv6UnderlayRoute(destination: String, interface: String) throws {
        guard let address = FlannelIPv6.parseAddress(destination), address.isUsableUnderlayAddress else {
            throw FlannelVXLANError.runtime("underlay route destination is not a usable IPv6 address")
        }
        try Self.validateInterfaceName(interface, description: "underlay route interface")

        let host = FlannelIPv6.CIDR(network: address, prefixLength: 128)
        if ipv6Routes?.confirmsEgress(interface, matching: { $0.contains(host) }) == true { return }
        let output = try run("/sbin/route", ["-n", "get", "-inet6", address.string])
        let interfaces = Self.routeInterfaces(in: output)
        guard interfaces.count == 1, let resolvedInterface = interfaces.first else {
            throw FlannelVXLANError.runtime(
                "underlay route to \(destination) did not identify exactly one egress interface"
            )
        }
        guard resolvedInterface == interface else {
            throw FlannelVXLANError.runtime(
                "underlay route to \(destination) uses \(resolvedInterface), expected \(interface)"
            )
        }
    }

    private func inspectUnderlayInterface(
        _ name: String,
        requiredIPv4Address: String?
    ) throws -> FlannelUnderlayInterface {
        guard name.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw FlannelVXLANError.runtime("underlay interface name is invalid")
        }
        let output = try run("/sbin/ifconfig", [name])
        let lines = output.split(separator: "\n")
        let ipv4Addresses = lines.compactMap { line -> String? in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, fields[0] == "inet", FlannelIPv4.parseAddress(String(fields[1])) != nil else {
                return nil
            }
            return String(fields[1])
        }
        let ipv4Address = requiredIPv4Address ?? ipv4Addresses.first
        let ipv6Address = lines.lazy.compactMap { line -> String? in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, fields[0] == "inet6" else {
                return nil
            }
            let value = String(fields[1]).split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
            guard let address = FlannelIPv6.parseAddress(value), address.isUsableUnderlayAddress else {
                return nil
            }
            return address.string
        }.first
        let mtu = lines.lazy.compactMap { line -> Int? in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let index = fields.firstIndex(of: "mtu"), fields.indices.contains(index + 1) else {
                return nil
            }
            return Int(fields[index + 1])
        }.first
        guard let ipv4Address, ipv4Addresses.contains(ipv4Address), let mtu, mtu >= 576 else {
            throw FlannelVXLANError.runtime("underlay interface \(name) has no usable IPv4 address or MTU")
        }
        return FlannelUnderlayInterface(
            name: name,
            ipv4Address: ipv4Address,
            ipv6Address: ipv6Address,
            mtu: mtu
        )
    }

    public func interfaceExists(_ name: String) throws -> Bool {
        do {
            _ = try run("/sbin/ifconfig", [name])
            return true
        } catch {
            guard String(describing: error).localizedCaseInsensitiveContains("does not exist") else {
                throw error
            }
            return false
        }
    }

    public func configureTunnelInterface(_ name: String, localAddress: String, mtu: Int) throws {
        guard FlannelIPv4.parseAddress(localAddress) != nil else {
            throw FlannelVXLANError.runtime("tunnel local address is not valid IPv4")
        }
        _ = try run(
            "/sbin/ifconfig",
            [name, "inet", localAddress, localAddress, "netmask", "255.255.255.255", "mtu", "\(mtu)", "up"]
        )
    }

    public func configureIPv6TunnelInterface(_ name: String, localAddress: String, mtu: Int) throws {
        guard let address = FlannelIPv6.parseAddress(localAddress), !address.isUnspecified else {
            throw FlannelVXLANError.runtime("tunnel local address is not valid IPv6")
        }
        try Self.validateInterfaceName(name, description: "tunnel interface")
        guard (1_280...9_000).contains(mtu) else {
            throw FlannelVXLANError.runtime("IPv6 tunnel MTU must be between 1280 and 9000")
        }
        _ = try run(
            "/sbin/ifconfig",
            [name, "inet6", address.string, address.string, "prefixlen", "128", "mtu", "\(mtu)", "up"]
        )
    }

    public func ensureRoute(podCIDR: String, interface: String) throws {
        let canonicalCIDR = try Self.validateManagedRoute(podCIDR: podCIDR, interface: interface)
        if ipv4Routes?.confirmsExact(canonicalCIDR, interface: interface) == true { return }
        if case .present(let existingInterface) = try exactRouteState(for: canonicalCIDR) {
            guard existingInterface == interface else {
                throw FlannelVXLANError.runtime(
                    "route \(canonicalCIDR.string) already exists on \(existingInterface), expected \(interface)"
                )
            }
            return
        }

        do {
            _ = try run("/sbin/route", ["-n", "add", "-net", canonicalCIDR.string, "-interface", interface])
        } catch {
            let state = try exactRouteState(for: canonicalCIDR)
            if state == .present(interface: interface) {
                return
            }
            if case .present(let existingInterface) = state {
                throw FlannelVXLANError.runtime(
                    "route \(canonicalCIDR.string) appeared on \(existingInterface) while adding it to \(interface)"
                )
            }
            throw error
        }
        let state = try exactRouteState(for: canonicalCIDR)
        guard state == .present(interface: interface) else {
            throw FlannelVXLANError.runtime(
                "route \(canonicalCIDR.string) was not installed on \(interface); found \(state.description)"
            )
        }
    }

    public func removeRoute(podCIDR: String, interface: String) throws {
        let canonicalCIDR = try Self.validateManagedRoute(podCIDR: podCIDR, interface: interface)
        let initialState = try exactRouteState(for: canonicalCIDR)
        guard case .present(let existingInterface) = initialState else {
            return
        }
        guard existingInterface == interface else {
            throw FlannelVXLANError.runtime(
                "refusing to remove route \(canonicalCIDR.string) from \(interface) because it exists on \(existingInterface)"
            )
        }
        do {
            _ = try run("/sbin/route", ["-n", "delete", "-net", canonicalCIDR.string, "-interface", interface])
        } catch {
            let state = try exactRouteState(for: canonicalCIDR)
            if state == .absent {
                return
            }
            if case .present(let currentInterface) = state, currentInterface != interface {
                throw FlannelVXLANError.runtime(
                    "route \(canonicalCIDR.string) moved to \(currentInterface) while removing it from \(interface)"
                )
            }
            throw error
        }
        let finalState = try exactRouteState(for: canonicalCIDR)
        guard finalState == .absent else {
            throw FlannelVXLANError.runtime(
                "route \(canonicalCIDR.string) remains after removal: \(finalState.description)"
            )
        }
    }

    public func ensureIPv6Route(podCIDR: String, interface: String) throws {
        let cidr = try Self.validateManagedIPv6Route(podCIDR: podCIDR, interface: interface)
        if ipv6Routes?.confirmsExact(cidr, interface: interface) == true { return }
        if let existingInterface = try exactIPv6RouteInterface(for: cidr) {
            guard existingInterface == interface else {
                throw FlannelVXLANError.runtime(
                    "route \(cidr.string) already exists on \(existingInterface), expected \(interface)"
                )
            }
            return
        }

        do {
            _ = try run("/sbin/route", ["-n", "add", "-inet6", "-net", cidr.string, "-interface", interface])
        } catch {
            if try exactIPv6RouteInterface(for: cidr) == interface {
                return
            }
            throw error
        }
        guard try exactIPv6RouteInterface(for: cidr) == interface else {
            throw FlannelVXLANError.runtime("route \(cidr.string) was not installed on \(interface)")
        }
    }

    public func removeIPv6Route(podCIDR: String, interface: String) throws {
        let cidr = try Self.validateManagedIPv6Route(podCIDR: podCIDR, interface: interface)
        guard let existingInterface = try exactIPv6RouteInterface(for: cidr) else {
            return
        }
        guard existingInterface == interface else {
            throw FlannelVXLANError.runtime(
                "refusing to remove route \(cidr.string) from \(interface) because it exists on \(existingInterface)"
            )
        }
        do {
            _ = try run("/sbin/route", ["-n", "delete", "-inet6", "-net", cidr.string, "-interface", interface])
        } catch {
            guard try exactIPv6RouteInterface(for: cidr) == nil else {
                throw error
            }
            return
        }
        guard try exactIPv6RouteInterface(for: cidr) == nil else {
            throw FlannelVXLANError.runtime("route \(cidr.string) remains after removal")
        }
    }

    private static func validateManagedRoute(podCIDR: String, interface: String) throws -> FlannelIPv4.CIDR {
        guard let canonicalCIDR = FlannelIPv4.parseCIDR(podCIDR), canonicalCIDR.prefixLength > 0 else {
            throw FlannelVXLANError.runtime("managed route PodCIDR must be valid IPv4 and must not be default")
        }
        guard interface.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil else {
            throw FlannelVXLANError.runtime("managed route interface is invalid")
        }
        return canonicalCIDR
    }

    private static func validateManagedIPv6Route(
        podCIDR: String,
        interface: String
    ) throws -> FlannelIPv6.CIDR {
        guard let canonicalCIDR = FlannelIPv6.parseCIDR(podCIDR), canonicalCIDR.prefixLength > 0 else {
            throw FlannelVXLANError.runtime("managed route PodCIDR must be valid IPv6 and must not be default")
        }
        try validateInterfaceName(interface, description: "managed route interface")
        return canonicalCIDR
    }

    private static func validateInterfaceName(_ value: String, description: String) throws {
        guard value.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil else {
            throw FlannelVXLANError.runtime("\(description) is invalid")
        }
    }

    private func exactIPv6RouteInterface(for podCIDR: FlannelIPv6.CIDR) throws -> String? {
        let output = try run("/usr/sbin/netstat", ["-rn", "-f", "inet6"])
        let matches = output.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4,
                let destination = FlannelIPv6.parseCIDR(String(fields[0])),
                destination == podCIDR
            else {
                return nil
            }
            return String(fields[3])
        }
        guard matches.count <= 1 else {
            throw FlannelVXLANError.runtime("route \(podCIDR.string) has multiple exact interfaces")
        }
        return matches.first
    }

    private func exactRouteState(for podCIDR: FlannelIPv4.CIDR) throws -> ManagedRouteState {
        // route(8) reports the best match, which may be the default route. The
        // destination and mask must match before its interface is actionable.
        let output = try run("/sbin/route", ["-n", "get", "-net", podCIDR.string])
        guard let routeCIDR = Self.routeCIDR(in: output) else {
            throw FlannelVXLANError.runtime("route query for \(podCIDR.string) returned an invalid destination or mask")
        }
        let interfaces = Self.routeInterfaces(in: output)
        guard interfaces.count == 1, let interface = interfaces.first else {
            throw FlannelVXLANError.runtime(
                "route query for \(podCIDR.string) did not identify exactly one interface"
            )
        }
        guard routeCIDR == podCIDR else {
            return .absent
        }
        return .present(interface: interface)
    }

    private enum ManagedRouteState: Equatable {
        case absent
        case present(interface: String)

        var description: String {
            switch self {
            case .absent:
                "absent"
            case .present(let interface):
                "interface \(interface)"
            }
        }
    }

    private static func routeCIDR(in output: String) -> FlannelIPv4.CIDR? {
        guard let destination = routeField("destination", in: output),
            let netmask = routeField("mask", in: output)
        else {
            return nil
        }
        if destination == "default" || netmask == "default" {
            guard destination == "default", netmask == "default" else {
                return nil
            }
            return FlannelIPv4.parseCIDR("0.0.0.0/0")
        }
        guard let address = FlannelIPv4.parseAddress(destination),
            let mask = FlannelIPv4.parseAddress(netmask)
        else {
            return nil
        }
        let prefixLength = mask.nonzeroBitCount
        let expectedMask = prefixLength == 0 ? UInt32(0) : UInt32.max << UInt32(32 - prefixLength)
        guard mask == expectedMask else {
            return nil
        }
        return FlannelIPv4.CIDR(network: address & mask, prefixLength: prefixLength)
    }

    private static func routeField(_ name: String, in output: String) -> String? {
        let values = output.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "\(name):" else {
                return nil
            }
            return String(fields[1])
        }
        guard values.count == 1 else {
            return nil
        }
        return values[0]
    }

    private static func routeInterfaces(in output: String) -> [String] {
        output.split(separator: "\n").compactMap { line -> String? in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count == 2, fields[0] == "interface:" else {
                return nil
            }
            return String(fields[1])
        }
    }

    @discardableResult
    private func run(_ executable: String, _ arguments: [String]) throws -> String {
        try commandRunner(executable, arguments)
    }

    private static func runProcess(_ executable: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stdout
        do {
            try process.run()
        } catch {
            throw FlannelVXLANError.runtime("failed to run \(executable): \(error)")
        }
        // A full route table can exceed the pipe buffer.
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: output, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw FlannelVXLANError.runtime(
                "\(executable) \(arguments.joined(separator: " ")) failed with status \(process.terminationStatus): \(message)"
            )
        }
        return String(decoding: output, as: UTF8.self)
    }
}
