//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the container project authors.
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

final class XPCClientCompletionState: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var timeoutTask: Task<Void, Never>?

    func installTimeoutTask(_ task: Task<Void, Never>) {
        let shouldCancel = lock.withLock {
            guard !completed else {
                return true
            }
            precondition(timeoutTask == nil, "XPC response timeout task was installed more than once")
            timeoutTask = task
            return false
        }

        if shouldCancel {
            task.cancel()
        }
    }

    func complete() -> Bool {
        let completion: (shouldComplete: Bool, timeoutTask: Task<Void, Never>?) = lock.withLock {
            guard !completed else {
                return (false, nil)
            }
            completed = true
            let timeoutTask = self.timeoutTask
            self.timeoutTask = nil
            return (true, timeoutTask)
        }

        completion.timeoutTask?.cancel()
        return completion.shouldComplete
    }
}

public final class XPCClient: Sendable {
    /// The maximum amount of time to wait for a request to a recently
    /// registered XPC service. Once a service has launched, XPC
    /// requests only have milliseconds of overhead, but in some instances,
    /// macOS can take 5 seconds (or considerably longer) to launch a
    /// service after it has been registered.
    public static let xpcRegistrationTimeout: Duration = .seconds(60)

    private nonisolated(unsafe) let connection: xpc_connection_t
    private let q: DispatchQueue?
    private let service: String

    public init(service: String, queue: DispatchQueue? = nil) {
        let connection = xpc_connection_create_mach_service(service, queue, 0)
        self.connection = connection
        self.q = queue
        self.service = service

        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_set_target_queue(connection, self.q)
        xpc_connection_activate(connection)
    }

    public init(connection: xpc_connection_t, label: String, queue: DispatchQueue? = nil) {
        self.connection = connection
        self.q = queue
        self.service = label

        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_set_target_queue(connection, self.q)
        xpc_connection_activate(connection)
    }

    deinit {
        self.close()
    }
}

extension XPCClient {
    /// Close the underlying XPC connection.
    public func close() {
        xpc_connection_cancel(connection)
    }

    /// Returns the pid of process to which we have a connection.
    /// Note: `xpc_connection_get_pid` returns 0 if no activity
    /// has taken place on the connection prior to it being called.
    public func remotePid() -> pid_t {
        xpc_connection_get_pid(self.connection)
    }

    /// Install a handler that is called whenever the connection receives an XPC error event.
    ///
    /// This replaces the existing (no-op) event handler. Call this before the first
    /// `send()` to avoid a disconnect-before-handler race.
    ///
    /// ```swift
    /// let client = XPCClient(service: "com.example.myservice")
    /// client.setDisconnectHandler {
    ///     print("service disconnected, cleaning up")
    /// }
    /// let response = try await client.send(request)
    /// ```
    public func setDisconnectHandler(_ handler: @Sendable @escaping () -> Void) {
        xpc_connection_set_event_handler(connection) { object in
            if xpc_get_type(object) == XPC_TYPE_ERROR { handler() }
        }
    }

    /// Create a persistent session backed by this client connection.
    ///
    /// The session installs a disconnect handler at initialisation time, before
    /// any messages are sent, ensuring no server-exit event is missed.
    public func openSession() -> XPCClientSession {
        XPCClientSession(client: self)
    }

    /// Send the provided message to the service.
    /// `replyQueue` selects where XPC delivers this reply, independently of connection events.
    /// Set `cancelConnectionOnCancellation` only when this operation owns the
    /// connection: cancelling it closes the transport and cancels server work.
    @discardableResult
    public func send(
        _ message: XPCMessage,
        responseTimeout: Duration? = nil,
        cancelConnectionOnCancellation: Bool = false,
        replyQueue: DispatchQueue? = nil
    ) async throws -> XPCMessage {
        if cancelConnectionOnCancellation {
            return try await Self.withConnectionCancellation(
                operation: { try await self.send(message, responseTimeout: responseTimeout, replyQueue: replyQueue) },
                close: { self.close() }
            )
        }
        let route = message.string(key: XPCMessage.routeKey) ?? "nil"
        return try await Self.awaitReply(
            responseTimeout: responseTimeout,
            service: self.service,
            route: route
        ) { finish in
            xpc_connection_send_message_with_reply(self.connection, message.underlying, replyQueue) { reply in
                do {
                    finish(.success(try self.parseReply(reply)))
                } catch {
                    finish(.failure(error))
                }
            }
        }
    }

    /// Use only for a connection owned by one operation; closing a shared connection
    /// would also cancel unrelated requests and persistent sessions.
    static func withConnectionCancellation<Response: Sendable>(
        operation: @Sendable () async throws -> Response,
        close: @Sendable () -> Void
    ) async throws -> Response {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            do {
                let response = try await operation()
                try Task.checkCancellation()
                return response
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            close()
        }
    }

    static func awaitReply(
        responseTimeout: Duration?,
        service: String,
        route: String,
        send: (@Sendable @escaping (Result<XPCMessage, Error>) -> Void) -> Void
    ) async throws -> XPCMessage {
        try await withCheckedThrowingContinuation { cont in
            // The XPC reply callback may never fire on timeout, so we gate completion
            // manually instead of relying on task-group cancellation semantics.
            let state = XPCClientCompletionState()

            let finish: @Sendable (Result<XPCMessage, Error>) -> Void = { result in
                guard state.complete() else {
                    return
                }
                cont.resume(with: result)
            }

            send(finish)

            guard let responseTimeout else {
                return
            }

            let timeoutTask = Task {
                do {
                    try await Task.sleep(for: responseTimeout)
                } catch {
                    return
                }
                finish(
                    .failure(
                        ContainerizationError(
                            .internalError,
                            message: "XPC timeout for request to \(service)/\(route)"
                        )))
            }
            state.installTimeoutTask(timeoutTask)
        }
    }

    private func parseReply(_ reply: xpc_object_t) throws -> XPCMessage {
        switch xpc_get_type(reply) {
        case XPC_TYPE_ERROR:
            var code = ContainerizationError.Code.invalidState
            if reply.connectionError {
                code = .interrupted
            }
            throw ContainerizationError(
                code,
                message: "XPC connection error: \(reply.errorDescription ?? "unknown")"
            )
        case XPC_TYPE_DICTIONARY:
            let message = XPCMessage(object: reply)
            // check errors from our protocol
            try message.error()
            return message
        default:
            fatalError("unhandled xpc object type: \(xpc_get_type(reply))")
        }
    }
}

#endif
