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

import ContainerizationOCI
import Foundation

public struct ContainerConfiguration: Sendable, Codable {
    /// Identifier for the container.
    public var id: String
    /// Image used to create the container.
    public var image: ImageDescription
    /// External mounts to add to the container.
    public var mounts: [Filesystem] = []
    /// Read-only files to inject into the guest at sandbox scope.
    public var readOnlyFiles: [ReadOnlyFileInjection] = []
    /// Ports to publish from container to host.
    public var publishedPorts: [PublishPort] = []
    /// Sockets to publish from container to host.
    public var publishedSockets: [PublishSocket] = []
    /// Key/Value labels for the container.
    public var labels: [String: String] = [:]
    /// System controls for the container.
    public var sysctls: [String: String] = [:]
    /// The networks the container will be added to.
    public var networks: [AttachmentConfiguration] = []
    /// The DNS configuration for the container.
    public var dns: DNSConfiguration? = nil
    /// Whether to enable rosetta x86-64 translation for the container.
    public var rosetta: Bool = false
    /// Initial or main process of the container.
    public var initProcess: ProcessConfiguration
    /// Platform for the container.
    public var platform: ContainerizationOCI.Platform = .current
    /// Resource values for the container.
    public var resources: Resources = .init()
    /// Name of the runtime that supports the container.
    public var runtimeHandler: String = "container-runtime-linux"
    /// Configure exposing virtualization support in the container.
    public var virtualization: Bool = false
    /// Enable SSH agent socket forwarding from host to container.
    public var ssh: Bool = false
    /// Whether to mount the rootfs as read-only.
    public var readOnly: Bool = false
    /// Whether to use a minimal init process inside the container.
    public var useInit: Bool = false
    /// Linux capabilities to add (normalized CAP_* strings, or "ALL").
    public var capAdd: [String] = []
    /// Linux capabilities to drop (normalized CAP_* strings, or "ALL").
    public var capDrop: [String] = []
    /// Size of /dev/shm in bytes. When nil, the default size is used.
    public var shmSize: UInt64?
    /// Signal to send to the container process on stop (from image config).
    public var stopSignal: String?
    /// The time at which the container was created.
    public var creationDate: Date = Date()
    /// macOS guest runtime options.
    public var macosGuest: MacOSGuestOptions? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case image
        case mounts
        case readOnlyFiles
        case publishedPorts
        case publishedSockets
        case labels
        case sysctls
        case networks
        case dns
        case rosetta
        case initProcess
        case platform
        case resources
        case runtimeHandler
        case virtualization
        case ssh
        case readOnly
        case useInit
        case capAdd
        case capDrop
        case shmSize
        case stopSignal
        case creationDate
        case macosGuest
    }

    /// Create a configuration from the supplied Decoder, initializing missing
    /// values where possible to reasonable defaults.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decode(String.self, forKey: .id)
        image = try container.decode(ImageDescription.self, forKey: .image)
        mounts = try container.decodeIfPresent([Filesystem].self, forKey: .mounts) ?? []
        readOnlyFiles = try container.decodeIfPresent([ReadOnlyFileInjection].self, forKey: .readOnlyFiles) ?? []
        publishedPorts = try container.decodeIfPresent([PublishPort].self, forKey: .publishedPorts) ?? []
        publishedSockets = try container.decodeIfPresent([PublishSocket].self, forKey: .publishedSockets) ?? []
        labels = try container.decodeIfPresent([String: String].self, forKey: .labels) ?? [:]
        sysctls = try container.decodeIfPresent([String: String].self, forKey: .sysctls) ?? [:]

        if container.contains(.networks) {
            networks = try container.decode([AttachmentConfiguration].self, forKey: .networks)
        } else {
            networks = []
        }

        dns = try container.decodeIfPresent(DNSConfiguration.self, forKey: .dns)
        rosetta = try container.decodeIfPresent(Bool.self, forKey: .rosetta) ?? false
        initProcess = try container.decode(ProcessConfiguration.self, forKey: .initProcess)
        platform = try container.decodeIfPresent(ContainerizationOCI.Platform.self, forKey: .platform) ?? .current
        resources = try container.decodeIfPresent(Resources.self, forKey: .resources) ?? .init()
        runtimeHandler = try container.decodeIfPresent(String.self, forKey: .runtimeHandler) ?? "container-runtime-linux"
        virtualization = try container.decodeIfPresent(Bool.self, forKey: .virtualization) ?? false
        ssh = try container.decodeIfPresent(Bool.self, forKey: .ssh) ?? false
        readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        useInit = try container.decodeIfPresent(Bool.self, forKey: .useInit) ?? false
        capAdd = try container.decodeIfPresent([String].self, forKey: .capAdd) ?? []
        capDrop = try container.decodeIfPresent([String].self, forKey: .capDrop) ?? []
        shmSize = try container.decodeIfPresent(UInt64.self, forKey: .shmSize)
        stopSignal = try container.decodeIfPresent(String.self, forKey: .stopSignal)
        creationDate = try container.decodeIfPresent(Date.self, forKey: .creationDate) ?? Date(timeIntervalSince1970: 0)
        macosGuest = try container.decodeIfPresent(MacOSGuestOptions.self, forKey: .macosGuest)
    }

    public struct DNSConfiguration: Sendable, Codable {
        public static let defaultNameservers = ["1.1.1.1"]

        public let nameservers: [String]
        public let domain: String?
        public let searchDomains: [String]
        public let options: [String]

        public init(
            nameservers: [String] = defaultNameservers,
            domain: String? = nil,
            searchDomains: [String] = [],
            options: [String] = []
        ) {
            self.nameservers = nameservers
            self.domain = domain
            self.searchDomains = searchDomains
            self.options = options
        }
    }

    /// Resources like cpu, memory, and storage quota.
    public struct Resources: Sendable, Codable {
        /// Number of CPU cores allocated.
        public var cpus: Int = 4
        /// Memory in bytes allocated.
        public var memoryInBytes: UInt64 = 1024.mib()
        /// Storage quota/size in bytes.
        public var storage: UInt64?
        /// Additional CPU cores allocated for VM overhead (guest agent, etc).
        public var cpuOverhead: Int = 1

        public init() {}

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.cpus = try c.decodeIfPresent(Int.self, forKey: .cpus) ?? 4
            self.memoryInBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryInBytes) ?? 1024.mib()
            self.storage = try c.decodeIfPresent(UInt64.self, forKey: .storage)
            self.cpuOverhead = try c.decodeIfPresent(Int.self, forKey: .cpuOverhead) ?? 1
        }
    }

    public struct MacOSGuestOptions: Sendable, Codable, Equatable {
        public enum NetworkBackend: String, Sendable, Codable, Equatable {
            case virtualizationNAT
            case vmnetShared
        }

        public enum VMNetDisconnectRecovery: String, Sendable, Codable, Equatable {
            case disabled
            case monitor
            case stopSandbox = "stop-sandbox"
            case rebootNode = "reboot-node"
        }

        public struct BlockDevice: Sendable, Codable, Equatable {
            public enum Kind: String, Sendable, Codable, Equatable {
                /// A disk image below the sandbox runtime directory.
                case runtimeDiskImage
                /// An NBD server reachable through a local Unix-domain socket.
                case nbdUnixSocket
                /// An existing writable ASIF overlay over an immutable RAW base.
                case nativeASIFOverlay
                /// A writable overlay over an ordered, immutable native image chain.
                case nativeASIFChain

                public var isNativeASIF: Bool {
                    self == .nativeASIFOverlay || self == .nativeASIFChain
                }
            }

            public enum SynchronizationMode: String, Sendable, Codable, Equatable {
                case full
                case none
            }

            public var identifier: String
            public var kind: Kind
            public var path: String
            /// Trusted runtime-relative RAW base path for native ASIF devices.
            public var nativeBasePath: String?
            /// Oldest-to-newest immutable layers for nativeASIFChain only.
            public var nativeParentPaths: [String]?
            public var exportName: String?
            /// Guest path for the optional, separately managed APFS volume.
            public var dataMount: String?

            public var isManagedDataDisk: Bool {
                kind == .nbdUnixSocket && identifier == "data" && dataMount != nil && !readOnly && synchronizationMode == .full
            }
            public var readOnly: Bool
            public var timeoutSeconds: Double
            public var synchronizationMode: SynchronizationMode

            public init(
                identifier: String,
                kind: Kind,
                path: String,
                nativeBasePath: String? = nil,
                nativeParentPaths: [String]? = nil,
                exportName: String? = nil,
                readOnly: Bool = false,
                timeoutSeconds: Double = 5,
                synchronizationMode: SynchronizationMode = .full
            ) {
                self.identifier = identifier
                self.kind = kind
                self.path = path
                self.nativeBasePath = nativeBasePath
                self.nativeParentPaths = nativeParentPaths
                self.exportName = exportName
                self.readOnly = readOnly
                self.timeoutSeconds = timeoutSeconds
                self.synchronizationMode = synchronizationMode
            }
        }

        /// Runtime-managed machine-state storage and control-plane settings.
        /// Callers must derive these paths from a trusted runtime policy rather
        /// than accepting arbitrary workload-provided paths.
        public struct MachineState: Sendable, Codable, Equatable {
            /// A per-sidecar boot identity used to prove that the process which
            /// owned a persistent VM has exited before its admission lease is
            /// released. This is optional so configurations written by older
            /// runtimes remain decodable.
            public struct SidecarLifecycleBarrier: Sendable, Codable, Equatable {
                public var protocolVersion: Int
                public var bootNonce: String

                public init(protocolVersion: Int, bootNonce: String) {
                    self.protocolVersion = protocolVersion
                    self.bootNonce = bootNonce
                }
            }

            public var protocolVersion: Int
            public var persistenceID: String
            public var storageDirectory: String
            public var controlSocketPath: String
            public var restoreStateID: String?
            /// Immutable external-storage generation captured by
            /// `restoreStateID`. This is present only for a restore.
            public var restoreStateGeneration: UInt64?
            /// Generation of the currently attached writable external
            /// storage. On restore, it must be newer than
            /// `restoreStateGeneration`.
            public var storageGeneration: UInt64?
            /// Durable-pair identity required for a protocol v6 restore.
            public var pairID: String?
            /// SHA-256 of the exact persisted adoption manifest bytes.
            public var adoptionManifestDigest: String?
            /// Stable control-plane identity for one restore attempt.
            public var restoreRequestID: String?
            /// Digest of a cold disk bundle under the trusted storage directory.
            /// It is independent of host-bound machine-state restoration.
            public var diskBundleDigest: String?
            /// Whether this restore can open a legacy v4 ASIF bundle.
            public var legacyASIFChainAllowed: Bool?
            public var sidecarLifecycleBarrier: SidecarLifecycleBarrier?

            public init(
                protocolVersion: Int = 2,
                persistenceID: String,
                storageDirectory: String,
                controlSocketPath: String,
                restoreStateID: String? = nil,
                restoreStateGeneration: UInt64? = nil,
                storageGeneration: UInt64? = nil,
                pairID: String? = nil,
                adoptionManifestDigest: String? = nil,
                restoreRequestID: String? = nil,
                diskBundleDigest: String? = nil,
                legacyASIFChainAllowed: Bool? = nil,
                sidecarLifecycleBarrier: SidecarLifecycleBarrier? = nil
            ) {
                self.protocolVersion = protocolVersion
                self.persistenceID = persistenceID
                self.storageDirectory = storageDirectory
                self.controlSocketPath = controlSocketPath
                self.restoreStateID = restoreStateID
                self.restoreStateGeneration = restoreStateGeneration
                self.storageGeneration = storageGeneration
                self.pairID = pairID
                self.adoptionManifestDigest = adoptionManifestDigest
                self.restoreRequestID = restoreRequestID
                self.diskBundleDigest = diskBundleDigest
                self.legacyASIFChainAllowed = legacyASIFChainAllowed
                self.sidecarLifecycleBarrier = sidecarLifecycleBarrier
            }
        }

        public var snapshotEnabled: Bool
        public var guiEnabled: Bool
        public var agentPort: UInt32
        public var networkBackend: NetworkBackend

        /// Node-selected migration policy for disks created before ownership tracking.
        public struct NATRecovery: Codable, Sendable, Equatable {
            public var legacyStaticIPv4Addresses: [String]?
            public var dnsServers: [String]?

            public init(legacyStaticIPv4Addresses: [String]? = nil, dnsServers: [String]? = nil) {
                self.legacyStaticIPv4Addresses = legacyStaticIPv4Addresses
                self.dnsServers = dnsServers
            }
        }

        public var natRecovery: NATRecovery?
        public var vmnetDisconnectRecovery: VMNetDisconnectRecovery
        public var vmnetRecoveryStatePath: String?
        public var vmnetRecoveryRequestPath: String?
        public var vmnetRecoveryBootSessionID: String?
        /// Block devices in guest-visible order. An empty list preserves the
        /// existing Disk.img-backed root device behavior.
        public var blockDevices: [BlockDevice]
        /// Present only when machine-state lifecycle support is enabled for
        /// this sandbox. Its storage survives the sandbox runtime directory.
        public var machineState: MachineState?

        enum CodingKeys: String, CodingKey {
            case snapshotEnabled
            case guiEnabled
            case agentPort
            case networkBackend
            case natRecovery
            case vmnetDisconnectRecovery
            case vmnetRecoveryStatePath
            case vmnetRecoveryRequestPath
            case vmnetRecoveryBootSessionID
            case blockDevices
            case machineState
        }

        public init(
            snapshotEnabled: Bool,
            guiEnabled: Bool,
            agentPort: UInt32,
            networkBackend: NetworkBackend = .virtualizationNAT,
            natRecovery: NATRecovery? = nil,
            vmnetDisconnectRecovery: VMNetDisconnectRecovery = .disabled,
            vmnetRecoveryStatePath: String? = nil,
            vmnetRecoveryRequestPath: String? = nil,
            vmnetRecoveryBootSessionID: String? = nil,
            blockDevices: [BlockDevice] = [],
            machineState: MachineState? = nil
        ) {
            self.snapshotEnabled = snapshotEnabled
            self.guiEnabled = guiEnabled
            self.agentPort = agentPort
            self.networkBackend = networkBackend
            self.natRecovery = natRecovery
            self.vmnetDisconnectRecovery = vmnetDisconnectRecovery
            self.vmnetRecoveryStatePath = vmnetRecoveryStatePath
            self.vmnetRecoveryRequestPath = vmnetRecoveryRequestPath
            self.vmnetRecoveryBootSessionID = vmnetRecoveryBootSessionID
            self.blockDevices = blockDevices
            self.machineState = machineState
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            snapshotEnabled = try container.decode(Bool.self, forKey: .snapshotEnabled)
            guiEnabled = try container.decode(Bool.self, forKey: .guiEnabled)
            agentPort = try container.decode(UInt32.self, forKey: .agentPort)
            networkBackend = try container.decodeIfPresent(NetworkBackend.self, forKey: .networkBackend) ?? .virtualizationNAT
            natRecovery = try container.decodeIfPresent(NATRecovery.self, forKey: .natRecovery)
            vmnetDisconnectRecovery =
                try container.decodeIfPresent(VMNetDisconnectRecovery.self, forKey: .vmnetDisconnectRecovery) ?? .disabled
            vmnetRecoveryStatePath = try container.decodeIfPresent(String.self, forKey: .vmnetRecoveryStatePath)
            vmnetRecoveryRequestPath = try container.decodeIfPresent(String.self, forKey: .vmnetRecoveryRequestPath)
            vmnetRecoveryBootSessionID = try container.decodeIfPresent(String.self, forKey: .vmnetRecoveryBootSessionID)
            blockDevices = try container.decodeIfPresent([BlockDevice].self, forKey: .blockDevices) ?? []
            machineState = try container.decodeIfPresent(MachineState.self, forKey: .machineState)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(snapshotEnabled, forKey: .snapshotEnabled)
            try container.encode(guiEnabled, forKey: .guiEnabled)
            try container.encode(agentPort, forKey: .agentPort)
            try container.encode(networkBackend, forKey: .networkBackend)
            try container.encodeIfPresent(natRecovery, forKey: .natRecovery)
            try container.encode(vmnetDisconnectRecovery, forKey: .vmnetDisconnectRecovery)
            try container.encodeIfPresent(vmnetRecoveryStatePath, forKey: .vmnetRecoveryStatePath)
            try container.encodeIfPresent(vmnetRecoveryRequestPath, forKey: .vmnetRecoveryRequestPath)
            try container.encodeIfPresent(vmnetRecoveryBootSessionID, forKey: .vmnetRecoveryBootSessionID)
            if !blockDevices.isEmpty {
                try container.encode(blockDevices, forKey: .blockDevices)
            }
            try container.encodeIfPresent(machineState, forKey: .machineState)
        }
    }

    public init(
        id: String,
        image: ImageDescription,
        process: ProcessConfiguration
    ) {
        self.id = id
        self.image = image
        self.initProcess = process
    }
}
