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

#if os(macOS)
import ContainerizationError
import Foundation
import Logging
import Testing

@testable import ContainerXPC

struct XPCClientReplyQueueTests {
    @Test func delayedReplyDoesNotBlockOtherRequests() async throws {
        let listener = xpc_connection_create(nil, nil)
        let server = XPCServer(
            connection: listener,
            routes: [
                "ping": { message, _ in
                    let response = message.reply()
                    response.set(key: "answer", value: "pong")
                    return response
                }
            ],
            log: Logger(label: "test.ping")
        )
        let task = Task { try await server.listen() }
        defer { task.cancel() }
        let endpoint = xpc_endpoint_create(listener)
        let connection = xpc_connection_create_from_endpoint(endpoint)
        let client = XPCClient(connection: connection, label: "test")
        defer { client.close() }

        let delayed = DispatchQueue(label: "test.delayed")
        delayed.suspend()
        defer { delayed.resume() }
        do {
            _ = try await client.send(XPCMessage(route: "ping"), responseTimeout: .milliseconds(150), replyQueue: delayed)
            Issue.record("Expected timeout while the reply queue is suspended")
        } catch let error as ContainerizationError {
            #expect(error.message == "XPC timeout for request to test/ping")
        }

        let response = try await client.send(XPCMessage(route: "ping"), responseTimeout: .seconds(2))
        #expect(response.string(key: "answer") == "pong")
    }
}
#endif
