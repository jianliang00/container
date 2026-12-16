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
import Network
import SystemConfiguration

enum TunnelDiscovery {
    static func isTunnel(_ name: String) -> Bool {
        name.hasPrefix("utun") && (5...9).contains(name.utf8.count)
            && name.utf8.dropFirst(4).allSatisfy { (48...57).contains($0) }
    }

    struct Interface {
        let name: String
        let address: String
        let hostMask: Bool
    }

    private static let servicePattern = "State:/Network/Service/[^/]+/IPv4"

    static func current(run: TunnelNAT.Run) throws -> String? {
        let interfaces = try activeInterfaces()
        guard !interfaces.isEmpty else { return nil }
        guard let services = SCDynamicStoreCopyMultiple(nil, nil, [servicePattern] as CFArray) as? [String: [String: Any]] else {
            throw CRIShimError.internalError("cannot read IPv4 network services for tunnelNAT")
        }
        let routes = try run("/usr/sbin/netstat", ["-rn", "-W", "-f", "inet"], nil)
        return select(interfaces, services: services, routes: routes)
    }

    private static func activeInterfaces() throws -> [Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { throw CRIShimError.internalError("cannot enumerate tunnelNAT interfaces") }
        defer { freeifaddrs(first) }
        let required = UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)
        var result: [Interface] = []
        var cursor = first
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard entry.ifa_flags & required == required, let addr = entry.ifa_addr,
                addr.pointee.sa_family == AF_INET, let mask = entry.ifa_netmask
            else { continue }
            let name = String(cString: entry.ifa_name)
            guard isTunnel(name) else { continue }
            let address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            guard let ip = withUnsafeBytes(of: address, { IPv4Address(Data($0)) }),
                !ip.isLinkLocal, !ip.isLoopback, !ip.isMulticast, ip != .any
            else { continue }
            let hostMask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr == UInt32.max }
            result.append(.init(name: name, address: ip.debugDescription, hostMask: hostMask))
        }
        return result
    }

    static func select(_ interfaces: [Interface], services: [String: [String: Any]], routes: String) -> String? {
        // Some VPN clients configure utun directly. A bare /32 also describes the
        // runtime's overlay tunnel, so require a matching network service for it.
        let eligible = interfaces.filter { interface in
            !interface.hostMask
                || services.values.contains {
                    $0["InterfaceName"] as? String == interface.name && ($0["Addresses"] as? [String])?.contains(interface.address) == true
                }
        }
        let names = Set(eligible.map(\.name))
        guard names.count == 1, let name = names.first, isTunnel(name) else { return nil }
        // A split VPN can leave the default route on Wi-Fi. Look for a usable
        // unscoped route beyond utun's own point-to-point address.
        let local = Set(interfaces.map(\.address))
        for line in routes.split(separator: "\n") {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4, fields[3] == name, fields[2].contains("U"),
                !fields[2].contains(where: { "IRB".contains($0) })
            else { continue }
            if fields[0] == "default" { return name }
            // Darwin shortens network prefixes, for example 10/8 or 224/4.
            let destination = fields[0].prefix { $0 != "/" }
            guard let first = UInt8(destination.prefix { $0 != "." }),
                first < 224, first != 127, destination != "169.254", !destination.hasPrefix("169.254."),
                !local.contains(String(destination))
            else { continue }
            return name
        }
        return nil
    }

    enum Refresh {
        case timer
        case networkChange
    }

    private final class Observer {
        let trigger: AsyncStream<Refresh>.Continuation
        init(_ trigger: AsyncStream<Refresh>.Continuation) { self.trigger = trigger }
    }

    // The dynamic store owns the callback context until all queued callbacks finish.
    // Periodic reconciliation still covers late route changes and configd outages.
    static func watch(_ trigger: AsyncStream<Refresh>.Continuation) -> SCDynamicStore? {
        let observer = Observer(trigger)
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(observer).toOpaque(),
            retain: {
                _ = Unmanaged<Observer>.fromOpaque($0).retain()
                return $0
            },
            release: { Unmanaged<Observer>.fromOpaque($0).release() }, copyDescription: nil)
        let store = withExtendedLifetime(observer) {
            SCDynamicStoreCreate(
                nil, "container-compat-tunnel" as CFString,
                { _, _, info in
                    if let info { Unmanaged<Observer>.fromOpaque(info).takeUnretainedValue().trigger.yield(.networkChange) }
                }, &context)
        }
        let patterns = ["State:/Network/Interface/utun[0-9]+/IPv4", servicePattern] as CFArray
        guard let store, SCDynamicStoreSetNotificationKeys(store, nil, patterns),
            SCDynamicStoreSetDispatchQueue(store, DispatchQueue.global(qos: .utility))
        else { return nil }
        return store
    }
}
