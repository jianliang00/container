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
import RuntimeMacOSSidecarShared
import SystemConfiguration
import SystemConfiguration.SCDynamicStoreCopyDHCPInfo

struct GuestSystemNetworkConfigurator {
    struct InterfaceConfiguration: Sendable, Equatable {
        let networkID: String
        let interfaceName: String
        let macAddress: String
        let ipv4Address: String
        let ipv4PrefixLength: UInt8
        let ipv4Gateway: String
        let ipv6Address: String?
        let ipv6PrefixLength: UInt8?
        let ipv6Gateway: String?

        init(
            networkID: String,
            interfaceName: String,
            macAddress: String,
            ipv4Address: String,
            ipv4PrefixLength: UInt8,
            ipv4Gateway: String,
            ipv6Address: String? = nil,
            ipv6PrefixLength: UInt8? = nil,
            ipv6Gateway: String? = nil
        ) {
            self.networkID = networkID
            self.interfaceName = interfaceName
            self.macAddress = macAddress
            self.ipv4Address = ipv4Address
            self.ipv4PrefixLength = ipv4PrefixLength
            self.ipv4Gateway = ipv4Gateway
            self.ipv6Address = ipv6Address
            self.ipv6PrefixLength = ipv6PrefixLength
            self.ipv6Gateway = ipv6Gateway
        }
    }

    struct AppliedInterface: Sendable, Equatable {
        let networkID: String
        let interfaceName: String
        let macAddress: String
        let ipv4Address: String
        let ipv6Address: String?

        init(
            networkID: String,
            interfaceName: String,
            macAddress: String,
            ipv4Address: String,
            ipv6Address: String? = nil
        ) {
            self.networkID = networkID
            self.interfaceName = interfaceName
            self.macAddress = macAddress
            self.ipv4Address = ipv4Address
            self.ipv6Address = ipv6Address
        }
    }

    struct Result: Sendable, Equatable {
        let interfaces: [AppliedInterface]
        let effectiveDNS: MacOSGuestEffectiveDNSConfiguration?
    }

    private struct ProtocolSnapshot {
        let configuration: CFDictionary?
        let enabled: Bool
    }

    private struct ServiceSnapshot {
        let service: SCNetworkService
        let created: Bool
        let addedToSet: Bool
        let enabled: Bool
        let ipv4: ProtocolSnapshot?
        let ipv6: ProtocolSnapshot?
        let dns: ProtocolSnapshot?
        let ownershipKey: CFString
        let ownership: CFPropertyList?
    }

    private static func snapshot(_ service: SCNetworkService, created: Bool = false, addedToSet: Bool = false, preferences: SCPreferences) throws -> ServiceSnapshot {
        let key = try ownershipKey(service)
        return ServiceSnapshot(
            service: service, created: created, addedToSet: addedToSet, enabled: SCNetworkServiceGetEnabled(service),
            ipv4: protocolSnapshot(service: service, type: kSCNetworkProtocolTypeIPv4),
            ipv6: protocolSnapshot(service: service, type: kSCNetworkProtocolTypeIPv6),
            dns: protocolSnapshot(service: service, type: kSCNetworkProtocolTypeDNS),
            ownershipKey: key, ownership: SCPreferencesGetValue(preferences, key)
        )
    }

    private struct ConfiguredInterface {
        let request: InterfaceConfiguration
        let service: SCNetworkService
        let serviceID: String
        let isPrimary: Bool
    }

