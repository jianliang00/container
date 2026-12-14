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
import Synchronization
import Testing

@testable import ContainerK8sFlannelVXLANMacOS

struct FlannelRouteManagementTests {
    @Test
    func addsExactPodCIDRRouteWhenLookupFallsBackToDefault() throws {
        let script = RouteCommandScript([
            .get(Self.defaultRoute(interface: "en0")),
            .add(),
            .get(Self.exactRoute(interface: "utun4")),
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        try manager.ensureRoute(podCIDR: "10.250.8.17/24", interface: "utun4")

        #expect(script.isExhausted)
        #expect(!script.commands.contains { $0.contains("change") })
    }

    @Test
    func addsExactPodCIDRRouteWhenLookupFindsOnlyABroaderRoute() throws {
        let script = RouteCommandScript([
            .get(Self.broaderRoute(interface: "en0")),
            .add(),
            .get(Self.exactRoute(interface: "utun4")),
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        try manager.ensureRoute(podCIDR: "10.250.8.0/24", interface: "utun4")

        #expect(script.isExhausted)
        #expect(!script.commands.contains { $0.contains("change") })
    }

    @Test
    func doesNotDeleteDefaultRouteWhenExactPodCIDRRouteIsAbsent() throws {
        let script = RouteCommandScript([
            .get(Self.defaultRoute(interface: "utun4"))
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        try manager.removeRoute(podCIDR: "10.250.8.0/24", interface: "utun4")

        #expect(script.isExhausted)
        #expect(!script.commands.contains { $0.contains("delete") })
    }

    @Test
    func refusesToReplaceExactRouteOwnedByAnotherInterface() {
        let script = RouteCommandScript([
            .get(Self.exactRoute(interface: "en0"))
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        #expect(throws: FlannelVXLANError.self) {
            try manager.ensureRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        }

        #expect(script.isExhausted)
        #expect(script.commands.count == 1)
    }

    @Test
    func acceptsAnExistingExactRouteOnTheOwnedInterface() throws {
        let script = RouteCommandScript([
            .get(Self.exactRoute(interface: "utun4"))
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        try manager.ensureRoute(podCIDR: "10.250.8.0/24", interface: "utun4")

        #expect(script.isExhausted)
        #expect(script.commands.count == 1)
    }

    @Test
    func deletesOnlyAnExactRouteOnTheOwnedInterface() throws {
        let script = RouteCommandScript([
            .get(Self.exactRoute(interface: "utun4")),
            .delete(),
            .get(Self.defaultRoute(interface: "en0")),
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        try manager.removeRoute(podCIDR: "10.250.8.0/24", interface: "utun4")

        #expect(script.isExhausted)
    }

    @Test
    func refusesToDeleteAnExactRouteOnAnotherInterface() {
        let script = RouteCommandScript([
            .get(Self.exactRoute(interface: "en0"))
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        #expect(throws: FlannelVXLANError.self) {
            try manager.removeRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        }

        #expect(script.isExhausted)
        #expect(!script.commands.contains { $0.contains("delete") })
    }

    @Test
    func failsClosedWhenRouteQueryFailsOrReturnsMalformedOutput() {
        let failedQuery = RouteCommandScript([
            .getFailure()
        ])
        let failedQueryManager = FlannelSystemManager(commandRunner: failedQuery.run)

        #expect(throws: FlannelVXLANError.self) {
            try failedQueryManager.removeRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        }
        #expect(failedQuery.isExhausted)

        let malformedQuery = RouteCommandScript([
            .get("interface: en0\n")
        ])
        let malformedQueryManager = FlannelSystemManager(commandRunner: malformedQuery.run)

        #expect(throws: FlannelVXLANError.self) {
            try malformedQueryManager.ensureRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        }
        #expect(malformedQuery.isExhausted)
    }

    @Test
    func acceptsConcurrentAddOrDeleteWhenTheExactPostconditionIsSatisfied() throws {
        let addRace = RouteCommandScript([
            .get(Self.defaultRoute(interface: "en0")),
            .addFailure(),
            .get(Self.exactRoute(interface: "utun4")),
        ])
        let addManager = FlannelSystemManager(commandRunner: addRace.run)
        try addManager.ensureRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        #expect(addRace.isExhausted)

        let deleteRace = RouteCommandScript([
            .get(Self.exactRoute(interface: "utun4")),
            .deleteFailure(),
            .get(Self.defaultRoute(interface: "en0")),
        ])
        let deleteManager = FlannelSystemManager(commandRunner: deleteRace.run)
        try deleteManager.removeRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        #expect(deleteRace.isExhausted)
    }

    @Test
    func rejectsSuccessfulCommandsWhoseExactPostconditionsAreNotSatisfied() {
        let addWithoutRoute = RouteCommandScript([
            .get(Self.defaultRoute(interface: "en0")),
            .add(),
            .get(Self.defaultRoute(interface: "en0")),
        ])
        let addManager = FlannelSystemManager(commandRunner: addWithoutRoute.run)
        #expect(throws: FlannelVXLANError.self) {
            try addManager.ensureRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        }
        #expect(addWithoutRoute.isExhausted)

        let deleteWithRouteRemaining = RouteCommandScript([
            .get(Self.exactRoute(interface: "utun4")),
            .delete(),
            .get(Self.exactRoute(interface: "utun4")),
        ])
        let deleteManager = FlannelSystemManager(commandRunner: deleteWithRouteRemaining.run)
        #expect(throws: FlannelVXLANError.self) {
            try deleteManager.removeRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        }
        #expect(deleteWithRouteRemaining.isExhausted)
    }

    @Test
    func rejectsUnsafeManagedRouteArgumentsBeforeRunningRouteCommands() {
        let script = RouteCommandScript([])
        let manager = FlannelSystemManager(commandRunner: script.run)

        #expect(throws: FlannelVXLANError.self) {
            try manager.ensureRoute(podCIDR: "0.0.0.0/0", interface: "utun4")
        }
        #expect(throws: FlannelVXLANError.self) {
            try manager.removeRoute(podCIDR: "10.250.8.0/24", interface: "-utun4")
        }

        #expect(script.commands.isEmpty)
    }

    @Test
    func addsAndRemovesExactIPv6PodCIDRRoute() throws {
        let addScript = IPv6RouteCommandScript([
            .netstat(Self.ipv6Routes()),
            .add(),
            .netstat(Self.ipv6Routes(interface: "utun6")),
        ])
        let addManager = FlannelSystemManager(commandRunner: addScript.run)

        try addManager.ensureIPv6Route(podCIDR: "fd42:10:244:8::17/64", interface: "utun6")

        #expect(addScript.isExhausted)

        let deleteScript = IPv6RouteCommandScript([
            .netstat(Self.ipv6Routes(interface: "utun6")),
            .delete(),
            .netstat(Self.ipv6Routes()),
        ])
        let deleteManager = FlannelSystemManager(commandRunner: deleteScript.run)

        try deleteManager.removeIPv6Route(podCIDR: "fd42:10:244:8::/64", interface: "utun6")

        #expect(deleteScript.isExhausted)
    }

    @Test
    func refusesIPv6RouteOwnedByAnotherInterfaceAndDefaultRoute() {
        let script = IPv6RouteCommandScript([
            .netstat(Self.ipv6Routes(interface: "en0"))
        ])
        let manager = FlannelSystemManager(commandRunner: script.run)

        #expect(throws: FlannelVXLANError.self) {
            try manager.ensureIPv6Route(podCIDR: "fd42:10:244:8::/64", interface: "utun6")
        }
        #expect(throws: FlannelVXLANError.self) {
            try manager.ensureIPv6Route(podCIDR: "::/0", interface: "utun6")
        }
        #expect(script.isExhausted)
    }

    @Test
    func routeBatchesReuseOnlyUnambiguousMatches() throws {
        let commands = Mutex<[[String]]>([])
        let manager = FlannelSystemManager { executable, arguments in
            commands.withLock { $0.append(arguments) }
            guard executable == "/usr/sbin/netstat" else { throw FlannelVXLANError.runtime("unexpected live lookup") }
            if arguments.last == "inet" {
                return """
                    Routing tables

                    Internet:
                    Destination Gateway Flags Netif Expire
                    default 192.0.2.1 UGScg en0
                    192.0.2/24 link#4 UCS en0
                    10.244/24 link#12 USc utun4
                    10.244.1/24 link#12 USc utun4
                    """
            }
            return """
                Internet6:
                Destination Gateway Flags Netif Expire
                default fe80::1 UGcg en0
                default fe80::%utun1 UGcIg utun1
                fe80::%en0/64 link#4 UcI en0
                fd42:10:244:8::/64 link#42 USc utun6
                """
        }
        let v4 = manager.routeChecks(for: .ipv4)
        let v6 = manager.routeChecks(for: .ipv6)
        for i in 1...64 {
            try v4.validateUnderlayRoute(destination: "192.0.2.\(i)", interface: "en0")
            try v6.validateIPv6UnderlayRoute(destination: "2001:db8::\(i)", interface: "en0")
        }
        try v4.ensureRoute(podCIDR: "10.244.0.0/24", interface: "utun4")
        try v4.ensureRoute(podCIDR: "10.244.1.0/24", interface: "utun4")
        try v6.ensureIPv6Route(podCIDR: "fd42:10:244:8::/64", interface: "utun6")
        #expect(commands.withLock { $0 } == [["-rn", "-W", "-f", "inet"], ["-rn", "-W", "-f", "inet6"]])
    }

    @Test
    func ambiguousEgressAndChangedBatchesUseCurrentRoutes() throws {
        let table = Mutex("default link#1 UG en0")
        let manager = FlannelSystemManager { executable, _ in
            if executable == "/usr/sbin/netstat" { return table.withLock { $0 } }
            return "interface: en1"
        }
        try manager.routeChecks(for: .ipv4).validateUnderlayRoute(destination: "192.0.2.3", interface: "en0")
        for route in ["192.0.2/24 link#2 USc en1", "192.0.2.3 link#2 UHI en1", "invalid"] {
            table.withLock { $0 = "default link#1 UG en0\n" + route }
            #expect(throws: FlannelVXLANError.self) {
                try manager.routeChecks(for: .ipv4).validateUnderlayRoute(destination: "192.0.2.3", interface: "en0")
            }
        }
    }

    @Test
    func failedSnapshotRefreshDoesNotReusePreviousBatch() throws {
        let calls = Mutex(0)
        let manager = FlannelSystemManager { executable, _ in
            if executable == "/sbin/route" { return "interface: en1" }
            let count = calls.withLock {
                $0 += 1
                return $0
            }
            guard count == 1 else { throw FlannelVXLANError.runtime("no snapshot") }
            return "default link#1 UG en0"
        }
        let first = manager.routeChecks(for: .ipv4)
        try first.validateUnderlayRoute(destination: "192.0.2.3", interface: "en0")
        #expect(throws: FlannelVXLANError.self) {
            try first.routeChecks(for: .ipv4).validateUnderlayRoute(destination: "192.0.2.3", interface: "en0")
        }
    }

    @Test
    func broaderSnapshotDoesNotSuppressRepairOrLiveVerification() throws {
        let script = RouteCommandScript([
            .get(Self.broaderRoute(interface: "utun4")), .add(), .get(Self.exactRoute(interface: "en0")),
        ])
        let manager = FlannelSystemManager { executable, args in
            if executable == "/usr/sbin/netstat" { return "10.250/16 link#42 USc utun4" }
            return try script.run(executable, args)
        }
        #expect(throws: FlannelVXLANError.self) {
            try manager.routeChecks(for: .ipv4).ensureRoute(podCIDR: "10.250.8.0/24", interface: "utun4")
        }
        #expect(script.isExhausted)
    }

    @Test
    func duplicateIPv6EntriesNeverCountAsAnOwnedRoute() throws {
        let routes = Self.ipv6Routes(interface: "utun6") + "fd42:10:244:8::/64 link#12 USc en0\n"
        let manager = FlannelSystemManager { _, _ in routes }
        #expect(throws: FlannelVXLANError.self) {
            try manager.routeChecks(for: .ipv6).ensureIPv6Route(podCIDR: "fd42:10:244:8::/64", interface: "utun6")
        }
    }

