import NIOHTTP1

/// The pre-upgrade gate: everything decided from the upgrade request's own headers, before the
/// handshake completes. A request that fails it is answered with plain HTTP and closed, so a client
/// that was never going to be allowed never sees a frame.
///
/// Pure and synchronous on purpose: it is testable without a socket, and the token it compares
/// against is value-captured when the server starts.
enum UpgradeAuthorization {

    /// Why an upgrade was refused, or `nil` when it was not.
    enum Refusal: Equatable {
        case unauthorized
        case forbiddenOrigin
    }

    static func refusal(for head: HTTPRequestHead, token: String?) -> Refusal? {
        guard isOriginAllowed(head.headers, tokenConfigured: token != nil) else { return .forbiddenOrigin }
        guard isAuthorized(head.headers, token: token) else { return .unauthorized }
        return nil
    }

    // MARK: - Origin

    /// Binding to loopback is not a boundary against a web page: a WebSocket handshake is exempt from
    /// the same-origin policy and from CORS preflight, so any site the user happens to visit can
    /// connect to `ws://127.0.0.1:<port>`, scan for this one, and drive the engine — start a turn,
    /// read the transcript, change the policy. The MCP listener this facade takes its threat model
    /// from gates on `Origin` for the same reason, and unlike a bearer token that gate costs the
    /// consumer nothing.
    ///
    /// Allowed: no `Origin` at all (a native client — the browser is what attaches one), `file://`
    /// (an Electron renderer or a local page), and any loopback origin (a local dev server). A
    /// sandboxed-iframe `Origin: null` handshake is refused unless the server requires a bearer
    /// token.
    static func isOriginAllowed(_ headers: HTTPHeaders, tokenConfigured: Bool) -> Bool {
        guard let origin = headers.first(name: "Origin") else { return true }
        return isLocalOrigin(origin, tokenConfigured: tokenConfigured)
    }

    static func isLocalOrigin(_ origin: String, tokenConfigured: Bool) -> Bool {
        let origin = origin.lowercased()
        if origin == "null" { return tokenConfigured }
        if origin.hasPrefix("file://") { return true }

        guard let separator = origin.range(of: "://") else { return false }
        let authority = origin[separator.upperBound...]

        // An origin is `scheme "://" host [":" port]` — RFC 6454 gives it no userinfo — so an
        // authority carrying one is not the host it appears to end in, and reading a host out of it
        // would be reading the wrong half.
        guard !authority.contains("@") else { return false }

        // A bracketed IPv6 literal is why the port cannot simply be split off at the first colon.
        let host: Substring
        if authority.hasPrefix("["), let end = authority.firstIndex(of: "]") {
            // What follows the literal must be a port or nothing. Taking the bracketed prefix and
            // ignoring the rest would read `[::1].evil.example` — a host somebody else owns — as
            // loopback, which is the one mistake this gate exists to not make.
            let trailing = authority[authority.index(after: end)...]
            guard trailing.isEmpty || trailing.hasPrefix(":") else { return false }
            host = authority[...end]
        } else {
            host = authority.prefix { $0 != ":" }
        }
        return host == "localhost" || host == "127.0.0.1" || host == "[::1]"
    }

    // MARK: - Bearer

    /// `true` when no token is configured — an unauthenticated loopback socket is the default, and
    /// this function is not the place that decides whether that is acceptable.
    static func isAuthorized(_ headers: HTTPHeaders, token: String?) -> Bool {
        guard let token else { return true }
        guard let header = headers.first(name: "Authorization") else { return false }

        let parts = header.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bearer" else { return false }
        return constantTimeEquals(String(parts[1]), token)
    }

    /// Compares in time independent of where the two inputs first differ, so the token cannot be
    /// recovered byte by byte from response timing. Always walks the full length of the longer
    /// input; a length mismatch is folded in rather than returned early.
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference: UInt8 = left.count == right.count ? 0 : 1
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= (a ^ b)
        }
        return difference == 0
    }
}