    static func apply(
        interfaces: [InterfaceConfiguration],
        primaryInterfaceIndex: Int,
        dns: MacOSGuestDNSConfiguration?
    ) throws -> Result {
        guard !interfaces.isEmpty else {
            return Result(interfaces: [], effectiveDNS: nil)
        }
        for interface in interfaces {
            _ = try requestedIPv6Configuration(interface)
        }

        let preferences = try lockedPreferences()
        defer {
            SCPreferencesUnlock(preferences)
        }

        let setResult = try currentNetworkSet(in: preferences)
        let networkSet = setResult.set
        var snapshots: [ServiceSnapshot] = []

        do {
            let primaryIndex = min(max(primaryInterfaceIndex, 0), interfaces.count - 1)
            var configured: [ConfiguredInterface] = []

            for (index, interface) in interfaces.enumerated() {
                let serviceResult = try networkService(
                    for: interface.interfaceName,
                    preferences: preferences,
                    networkSet: networkSet
                )
                let service = serviceResult.service
                snapshots.append(
                    try snapshot(service, created: serviceResult.created, addedToSet: serviceResult.addedToSet, preferences: preferences)
                )

                guard SCNetworkServiceSetEnabled(service, true) else {
                    throw makeSystemConfigurationError("enable network service for \(interface.interfaceName)")
                }
                try setProtocolConfiguration(
                    service: service,
                    type: kSCNetworkProtocolTypeIPv4,
                    configuration: ipv4ConfigurationDictionary(
                        for: interface,
                        includeDefaultRoute: index == primaryIndex
                    ),
                    enabled: true
                )
                if try requestedIPv6Configuration(interface) != nil {
                    try setProtocolConfiguration(
                        service: service,
                        type: kSCNetworkProtocolTypeIPv6,
                        configuration: try ipv6ConfigurationDictionary(
                            for: interface,
                            includeDefaultRoute: index == primaryIndex
                        ),
                        enabled: true
                    )
                } else if SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv6) != nil {
                    try disableProtocolConfiguration(
                        service: service,
                        type: kSCNetworkProtocolTypeIPv6
                    )
                }

                if index == primaryIndex, let dns {
                    try setProtocolConfiguration(
                        service: service,
                        type: kSCNetworkProtocolTypeDNS,
                        configuration: dnsConfigurationDictionary(for: dns),
                        enabled: true
                    )
                } else if dns != nil {
                    try setProtocolConfiguration(
                        service: service,
                        type: kSCNetworkProtocolTypeDNS,
                        configuration: [:],
                        enabled: false
                    )
                }

                guard let serviceID = SCNetworkServiceGetServiceID(service) as String? else {
                    throw makeError("network service for \(interface.interfaceName) has no service identifier")
                }
                try recordManagedConfiguration(service, managesDNS: dns != nil, preferences: preferences)
                configured.append(
                    ConfiguredInterface(
                        request: interface,
                        service: service,
                        serviceID: serviceID,
                        isPrimary: index == primaryIndex
                    )
                )
            }

            try commitAndApply(preferences)

            return try waitForEffectiveConfiguration(
                configured,
                primaryInterfaceIndex: primaryIndex,
                dns: dns
            )
        } catch {
            rollback(
                snapshots: snapshots,
                networkSet: networkSet,
                removeNetworkSet: setResult.created,
                preferences: preferences
            )
            throw error
        }
    }

    static func ipv4ConfigurationDictionary(
        for interface: InterfaceConfiguration,
        includeDefaultRoute: Bool = true
    ) -> [String: Any] {
        var configuration: [String: Any] = [
            kSCPropNetIPv4ConfigMethod as String: kSCValNetIPv4ConfigMethodManual as String,
            kSCPropNetIPv4Addresses as String: [interface.ipv4Address],
            kSCPropNetIPv4SubnetMasks as String: [ipv4NetmaskString(prefixLength: interface.ipv4PrefixLength)],
        ]
        if includeDefaultRoute {
            configuration[kSCPropNetIPv4Router as String] = interface.ipv4Gateway
        }
        return configuration
    }

    static func ipv6ConfigurationDictionary(
        for interface: InterfaceConfiguration,
        includeDefaultRoute: Bool = true
    ) throws -> [String: Any] {
        guard let ipv6 = try requestedIPv6Configuration(interface) else {
            throw makeError("IPv6 configuration is not present for \(interface.interfaceName)")
        }
        var configuration: [String: Any] = [
            kSCPropNetIPv6ConfigMethod as String: kSCValNetIPv6ConfigMethodManual as String,
            kSCPropNetIPv6Addresses as String: [ipv6.address],
            kSCPropNetIPv6PrefixLength as String: [Int(ipv6.prefixLength)],
        ]
        if includeDefaultRoute {
            configuration[kSCPropNetIPv6Router as String] = ipv6.gateway
        }
        return configuration
    }

    static func dnsConfigurationDictionary(
        for dns: MacOSGuestDNSConfiguration
    ) -> [String: Any] {
        var configuration: [String: Any] = [
            kSCPropNetDNSServerAddresses as String: dns.nameservers,
            kSCPropNetDNSSearchDomains as String: dns.searchDomains,
        ]
        if let domain = dns.domain, !domain.isEmpty {
            configuration[kSCPropNetDNSDomainName as String] = domain
        }
        if !dns.options.isEmpty {
            configuration[kSCPropNetDNSOptions as String] = dns.options.joined(separator: " ")
        }
        return configuration
    }

    static func effectiveDNSConfiguration(
        serviceID: String,
        interfaceName: String,
        requested: MacOSGuestDNSConfiguration,
        configuredProperties: NSDictionary,
        effectiveProperties: NSDictionary
    ) throws -> MacOSGuestEffectiveDNSConfiguration {
        _ = try validatedDNSProperties(
            requested: requested,
            properties: configuredProperties,
            stateDescription: "configured"
        )
        let effective = try validatedDNSProperties(
            requested: requested,
            properties: effectiveProperties,
            stateDescription: "effective"
        )

        return MacOSGuestEffectiveDNSConfiguration(
            serviceID: serviceID,
            interfaceName: interfaceName,
            nameservers: effective.nameservers,
            domain: effective.domain,
            searchDomains: effective.searchDomains,
            options: effective.options
        )
    }

    private static func validatedDNSProperties(
        requested: MacOSGuestDNSConfiguration,
        properties: NSDictionary,
        stateDescription: String
    ) throws -> (
        nameservers: [String],
        domain: String?,
        searchDomains: [String],
        options: [String]
    ) {
        let nameservers = stringArray(properties[kSCPropNetDNSServerAddresses as String])
        let searchDomains = stringArray(properties[kSCPropNetDNSSearchDomains as String])
        let domain = nonEmptyString(properties[kSCPropNetDNSDomainName as String])
        let options =
            (properties[kSCPropNetDNSOptions as String] as? String)?
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init) ?? []

        guard nameservers == requested.nameservers else {
            throw makeError("\(stateDescription) DNS nameserver mismatch: requested \(requested.nameservers), found \(nameservers)")
        }
        guard searchDomains == requested.searchDomains else {
            throw makeError("\(stateDescription) DNS search domain mismatch: requested \(requested.searchDomains), found \(searchDomains)")
        }
        guard domain == nonEmptyString(requested.domain) else {
            throw makeError("\(stateDescription) DNS domain mismatch: requested \(requested.domain ?? "none"), found \(domain ?? "none")")
        }
        guard options == requested.options else {
            throw makeError("\(stateDescription) DNS option mismatch: requested \(requested.options), found \(options)")
        }

        return (nameservers, domain, searchDomains, options)
    }

    private static func lockedPreferences() throws -> SCPreferences {
        guard let preferences = SCPreferencesCreate(nil, "container-macos-guest-agent" as CFString, nil) else {
            throw makeSystemConfigurationError("create preferences session")
        }
        guard lockPreferences(preferences) else {
            throw makeSystemConfigurationError("lock network preferences")
        }
        return preferences
    }

    private static func lockPreferences(_ preferences: SCPreferences) -> Bool {
        for attempt in 0..<50 {
            if SCPreferencesLock(preferences, false) {
                return true
            }
            if attempt < 49 {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        return false
    }

    private static func currentNetworkSet(
        in preferences: SCPreferences
    ) throws -> (set: SCNetworkSet, created: Bool) {
        if let current = SCNetworkSetCopyCurrent(preferences) {
            return (current, false)
        }
        guard let created = SCNetworkSetCreate(preferences) else {
            throw makeSystemConfigurationError("create network set")
        }
        guard SCNetworkSetSetName(created, "Container" as CFString) else {
            throw makeSystemConfigurationError("name network set")
        }
        guard SCNetworkSetSetCurrent(created) else {
            throw makeSystemConfigurationError("select network set")
        }
        return (created, true)
    }

    private static func networkService(
        for interfaceName: String,
        preferences: SCPreferences,
        networkSet: SCNetworkSet
    ) throws -> (service: SCNetworkService, created: Bool, addedToSet: Bool) {
        let services = (SCNetworkServiceCopyAll(preferences) as NSArray?) ?? []
        let setServices = (SCNetworkSetCopyServices(networkSet) as NSArray?) ?? []
        let setServiceIDs = Set(
            setServices.compactMap { value -> String? in
                guard let service = networkService(from: value) else {
                    return nil
                }
                return SCNetworkServiceGetServiceID(service) as String?
            }
        )
        let setServiceNames = Set(
            setServices.compactMap { value -> String? in
                guard let service = networkService(from: value) else {
                    return nil
                }
                return SCNetworkServiceGetName(service) as String?
            }
        )
        let matchingServices = services.compactMap { value -> SCNetworkService? in
            guard let service = networkService(from: value) else {
                return nil
            }
            guard
                let interface = SCNetworkServiceGetInterface(service),
                SCNetworkInterfaceGetBSDName(interface) as String? == interfaceName
            else {
                return nil
            }
            return service
        }

        let existing =
            matchingServices.first {
                guard let serviceID = SCNetworkServiceGetServiceID($0) as String? else {
                    return false
                }
                return setServiceIDs.contains(serviceID)
            } ?? matchingServices.first

        let service: SCNetworkService
        let created: Bool
        if let existing {
            service = existing
            created = false
        } else {
            let availableInterfaces = SCNetworkInterfaceCopyAll() as NSArray
            guard
                let interface = availableInterfaces.compactMap(networkInterface(from:)).first(where: {
                    SCNetworkInterfaceGetBSDName($0) as String? == interfaceName
                })
            else {
                throw makeError("SystemConfiguration interface not found for \(interfaceName)")
            }
            guard let newService = SCNetworkServiceCreate(preferences, interface) else {
                throw makeSystemConfigurationError("create network service for \(interfaceName)")
            }
            guard SCNetworkServiceEstablishDefaultConfiguration(newService) else {
                throw makeSystemConfigurationError("establish network service for \(interfaceName)")
            }
            service = newService
            created = true

            guard let serviceID = SCNetworkServiceGetServiceID(service) as String? else {
                throw makeError("new network service for \(interfaceName) has no service identifier")
            }
            let baseName = "Container \(interfaceName)"
            let serviceName = setServiceNames.contains(baseName) ? "\(baseName) \(serviceID.prefix(8))" : baseName
            guard SCNetworkServiceSetName(service, serviceName as CFString) else {
                throw makeSystemConfigurationError("name network service for \(interfaceName)")
            }
        }

        let serviceID = SCNetworkServiceGetServiceID(service) as String?
        let isInSet = serviceID.map(setServiceIDs.contains) ?? false
        if !isInSet, !SCNetworkSetAddService(networkSet, service) {
            throw makeSystemConfigurationError("add network service for \(interfaceName) to current set")
        }
        return (service, created, !isInSet)
    }

    private static func networkService(from value: Any) -> SCNetworkService? {
        let object = value as AnyObject
        guard CFGetTypeID(object) == SCNetworkServiceGetTypeID() else {
            return nil
        }
        return unsafeDowncast(object, to: SCNetworkService.self)
    }

    private static func networkInterface(from value: Any) -> SCNetworkInterface? {
        let object = value as AnyObject
        guard CFGetTypeID(object) == SCNetworkInterfaceGetTypeID() else {
            return nil
        }
        return unsafeDowncast(object, to: SCNetworkInterface.self)
    }

    private static func setProtocolConfiguration(
        service: SCNetworkService,
        type: CFString,
        configuration: [String: Any],
        enabled: Bool
    ) throws {
        if SCNetworkServiceCopyProtocol(service, type) == nil,
            !SCNetworkServiceAddProtocolType(service, type)
        {
            throw makeSystemConfigurationError("add \(type) network protocol")
        }
        guard let networkProtocol = SCNetworkServiceCopyProtocol(service, type) else {
            throw makeSystemConfigurationError("load \(type) network protocol")
        }
        guard SCNetworkProtocolSetConfiguration(networkProtocol, configuration as CFDictionary) else {
            throw makeSystemConfigurationError("configure \(type) network protocol")
        }
        guard SCNetworkProtocolSetEnabled(networkProtocol, enabled) else {
            throw makeSystemConfigurationError("set \(type) network protocol state")
        }
    }

    private static func disableProtocolConfiguration(
        service: SCNetworkService,
        type: CFString
    ) throws {
        guard let networkProtocol = SCNetworkServiceCopyProtocol(service, type) else {
            return
        }
        guard SCNetworkProtocolSetConfiguration(networkProtocol, nil) else {
            throw makeSystemConfigurationError("clear \(type) network protocol configuration")
        }
        guard SCNetworkProtocolSetEnabled(networkProtocol, false) else {
            throw makeSystemConfigurationError("disable \(type) network protocol")
        }
    }

    private static func protocolSnapshot(
        service: SCNetworkService,
        type: CFString
    ) -> ProtocolSnapshot? {
        guard let networkProtocol = SCNetworkServiceCopyProtocol(service, type) else {
            return nil
        }
        return ProtocolSnapshot(
            configuration: SCNetworkProtocolGetConfiguration(networkProtocol),
            enabled: SCNetworkProtocolGetEnabled(networkProtocol)
        )
    }

    private static func commitAndApply(_ preferences: SCPreferences) throws {
        guard SCPreferencesCommitChanges(preferences) else {
            throw makeSystemConfigurationError("commit network preferences")
        }
        guard SCPreferencesApplyChanges(preferences) else {
            throw makeSystemConfigurationError("apply network preferences")
        }
    }

    private static func rollback(
        snapshots: [ServiceSnapshot],
        networkSet: SCNetworkSet,
        removeNetworkSet: Bool,
        preferences: SCPreferences,
        persist: (SCPreferences) throws -> Void = commitAndApply
    ) {
        for snapshot in snapshots.reversed() {
            let key = snapshot.ownershipKey
            if let ownership = snapshot.ownership {
                SCPreferencesSetValue(preferences, key, ownership)
            } else if SCPreferencesGetValue(preferences, key) != nil {
                SCPreferencesRemoveValue(preferences, key)
            }
            if snapshot.created {
                _ = SCNetworkServiceRemove(snapshot.service)
                continue
            }
            restoreProtocol(snapshot.ipv4, service: snapshot.service, type: kSCNetworkProtocolTypeIPv4)
            restoreProtocol(snapshot.ipv6, service: snapshot.service, type: kSCNetworkProtocolTypeIPv6)
            restoreProtocol(snapshot.dns, service: snapshot.service, type: kSCNetworkProtocolTypeDNS)
            _ = SCNetworkServiceSetEnabled(snapshot.service, snapshot.enabled)
            if snapshot.addedToSet {
                _ = SCNetworkSetRemoveService(networkSet, snapshot.service)
            }
        }
        if removeNetworkSet {
            _ = SCNetworkSetRemove(networkSet)
        }
        try? persist(preferences)
    }

    private static func restoreProtocol(
        _ snapshot: ProtocolSnapshot?,
        service: SCNetworkService,
        type: CFString
    ) {
        guard let snapshot else {
            _ = SCNetworkServiceRemoveProtocolType(service, type)
            return
        }
        guard let networkProtocol = SCNetworkServiceCopyProtocol(service, type) else {
            return
        }
        _ = SCNetworkProtocolSetConfiguration(networkProtocol, snapshot.configuration)
        _ = SCNetworkProtocolSetEnabled(networkProtocol, snapshot.enabled)
    }

    private static func waitForEffectiveConfiguration(
        _ configured: [ConfiguredInterface],
        primaryInterfaceIndex: Int,
        dns: MacOSGuestDNSConfiguration?
    ) throws -> Result {
        guard
            let store = SCDynamicStoreCreate(
                nil,
                "container-macos-guest-agent-validation" as CFString,
                nil,
                nil
            )
        else {
            throw makeSystemConfigurationError("create dynamic store session")
        }

        return try waitForPublishedState {
            let globalIPv6Properties = dynamicStoreDictionary(
                store: store,
                key: SCDynamicStoreKeyCreateNetworkGlobalEntity(
                    nil,
                    kSCDynamicStoreDomainState,
                    kSCEntNetIPv6
                ) as String
            )
            let appliedInterfaces = try configured.map {
                let ipv4 = try readEffectiveIPv4($0, store: store)
                let ipv6 = try readEffectiveIPv6(
                    $0,
                    store: store,
                    globalProperties: globalIPv6Properties
                )
                return AppliedInterface(
                    networkID: ipv4.networkID,
                    interfaceName: ipv4.interfaceName,
                    macAddress: ipv4.macAddress,
                    ipv4Address: ipv4.ipv4Address,
                    ipv6Address: ipv6
                )
            }
            let effectiveDNS: MacOSGuestEffectiveDNSConfiguration?
            if let dns {
                effectiveDNS = try readEffectiveDNS(
                    configured[primaryInterfaceIndex],
                    requested: dns,
                    store: store
                )
            } else {
                effectiveDNS = nil
            }
            return Result(interfaces: appliedInterfaces, effectiveDNS: effectiveDNS)
        }
    }

    // Address and default-route publication converge asynchronously during guest boot.
    static func waitForPublishedState<Value>(
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        observe: () throws -> Value
    ) throws -> Value {
        let deadline = now() + 30
        var lastMismatch = "active network state was not published"
        while now() < deadline {
            do {
                let value = try observe()
                guard now() < deadline else {
                    lastMismatch = "active network state became ready after the convergence deadline"
                    break
                }
                return value
            } catch {
                lastMismatch = error.localizedDescription
            }
            let remaining = deadline - now()
            guard remaining > 0 else { break }
            sleep(min(0.1, remaining))
        }
        throw makeError("active SystemConfiguration state did not match the request before the convergence deadline: \(lastMismatch)")
    }

    private static func readEffectiveIPv4(
        _ configured: ConfiguredInterface,
        store: SCDynamicStore
    ) throws -> AppliedInterface {
        let key = "State:/Network/Service/\(configured.serviceID)/IPv4"
        guard let dictionary = dynamicStoreDictionary(store: store, key: key) else {
            throw makeError("active IPv4 state is missing for service \(configured.serviceID)")
        }

        let request = configured.request
        let addresses = stringArray(dictionary[kSCPropNetIPv4Addresses as String])
        let subnetMasks = stringArray(dictionary[kSCPropNetIPv4SubnetMasks as String])
        let router = dictionary[kSCPropNetIPv4Router as String] as? String
        let interfaceName = dictionary[kSCPropInterfaceName as String] as? String ?? request.interfaceName
        let expectedMask = ipv4NetmaskString(prefixLength: request.ipv4PrefixLength)

        guard addresses.contains(request.ipv4Address) else {
            throw makeError("active IPv4 address mismatch for \(request.interfaceName): \(addresses)")
        }
        guard subnetMasks.contains(expectedMask) else {
            throw makeError("active IPv4 subnet mask mismatch for \(request.interfaceName): \(subnetMasks)")
        }
        if configured.isPrimary {
            guard router == request.ipv4Gateway else {
                throw makeError("active IPv4 router mismatch for \(request.interfaceName): \(router ?? "missing")")
            }
        } else if let router {
            throw makeError("secondary interface \(request.interfaceName) unexpectedly installed router \(router)")
        }
        guard interfaceName == request.interfaceName else {
            throw makeError("active interface mismatch for service \(configured.serviceID): \(interfaceName)")
        }

        return AppliedInterface(
            networkID: request.networkID,
            interfaceName: interfaceName,
            macAddress: request.macAddress,
            ipv4Address: "\(request.ipv4Address)/\(request.ipv4PrefixLength)",
            ipv6Address: nil
        )
    }

    private static func readEffectiveIPv6(
        _ configured: ConfiguredInterface,
        store: SCDynamicStore,
        globalProperties: NSDictionary?
    ) throws -> String? {
        let networkProtocol = SCNetworkServiceCopyProtocol(
            configured.service,
            kSCNetworkProtocolTypeIPv6
        )
        let configuredProperties = networkProtocol.flatMap {
            SCNetworkProtocolGetConfiguration($0).map { $0 as NSDictionary }
        }
        let setupProperties = dynamicStoreDictionary(
            store: store,
            key: SCDynamicStoreKeyCreateNetworkServiceEntity(
                nil,
                kSCDynamicStoreDomainSetup,
                configured.serviceID as CFString,
                kSCEntNetIPv6
            ) as String
        )

        guard try requestedIPv6Configuration(configured.request) != nil else {
            try validateDisabledIPv6State(
                protocolEnabled: networkProtocol.map { SCNetworkProtocolGetEnabled($0) },
                configuredProperties: configuredProperties,
                setupProperties: setupProperties,
                effectiveProperties: dynamicStoreDictionary(
                    store: store,
                    key: "State:/Network/Service/\(configured.serviceID)/IPv6"
                ),
                serviceID: configured.serviceID,
                interfaceName: configured.request.interfaceName,
                globalProperties: globalProperties
            )
            return nil
        }
        let key = "State:/Network/Service/\(configured.serviceID)/IPv6"
        guard let dictionary = dynamicStoreDictionary(store: store, key: key) else {
            throw makeError("active IPv6 state is missing for service \(configured.serviceID)")
        }

        return try validateEnabledIPv6State(
            request: configured.request,
            serviceID: configured.serviceID,
            isPrimary: configured.isPrimary,
            protocolEnabled: networkProtocol.map { SCNetworkProtocolGetEnabled($0) },
            configuredProperties: configuredProperties,
            setupProperties: setupProperties,
            effectiveProperties: dictionary,
            globalProperties: globalProperties
        )
    }

    static func validateEnabledIPv6State(
        request: InterfaceConfiguration,
        serviceID: String,
        isPrimary: Bool,
        protocolEnabled: Bool?,
        configuredProperties: NSDictionary?,
        setupProperties: NSDictionary?,
        effectiveProperties: NSDictionary,
        globalProperties: NSDictionary?
    ) throws -> String {
        guard let expected = try requestedIPv6Configuration(request) else {
            throw makeError("IPv6 configuration is not present for \(request.interfaceName)")
        }
        guard protocolEnabled == true else {
            throw makeError("IPv6 protocol is not enabled for \(request.interfaceName)")
        }
        try validateConfiguredIPv6State(
            configuredProperties,
            stateDescription: "preferences",
            request: request,
            expected: expected,
            isPrimary: isPrimary
        )
        try validateConfiguredIPv6State(
            setupProperties,
            stateDescription: "Setup",
            request: request,
            expected: expected,
            isPrimary: isPrimary
        )

        let addresses = stringArray(effectiveProperties[kSCPropNetIPv6Addresses as String])
        let prefixLengths = integerArray(effectiveProperties[kSCPropNetIPv6PrefixLength as String])
        let interfaceName = nonEmptyString(effectiveProperties[kSCPropInterfaceName as String])
        let effectiveRouter = nonEmptyString(effectiveProperties[kSCPropNetIPv6Router as String])

        guard addresses.count == prefixLengths.count,
            zip(addresses, prefixLengths).contains(where: {
                ipv6AddressesEqual($0.0, expected.address) && $0.1 == Int(expected.prefixLength)
            })
        else {
            throw makeError(
                "active IPv6 address/prefix mismatch for \(request.interfaceName): \(addresses), \(prefixLengths)"
            )
        }
        guard let interfaceName, interfaceName == request.interfaceName else {
            throw makeError(
                "active IPv6 interface mismatch for service \(serviceID): \(interfaceName ?? "missing")"
            )
        }
        if isPrimary {
            if let effectiveRouter, !ipv6AddressesEqual(effectiveRouter, expected.gateway) {
                throw makeError(
                    "active IPv6 router mismatch for \(request.interfaceName): \(effectiveRouter)"
                )
            }
        } else if let effectiveRouter {
            throw makeError(
                "secondary interface \(request.interfaceName) unexpectedly published IPv6 router \(effectiveRouter)"
            )
        }

        if isPrimary {
            try validatePrimaryIPv6Route(
                serviceID: serviceID,
                interfaceName: request.interfaceName,
                gateway: expected.gateway,
                globalProperties: globalProperties
            )
        } else {
            try validateNoPrimaryIPv6Route(
                serviceID: serviceID,
                interfaceName: request.interfaceName,
                globalProperties: globalProperties
            )
        }

        return "\(expected.address)/\(expected.prefixLength)"
    }

    private static func validateConfiguredIPv6State(
        _ properties: NSDictionary?,
        stateDescription: String,
        request: InterfaceConfiguration,
        expected: (address: String, prefixLength: UInt8, gateway: String),
        isPrimary: Bool
    ) throws {
        guard let properties else {
            throw makeError("\(stateDescription) IPv6 state is missing for \(request.interfaceName)")
        }

        let method = nonEmptyString(properties[kSCPropNetIPv6ConfigMethod as String])
        guard method == kSCValNetIPv6ConfigMethodManual as String else {
            throw makeError(
                "\(stateDescription) IPv6 method mismatch for \(request.interfaceName): \(method ?? "missing")"
            )
        }
        let addresses = stringArray(properties[kSCPropNetIPv6Addresses as String])
        guard addresses.count == 1,
            addresses.contains(where: { ipv6AddressesEqual($0, expected.address) })
        else {
            throw makeError(
                "\(stateDescription) IPv6 address mismatch for \(request.interfaceName): \(addresses)"
            )
        }
        let prefixLengths = integerArray(properties[kSCPropNetIPv6PrefixLength as String])
        guard prefixLengths == [Int(expected.prefixLength)] else {
            throw makeError(
                "\(stateDescription) IPv6 prefix mismatch for \(request.interfaceName): \(prefixLengths)"
            )
        }
        let router = nonEmptyString(properties[kSCPropNetIPv6Router as String])
        if isPrimary {
            guard let router, ipv6AddressesEqual(router, expected.gateway) else {
                throw makeError(
                    "\(stateDescription) IPv6 router mismatch for \(request.interfaceName): \(router ?? "missing")"
                )
            }
        } else if let router {
            throw makeError(
                "secondary interface \(request.interfaceName) unexpectedly has \(stateDescription) IPv6 router \(router)"
            )
        }
    }

    static func validateDisabledIPv6State(
        protocolEnabled: Bool?,
        configuredProperties: NSDictionary?,
        setupProperties: NSDictionary? = nil,
        effectiveProperties: NSDictionary?,
        serviceID: String? = nil,
        interfaceName: String,
        globalProperties: NSDictionary? = nil
    ) throws {
        if protocolEnabled == true {
            throw makeError("IPv6 protocol remained enabled for \(interfaceName)")
        }
        if configuredProperties != nil {
            throw makeError("static IPv6 configuration remained for \(interfaceName)")
        }
        if let setupProperties {
            let method = nonEmptyString(setupProperties[kSCPropNetIPv6ConfigMethod as String])
            if method == kSCValNetIPv6ConfigMethodManual as String {
                throw makeError("manual Setup IPv6 configuration remained for \(interfaceName)")
            }

            let addresses = stringArray(setupProperties[kSCPropNetIPv6Addresses as String])
            let unexpectedAddresses = addresses.filter { !isLinkLocalIPv6Address($0) }
            guard unexpectedAddresses.isEmpty else {
                throw makeError("Setup IPv6 address remained for \(interfaceName): \(unexpectedAddresses)")
            }

            if let router = nonEmptyString(setupProperties[kSCPropNetIPv6Router as String]) {
                throw makeError("Setup IPv6 router remained for \(interfaceName): \(router)")
            }
        }
        if let effectiveProperties {
            let addresses = stringArray(effectiveProperties[kSCPropNetIPv6Addresses as String])
            let unexpectedAddresses = addresses.filter { !isLinkLocalIPv6Address($0) }
            guard unexpectedAddresses.isEmpty else {
                throw makeError("active IPv6 address remained for \(interfaceName): \(unexpectedAddresses)")
            }

            if let router = nonEmptyString(effectiveProperties[kSCPropNetIPv6Router as String]) {
                throw makeError("active IPv6 router remained for \(interfaceName): \(router)")
            }
        }

        if let serviceID {
            try validateNoPrimaryIPv6Route(
                serviceID: serviceID,
                interfaceName: interfaceName,
                globalProperties: globalProperties
            )
        }
    }

    private static func validatePrimaryIPv6Route(
        serviceID: String,
        interfaceName: String,
        gateway: String,
        globalProperties: NSDictionary?
    ) throws {
        guard let globalProperties else {
            throw makeError("active global IPv6 state is missing")
        }
        let primaryService = nonEmptyString(
            globalProperties[kSCDynamicStorePropNetPrimaryService as String]
        )
        let primaryInterface = nonEmptyString(
            globalProperties[kSCDynamicStorePropNetPrimaryInterface as String]
        )
        let router = nonEmptyString(globalProperties[kSCPropNetIPv6Router as String])

        guard primaryService == serviceID else {
            throw makeError("active primary IPv6 service mismatch: \(primaryService ?? "missing")")
        }
        guard primaryInterface == interfaceName else {
            throw makeError("active primary IPv6 interface mismatch: \(primaryInterface ?? "missing")")
        }
        guard let router, ipv6AddressesEqual(router, gateway) else {
            throw makeError("active primary IPv6 router mismatch: \(router ?? "missing")")
        }
    }

    private static func validateNoPrimaryIPv6Route(
        serviceID: String,
        interfaceName: String,
        globalProperties: NSDictionary?
    ) throws {
        guard let globalProperties else {
            return
        }
        let primaryService = nonEmptyString(
            globalProperties[kSCDynamicStorePropNetPrimaryService as String]
        )
        let primaryInterface = nonEmptyString(
            globalProperties[kSCDynamicStorePropNetPrimaryInterface as String]
        )
        guard primaryService != serviceID, primaryInterface != interfaceName else {
            let router = nonEmptyString(globalProperties[kSCPropNetIPv6Router as String]) ?? "missing"
            throw makeError(
                "unexpected primary IPv6 route for \(interfaceName): service \(primaryService ?? "missing"), router \(router)"
            )
        }
    }

    private static func readEffectiveDNS(
        _ configured: ConfiguredInterface,
        requested: MacOSGuestDNSConfiguration,
        store: SCDynamicStore
    ) throws -> MacOSGuestEffectiveDNSConfiguration {
        // Static service DNS is published in Setup:. IPMonitor folds that configuration into
        // State:/Network/Global/DNS; per-service State: DNS is reserved for dynamic sources.
        let configuredKey =
            SCDynamicStoreKeyCreateNetworkServiceEntity(
                nil,
                kSCDynamicStoreDomainSetup,
                configured.serviceID as CFString,
                kSCEntNetDNS
            ) as String
        guard let configuredDictionary = dynamicStoreDictionary(store: store, key: configuredKey) else {
            throw makeError("configured DNS state is missing for service \(configured.serviceID)")
        }

        let effectiveKey =
            SCDynamicStoreKeyCreateNetworkGlobalEntity(
                nil,
                kSCDynamicStoreDomainState,
                kSCEntNetDNS
            ) as String
        guard let effectiveDictionary = dynamicStoreDictionary(store: store, key: effectiveKey) else {
            throw makeError("effective global DNS state is missing")
        }

        return try effectiveDNSConfiguration(
            serviceID: configured.serviceID,
            interfaceName: configured.request.interfaceName,
            requested: requested,
            configuredProperties: configuredDictionary,
            effectiveProperties: effectiveDictionary
        )
    }

    private static func dynamicStoreDictionary(
        store: SCDynamicStore,
        key: String
    ) -> NSDictionary? {
        guard let value = SCDynamicStoreCopyValue(store, key as CFString) else {
            return nil
        }
        return value as? NSDictionary
    }

    private static func stringArray(_ value: Any?) -> [String] {
        (value as? [String]) ?? []
    }

    private static func integerArray(_ value: Any?) -> [Int] {
        guard let values = value as? [NSNumber] else {
            return []
        }
        return values.map(\.intValue)
    }

    private static func requestedIPv6Configuration(
        _ interface: InterfaceConfiguration
    ) throws -> (address: String, prefixLength: UInt8, gateway: String)? {
        switch (interface.ipv6Address, interface.ipv6PrefixLength, interface.ipv6Gateway) {
        case (nil, nil, nil):
            return nil
        case (.some(let address), .some(let prefixLength), .some(let gateway)):
            guard prefixLength == 64,
                let addressBytes = normalizedIPv6Address(address),
                let gatewayBytes = normalizedIPv6Address(gateway),
                usableIPv6Unicast(addressBytes),
                usableIPv6Unicast(gatewayBytes),
                addressBytes != gatewayBytes,
                addressBytes.suffix(8).contains(where: { $0 != 0 }),
                gatewayBytes.suffix(8).contains(where: { $0 != 0 }),
                addressBytes.prefix(8).elementsEqual(gatewayBytes.prefix(8))
            else {
                throw makeError("invalid IPv6 configuration for \(interface.interfaceName)")
            }
            return (address, prefixLength, gateway)
        default:
            throw makeError("incomplete IPv6 configuration for \(interface.interfaceName)")
        }
    }

    private static func ipv6AddressesEqual(_ lhs: String, _ rhs: String) -> Bool {
        normalizedIPv6Address(lhs) == normalizedIPv6Address(rhs)
    }

    private static func normalizedIPv6Address(_ value: String) -> [UInt8]? {
        var address = in6_addr()
        guard value.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    private static func isLinkLocalIPv6Address(_ value: String) -> Bool {
        guard let addressPart = value.split(separator: "%", maxSplits: 1).first else {
            return false
        }
        let unscoped = String(addressPart)
        guard let address = normalizedIPv6Address(unscoped) else {
            return false
        }
        return address[0] == 0xfe && (address[1] & 0xc0) == 0x80
    }

    private static func usableIPv6Unicast(_ address: [UInt8]) -> Bool {
        guard address.count == 16,
            address.contains(where: { $0 != 0 }),
            address[0] != 0xff,
            !(address[0] == 0xfe && (address[1] & 0xc0) == 0x80),
            address != [UInt8](repeating: 0, count: 15) + [1]
        else {
            return false
        }
        let ipv4MappedPrefix = [UInt8](repeating: 0, count: 10) + [0xff, 0xff]
        return !address.prefix(12).elementsEqual(ipv4MappedPrefix)
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func nonEmptyString(_ value: String?) -> String? {
        guard let value, !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func ipv4NetmaskString(prefixLength: UInt8) -> String {
        let bits = Int(prefixLength)
        let value: UInt32 = bits == 0 ? 0 : ~UInt32(0) << (32 - bits)
        return [
            String((value >> 24) & 0xff),
            String((value >> 16) & 0xff),
            String((value >> 8) & 0xff),
            String(value & 0xff),
        ].joined(separator: ".")
    }

    private static func makeSystemConfigurationError(_ action: String) -> NSError {
        let code = SCError()
        return NSError(
            domain: "container.macos.guest-agent.system-configuration",
            code: Int(code),
            userInfo: [
                NSLocalizedDescriptionKey: "failed to \(action): \(String(cString: SCErrorString(code)))"
            ]
        )
    }

    private static func makeError(_ message: String) -> NSError {
        NSError(
            domain: "container.macos.guest-agent.system-configuration",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}

extension GuestSystemNetworkConfigurator {
    // Store ownership in the same transaction as the service settings. Service IDs
    // survive a disk move even when VZ assigns the new device a different MAC.
    private static func ownershipKey(_ service: SCNetworkService) throws -> CFString {
        guard let id = SCNetworkServiceGetServiceID(service) else { throw makeError("missing network service identifier") }
        return "ContainerManagedNetwork-\(id)" as CFString
    }

    private static func settings(_ service: SCNetworkService, type: CFString) -> NSDictionary {
        guard let value = protocolSnapshot(service: service, type: type) else { return [:] }
        return ["enabled": value.enabled, "configuration": value.configuration as NSDictionary? ?? [:]]
    }

    static func recordManagedConfiguration(_ service: SCNetworkService, managesDNS: Bool, preferences: SCPreferences) throws {
        var record = [
            "ipv4": settings(service, type: kSCNetworkProtocolTypeIPv4),
            "ipv6": settings(service, type: kSCNetworkProtocolTypeIPv6),
        ]
        if managesDNS { record["dns"] = settings(service, type: kSCNetworkProtocolTypeDNS) }
        guard SCPreferencesSetValue(preferences, try ownershipKey(service), record as CFDictionary) else {
            throw makeSystemConfigurationError("record managed network settings")
        }
    }

    static func validateNATLease(routers: Data?, published: NSDictionary?) throws {
        // DHCP option 3 is a list of four-byte routers, in preference order.
        guard let routers, routers.count >= 4, routers.count.isMultiple(of: 4),
            let published, let router = published[kSCPropNetIPv4Router as String] as? String,
            router == routers.prefix(4).map(String.init).joined(separator: "."),
            let address = stringArray(published[kSCPropNetIPv4Addresses as String]).first,
            !address.isEmpty, address != "0.0.0.0", !address.hasPrefix("169.254.")
        else { throw makeError("waiting for a DHCP address and matching IPv4 gateway") }
    }

    private static func waitForNATLease(serviceID: CFString) throws {
        guard let store = SCDynamicStoreCreate(nil, "container-macos-guest-agent-nat" as CFString, nil, nil) else {
            throw makeSystemConfigurationError("create DHCP validation session")
        }
        try waitForPublishedState {
            let dhcp = SCDynamicStoreCopyDHCPInfo(store, serviceID)
            let routers = dhcp.flatMap { DHCPInfoGetOptionData($0, 3) as Data? }
            let active = dynamicStoreDictionary(store: store, key: "State:/Network/Service/\(serviceID)/IPv4")
            try validateNATLease(routers: routers, published: active)
        }
    }

    static func restoreNAT(_ request: MacOSGuestNATRecovery, interfaceName: String) throws -> Bool {
        let preferences = try lockedPreferences()
        defer { SCPreferencesUnlock(preferences) }
        guard let networkSet = SCNetworkSetCopyCurrent(preferences) else { return false }
        let services = (SCNetworkSetCopyServices(networkSet) as NSArray? ?? []).compactMap(networkService(from:)).filter { service in
            guard let interface = SCNetworkServiceGetInterface(service) else { return false }
            return SCNetworkInterfaceGetBSDName(interface) as String? == interfaceName
        }
        guard services.count == 1, let service = services.first, let serviceID = SCNetworkServiceGetServiceID(service) else { return false }
        return try restoreNAT(
            request, service: service, networkSet: networkSet, preferences: preferences,
            persist: commitAndApply, waitForLease: { try waitForNATLease(serviceID: serviceID) }
        )
    }

    static func restoreNAT(
        _ request: MacOSGuestNATRecovery, service: SCNetworkService, networkSet: SCNetworkSet, preferences: SCPreferences,
        persist: (SCPreferences) throws -> Void, waitForLease: () throws -> Void
    ) throws -> Bool {
        let original = try snapshot(service, preferences: preferences)
        guard original.enabled, original.ipv4?.enabled == true, let ipv4 = original.ipv4?.configuration as? [String: Any],
            ipv4[kSCPropNetIPv4ConfigMethod as String] as? String == kSCValNetIPv4ConfigMethodManual as String,
            let addresses = ipv4[kSCPropNetIPv4Addresses as String] as? [String], addresses.count == 1
        else { return false }

        let record = original.ownership as? [String: NSDictionary]
        if let record {
            guard record["ipv4"] == settings(service, type: kSCNetworkProtocolTypeIPv4) else { return false }
        } else {
            guard original.ownership == nil, request.legacyStaticIPv4Addresses.contains(addresses[0]) else { return false }
        }

        // Each protocol can be edited independently after the Full-mode boot.
        let resetIPv6 = record == nil || record?["ipv6"] == settings(service, type: kSCNetworkProtocolTypeIPv6)
        let resetDNS = record == nil || record?["dns"] == settings(service, type: kSCNetworkProtocolTypeDNS)
        try setProtocolConfiguration(
            service: service, type: kSCNetworkProtocolTypeIPv4,
            configuration: [kSCPropNetIPv4ConfigMethod as String: kSCValNetIPv4ConfigMethodDHCP], enabled: true)
        if resetIPv6 {
            try setProtocolConfiguration(
                service: service, type: kSCNetworkProtocolTypeIPv6,
                configuration: [kSCPropNetIPv6ConfigMethod as String: kSCValNetIPv6ConfigMethodAutomatic], enabled: true)
        }
        if resetDNS {
            let dns = request.dnsServers.isEmpty ? [:] : [kSCPropNetDNSServerAddresses as String: request.dnsServers]
            try setProtocolConfiguration(service: service, type: kSCNetworkProtocolTypeDNS, configuration: dns, enabled: true)
        }
        if record != nil, !SCPreferencesRemoveValue(preferences, original.ownershipKey) {
            throw makeSystemConfigurationError("remove network ownership")
        }
        do {
            try persist(preferences)
            try waitForLease()
        } catch {
            rollback(snapshots: [original], networkSet: networkSet, removeNetworkSet: false, preferences: preferences, persist: persist)
            throw error
        }
        return resetDNS
    }
}
