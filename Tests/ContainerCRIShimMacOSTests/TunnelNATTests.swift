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
import os

@testable import ContainerCRIShimMacOS

struct TunnelNATTests {
    private let rule = TunnelNATRule(guestMAC: "02:00:01:02:03:04", tunnel: "utun4")
    private let lease = """
        {
            name=guest
            ip_address=192.168.65.2
            hw_address=1,2:0:1:2:3:4
            lease=0x100
        }
        """
    private let arp = "? (192.168.65.2) at 2:0:1:2:3:4 on bridge100 ifscope [bridge]"
    private let line = "nat on utun4 inet from 192.168.65.2 to any -> (utun4:0)"

    @Test
    func configIsOptInAndRequiresSpecificGuest() throws {
        var config = CRIShimConfig(defaults: .init(networkBackend: "virtualizationNAT"))
        #expect(config.tunnelNAT == nil)
        config.tunnelNAT = [rule]
        config.natRecovery = .init(legacyStaticIPv4Addresses: ["10.42.1.5"], dnsServers: ["fd00::53"])
        #expect(config.compatNetworkValidationIssues.isEmpty)
        #expect(try JSONDecoder().decode(CRIShimConfig.self, from: JSONEncoder().encode(config)) == config)
        config.defaults?.networkBackend = "vmnetShared"
        #expect(!config.compatNetworkValidationIssues.isEmpty)
        config.defaults?.networkBackend = "virtualizationNAT"
        config.natRecovery = .init(legacyStaticIPv4Addresses: ["0.0.0.0/0"], dnsServers: ["bad"])
        #expect(config.compatNetworkValidationIssues.count == 2)
        for invalid in [
            TunnelNATRule(guestMAC: "ff:ff:ff:ff:ff:ff", tunnel: "utun1"),
            .init(guestMAC: "any", tunnel: "utun1"),
            .init(guestMAC: rule.guestMAC, tunnel: "utun4\npass all"),
            .init(guestMAC: rule.guestMAC, tunnel: "utun"),
            .init(guestMAC: rule.guestMAC, tunnel: "utun*"),
            .init(guestMAC: rule.guestMAC, tunnel: "en0"),
        ] {
            #expect(!invalid.valid)
            #expect(TunnelNAT.render([invalid], leases: lease, neighbours: arp, now: 1).isEmpty)
        }
    }

