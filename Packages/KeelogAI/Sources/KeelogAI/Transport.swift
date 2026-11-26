import Foundation
import KeelogKeychain
import os

/// Shared HTTP transport for both wires (WI-006 card "Transport shared"):
/// URLSession with request timeouts, 429/5xx/network exponential backoff
/// (1s, 2s, 4s; ≤4 attempts) honoring `Retry-After`, typed `KeelogError`
/// mapping (§14), insecure-URL pre-flight refusal (§10), and mandatory
/// redaction of anything that reaches logs or error messages (§14).
///
/// Test seams (docs/04 §4.2): `session` (URLProtocol-injected configuration),
/// `sleeper` (injected clock for backoff timing), `logSink` (captured log
/// lines for the sentinel-secret test).
public struct ProviderTransport: Sendable {
    public struct RetryPolicy: Sendable, Equatable {
        /// Total attempts including the first (arch §10: "≤4 attempts").
        public var maxAttempts: Int
        /// Sleep after attempt N (1-based) when no `Retry-After` is present.
        public var backoff: [TimeInterval]
        /// Upper clamp for a server-supplied `Retry-After` (seconds).
        public var maxRetryAfter: TimeInterval

        public init(
            maxAttempts: Int = 4,
            backoff: [TimeInterval] = [1, 2, 4],
            maxRetryAfter: TimeInterval = 60
        ) {
            self.maxAttempts = maxAttempts
            self.backoff = backoff
            self.maxRetryAfter = maxRetryAfter
        }
    }

    public typealias Sleeper = @Sendable (TimeInterval) async -> Void
    public typealias LogSink = @Sendable (String) -> Void

    public let session: URLSession
    public let retry: RetryPolicy
    public let sleeper: Sleeper
    public let logSink: LogSink

    let redaction: SecretRedaction
    /// Secrets held by the owning client, for stateless redaction of every
    /// outbound string even when the shared registry lacks them.
    let secrets: [String]

