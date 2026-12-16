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

import ContainerCRI
import Foundation
import GRPC
import NIO

public protocol CRIShimServerLifecycle: Sendable {
    func run() async throws
    func stop() async
}

public protocol CRIShimServerStartupTask {
    func run() async throws
}

public protocol CRIShimServerFactory: Sendable {
    func makeServer(config: CRIShimConfig) throws -> any CRIShimServerLifecycle
}

public struct CRIShimRunner<Factory: CRIShimServerFactory>: Sendable {
    public var config: CRIShimConfig
    public var serverFactory: Factory

    public init(config: CRIShimConfig, serverFactory: Factory) {
        self.config = config
        self.serverFactory = serverFactory
    }

    public func run() async throws {
        try config.validate()
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: config.normalizedStateDirectory, isDirectory: true),
            withIntermediateDirectories: true
        )
        let processLock = try CRIShimProcessLock.acquire(stateDirectory: config.normalizedStateDirectory)
        defer { withExtendedLifetime(processLock) {} }
        let server = try serverFactory.makeServer(config: config)
        try await TunnelNAT.supervise(config: config, server: server)
    }
}

public struct DefaultCRIShimServerFactory: CRIShimServerFactory {
    public init() {}

    public func makeServer(config: CRIShimConfig) throws -> any CRIShimServerLifecycle {
        guard let runtimeEndpoint = config.normalizedRuntimeEndpoint else {
            throw CRIShimServerFactoryError.missingRuntimeEndpoint
        }
        return try CRIShimGRPCServer(socketPath: runtimeEndpoint, config: config)
    }
}

public enum CRIShimServerFactoryError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingRuntimeEndpoint

    public var description: String {
        switch self {
        case .missingRuntimeEndpoint:
            return "runtimeEndpoint is required"
        }
    }
}

public final class CRIShimGRPCServer: CRIShimServerLifecycle, @unchecked Sendable {
    public let socketPath: String

    private let eventLoopGroup: any EventLoopGroup
    private let ownsEventLoopGroup: Bool
    private let serviceProviders: [any CallHandlerProvider]
    private let startupTasks: [any CRIShimServerStartupTask]
    private let streamingServer: CRIShimStreamingServer?
    private let stateLock = NSLock()
    private var server: Server?

