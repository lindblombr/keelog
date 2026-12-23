import Foundation
import os

/// Keelog's own web browsing for helpers that cannot search: the APP does
/// the searching and page-reading (URLSession only — Apple's framework,
/// zero third-party deps), and the helper afterward reads exactly what
/// Keelog fetched, the same way it reads manual chunks in
/// `ManualLearningPipeline`. Nothing here is ever stored in SQLite beyond
/// what the existing offers/enrich paths already store; the whole lookup
/// lives and dies inside one run.
///
/// Two seams keep it testable:
/// - ``WebFetcher`` — one GET, one response. Tests hand it canned HTML;
///   production uses ``URLSessionWebFetcher`` (10 s per request, 400 KB
///   per response, http/https only, honest User-Agent, no cookies).
/// - The parse helpers are plain static functions over HTML strings —
///   forgiving NSRegularExpression passes, never a parser dependency.

// MARK: - Fetch seam

/// One URL in, one response out. Implementations must follow redirects
/// themselves (or refuse them) and must never load subresources: Keelog
/// reads page HTML text, never images or scripts.
public protocol WebFetcher: Sendable {
    func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse)
}

/// Errors for the native lookup. Never carries page content or URLs with
/// query strings — these flow into copy paths that only ever print the
/// honest general reason.
public enum WebLookupError: Error, Equatable, Sendable {
    case unsupportedScheme
    case unsafeTarget
    case notAnHTTPResponse
    case httpStatus(Int)
    case tooManyRedirects
}

/// The production fetcher: `URLSession` with a 10-second per-request
/// timeout, a hard 400 KB cap per response (the read loop stops early),
/// http/https only on the initial URL AND every redirect hop, cookies
/// off, cache off, and an honest User-Agent that says who is reading and
/// why. Subresources (images, JS) are never fetched — Keelog reads HTML
/// text with regexes, so there is nothing to render.
public struct URLSessionWebFetcher: WebFetcher {
    public static let userAgent = "Keelog/1.0 (maintenance tracker; reading pages to summarize)"
    public static let timeoutSeconds: TimeInterval = 10
    /// Hard cap per response body. Anything past it is not Keelog's problem.
    public static let byteCap = 400_000
    /// Redirect hops to follow before giving up (DDG's own redirect is
    /// one hop; sites bounce occasionally).
    public static let maxRedirects = 5

    public var resolver: WebAddressResolver

    public init(resolver: @escaping WebAddressResolver = SystemWebAddressResolver.resolve) {
        self.resolver = resolver
    }

    static func isSafeRedirect(
        _ url: URL?, resolver: WebAddressResolver
    ) -> Bool {
        guard let url else { return false }
        return WebLookupSecurity.isSafeURL(url, resolver: resolver)
    }