    @Test
    func omittedTunnelSelectsAutomaticDiscoveryWithoutRelaxingDecoding() throws {
        let decoder = JSONDecoder()
        let mac = #""guestMAC":"02:00:01:02:03:04""#
        let automatic = TunnelNATRule(guestMAC: rule.guestMAC)
        for fields in [mac, mac + #","tunnel":"auto""#] {
            let value = try decoder.decode(TunnelNATRule.self, from: Data(#"{\#(fields)}"#.utf8))
            #expect(value == automatic)
            #expect(value.valid)
        }
        for extra in [#""tunnel":null"#, #""destination":"192.0.2.3""#, #""port":"443""#, #""tunel":"utun4""#] {
            let json = Data(#"{\#(mac),\#(extra)}"#.utf8)
            #expect(throws: DecodingError.self) { try decoder.decode(TunnelNATRule.self, from: json) }
        }
        #expect(TunnelNAT.render([automatic], leases: lease, neighbours: arp, now: 1, automatic: "en0").isEmpty)
        #expect(TunnelNAT.render([rule], leases: lease, neighbours: arp, now: 1, automatic: "utun8") == [line])
    }

    @Test
    func automaticDiscoveryRequiresUnambiguousRoutedTunnel() {
        let vpn = TunnelDiscovery.Interface(name: "utun4", address: "10.27.40.8", hostMask: false)
        let second = TunnelDiscovery.Interface(name: "utun5", address: "10.27.41.9", hostMask: false)
        let overlay = TunnelDiscovery.Interface(name: "utun6", address: "10.42.0.1", hostMask: true)
        let routing = """
            Destination Gateway Flags Netif Expire
            default 192.0.2.1 UGScg en0
            10.27.40.8 10.27.40.8 UH utun4
            10.42.1/24 utun6 US utun6
            """
        for ignored in ["default utun4 UGSI utun4", "10 utun4 UR utun4", "10 utun4 UB utun4", "10 utun4 S utun4", "224/4 utun4 U utun4", "10.27.40.8/32 utun4 UH utun4", ""] {
            #expect(TunnelDiscovery.select([vpn, overlay], services: [:], routes: routing + "\n" + ignored) == nil)
        }
        let split = routing + "\n198.51.100.22 utun4 UHS utun4"
        #expect(TunnelDiscovery.select([vpn, overlay], services: [:], routes: split) == "utun4")
        #expect(TunnelDiscovery.select([vpn, vpn], services: [:], routes: "default 10.27.40.8 UGSc utun4") == "utun4")
        #expect(TunnelDiscovery.select([vpn, second], services: [:], routes: split + "\n10 utun5 US utun5") == nil)
        #expect(TunnelDiscovery.select([], services: [:], routes: split) == nil)
    }

    @Test
    func hostMaskRequiresMatchingActiveService() {
        let tunnel = TunnelDiscovery.Interface(name: "utun7", address: "10.27.40.8", hostMask: true)
        let route = "10 utun7 US utun7"
        let service = ["InterfaceName": "utun7", "Addresses": [tunnel.address]] as [String: Any]
        #expect(TunnelDiscovery.select([tunnel], services: [:], routes: route) == nil)
        #expect(TunnelDiscovery.select([tunnel], services: ["vpn": service], routes: route) == tunnel.name)
        let reused = TunnelDiscovery.Interface(name: "utun7", address: "10.42.0.1", hostMask: true)
        #expect(TunnelDiscovery.select([reused], services: ["vpn": service], routes: route) == nil)
    }

    @Test
    func reconnectReplacesTheOldTunnelAndWithdrawsOnDiscoveryFailure() throws {
        let rules = [TunnelNATRule(guestMAC: rule.guestMAC)]
        let installed = OSAllocatedUnfairLock(initialState: "")
        let neighbours = arp
        let run: TunnelNAT.Run = { path, args, input in
            if path == "/usr/sbin/arp" { return neighbours }
            #expect(path == "/sbin/pfctl" && args.contains(TunnelNAT.anchor))
            if args.contains("-s") { return installed.withLock { $0 } }
            if let input, !args.contains("-n") { installed.withLock { $0 = input } }
            return ""
        }
        for name: String? in ["utun4", nil, "utun5", "utun7"] {
            try TunnelNAT.reconcile(rules, now: 5, leases: { lease }, run: run, discover: { _ in name })
            let expected = name.map { line.replacingOccurrences(of: "utun4", with: $0) } ?? ""
            #expect(installed.withLock { $0 } == expected + "\n")
        }
        #expect(throws: POSIXError.self) {
            try TunnelNAT.reconcile(rules, now: 5, leases: { lease }, run: run, discover: { _ in throw POSIXError(.EIO) })
        }
        #expect(installed.withLock { $0 } == "\n")
    }

    @Test
    func decodingNeverWidensEndpointScopedConfig() throws {
        let decoder = JSONDecoder()
        let fields = #""guestMAC":"02:00:01:02:03:04","tunnel":"utun4""#
        let valid = Data(#"{"tunnelNAT":[{\#(fields)}]}"#.utf8)
        #expect(try decoder.decode(CRIShimConfig.self, from: valid).tunnelNAT == [rule])
        for extra in [#""destination":"192.0.2.3","port":443"#, #""destination":"192.0.2.3""#, #""port":443"#, #""protocol":"tcp""#] {
            let json = Data(#"{"tunnelNAT":[{\#(fields),\#(extra)}]}"#.utf8)
            #expect(throws: DecodingError.self) { try decoder.decode(CRIShimConfig.self, from: json) }
        }
    }

    @Test
    func allIPv4EgressStaysBoundToEachGuestAndTunnel() {
        let other = TunnelNATRule(guestMAC: "02:00:01:02:03:05", tunnel: "utun7")
        let leases = lease + lease.replacingOccurrences(of: "65.2", with: "65.3").replacingOccurrences(of: "3:4", with: "3:5")
        let neighbours = arp + "\n" + arp.replacingOccurrences(of: "65.2", with: "65.3").replacingOccurrences(of: "3:4", with: "3:5")
        #expect(TunnelNAT.render([rule], leases: leases, neighbours: neighbours, now: 1) == [line])
        let both = TunnelNAT.render([other, rule], leases: leases, neighbours: neighbours, now: 1)
        #expect(both == [line, "nat on utun7 inet from 192.168.65.3 to any -> (utun7:0)"])
    }

    @Test
    func addressChangeAndLeaseExpiry() {
        #expect(TunnelNAT.render([rule, rule], leases: lease, neighbours: arp, now: 255) == [line])
        #expect(TunnelNAT.render([rule], leases: lease, neighbours: arp, now: 256).isEmpty)
        #expect(TunnelNAT.render([rule], leases: lease, neighbours: "", now: 1).isEmpty)
        let newLease = lease.replacingOccurrences(of: "65.2", with: "65.3")
        let newARP = arp.replacingOccurrences(of: "65.2", with: "65.3")
        #expect(TunnelNAT.render([rule], leases: newLease, neighbours: arp, now: 1).isEmpty)
        #expect(TunnelNAT.render([rule], leases: lease + newLease, neighbours: arp, now: 1).isEmpty)
        #expect(TunnelNAT.render([rule], leases: newLease, neighbours: newARP, now: 1) == [line.replacingOccurrences(of: "65.2", with: "65.3")])
        let collision = lease.replacingOccurrences(of: "3:4", with: "3:5")
        #expect(TunnelNAT.render([rule], leases: lease + collision, neighbours: arp, now: 1).isEmpty)
        #expect(TunnelNAT.render([rule], leases: lease, neighbours: arp.replacingOccurrences(of: "bridge100", with: "en0"), now: 1).isEmpty)
    }

    @Test
    func pfParserAcceptsRenderedAndEmptyAnchor() throws {
        for lines in [TunnelNAT.render([rule], leases: lease, neighbours: arp, now: 1), []] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/sbin/pfctl")
            process.arguments = ["-n", "-a", TunnelNAT.anchor, "-N", "-f", "-"]
            let input = Pipe()
            process.standardInput = input
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
    }

    @Test
    func reconciliationRemovesStaleRulesOnLeaseReadFailure() throws {
        let installed = OSAllocatedUnfairLock(initialState: "")
        let neighbours = arp
        let run: TunnelNAT.Run = { path, args, input in
            if path == "/usr/sbin/arp" { return neighbours }
            #expect(path == "/sbin/pfctl")
            #expect(args.contains(TunnelNAT.anchor))
            if args.contains("-s") { return installed.withLock { $0 } }
            if let input, !args.contains("-n") { installed.withLock { $0 = input } }
            return ""
        }
        try TunnelNAT.reconcile([rule], now: 5, leases: { lease }, run: run)
        #expect(installed.withLock { $0 } == line + "\n")
        #expect(throws: POSIXError.self) {
            try TunnelNAT.reconcile([rule], now: 6, leases: { throw POSIXError(.EIO) }, run: run)
        }
        #expect(installed.withLock { $0 } == "\n")
        #expect(throws: CRIShimError.self) {
            try TunnelNAT.replace([line]) { _, _, _ in "" }
        }
    }

    @Test
    func anchorOwnershipAndShutdown() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let installed = OSAllocatedUnfairLock(initialState: line + "\n")
        let neighbours = arp
        let leases = lease.replacingOccurrences(of: "0x100", with: "0xffffffff")
        let run: TunnelNAT.Run = { path, args, input in
            if path == "/usr/sbin/arp" { return neighbours }
            if args == ["-s", "nat"] { return "nat-anchor \"com.apple/*\" all\n" }
            #expect(args.contains(TunnelNAT.anchor))
            if args.contains("-s") { return installed.withLock { $0 } }
            if let input, !args.contains("-n") { installed.withLock { $0 = input } }
            return ""
        }
        await #expect(throws: CRIShimError.self) {
            try await TunnelNAT.withAnchor(marker: marker, rules: [rule], run: run, leases: { leases }) {
                Issue.record("an unrelated anchor must prevent startup")
            }
        }
        #expect(installed.withLock { $0 } == line + "\n")
        try Data().write(to: marker)
        try await TunnelNAT.withAnchor(marker: marker, rules: [], run: run, leases: { leases }) {
            #expect(!FileManager.default.fileExists(atPath: marker.path))
            #expect(installed.withLock { $0 } == "\n")
        }
        installed.withLock { $0 = "" }
        await #expect(throws: POSIXError.self) {
            try await TunnelNAT.withAnchor(marker: marker, rules: [rule], run: run, leases: { leases }) {
                for _ in 0..<100 where installed.withLock({ $0.isEmpty }) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(installed.withLock { $0 } == line + "\n")
                throw POSIXError(.EIO)
            }
        }
        #expect(installed.withLock { $0 } == "\n")
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test
    func onlyReplacesScopedNATWhenNeeded() throws {
        let scope = ["-a", TunnelNAT.anchor]
        let current = line
        try TunnelNAT.replace([line]) { path, args, input in
            #expect(path == "/sbin/pfctl")
            #expect(args == scope + ["-s", "nat"])
            #expect(input == nil)
            return current + "\n"
        }
        let calls = OSAllocatedUnfairLock(initialState: [[String]]())
        try TunnelNAT.replace([]) { _, args, input in
            let first = calls.withLock {
                $0.append(args)
                return $0.count == 1
            }
            if input != nil { #expect(input == "\n") }
            return first ? current : ""
        }
        let load = scope + ["-N", "-f", "-"]
        #expect(calls.withLock { $0 } == [scope + ["-s", "nat"], ["-n"] + load, load, scope + ["-s", "nat"]])
        #expect(throws: POSIXError.self) {
            try TunnelNAT.replace([line]) { _, args, _ in
                if args.first == "-n" { throw POSIXError(.EINVAL) }
                #expect(args == scope + ["-s", "nat"])
                return ""
            }
        }
    }
}
