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

/// A short-lived view of one address family from Darwin netstat -rn -W.
struct FlannelRouteTable<Prefix: Hashable & Sendable>: Sendable {
    private enum Match: Equatable, Sendable {
        case unique(String)
        case needsLookup
    }

    private var interfaces: [Prefix: Match] = [:]

    init?(_ output: String, parse: (String) -> Prefix?) {
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let destination = fields.first else { continue }
            if destination == "Routing" || destination == "Internet:" || destination == "Internet6:" || destination == "Destination" {
                continue
            }
            guard fields.count >= 4 else { return nil }
            let flags = fields[2]
            // Interface-scoped defaults are not candidates for unbound route lookups.
            if destination == "default", flags.contains("I") { continue }
            guard let prefix = parse(String(destination)) else { return nil }
            let usable = flags.contains("U") && !flags.contains(where: { "IRB".contains($0) })
            interfaces[prefix] = usable && interfaces[prefix] == nil ? .unique(String(fields[3])) : .needsLookup
        }
    }

    func confirmsExact(_ prefix: Prefix, interface: String) -> Bool {
        interfaces[prefix] == .unique(interface)
    }

    // Only skip route get when all matching prefixes agree. Leave longest-prefix
    // selection, scoped routes and conflicting interfaces to the kernel.
    func confirmsEgress(_ interface: String, matching: (Prefix) -> Bool) -> Bool {
        var found = false
        for (prefix, match) in interfaces where matching(prefix) {
            guard match == .unique(interface) else { return false }
            found = true
        }
        return found
    }
}

extension FlannelIPv4 {
    static func routePrefix(_ destination: String) -> CIDR? {
        if destination == "default" { return CIDR(network: 0, prefixLength: 0) }
        // Darwin omits trailing zero octets, e.g. 10.244/24 and 169.254.
        let parts = destination.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false).count
        guard (1...4).contains(octets) else { return nil }
        let address = String(parts[0]) + String(repeating: ".0", count: 4 - octets)
        let length = parts.count == 2 ? String(parts[1]) : String(octets * 8)
        return parseCIDR("\(address)/\(length)")
    }
}

extension FlannelIPv6 {
    static func routePrefix(_ destination: String) -> CIDR? {
        if destination == "default" { return parseCIDR("::/0") }
        let parts = destination.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2,
            let address = parts[0].split(separator: "%", omittingEmptySubsequences: false).first
        else { return nil }
        let length = parts.count == 2 ? String(parts[1]) : "128"
        return parseCIDR("\(address)/\(length)")
    }
}