    public func fetch(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        let safe = await Task.detached {
            WebLookupSecurity.isSafeURL(url, resolver: resolver)
        }.value
        guard safe else { throw WebLookupError.unsafeTarget }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.timeoutSeconds
        config.timeoutIntervalForResource = Self.timeoutSeconds * 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        let session = URLSession(
            configuration: config,
            delegate: RedirectGuard(maxRedirects: Self.maxRedirects, resolver: resolver),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, timeoutInterval: Self.timeoutSeconds)
        request.httpMethod = "GET"
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,text/plain;q=0.9,*/*;q=0.2", forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.httpBody = nil

        // `bytes(for:)` streams; breaking out of the loop cancels the
        // task, so an over-cap response is abandoned, not buffered.
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw WebLookupError.notAnHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw WebLookupError.httpStatus(http.statusCode)
        }
        var data = Data()
        for try await byte in stream {
            data.append(byte)
            if data.count >= Self.byteCap { break }
        }
        return (data, http)
    }

    static func isHTTP(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    }
}

/// Rejects non-http(s) redirect targets and hop overflow. NSObject because
/// URLSession's delegate protocol is Objective-C shaped.
private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let maxRedirects: Int
    private let resolver: WebAddressResolver
    private let hops = OSAllocatedUnfairLock(initialState: 0)

    init(maxRedirects: Int, resolver: @escaping WebAddressResolver) {
        self.maxRedirects = maxRedirects
        self.resolver = resolver
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              URLSessionWebFetcher.isSafeRedirect(url, resolver: resolver)
        else {
            completionHandler(nil)
            return
        }
        let count = hops.withLock { hop in
            hop += 1
            return hop
        }
        completionHandler(count > maxRedirects ? nil : request)
    }
}

// MARK: - Findings

/// What one native lookup turned up: the search-result list (titles,
/// links, snippets — max 10) and the top pages Keelog actually read
/// (max 4, ≤ 6 000 chars each, ≤ 20 000 in total).
public struct WebFindings: Sendable, Equatable {
    public struct Result: Sendable, Equatable {
        public var title: String
        public var url: URL?
        public var snippet: String

        public init(title: String, url: URL?, snippet: String) {
            self.title = title
            self.url = url
            self.snippet = snippet
        }
    }

    public struct Page: Sendable, Equatable {
        public var url: URL
        public var text: String

        public init(url: URL, text: String) {
            self.url = url
            self.text = text
        }
    }

    public var results: [Result]
    public var pages: [Page]

    public init(results: [Result] = [], pages: [Page] = []) {
        self.results = results
        self.pages = pages
    }

    /// "Zero usable results" — the shape that triggers the honest
    /// can't-reach-the-web copy.
    public var isEmpty: Bool { results.isEmpty }

    /// The one-line summary for the call log + Activity helper lane:
    /// what Keelog did, in the owner's words, with the page count.
    public var summaryLine: String {
        "looked up on the web · \(pages.count) page\(pages.count == 1 ? "" : "s") read"
    }
}

// MARK: - The lookup itself

/// Search DuckDuckGo's no-JS endpoints, parse the result list, read the
/// top pages, and hand the whole bundle back as plain text. Every failure
/// mode (endpoint down, parse to nothing, all page fetches failing)
/// collapses into `WebFindings.isEmpty` or an empty `pages` list — this
/// type never throws past `lookUp`, so callers show one honest sentence
/// instead of an error taxonomy.
public struct NativeWebLookup: Sendable {
    /// Results to keep per run.
    public static let resultLimit = 10
    /// Pages to actually read per run (fetched concurrently).
    public static let pageLimit = 4
    /// Text cap per page fed to the helper.
    public static let perPageCharCap = 6_000
    /// Text cap for ALL pages combined (the ChatRequest context budget).
    public static let totalCharCap = 20_000
    /// Snippets are a tasting menu, not a course.
    public static let snippetCharCap = 400

    public var fetcher: any WebFetcher

    public init(fetcher: any WebFetcher = URLSessionWebFetcher()) {
        self.fetcher = fetcher
    }

    // MARK: Search endpoints (no-JS HTML surfaces — no JS, no images, no
    // cookies; exactly what a text reader wants)

    static func searchURL(endpoint: String, query: String) -> URL? {
        guard var components = URLComponents(
            string: "https://\(endpoint)/"
        ) else { return nil }
        components.path = endpoint.hasPrefix("lite.") ? "/lite/" : "/html/"
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        return components.url
    }

    /// `lookUp` never throws: a search that cannot be reached or parsed
    /// returns zero findings, and the caller shows the honest copy.
    public func lookUp(query: String) async -> WebFindings {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return WebFindings() }
        var results: [WebFindings.Result] = []
        // lite first (cheapest, tidiest), the html surface as fallback —
        // both are DuckDuckGo's no-JS endpoints, class names differ.
        for endpoint in ["lite.duckduckgo.com", "html.duckduckgo.com"] {
            guard let url = Self.searchURL(endpoint: endpoint, query: trimmed),
                  let (data, _) = try? await fetcher.fetch(url)
            else { continue }
            let html = String(decoding: data, as: UTF8.self)
            results = Self.parseResults(html: html)
            if !results.isEmpty { break }
        }
        results = Self.usable(results)
        guard !results.isEmpty else { return WebFindings() }

        // Read the top pages concurrently; one page failing skips that
        // page, never the run.
        let toFetch = results.prefix(Self.pageLimit).compactMap(\.url).prefix(Self.pageLimit)
        var pages: [WebFindings.Page] = []
        await withTaskGroup(of: (Int, WebFindings.Page?).self) { group in
            for (index, url) in toFetch.enumerated() {
                group.addTask {
                    guard let (data, _) = try? await self.fetcher.fetch(url) else {
                        return (index, nil)
                    }
                    let text = Self.plainText(fromHTML: String(decoding: data, as: UTF8.self))
                    guard !text.isEmpty else { return (index, nil) }
                    return (index, WebFindings.Page(
                        url: url, text: String(text.prefix(Self.perPageCharCap))
                    ))
                }
            }
            var resolved: [(Int, WebFindings.Page)] = []
            for await (index, page) in group {
                if let page { resolved.append((index, page)) }
            }
            // Result order, per-page cap already applied inside the task;
            // trim the WHOLE set to the shared ChatRequest budget here so
            // `WebFindings` never carries more than `totalCharCap`.
            var used = 0
            for page in resolved.sorted(by: { $0.0 < $1.0 }).map(\.1) {
                let room = Self.totalCharCap - used
                if room <= 200 { break }
                var kept = page
                if kept.text.count > room { kept.text = String(kept.text.prefix(room)) }
                pages.append(kept)
                used += kept.text.count
            }
        }
        return WebFindings(results: Array(results.prefix(Self.resultLimit)), pages: pages)
    }

    // MARK: Parsing (forgiving regexes over the raw HTML)

    /// One anchor: attrs + inner HTML. Attribute order varies between the
    /// two endpoints, so match loosely and inspect the attributes after.
    private static let anchorPattern = try! NSRegularExpression(
        pattern: #"<a\b([^>]*)>(.*?)</a>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let snippetPattern = try! NSRegularExpression(
        // <td class='result-snippet'>… (lite) and
        // <a class="result__snippet …">… (html surface). `[-_]+` because
        // BEM-style classes carry TWO underscores.
        pattern: #"<(td|a|div)\b[^>]*class=['"][^'"]*result[-_]+snippet[^'"]*['"][^>]*>(.*?)</\1>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let hrefPattern = try! NSRegularExpression(
        pattern: #"href=['"]([^'"]+)['"]"#, options: .caseInsensitive
    )
    private static let classPattern = try! NSRegularExpression(
        pattern: #"class=['"]([^'"]+)['"]"#, options: .caseInsensitive
    )
    private static let uddgPattern = try! NSRegularExpression(
        // The redirect wrapper: //duckduckgo.com/l/?uddg=<encoded target>
        pattern: #"[?&]uddg=([^&]+)"#, options: [])

    /// Result links + snippets from either no-JS layout, paired in
    /// document order (both endpoints print link-then-snippet per result).
    public static func parseResults(html: String) -> [WebFindings.Result] {
        let text = html as NSString
        let full = NSRange(location: 0, length: text.length)
        var links: [(url: URL?, title: String)] = []
        for match in anchorPattern.matches(in: html, range: full) {
            let attrs = text.substring(with: match.range(at: 1))
            guard let css = firstMatch(classPattern, in: attrs),
                  css.contains("result-link") || css.contains("result__a")
            else { continue }
            guard let rawHref = firstMatch(hrefPattern, in: attrs) else { continue }
            let inner = text.substring(with: match.range(at: 2))
            links.append((
                resultURL(fromHref: rawHref),
                decodeEntities(stripTags(inner))
            ))
        }
        var snippets: [String] = []
        for match in snippetPattern.matches(in: html, range: full) {
            snippets.append(decodeEntities(stripTags(text.substring(with: match.range(at: 2)))))
        }
        return links.enumerated().map { index, link in
            WebFindings.Result(
                title: link.title,
                url: link.url,
                snippet: index < snippets.count
                    ? String(snippets[index].prefix(snippetCharCap))
                    : ""
            )
        }
    }

    /// `uddg=<encoded>` wins (decoded once), otherwise the href itself;
    /// scheme-relative hrefs resolve against https.
    public static func resultURL(fromHref href: String) -> URL? {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let encoded = firstMatch(uddgPattern, in: trimmed),
           let decoded = encoded.removingPercentEncoding,
           let url = URL(string: decoded), url.host != nil {
            return url
        }
        if let url = URL(string: trimmed), url.host != nil { return url }
        if trimmed.hasPrefix("//"), let url = URL(string: "https:" + trimmed), url.host != nil {
            return url
        }
        return nil
    }

    /// Dedupe by host+path and drop the noise every DDG page carries:
    /// DuckDuckGo's own pages and Yahoo/Bing help articles.
    public static func usable(_ results: [WebFindings.Result]) -> [WebFindings.Result] {
        var seen = Set<String>()
        return results.compactMap { result in
            guard let url = result.url, let host = url.host?.lowercased() else { return nil }
            let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let path = url.path.lowercased()
            if bare == "duckduckgo.com" || bare.hasSuffix(".duckduckgo.com") { return nil }
            if (bare == "yahoo.com" || bare.hasSuffix(".yahoo.com")
                    || bare == "bing.com" || bare.hasSuffix(".bing.com")),
               bare.contains("help") || path.contains("help") { return nil }
            let key = bare + path
            guard seen.insert(key).inserted else { return nil }
            return result
        }
    }

    /// HTML → readable plain text: script/style CONTENTS go first (a
    /// JS blob is not a paragraph), then comments, then every remaining
    /// tag becomes a space, entities decode, whitespace collapses.
    public static func plainText(fromHTML html: String) -> String {
        var text = html
        for pattern in [
            #"(?is)<script\b[^>]*>.*?</script>"#,
            #"(?is)<style\b[^>]*>.*?</style>"#,
            #"(?is)<noscript\b[^>]*>.*?</noscript>"#,
            #"(?s)<!--.*?-->"#,
        ] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            text = regex.stringByReplacingMatches(
                in: text, range: NSRange(location: 0, length: (text as NSString).length),
                withTemplate: " "
            )
        }
        text = stripTags(text)
        text = decodeEntities(text)
        let pieces = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
        return pieces.joined(separator: " ")
    }

    /// Drop every tag (nothing left to decode inside them).
    private static func stripTags(_ html: String) -> String {
        guard let tags = try? NSRegularExpression(
            pattern: #"(?s)<[^>]*>"#, options: []
        ) else { return html }
        // `[^>]*` cannot match across a `>`, so a stray `<` in prose
        // ("3 < 5") simply does not match — nothing to destroy.
        return tags.stringByReplacingMatches(
            in: html, range: NSRange(location: 0, length: (html as NSString).length),
            withTemplate: " "
        )
    }

    /// Named entities that actually show up in listings, plus numeric
    /// `&#…;` / `&#x…;`. Unknown entities stay as-is — never a crash.
    public static func decodeEntities(_ text: String) -> String {
        var out = text
        let named: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&apos;", "'"), ("&#39;", "'"), ("&nbsp;", " "),
            ("&ndash;", "–"), ("&mdash;", "—"), ("&hellip;", "…"),
            ("&rsquo;", "'"), ("&lsquo;", "'"), ("&rdquo;", "\""), ("&ldquo;", "\""),
            ("&deg;", "°"), ("&times;", "×"),
        ]
        for (entity, replacement) in named {
            out = out.replacingOccurrences(of: entity, with: replacement)
        }
        guard let numeric = try? NSRegularExpression(pattern: #"&#([xX]?)([0-9A-Fa-f]+);"#) else {
            return out
        }
        let ns = out as NSString
        var result = ""
        var cursor = 0
        for match in numeric.matches(in: out, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let hex = ns.substring(with: match.range(at: 2))
            let isHex = !ns.substring(with: match.range(at: 1)).isEmpty
            let scalarValue = isHex ? UInt32(hex, radix: 16) : UInt32(hex)
            if let value = scalarValue, let scalar = Unicode.Scalar(value) {
                result += String(Character(scalar))
            } else {
                // Out-of-range number: leave the text as printed.
                result += ns.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    // MARK: Findings → prompt context

    /// The extra user-message context: what was found, what was read.
    /// Page text rides under a hard total budget — the helper reads only
    /// what fits.
    public static func findingsText(
        _ findings: WebFindings, nonce: String = UUID().uuidString
    ) -> String {
        let intro = "Latest pages found for this part — Keelog fetched these from the web just now. "
            + "You did not browse; work ONLY from the material below."
        var bodyLines: [String] = []
        for (index, result) in findings.results.prefix(resultLimit).enumerated() {
            var line = "\(index + 1). \(result.title)"
            if let url = result.url { line += " — \(url.absoluteString)" }
            bodyLines.append(line)
            if !result.snippet.isEmpty { bodyLines.append("   \(result.snippet)") }
        }
        var used = intro.count + bodyLines.reduce(0) { $0 + $1.count }
        for (index, page) in findings.pages.enumerated() {
            let header = "\nPage \(index + 1) — \(page.url.absoluteString)"
            let budget = totalCharCap - used
            if budget <= 200 { break }
            let text = String(page.text.prefix(min(perPageCharCap, budget)))
            bodyLines.append(header)
            bodyLines.append(text)
            used += header.count + text.count
        }
        let wrapped = WebLookupSecurity.wrapUntrustedContent(
            nonce: nonce, source: "native web lookup", body: bodyLines.joined(separator: "\n")
        )
        return intro + "\n" + wrapped
    }

    private static func firstMatch(_ regex: NSRegularExpression, in text: String) -> String? {
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length))
        else { return nil }
        return ns.substring(with: match.range(at: 1))
    }
}