    public convenience init(
        socketPath: String,
        config: CRIShimConfig,
        versionInfo: CRIShimRuntimeVersionInfo = CRIShimRuntimeVersionInfo(),
        runtimeManager: any CRIShimRuntimeManaging = ContainerKitCRIShimRuntimeManager(),
        imageManager: any CRIShimImageManaging = ContainerKitCRIShimImageManager(),
        cniManager: any CRIShimCNIManaging = ProcessCRIShimCNIManager()
    ) throws {
        let stateDirectoryURL = URL(fileURLWithPath: config.normalizedStateDirectory)
        let metadataStore = try CRIShimMetadataStore(rootURL: stateDirectoryURL)
        let imageGCProtection = CRIShimImageGCProtection(config: config, metadataStore: metadataStore, runtimeManager: runtimeManager)
        let logManager = CRIShimLogManager(stateDirectoryURL: stateDirectoryURL)
        let streamingServer = CRIShimStreamingServer(
            config: config,
            runtimeManager: runtimeManager
        )
        let startupTasks: [any CRIShimServerStartupTask] = [
            CRIShimMachineStateDirectoryStartupTask(policy: config.machineState),
            CRIShimMetadataReconcileStartupTask(
                metadataStore: metadataStore,
                runtimeManager: runtimeManager,
                machineStatePolicy: config.machineState
            ),
            CRIShimLogReconcileStartupTask(
                metadataStore: metadataStore,
                runtimeManager: runtimeManager,
                logManager: logManager
            ),
        ]
        self.init(
            socketPath: socketPath,
            serviceProviders: [
                CRIShimRuntimeServiceProvider(
                    config: config,
                    metadataStore: metadataStore,
                    versionInfo: versionInfo,
                    runtimeManager: runtimeManager,
                    imageManager: imageManager,
                    cniManager: cniManager,
                    logManager: logManager,
                    streamingServer: streamingServer,
                    imageGCProtection: imageGCProtection
                ),
                CRIShimImageServiceProvider(imageManager: imageManager, protection: imageGCProtection),
            ],
            eventLoopGroup: MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount),
            ownsEventLoopGroup: true,
            startupTasks: startupTasks,
            streamingServer: streamingServer
        )
    }

    public convenience init(
        socketPath: String,
        config: CRIShimConfig,
        versionInfo: CRIShimRuntimeVersionInfo,
        eventLoopGroup: any EventLoopGroup,
        readinessChecker: any CRIShimReadinessChecking = ContainerKitCRIShimReadinessChecker(),
        runtimeManager: any CRIShimRuntimeManaging = ContainerKitCRIShimRuntimeManager(),
        imageManager: any CRIShimImageManaging = ContainerKitCRIShimImageManager(),
        cniManager: any CRIShimCNIManaging = ProcessCRIShimCNIManager()
    ) throws {
        let stateDirectoryURL = URL(fileURLWithPath: config.normalizedStateDirectory)
        let metadataStore = try CRIShimMetadataStore(rootURL: stateDirectoryURL)
        let imageGCProtection = CRIShimImageGCProtection(config: config, metadataStore: metadataStore, runtimeManager: runtimeManager)
        let logManager = CRIShimLogManager(stateDirectoryURL: stateDirectoryURL)
        let streamingServer = CRIShimStreamingServer(
            config: config,
            runtimeManager: runtimeManager
        )
        let startupTasks: [any CRIShimServerStartupTask] = [
            CRIShimMachineStateDirectoryStartupTask(policy: config.machineState),
            CRIShimMetadataReconcileStartupTask(
                metadataStore: metadataStore,
                runtimeManager: runtimeManager,
                machineStatePolicy: config.machineState
            ),
            CRIShimLogReconcileStartupTask(
                metadataStore: metadataStore,
                runtimeManager: runtimeManager,
                logManager: logManager
            ),
        ]
        self.init(
            socketPath: socketPath,
            serviceProviders: [
                CRIShimRuntimeServiceProvider(
                    config: config,
                    metadataStore: metadataStore,
                    versionInfo: versionInfo,
                    readinessChecker: readinessChecker,
                    runtimeManager: runtimeManager,
                    imageManager: imageManager,
                    cniManager: cniManager,
                    logManager: logManager,
                    streamingServer: streamingServer,
                    imageGCProtection: imageGCProtection
                ),
                CRIShimImageServiceProvider(imageManager: imageManager, protection: imageGCProtection),
            ],
            eventLoopGroup: eventLoopGroup,
            startupTasks: startupTasks,
            streamingServer: streamingServer
        )
    }

    public init(
        socketPath: String,
        serviceProviders: [any CallHandlerProvider],
        eventLoopGroup: any EventLoopGroup,
        ownsEventLoopGroup: Bool = false,
        startupTasks: [any CRIShimServerStartupTask] = [],
        streamingServer: CRIShimStreamingServer? = nil
    ) {
        self.socketPath = socketPath
        self.serviceProviders = serviceProviders
        self.eventLoopGroup = eventLoopGroup
        self.ownsEventLoopGroup = ownsEventLoopGroup
        self.startupTasks = startupTasks
        self.streamingServer = streamingServer
    }

    public func run() async throws {
        for task in startupTasks {
            try await task.run()
        }
        try await streamingServer?.start(eventLoopGroup: eventLoopGroup)
        _ = try? FileManager.default.removeItem(atPath: socketPath)
        do {
            let server = try await Server.insecure(group: eventLoopGroup)
                .withServiceProviders(serviceProviders)
                .bind(unixDomainSocketPath: socketPath)
                .get()
            setServer(server)
            try await server.onClose.get()
            _ = try? FileManager.default.removeItem(atPath: socketPath)
            await streamingServer?.stop()
            await shutdownOwnedEventLoopGroupIfNeeded()
        } catch {
            _ = try? FileManager.default.removeItem(atPath: socketPath)
            await streamingServer?.stop()
            await shutdownOwnedEventLoopGroupIfNeeded()
            throw error
        }
    }

    public func stop() async {
        await streamingServer?.stop()
        guard let server = currentServer() else {
            return
        }
        try? await server.close().get()
    }

    private func setServer(_ server: Server?) {
        stateLock.lock()
        self.server = server
        stateLock.unlock()
    }

    private func currentServer() -> Server? {
        stateLock.lock()
        let server = self.server
        stateLock.unlock()
        return server
    }

    private func shutdownOwnedEventLoopGroupIfNeeded() async {
        setServer(nil)
        guard ownsEventLoopGroup else {
            return
        }
        await withCheckedContinuation { continuation in
            eventLoopGroup.shutdownGracefully { _ in
                continuation.resume()
            }
        }
    }
}
