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

import ContainerRuntimeClient
import ContainerXPC
import ContainerizationError
import Foundation
import RuntimeMacOSSidecarShared

extension MacOSSandboxService {
    @Sendable
    public func fsBegin(_ message: XPCMessage) async throws -> XPCMessage {
        let payload = try message.fsBeginRequest()
        try await sendFSBegin(payload)
        return message.reply()
    }

    @Sendable
    public func fsChunk(_ message: XPCMessage) async throws -> XPCMessage {
        let payload = try message.fsChunkRequest()
        try await sendFSChunk(payload)
        return message.reply()
    }

    @Sendable
    public func fsEnd(_ message: XPCMessage) async throws -> XPCMessage {
        let payload = try message.fsEndRequest()
        try await sendFSEnd(payload)
        return message.reply()
    }

    func sendFSBegin(_ payload: MacOSSidecarFSBeginRequestPayload) async throws {
        let port = try guestAgentPort()
        try await withSidecarFilesystem { client in
            try client.fsBegin(port: port, request: payload)
        }
    }

    func sendFSChunk(_ payload: MacOSSidecarFSChunkRequestPayload) async throws {
        try await withSidecarFilesystem { client in
            try client.fsChunk(request: payload)
        }
    }

    func sendFSEnd(_ payload: MacOSSidecarFSEndRequestPayload) async throws {
        try await withSidecarFilesystem { client in
            try client.fsEnd(request: payload)
        }
    }

    @Sendable
    public func fsReadBegin(_ message: XPCMessage) async throws -> XPCMessage {
        let payload = try message.fsReadBeginRequest()
        let result = try await sendFSReadBegin(payload)
        let reply = message.reply()
        reply.set(key: RuntimeKeys.fsPayload.rawValue, value: try JSONEncoder().encode(result))
        return reply
    }

    @Sendable
    public func fsReadChunk(_ message: XPCMessage) async throws -> XPCMessage {
        let payload = try message.fsReadChunkRequest()
        let data = try await sendFSReadChunk(payload)
        let reply = message.reply()
        if let data {
            reply.set(key: RuntimeKeys.fsPayload.rawValue, value: data)
        }
        return reply
    }

    @Sendable
    public func fsReadEnd(_ message: XPCMessage) async throws -> XPCMessage {
        guard let data = message.dataNoCopy(key: RuntimeKeys.fsPayload.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "missing filesystem payload")
        }
        let decoded = try JSONDecoder().decode([String: String].self, from: data)
        guard let txID = decoded["txID"] else {
            throw ContainerizationError(.invalidArgument, message: "missing txID in filesystem read end payload")
        }
        try await sendFSReadEnd(txID: txID)
        return message.reply()
    }

    @Sendable
    public func fsListDir(_ message: XPCMessage) async throws -> XPCMessage {
        let payload = try message.fsListDirRequest()
        let entries = try await sendFSListDir(payload)
        let reply = message.reply()
        reply.set(key: RuntimeKeys.fsPayload.rawValue, value: try JSONEncoder().encode(entries))
        return reply
    }

    func sendFSReadBegin(_ payload: MacOSSidecarFSReadBeginRequestPayload) async throws -> MacOSSidecarFSReadBeginResponsePayload {
        let port = try guestAgentPort()
        return try await withSidecarFilesystem { client in
            try client.fsReadBegin(port: port, request: payload)
        }
    }

    func sendFSReadChunk(_ payload: MacOSSidecarFSReadChunkRequestPayload) async throws -> Data? {
        try await withSidecarFilesystem { client in
            try client.fsReadChunk(request: payload)
        }
    }

    func sendFSReadEnd(txID: String) async throws {
        try await withSidecarFilesystem { client in
            try client.fsReadEnd(txID: txID)
        }
    }

    func sendFSListDir(_ payload: MacOSSidecarFSListDirRequestPayload) async throws -> [MacOSSidecarFSListDirEntry] {
        let port = try guestAgentPort()
        return try await withSidecarFilesystem { client in
            try client.fsListDir(port: port, path: payload.path, txID: payload.txID)
        }
    }

    private func withSidecarFilesystem<Value: Sendable>(_ operation: @escaping @Sendable (MacOSSidecarClient) throws -> Value) async throws -> Value {
        guard let client = sidecarHandle?.client else {
            throw ContainerizationError(.invalidState, message: "macOS sidecar is not initialized")
        }
        return try await client.performFilesystem { try operation(client) }
    }

    func guestAgentPort() throws -> UInt32 {
        guard let configuration else {
            throw ContainerizationError(.invalidState, message: "container not bootstrapped")
        }
        return configuration.macosGuest?.agentPort ?? 27000
    }
}

extension XPCMessage {
    fileprivate func fsBeginRequest() throws -> MacOSSidecarFSBeginRequestPayload {
        try decodePayload(MacOSSidecarFSBeginRequestPayload.self)
    }

    fileprivate func fsChunkRequest() throws -> MacOSSidecarFSChunkRequestPayload {
        try decodePayload(MacOSSidecarFSChunkRequestPayload.self)
    }

    fileprivate func fsEndRequest() throws -> MacOSSidecarFSEndRequestPayload {
        try decodePayload(MacOSSidecarFSEndRequestPayload.self)
    }

    fileprivate func fsReadBeginRequest() throws -> MacOSSidecarFSReadBeginRequestPayload {
        try decodePayload(MacOSSidecarFSReadBeginRequestPayload.self)
    }

    fileprivate func fsReadChunkRequest() throws -> MacOSSidecarFSReadChunkRequestPayload {
        try decodePayload(MacOSSidecarFSReadChunkRequestPayload.self)
    }

    fileprivate func fsListDirRequest() throws -> MacOSSidecarFSListDirRequestPayload {
        try decodePayload(MacOSSidecarFSListDirRequestPayload.self)
    }

    private func decodePayload<T: Decodable>(_ type: T.Type) throws -> T {
        guard let data = dataNoCopy(key: RuntimeKeys.fsPayload.rawValue) else {
            throw ContainerizationError(.invalidArgument, message: "missing filesystem payload")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
