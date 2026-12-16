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
import Logging
import Network
import SystemConfiguration

/// A host administrator authorizes a VM NIC to share all IPv4 egress
/// routed through the automatically selected or explicitly pinned tunnel.
public struct TunnelNATRule: Codable, Equatable, Sendable {
    public let guestMAC: String
    public let tunnel: String

    public init(guestMAC: String, tunnel: String = "auto") {
        self.guestMAC = guestMAC
        self.tunnel = tunnel
    }

    public init(from decoder: Decoder) throws {
        // Ignoring an old destination or port here would silently expand access.
        guard let fields = try? [String: String](from: decoder),
            let guestMAC = fields["guestMAC"], fields.keys.allSatisfy({ $0 == "guestMAC" || $0 == "tunnel" })
        else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "tunnelNAT accepts only guestMAC and an optional tunnel. Each entry authorizes all IPv4 traffic routed through that tunnel."
                ))
        }
        self.init(guestMAC: guestMAC, tunnel: fields["tunnel"] ?? "auto")
    }

    var automatic: Bool { tunnel == "auto" }

    var valid: Bool {
        guard let first = TunnelNAT.mac(guestMAC)?.first, first & 3 == 2 else { return false }
        return automatic || TunnelDiscovery.isTunnel(tunnel)
    }
}

extension CRIShimConfig {
    var compatNetworkValidationIssues: [String] {
        var issues: [String] = []
        if let natRecovery {
            if !(natRecovery.legacyStaticIPv4Addresses ?? []).allSatisfy({ IPv4Address($0) != nil }) {
                issues.append("natRecovery.legacyStaticIPv4Addresses requires exact IPv4 addresses")
            }
            if !(natRecovery.dnsServers ?? []).allSatisfy({ IPv4Address($0) != nil || IPv6Address($0) != nil }) {
                issues.append("natRecovery.dnsServers requires IP addresses")
            }
        }
        if let tunnelNAT, !tunnelNAT.isEmpty {
            if defaults?.networkBackend != "virtualizationNAT" || requiresCNI {
                issues.append("tunnelNAT requires a dedicated virtualizationNAT node")
            }
            if tunnelNAT.count > 64 || !tunnelNAT.allSatisfy(\.valid) {
                issues.append("tunnelNAT requires at most 64 guest MAC entries with auto or an exact utun interface")
            }
        }
        return issues
    }
}

enum TunnelNAT {
    static func mac(_ text: String) -> [UInt8]? {
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 6, fields.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        let bytes = fields.compactMap { UInt8($0, radix: 16) }
        return bytes.count == 6 ? bytes : nil
    }

    // The host's DHCP database uses unpadded hexadecimal octets. Require a
    // unique unexpired lease and a matching neighbour on a VM bridge.
    static func bindings(leases: String, neighbours: String, now: TimeInterval) -> [[UInt8]: String] {
        var byIP = [String: Set<[UInt8]>]()
        var byMAC = [[UInt8]: Set<String>]()
        for entry in leases.split(separator: "}") where entry.contains("{") {
            var fields = [Substring: Substring]()
            for line in entry.split(separator: "\n") {
                let pair = line.drop(while: \.isWhitespace).split(separator: "=", maxSplits: 1)
                if pair.count == 2 { fields[pair[0]] = pair[1] }
            }
            guard let address = fields["ip_address"], let ip = IPv4Address(String(address)),
                ip.debugDescription == address, privateAddress(ip),
                let hw = fields["hw_address"], hw.hasPrefix("1,"), let nic = mac(String(hw.dropFirst(2))),
                let lease = fields["lease"], lease.hasPrefix("0x"),
                let expires = UInt64(lease.dropFirst(2), radix: 16), Double(expires) > now
            else { continue }
            byIP[String(address), default: []].insert(nic)
            byMAC[nic, default: []].insert(String(address))
        }

        var result = [[UInt8]: String]()
        for line in neighbours.split(separator: "\n") {
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count >= 6, columns[2] == "at", columns[4] == "on", columns[5].hasPrefix("bridge"),
                let nic = mac(String(columns[3])), let ips = byMAC[nic], ips.count == 1,
                let address = ips.first, columns[1] == "(\(address))", byIP[address]?.count == 1
            else { continue }
            result[nic] = address
        }
        return result
    }

