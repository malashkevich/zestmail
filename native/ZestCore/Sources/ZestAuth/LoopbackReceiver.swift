import Foundation
import Network

package enum LoopbackError: Error, Sendable, Equatable {
    /// Could not start the listener for a reason other than a taken port.
    case listenerFailed(String)
    /// Another program already listens on the registered redirect port.
    case portInUse(UInt16)
    /// The service returned `error` to the redirect address. The user's refusal is `CancellationError` instead.
    case refused(code: String, description: String?)
}

/// An exact redirect address on this computer, `http://localhost:PORT/PATH`, registered with the service in
/// advance.
package struct LoopbackRedirect: Sendable, Equatable {
    package var port: UInt16
    /// Starts with "/".
    package var path: String
    package init(port: UInt16, path: String) { self.port = port; self.path = path }
}

/// The wording of the page the browser shows at the end.
package struct LoopbackPages: Sendable {
    package var success: String
    package var cancelled: String
    package init(success: String, cancelled: String) { self.success = success; self.cancelled = cancelled }
}

/// A one-time HTTP listener on 127.0.0.1 for the OAuth redirect address (loopback redirect). Accepts only GET /
/// with the right state, answers with a short page and closes.
package final class LoopbackReceiver: @unchecked Sendable {
    // All mutable state is touched only on `queue`.
    private let queue: DispatchQueue
    private let listener: NWListener
    private let expectedState: String
    private var continuation: CheckedContinuation<String, any Error>?
    private var result: Result<String, any Error>?

    package let port: UInt16
    /// Exactly this address goes both into the authorization request and into the code exchange.
    package var redirectURI: String { "http://\(host):\(port)\(path == "/" ? "" : path)" }
    private let host: String
    private let pages: LoopbackPages
    private let onStaleCallback: @Sendable () -> Void
    /// The path the service will return the browser to. "/" is the usual case of a Desktop client.
    private let path: String

    private init(listener: NWListener, queue: DispatchQueue, expectedState: String, port: UInt16,
                 host: String, path: String, pages: LoopbackPages, onStaleCallback: @escaping @Sendable () -> Void) {
        self.pages = pages
        self.onStaleCallback = onStaleCallback
        self.host = host
        self.path = path
        self.listener = listener
        self.queue = queue
        self.expectedState = expectedState
        self.port = port
    }

    /// Starts a listener on a free port and waits until it is ready.
    ///
    /// `fixed` is the exact redirect address registered in advance for a Web application client (for example,
    /// `http://localhost:47813/api/oauth/google/callback`). A Desktop client does not need it.
    ///
    /// `onStaleCallback` is told about a callback with a wrong state (for the log).
    package static func start(expectedState: String, fixed: LoopbackRedirect? = nil, pages: LoopbackPages,
                              onStaleCallback: @escaping @Sendable () -> Void = {}) async throws -> LoopbackReceiver {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: fixed.flatMap { NWEndpoint.Port(rawValue: $0.port) } ?? .any)
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = false
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw LoopbackError.starting(error, fixedPort: fixed?.port)
        }
        let queue = DispatchQueue(label: "app.zestmail.oauth-loopback")
        let starter = ListenerStarter(listener: listener, queue: queue, fixedPort: fixed?.port)
        let port = try await starter.start()
        let receiver = LoopbackReceiver(listener: listener, queue: queue, expectedState: expectedState, port: port,
                                        host: fixed == nil ? "127.0.0.1" : "localhost", path: fixed?.path ?? "/",
                                        pages: pages, onStaleCallback: onStaleCallback)
        receiver.activate()
        return receiver
    }

    private func activate() {
        queue.async { [self] in
            self.listener.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    self?.finish(.failure(LoopbackError.listenerFailed(String(describing: error))))
                }
            }
            self.listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
        }
    }

    /// Waits for the code. Cancelling the task closes the listener.
    package func waitForCode() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, any Error>) in
                queue.async {
                    if let result = self.result {
                        continuation.resume(with: result)
                    } else {
                        self.continuation = continuation
                    }
                }
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    package func stop() { finish(.failure(CancellationError())) }

    private func finish(_ outcome: Result<String, any Error>) {
        queue.async {
            guard self.result == nil else { return }
            self.result = outcome
            self.listener.newConnectionHandler = nil
            self.listener.cancel()
            self.continuation?.resume(with: outcome)
            self.continuation = nil
        }
    }

    // MARK: - HTTP

    private func handle(_ connection: NWConnection) {
        guard result == nil else { connection.cancel(); return }
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil || isComplete || error != nil || buffer.count > 16_384 {
                self.respond(to: buffer, on: connection)
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: Data, on connection: NWConnection) {
        let firstLine = String(decoding: request.prefix(4096), as: UTF8.self)
            .split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET",
              let components = URLComponents(string: "http://127.0.0.1" + parts[1]) else {
            send(status: "400 Bad Request", body: Page.invalid, on: connection)
            return
        }
        guard components.path == path || (path == "/" && components.path.isEmpty) else {
            send(status: "404 Not Found", body: Page.invalid, on: connection)
            return
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }

        // Ignore a foreign or outdated state and keep waiting for the real response
        guard let state = value("state"), constantTimeEqual(state, expectedState) else {
            onStaleCallback()
            send(status: "400 Bad Request", body: Page.invalid, on: connection)
            return
        }
        if let error = value("error") {
            send(status: "200 OK", body: Page.page(pages.cancelled, Page.goBack), on: connection)
            finish(.failure(error == "access_denied" ? CancellationError() : LoopbackError.refused(code: error, description: value("error_description"))))
            return
        }
        guard let code = value("code"), !code.isEmpty else {
            send(status: "400 Bad Request", body: Page.invalid, on: connection)
            return
        }
        send(status: "200 OK", body: Page.page(pages.success, Page.goBack), on: connection)
        finish(.success(code))
    }

    private func send(status: String, body: String, on connection: NWConnection) {
        let bodyData = Data(body.utf8)
        let head = "HTTP/1.1 \(status)\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(bodyData.count)\r\n"
            + "Cache-Control: no-store\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + bodyData, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    enum Page {
        static func page(_ title: String, _ text: String) -> String {
            """
            <!doctype html><html><head><meta charset="utf-8"><title>\(title)</title>
            <style>body{font:16px -apple-system,system-ui,sans-serif;display:flex;align-items:center;justify-content:center;height:90vh;margin:0;color:#222;background:#fafafa}
            @media (prefers-color-scheme:dark){body{color:#eee;background:#1e1e1e}}main{text-align:center}h1{font-size:22px;font-weight:600}</style>
            </head><body><main><h1>\(title)</h1><p>\(text)</p></main></body></html>
            """
        }
        static let goBack = "You can close this tab and return to ZestMail."
        static let invalid = page("ZestMail", "This link isn’t valid. Return to ZestMail and try signing in again.")
    }
}