    /// 30s connect / 300s request (card). URLSession has no separate
    /// connect-timeout knob — `timeoutIntervalForRequest` bounds the whole
    /// attempt including connection (documented deviation).
    public static func defaultSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 600
        config.urlCache = nil
        config.httpCookieStorage = nil
        return config
    }

    public init(
        session: URLSession? = nil,
        retry: RetryPolicy = RetryPolicy(),
        sleeper: Sleeper? = nil,
        logSink: LogSink? = nil,
        redaction: SecretRedaction = .shared,
        secrets: [String] = []
    ) {
        self.session = session ?? URLSession(configuration: Self.defaultSessionConfiguration())
        self.retry = retry
        self.sleeper = sleeper ?? { seconds in
            guard seconds > 0 else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        self.logSink = logSink ?? { line in
            Logger(subsystem: "com.keelog.app", category: "provider")
                .log("\(line, privacy: .public)")
        }
        self.redaction = redaction
        self.secrets = secrets
    }

    // MARK: - Request execution

    /// Performs `{method} {baseURL}{path}` with the retry policy. Returns
    /// `(status, body)` for any final 2xx response; every failure path
    /// throws a typed, secret-free `KeelogError` (§14).
    public func execute(
        method: String,
        path: String,
        headers: [String: String],
        body: JSONValue?,
        baseURL: URL,
        allowInsecure: Bool
    ) async throws -> (status: Int, body: Data) {
        let url = try Self.validatedURL(base: baseURL, path: path, allowInsecure: allowInsecure)
        var lastFailure: KeelogError = .provider(.transport("AI helper request never ran."))

        for attempt in 1...retry.maxAttempts {
            let request = try makeRequest(
                method: method, url: url, headers: headers, body: body)
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw KeelogError.provider(.transport(
                        "AI helper replied without an HTTP status."))
                }
                switch http.statusCode {
                case 200..<300:
                    return (http.statusCode, data)
                case 401, 403:
                    // Never retried, never carrying the secret (§14).
                    throw KeelogError.provider(.unauthorized(
                        "The access code for this AI helper was rejected. "
                        + "Check the code entered in Settings › AI helper."))
                case 429:
                    lastFailure = .provider(.rateLimited("The AI helper is busy (rate limit)."))
                    if attempt < retry.maxAttempts {
                        let wait = Self.retryAfter(from: http, clamp: retry.maxRetryAfter)
                            ?? backoffDelay(forNextAttempt: attempt)
                        log("provider retry \(attempt)/\(retry.maxAttempts) after HTTP 429, waiting \(wait)s")
                        await sleeper(wait)
                        continue
                    }
                case 500...599:
                    lastFailure = .provider(.server(
                        status: http.statusCode, message: excerpt(data)))
                    if attempt < retry.maxAttempts {
                        let wait = backoffDelay(forNextAttempt: attempt)
                        log("provider retry \(attempt)/\(retry.maxAttempts) after HTTP \(http.statusCode), waiting \(wait)s")
                        await sleeper(wait)
                        continue
                    }
                default:
                    // Other 4xx: retrying cannot help.
                    throw KeelogError.provider(.server(
                        status: http.statusCode, message: excerpt(data)))
                }
            } catch let error as KeelogError {
                throw error // typed mapping wins immediately (incl. unauthorized)
            } catch is CancellationError {
                throw KeelogError.provider(.transport("Request cancelled."))
            } catch let error as URLError where error.code == .cancelled {
                throw KeelogError.provider(.transport("Request cancelled."))
            } catch let error as URLError {
                lastFailure = .provider(.transport(
                    "Could not reach the AI helper (\(error.code == .timedOut ? "timed out" : "connection problem"))."))
                if attempt < retry.maxAttempts {
                    let wait = backoffDelay(forNextAttempt: attempt)
                    log("provider retry \(attempt)/\(retry.maxAttempts) after network error \(error.code.rawValue), waiting \(wait)s")
                    await sleeper(wait)
                    continue
                }
            } catch {
                // Decoding-level surprises in URLSession plumbing: transport-class.
                lastFailure = .provider(.transport("AI helper request failed."))
                if attempt < retry.maxAttempts {
                    let wait = backoffDelay(forNextAttempt: attempt)
                    log("provider retry \(attempt)/\(retry.maxAttempts) after unexpected error, waiting \(wait)s")
                    await sleeper(wait)
                    continue
                }
            }
        }
        throw lastFailure
    }

    // MARK: - URL policy

    /// Pre-flight refusal *before any request leaves the process*: invalid
    /// URL, or cleartext `http://` without `allowInsecure` (§10).
    static func validatedURL(base: URL, path: String, allowInsecure: Bool) throws -> URL {
        let scheme = base.scheme?.lowercased()
        guard scheme == "https" || (scheme == "http" && allowInsecure) else {
            if scheme == "http" {
                throw KeelogError.provider(.transport(
                    "Cleartext http:// endpoints need the explicit allow-insecure option on this endpoint."))
            }
            throw KeelogError.provider(.transport(
                "Endpoint URL scheme '\(base.scheme ?? "?")' is not supported; use https."))
        }
        var absolute = base.absoluteString
        while absolute.hasSuffix("/") { absolute = String(absolute.dropLast()) }
        // Tolerate the `https://host/v1` base convention (the convention our
        // own AI-helper example and every OpenAI-style config use): when the
        // base already ends in /v1 and the adapter path re-opens with /v1/,
        // don't double it. User repro 2026-11-26: a `…/v1` base on the
        // Anthropic wire produced /v1/v1/messages → HTTP 404.
        if path.hasPrefix("/v1/"), absolute.hasSuffix("/v1") {
            absolute += path.dropFirst(3)
        } else {
            absolute += path
        }
        guard let url = URL(string: absolute) else {
            throw KeelogError.provider(.transport("Endpoint URL could not be parsed."))
        }
        return url
    }

    func makeRequest(
        method: String,
        url: URL,
        headers: [String: String],
        body: JSONValue?
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try body.canonicalData()
        }
        return request
    }

    // MARK: - Redaction + logging (mandatory middleware, §14)

    func scrub(_ message: String) -> String {
        let stateless = SecretRedaction.redact(message, secrets: secrets)
        return redaction.redact(stateless)
    }

    func log(_ line: String) {
        logSink(scrub(line))
    }

    /// Body excerpt safe for error messages: length-capped + scrubbed.
    func excerpt(_ data: Data, limit: Int = 300) -> String {
        let text = String(decoding: data.prefix(limit), as: UTF8.self)
            .replacingOccurrences(of: "\n", with: " ")
        return scrub(text)
    }

    /// `Retry-After` header (delta-seconds form; HTTP-date tolerated via
    /// `DateFormatter`) clamped to `retry.maxRetryAfter`. Nil when absent.
    static func retryAfter(from response: HTTPURLResponse, clamp: TimeInterval) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?
            .trimmingCharacters(in: .whitespaces), !raw.isEmpty
        else { return nil }
        if let seconds = TimeInterval(raw) {
            return min(max(seconds, 0), clamp)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: raw) {
            return min(max(date.timeIntervalSinceNow, 0), clamp)
        }
        return nil
    }

    func backoffDelay(forNextAttempt attempt: Int) -> TimeInterval {
        // attempt = attempts completed so far (1 after the first try)
        guard retry.backoff.indices.contains(attempt - 1) else {
            return retry.backoff.last ?? 0
        }
        return retry.backoff[attempt - 1]
    }
}
