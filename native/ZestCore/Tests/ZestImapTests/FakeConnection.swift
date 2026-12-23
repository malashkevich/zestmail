import Foundation
import Network
import Synchronization

/// A TCP server on this computer for protocol tests. Everything happens on one queue.
final class FakeListener: @unchecked Sendable {
    let queue = DispatchQueue(label: "fake-mail-server")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: FakeConnection] = [:]
    private(set) var port = 0
    /// With it the server speaks TLS from the first byte.
    var identity: sec_identity_t?
    /// How many connections were opened.
    private(set) var accepted = 0

    /// - Parameter serve: called for every new connection, on the queue.
    func start(_ serve: @escaping @Sendable (FakeConnection) -> Void) async throws {
        var parameters = NWParameters.tcp
        if let identity {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, identity)
            parameters = NWParameters(tls: options)
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            let wrapped = FakeConnection(connection)
            accepted += 1
            connections[ObjectIdentifier(wrapped)] = wrapped
            wrapped.onClose = { [weak self, weak wrapped] in wrapped.map { _ = self?.connections.removeValue(forKey: ObjectIdentifier($0)) } }
            connection.start(queue: queue)
            serve(wrapped)
            wrapped.read()
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let waiting = Mutex<CheckedContinuation<Void, any Error>?>(continuation)
            let finish: @Sendable (Result<Void, any Error>) -> Void = { result in
                waiting.withLock { continuation in continuation?.resume(with: result); continuation = nil }
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let error): finish(.failure(error))
                default: break
                }
            }
            listener.start(queue: queue)
        }
        port = Int(listener.port?.rawValue ?? 0)
    }

    /// On the queue.
    func dropAll() { for connection in Array(connections.values) { connection.drop() } }

    deinit { listener?.cancel(); connections.values.forEach { $0.drop() } }
}

final class FakeConnection: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()
    var isOpen = true
    var onClose: () -> Void = {}
    /// Takes what it understands from the beginning of the buffer; false means more data is needed.
    var consume: (inout Data) -> Bool = { _ in false }

    init(_ connection: NWConnection) { self.connection = connection }

    func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isDone, error in
            guard let self, isOpen else { return }
            if let data { buffer.append(data) }
            while isOpen, !buffer.isEmpty, consume(&buffer) {}
            if isDone || error != nil { drop() } else if isOpen { read() }
        }
    }

    func write(_ text: String) { write(Data(text.utf8)) }
    func write(_ data: Data) { if isOpen { connection.send(content: data, completion: .contentProcessed { _ in }) } }

    func drop() {
        guard isOpen else { return }
        isOpen = false
        connection.cancel()
        onClose()
    }
}

extension Data {
    /// Removes and returns the first line without its ending.
    mutating func takeLine() -> String? {
        guard let end = firstRange(of: Data("\r\n".utf8)) else { return nil }
        let line = String(decoding: self[startIndex..<end.lowerBound], as: UTF8.self)
        self = Data(self[end.upperBound...])
        return line
    }
}