    private static func ipv6Routes(interface: String? = nil) -> String {
        var output = "Routing tables\n\nInternet6:\nDestination Gateway Flags Netif Expire\n"
        if let interface {
            output += "fd42:10:244:8::/64 link#42 UCS \(interface)\n"
        }
        return output
    }

    private static func defaultRoute(interface: String) -> String {
        """
           route to: 10.250.8.0
        destination: default
               mask: default
          interface: \(interface)
        """
    }

    private static func exactRoute(interface: String) -> String {
        """
           route to: 10.250.8.0
        destination: 10.250.8.0
               mask: 255.255.255.0
          interface: \(interface)
        """
    }

    private static func broaderRoute(interface: String) -> String {
        """
           route to: 10.250.8.0
        destination: 10.250.0.0
               mask: 255.255.0.0
          interface: \(interface)
        """
    }
}

private final class IPv6RouteCommandScript: @unchecked Sendable {
    struct Step: Sendable {
        var executable: String
        var arguments: [String]
        var output: String

        static func netstat(_ output: String) -> Self {
            Self(executable: "/usr/sbin/netstat", arguments: ["-rn", "-f", "inet6"], output: output)
        }

        static func add() -> Self {
            Self(
                executable: "/sbin/route",
                arguments: ["-n", "add", "-inet6", "-net", "fd42:10:244:8::/64", "-interface", "utun6"],
                output: ""
            )
        }

