import dnssd
import Foundation
import Network
import Synchronization
import ZestAuth

/// The real network for discovery. Every question gives up after three seconds: the user is waiting.
struct SystemDiscoveryNetwork: DiscoveryNetwork {
    private static let timeout: TimeInterval = 3
    let http: any HTTPTransport

    init(http: any HTTPTransport = URLSessionTransport()) { self.http = http }

    func text(at url: URL) async -> String? {
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.timeout
        guard let (data, response) = try? await http.send(request), response.statusCode == 200,
              // A redirect must not lead to an unencrypted page
              response.url?.scheme ?? "https" == "https", data.count <= 64 << 10 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func mailExchangers(of domain: String) async -> [String] {
        await DNSQuery.records(domain, type: kDNSServiceType_MX, timeout: Self.timeout)
            .compactMap(DNSRecord.mailExchanger).sorted { $0.preference < $1.preference }
            .map(\.host).filter { !$0.isEmpty }
    }

    func services(_ name: String) async -> [ServiceRecord] {
        await DNSQuery.records(name, type: kDNSServiceType_SRV, timeout: Self.timeout).compactMap(DNSRecord.service)
    }

    func accepts(host: String, port: Int) async -> Bool {
        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        return await firstAnswer(timeout: Self.timeout, otherwise: false) { answer in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: answer(true)
                // .waiting: refused or no such name; it would wait for the network to change
                case .failed, .cancelled, .waiting: answer(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
        } cleanup: { connection.cancel() }
    }

    func isPrivate(host: String) async -> Bool {
        await firstAnswer(timeout: Self.timeout, otherwise: false) { answer in
            DispatchQueue.global(qos: .userInitiated).async { answer(Self.addresses(host).contains(where: PrivateAddress.isPrivate)) }
        } cleanup: {}
    }

    private static func addresses(_ host: String) -> [String] {
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, nil, &list) == 0 else { return [] }
        defer { freeaddrinfo(list) }
        return sequence(first: list, next: { $0?.pointee.ai_next }).compactMap { entry in
            guard let info = entry?.pointee, let address = info.ai_addr else { return nil }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, info.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
    }
}

enum PrivateAddress {
    static func isPrivate(_ address: String) -> Bool {
        if let v4 = IPv4Address(address) { return isPrivate([UInt8](v4.rawValue)) }
        guard let v6 = IPv6Address(address.split(separator: "%").first.map(String.init) ?? address) else { return false }
        let bytes = [UInt8](v6.rawValue)
        if v6.isIPv4Mapped { return isPrivate(Array(bytes.suffix(4))) }
        return v6.isLoopback || v6.isLinkLocal || v6.isAny || bytes[0] & 0xFE == 0xFC
    }

    private static func isPrivate(_ v4: [UInt8]) -> Bool {
        switch (v4[0], v4[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168): true
        case (172, 16...31), (100, 64...127): true
        default: false
        }
    }
}

/// Waits for one answer from a callback, but not longer than the timeout.
private func firstAnswer<T: Sendable>(timeout: TimeInterval, otherwise: T,
                                      _ start: (@escaping @Sendable (T) -> Void) -> Void,
                                      cleanup: @escaping @Sendable () -> Void) async -> T {
    await withCheckedContinuation { continuation in
        let waiting = Mutex<CheckedContinuation<T, Never>?>(continuation)
        let box = AnswerBox(waiting)
        let answer: @Sendable (T) -> Void = { value in
            guard let continuation = box.take() else { return }
            cleanup()
            continuation.resume(returning: value)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { answer(otherwise) }
        start(answer)
    }
}

private final class AnswerBox<T: Sendable>: Sendable {
    private let continuation: Mutex<CheckedContinuation<T, Never>?>
    init(_ continuation: consuming Mutex<CheckedContinuation<T, Never>?>) { self.continuation = continuation }
    func take() -> CheckedContinuation<T, Never>? { continuation.withLock { value in defer { value = nil }; return value } }
}

/// A DNS query through the system resolver.
private enum DNSQuery {
    private final class Answers: Sendable {
        let records = Mutex<[Data]>([])
        let finish: @Sendable ([Data]) -> Void
        init(finish: @escaping @Sendable ([Data]) -> Void) { self.finish = finish }
    }

    /// The system's handle is a plain pointer; it is used only on the query's own queue.
    private final class Handle: @unchecked Sendable { var service: DNSServiceRef? }

    static func records(_ name: String, type: Int, timeout: TimeInterval) async -> [Data] {
        let queue = DispatchQueue(label: "app.zestmail.dns")
        let handle = Handle()
        return await firstAnswer(timeout: timeout, otherwise: []) { answer in
            queue.async {
                let answers = Answers(finish: answer)
                // Balanced in the cleanup below, together with the query itself
                let context = Unmanaged.passRetained(answers)
                let callback: DNSServiceQueryRecordReply = { _, flags, _, error, _, _, _, length, bytes, _, context in
                    guard let context else { return }
                    let answers = Unmanaged<Answers>.fromOpaque(context).takeUnretainedValue()
                    guard error == kDNSServiceErr_NoError else { return answers.finish([]) }
                    if let bytes, flags & kDNSServiceFlagsAdd != 0 {
                        answers.records.withLock { $0.append(Data(bytes: bytes, count: Int(length))) }
                    }
                    if flags & kDNSServiceFlagsMoreComing == 0 { answers.finish(answers.records.withLock { $0 }) }
                }
                // ReturnIntermediates: the answer "there is no such record" instead of silence
                let status = DNSServiceQueryRecord(&handle.service, kDNSServiceFlagsReturnIntermediates | kDNSServiceFlagsTimeout, 0, name,
                                                   UInt16(type), UInt16(kDNSServiceClass_IN), callback, context.toOpaque())
                guard status == kDNSServiceErr_NoError, let service = handle.service else {
                    context.release()
                    return answer([])
                }
                DNSServiceSetDispatchQueue(service, queue)
                // Released after the query is closed, and that happens on this queue
                queue.asyncAfter(deadline: .now() + timeout + 1) {
                    if let service = handle.service { DNSServiceRefDeallocate(service); handle.service = nil }
                    context.release()
                }
            }
        } cleanup: {
            queue.async { if let service = handle.service { DNSServiceRefDeallocate(service); handle.service = nil } }
        }
    }
}

/// The contents of DNS records. Names in them are not compressed: the system has unpacked them.
enum DNSRecord {
    static func mailExchanger(_ data: Data) -> (preference: Int, host: String)? {
        let bytes = [UInt8](data)
        guard bytes.count > 2, let host = name(bytes[2...]) else { return nil }
        return (Int(bytes[0]) << 8 | Int(bytes[1]), host)
    }

    static func service(_ data: Data) -> ServiceRecord? {
        let bytes = [UInt8](data)
        guard bytes.count > 6, let host = name(bytes[6...]) else { return nil }
        func number(_ at: Int) -> Int { Int(bytes[at]) << 8 | Int(bytes[at + 1]) }
        return ServiceRecord(priority: number(0), weight: number(2), port: number(4), target: host)
    }

    private static func name(_ bytes: ArraySlice<UInt8>) -> String? {
        var labels: [String] = [], rest = bytes
        while let length = rest.popFirst() {
            if length == 0 { return labels.joined(separator: ".") }
            guard length < 64, rest.count >= Int(length) else { return nil }
            labels.append(String(decoding: rest.prefix(Int(length)), as: UTF8.self))
            rest = rest.dropFirst(Int(length))
        }
        return nil
    }
}
