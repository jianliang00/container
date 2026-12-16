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
import RuntimeMacOSSidecarShared
import SystemConfiguration
import Testing

@testable import container_macos_guest_agent

struct GuestNetworkRecoveryTests {
    private let address = "10.1.2.3"
    private let mac = "02:00:00:00:00:01"
    private let v4 = kSCNetworkProtocolTypeIPv4
    private let dns = kSCNetworkProtocolTypeDNS

    // Only the interface description is real. All writes go to a disposable
    // preferences database. The apply callback never signals the host configd.
    private func withService(_ test: (SCPreferences, SCNetworkSet, SCNetworkService) throws -> Void) throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let path = temp.appendingPathComponent("preferences.plist").path
        let prefs = try #require(SCPreferencesCreate(nil, "guest-test" as CFString, path as CFString))
        let interfaces = try #require((SCNetworkInterfaceCopyAll() as NSArray) as? [SCNetworkInterface])
        let nic = try #require(interfaces.first { (SCNetworkInterfaceGetBSDName($0) as String?)?.hasPrefix("en") == true })
        let set = try #require(SCNetworkSetCreate(prefs))
        let service = try #require(SCNetworkServiceCreate(prefs, nic))
        try #require(SCNetworkSetSetCurrent(set))
        try #require(SCNetworkServiceEstablishDefaultConfiguration(service))
        try #require(SCNetworkSetAddService(set, service))
        try #require(SCNetworkServiceSetEnabled(service, true))
        try write(service, v4, ["ConfigMethod": "Manual", "Addresses": [address], "Router": "10.1.2.1", "SubnetMasks": ["255.255.255.0"]])
        try write(service, dns, ["ServerAddresses": ["10.1.2.53"], "SearchDomains": ["svc.cluster.local"]])
        try test(prefs, set, service)
    }

    private func persist(_ prefs: SCPreferences) throws {
        let keys = try #require(SCPreferencesCopyKeyList(prefs) as? [String])
        var state: [String: Any] = [:]
        for key in keys { state[key] = SCPreferencesGetValue(prefs, key as CFString) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try PropertyListSerialization.data(fromPropertyList: state, format: .binary, options: 0).write(to: url)
        let loaded = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        #expect((loaded as? NSDictionary) == state as NSDictionary)
    }

    private func write(_ service: SCNetworkService, _ type: CFString, _ config: [String: Any]) throws {
        let proto = try #require(SCNetworkServiceCopyProtocol(service, type))
        try #require(SCNetworkProtocolSetConfiguration(proto, config as CFDictionary))
        try #require(SCNetworkProtocolSetEnabled(proto, true))
    }

    private func read(_ service: SCNetworkService, _ type: CFString) throws -> [String: Any] {
        let proto = try #require(SCNetworkServiceCopyProtocol(service, type))
        return SCNetworkProtocolGetConfiguration(proto) as? [String: Any] ?? [:]
    }

    @Test
    func leaseRequiresPublishedDHCPGateway() throws {
        let published = ["Addresses": ["192.168.65.3"], "Router": "192.168.65.1"] as NSDictionary
        let routers = Data([192, 168, 65, 1])
        try GuestSystemNetworkConfigurator.validateNATLease(routers: routers, published: published)
        for invalid in [nil, Data([1]), Data([10, 1, 2, 1])] {
            #expect(throws: (any Error).self) {
                try GuestSystemNetworkConfigurator.validateNATLease(routers: invalid, published: published)
            }
        }
        #expect(throws: (any Error).self) {
            try GuestSystemNetworkConfigurator.validateNATLease(routers: routers, published: ["Addresses": ["169.254.1.2"], "Router": "192.168.65.1"])
        }
    }

    @Test
    func managedDiskGetsDHCPAndDropsClusterDNSOnce() throws {
        try withService { prefs, set, service in
            try GuestSystemNetworkConfigurator.recordManagedConfiguration(service, managesDNS: true, preferences: prefs)
            try persist(prefs)
            let request = MacOSGuestNATRecovery(macAddress: mac, dnsServers: ["fd00::53"])
            var checks = 0
            for _ in 0..<2 {
                _ = try GuestSystemNetworkConfigurator.restoreNAT(
                    request, service: service, networkSet: set, preferences: prefs, persist: persist, waitForLease: { checks += 1 })
            }
            #expect(checks == 1)
            #expect(try read(service, v4)["ConfigMethod"] as? String == "DHCP")
            #expect(try read(service, v4)["Router"] == nil)
            #expect(try read(service, kSCNetworkProtocolTypeIPv6)["ConfigMethod"] as? String == "Automatic")
            #expect(try read(service, dns)["ServerAddresses"] as? [String] == ["fd00::53"])
            #expect(try read(service, dns)["SearchDomains"] == nil)
        }
    }

    @Test
    func unmanagedDiskNeedsExplicitLegacyMatch() throws {
        try withService { prefs, set, service in
            for addresses in [[], ["10.1.2.4"], [address]] {
                let changed = try GuestSystemNetworkConfigurator.restoreNAT(
                    .init(macAddress: mac, legacyStaticIPv4Addresses: addresses), service: service, networkSet: set, preferences: prefs,
                    persist: persist, waitForLease: {})
                #expect(changed == addresses.contains(address))
            }
            #expect(try read(service, dns)["ServerAddresses"] == nil)
        }
    }

    @Test
    func userChangesWinOverOwnershipAndLegacyMatch() throws {
        try withService { prefs, set, service in
            try GuestSystemNetworkConfigurator.recordManagedConfiguration(service, managesDNS: true, preferences: prefs)
            try write(service, v4, ["ConfigMethod": "Manual", "Addresses": [address], "Router": "10.1.2.200"])
            let reset = try GuestSystemNetworkConfigurator.restoreNAT(
                .init(macAddress: mac, legacyStaticIPv4Addresses: [address]), service: service, networkSet: set, preferences: prefs,
                persist: { _ in Issue.record("unexpected write") }, waitForLease: { Issue.record("unexpected DHCP request") })
            #expect(!reset)
            #expect(try read(service, v4)["Router"] as? String == "10.1.2.200")
        }
    }

    @Test
    func leaseFailureRollsBackAndRetryPreservesUserDNS() throws {
        try withService { prefs, set, service in
            try GuestSystemNetworkConfigurator.recordManagedConfiguration(service, managesDNS: true, preferences: prefs)
            try write(service, dns, ["ServerAddresses": ["192.0.2.53"]])
            try persist(prefs)
            let request = MacOSGuestNATRecovery(macAddress: mac)
            #expect(throws: POSIXError.self) {
                _ = try GuestSystemNetworkConfigurator.restoreNAT(
                    request, service: service, networkSet: set, preferences: prefs, persist: persist,
                    waitForLease: { throw POSIXError(.ETIMEDOUT) })
            }
            #expect(try read(service, v4)["Router"] as? String == "10.1.2.1")
            _ = try GuestSystemNetworkConfigurator.restoreNAT(
                request, service: service, networkSet: set, preferences: prefs, persist: persist, waitForLease: {})
            #expect(try read(service, v4)["ConfigMethod"] as? String == "DHCP")
            #expect(try read(service, dns)["ServerAddresses"] as? [String] == ["192.0.2.53"])
        }
    }
}