        static func delete() -> Self {
            Self(
                executable: "/sbin/route",
                arguments: ["-n", "delete", "-inet6", "-net", "fd42:10:244:8::/64", "-interface", "utun6"],
                output: ""
            )
        }
    }

    private let lock = NSLock()
    private var steps: [Step]

    init(_ steps: [Step]) {
        self.steps = steps
    }

    var isExhausted: Bool {
        lock.withLock { steps.isEmpty }
    }

    func run(_ executable: String, _ arguments: [String]) throws -> String {
        try lock.withLock {
            guard let step = steps.first else {
                throw FlannelVXLANError.runtime("unexpected IPv6 route command")
            }
            steps.removeFirst()
            guard executable == step.executable, arguments == step.arguments else {
                throw FlannelVXLANError.runtime("unexpected IPv6 route command: \(executable) \(arguments)")
            }
            return step.output
        }
    }
}

private final class RouteCommandScript: @unchecked Sendable {
    struct Step: Sendable {
        var arguments: [String]
        var output: String
        var errorMessage: String?

        static func get(_ output: String) -> Self {
            Self(arguments: ["-n", "get", "-net", "10.250.8.0/24"], output: output, errorMessage: nil)
        }

        static func getFailure() -> Self {
            Self(
                arguments: ["-n", "get", "-net", "10.250.8.0/24"],
                output: "",
                errorMessage: "injected route query failure"
            )
        }