    private static func privateAddress(_ ip: IPv4Address) -> Bool {
        let bytes = ip.rawValue
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) || (bytes[0] == 192 && bytes[1] == 168)
    }

    static func render(_ rules: [TunnelNATRule], leases: String, neighbours: String, now: TimeInterval, automatic: String? = nil) -> [String] {
        let addresses = bindings(leases: leases, neighbours: neighbours, now: now)
        var lines: Set<String> = []
        for rule in rules {
            guard let nic = mac(rule.guestMAC), let address = addresses[nic],
                rule.valid, let tunnel = rule.automatic ? automatic : rule.tunnel, TunnelDiscovery.isTunnel(tunnel)
            else { continue }
            lines.insert("nat on \(tunnel) inet from \(address) to any -> (\(tunnel):0)")
        }
        return lines.sorted()
    }

    static let anchor = "com.apple/container-compat-tunnel"
    typealias Run = @Sendable (_ path: String, _ arguments: [String], _ input: String?) throws -> String

    static func replace(_ desired: [String], run: Run) throws {
        let scope = ["-a", anchor]
        func installed() throws -> [String] {
            let current = try run("/sbin/pfctl", scope + ["-s", "nat"], nil)
            return current.split(separator: "\n").map(String.init).sorted()
        }
        guard try installed() != desired else { return }
        let program = desired.joined(separator: "\n") + "\n"
        let arguments = scope + ["-N", "-f", "-"]
        _ = try run("/sbin/pfctl", ["-n"] + arguments, program)
        _ = try run("/sbin/pfctl", arguments, program)
        guard try installed() == desired else {
            throw CRIShimError.internalError("tunnelNAT rule readback did not match requested scope")
        }
    }

    static func reconcile(
        _ rules: [TunnelNATRule], now: TimeInterval, leases: () throws -> String, run: @escaping Run,
        discover: (Run) throws -> String? = TunnelDiscovery.current
    ) throws {
        do {
            let automatic = rules.contains(where: \.automatic) ? try discover(run) : nil
            let desired = try render(rules, leases: leases(), neighbours: run("/usr/sbin/arp", ["-an"], nil), now: now, automatic: automatic)
            try replace(desired, run: run)
        } catch {
            try replace([], run: run)
            throw error
        }
    }

    private static func command(_ path: String, _ arguments: [String], _ input: String?) throws -> String {
        let process = Process()
        let output = Pipe()
        let stdin = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardInput = stdin
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: timeout)
        defer { timeout.cancel() }
        do {
            defer { try? stdin.fileHandleForWriting.close() }
            if let input {
                _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
                try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            }
        }
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CRIShimError.internalError("\(path) \(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The CRI process lock serializes the anchor owner. The marker also lets a
    /// later boot with the option removed withdraw a previous process's rules.
    static func supervise(config: CRIShimConfig, server: any CRIShimServerLifecycle) async throws {
        let marker = URL(fileURLWithPath: config.normalizedStateDirectory).appendingPathComponent("tunnel-nat.active")
        let rules = config.tunnelNAT ?? []
        let priorOwner = FileManager.default.fileExists(atPath: marker.path)
        guard !rules.isEmpty || priorOwner else { return try await server.run() }
        guard geteuid() == 0 else { throw CRIShimError.internalError("tunnelNAT requires the root CRI service") }
        try await withAnchor(
            marker: marker, rules: rules, run: command,
            leases: { try String(contentsOfFile: "/var/db/dhcpd_leases", encoding: .utf8) },
            serve: { try await server.run() })
    }

    static func withAnchor(
        marker: URL, rules: [TunnelNATRule], run: @escaping Run, leases: @escaping @Sendable () throws -> String,
        serve: () async throws -> Void
    ) async throws {
        let priorOwner = FileManager.default.fileExists(atPath: marker.path)
        if priorOwner {
            try replace([], run: run)
            if rules.isEmpty {
                try FileManager.default.removeItem(at: marker)
                return try await serve()
            }
        } else {
            let existing = try run("/sbin/pfctl", ["-a", anchor, "-s", "nat"], nil)
            guard existing.isEmpty else {
                throw CRIShimError.internalError("refusing to overwrite an unowned tunnelNAT anchor")
            }
        }
        let anchors = try run("/sbin/pfctl", ["-s", "nat"], nil)
        guard anchors.contains("nat-anchor \"com.apple/*\"") else {
            throw CRIShimError.internalError("tunnelNAT requires the macOS NAT anchor")
        }
        if !priorOwner { try Data().write(to: marker, options: .withoutOverwriting) }
        let log = Logger(label: "com.apple.container.cri-shim.tunnel-nat")
        defer {
            do {
                try replace([], run: run)
                try FileManager.default.removeItem(at: marker)
            } catch {
                log.error("failed to withdraw tunnel NAT: \(error)")
            }
        }
        // Join the worker before cleanup so it cannot re-install rules on exit.
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(priority: .utility) {
                let (changes, trigger) = AsyncStream<TunnelDiscovery.Refresh>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let automatic = rules.contains(where: \.automatic)
                let monitor = automatic ? TunnelDiscovery.watch(trigger) : nil
                if automatic && monitor == nil {
                    log.warning("tunnelNAT notifications unavailable, using periodic refresh")
                }
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                let interval = DispatchTimeInterval.seconds(10)
                timer.schedule(deadline: .now(), repeating: interval)
                timer.setEventHandler { trigger.yield(.timer) }
                timer.activate()
                defer {
                    timer.cancel()
                    if let monitor { SCDynamicStoreSetDispatchQueue(monitor, nil) }
                    trigger.finish()
                }
                for await event in changes {
                    if Task.isCancelled { break }
                    // Withdraw stale rules now, then check again after the VPN client
                    // has had a chance to install routes without a second notification.
                    if event == .networkChange {
                        timer.schedule(deadline: .now() + .seconds(1), repeating: interval)
                    }
                    do {
                        try reconcile(rules, now: Date().timeIntervalSince1970, leases: leases, run: run)
                    } catch {
                        log.error("failed to refresh tunnel NAT", metadata: ["error": "\(error)"])
                    }
                }
            }
            defer { group.cancelAll() }
            try await serve()
        }
    }
}