extension LoopbackError {
    /// A taken port is told apart from the rest: the user can free it, and only a fixed port can be taken.
    fileprivate static func starting(_ error: any Error, fixedPort: UInt16?) -> LoopbackError {
        if let fixedPort, case .posix(.EADDRINUSE)? = error as? NWError { return .portInUse(fixedPort) }
        return .listenerFailed(String(describing: error))
    }
}

/// Waits for the .ready state of NWListener and returns the chosen port.
private final class ListenerStarter: @unchecked Sendable {
    private let listener: NWListener
    private let queue: DispatchQueue
    private let fixedPort: UInt16?
    private var continuation: CheckedContinuation<UInt16, any Error>?

    init(listener: NWListener, queue: DispatchQueue, fixedPort: UInt16?) {
        self.listener = listener; self.queue = queue; self.fixedPort = fixedPort
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
            queue.async {
                self.continuation = continuation
                self.listener.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        self.resume(.success(self.listener.port?.rawValue ?? 0))
                    case .failed(let error):
                        self.resume(.failure(LoopbackError.starting(error, fixedPort: self.fixedPort)))
                    case .waiting(let error):
                        self.listener.cancel()
                        self.resume(.failure(LoopbackError.starting(error, fixedPort: self.fixedPort)))
                    default:
                        break
                    }
                }
                // Don't accept connections until the listener is handed to the receiver
                self.listener.newConnectionHandler = { $0.cancel() }
                self.listener.start(queue: self.queue)
            }
        }
    }

    private func resume(_ result: Result<UInt16, any Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}