        static func add() -> Self {
            Self(
                arguments: ["-n", "add", "-net", "10.250.8.0/24", "-interface", "utun4"],
                output: "",
                errorMessage: nil
            )
        }

        static func addFailure() -> Self {
            Self(
                arguments: ["-n", "add", "-net", "10.250.8.0/24", "-interface", "utun4"],
                output: "",
                errorMessage: "injected route add failure"
            )
        }

        static func delete() -> Self {
            Self(
                arguments: ["-n", "delete", "-net", "10.250.8.0/24", "-interface", "utun4"],
                output: "",
                errorMessage: nil
            )
        }

        static func deleteFailure() -> Self {
            Self(
                arguments: ["-n", "delete", "-net", "10.250.8.0/24", "-interface", "utun4"],
                output: "",
                errorMessage: "injected route delete failure"
            )
        }
    }

    private let lock = NSLock()
    private var steps: [Step]
    private var commandValues: [[String]] = []

    init(_ steps: [Step]) {
        self.steps = steps
    }

    var isExhausted: Bool {
        lock.withLock { steps.isEmpty }
    }

    var commands: [[String]] {
        lock.withLock { commandValues }
    }

    func run(_ executable: String, _ arguments: [String]) throws -> String {
        try lock.withLock {
            guard executable == "/sbin/route", let step = steps.first else {
                throw FlannelVXLANError.runtime("unexpected route command")
            }
            steps.removeFirst()
            commandValues.append(arguments)
            guard arguments == step.arguments else {
                throw FlannelVXLANError.runtime("unexpected route arguments: \(arguments)")
            }
            if let errorMessage = step.errorMessage {
                throw FlannelVXLANError.runtime(errorMessage)
            }
            return step.output
        }
    }
}
