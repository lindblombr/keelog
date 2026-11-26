import Foundation
import Testing
@testable import KeelogAI

// MARK: - URLProtocol fake (docs/04 §4.2: zero real network in this package)

/// Per-host scripted URLProtocol fake. Tests `register(host:)` a unique host
/// (never resolved — the protocol answers before DNS), script replies FIFO,
/// and read back `capturedRequests(host:)`. Per-host state keeps suites
/// safely parallel under Swift Testing.
final class MockURLProtocol: URLProtocol {
    struct Reply {
        var status: Int = 200
        var body: String = ""
        var headers: [String: String] = [:]
        var networkError: (any Error)?
    }

    struct Captured: Sendable {
        var method: String
        var url: String
        var headers: [String: String]   // lower-cased names
        var body: String?

        var jsonBody: JSONValue? { body.flatMap { try? JSONValue.decode($0) } }
        func header(_ name: String) -> String? { headers[name.lowercased()] }
    }

    struct Server {
        var replies: [Reply] = []
        var captured: [Captured] = []
    }

    // Lock-guarded box (NSLock discipline inside; @unchecked is honest here).
    private static let registry = RegistryBox()

    private final class RegistryBox: @unchecked Sendable {
        let lock = NSLock()
        var servers: [String: Server] = [:]
    }

    private static func mutateReturn<T>(_ body: (inout [String: Server]) -> T) -> T {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        return body(&registry.servers)
    }

    private static func read<T>(_ body: ([String: Server]) -> T) -> T {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        return body(registry.servers)
    }

    static func register(host: String, replies: [Reply] = []) {
        mutateReturn { $0[host] = Server(replies: replies) }
    }

    static func capturedRequests(host: String) -> [Captured] {
        read { $0[host]?.captured ?? [] }
    }

    static func unregister(host: String) {
        mutateReturn { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] {
            headers[name.lowercased()] = value
        }
        let capture = Captured(
            method: request.httpMethod ?? "GET",
            url: url.absoluteString,
            headers: headers,
            body: Self.bodyString(request))
        let reply: Reply = MockURLProtocol.mutateReturn { registry in
            guard var server = registry[host] else {
                return Reply(status: 599, body: #"{"mock":"no server registered"}"#)
            }
            server.captured.append(capture)
            let next = server.replies.isEmpty
                ? Reply(status: 599, body: #"{"mock":"script exhausted"}"#)
                : server.replies.removeFirst()
            registry[host] = server
            return next
        }
        if let error = reply.networkError {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(
            url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
            headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let data = Data(reply.body.utf8)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession may hand httpBody to us as a stream — read both forms.
    private static func bodyString(_ request: URLRequest) -> String? {
        if let body = request.httpBody {
            return String(decoding: body, as: UTF8.self)
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(contentsOf: buffer[..<read])
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Shared test helpers

enum TestHelp {
    /// URLSession wired to the mock protocol only.
    static func mockSession() -> URLSession {
        let config = ProviderTransport.defaultSessionConfiguration()
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// Canonical string for expected-body byte comparisons (same encoder the
    /// transport uses; the literals themselves are hand-authored in tests).
    static func canonical(_ value: JSONValue) -> String {
        (try? value.canonicalString()) ?? "<unencodable>"
    }

    /// Asserts a specific `KeelogError` shape.
    static func expectKeelogError(
        _ name: String,
        matching isKind: @Sendable (KeelogError) -> Bool,
        _ operation: () async throws -> Void,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        do {
            try await operation()
            Issue.record("expected KeelogError.\(name), but nothing threw",
                         sourceLocation: sourceLocation)
        } catch let error as KeelogError {
            if !isKind(error) {
                Issue.record("expected KeelogError.\(name), got: \(error)",
                             sourceLocation: sourceLocation)
            }
        } catch {
            Issue.record("expected KeelogError.\(name), got other error: \(error)",
                         sourceLocation: sourceLocation)
        }
    }

    /// Base URL on a registered mock host.
    static func mockBase(_ host: String, path: String = "/v1") -> URL {
        URL(string: "https://\(host)\(path)")!
    }
}

/// Injectable clock recorder for backoff-timing assertions (docs/04 §4.2
/// "retry counts/backoff timing (injected clock)").
actor DelayRecorder {
    private(set) var delays: [TimeInterval] = []

    nonisolated func sleeper() -> ProviderTransport.Sleeper {
        { [self] seconds in await self.record(seconds) }
    }

    private func record(_ seconds: TimeInterval) { delays.append(seconds) }
}

/// Injectable log sink capturing every line for sentinel scans.
final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var sink: ProviderTransport.LogSink { { [self] line in self.append(line) } }
    var all: String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }

    private func append(_ line: String) {
        lock.lock(); lines.append(line); lock.unlock()
    }
}
