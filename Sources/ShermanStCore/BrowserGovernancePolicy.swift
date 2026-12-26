import Foundation

public enum BrowserKind: String, Codable, Equatable, CaseIterable, Sendable {
    case auto
    case safari
    case chrome
    case chromium
}

public enum BrowserNavigationAction: String, Codable, Equatable, CaseIterable, Sendable {
    case goto
    case back
    case forward
    case reload
    case listTabs = "list_tabs"
    case switchTab = "switch_tab"
    case newTab = "new_tab"
}

public enum BrowserDOMReadMode: String, Codable, Equatable, CaseIterable, Sendable {
    case interactive
    case text
    case htmlExcerpt = "html_excerpt"
}

public enum BrowserDomainDecision: Equatable, Sendable {
    case allowed(normalizedHost: String)
    case denied(code: String, reason: String)

    public var isAllowed: Bool {
        if case .allowed = self { return true }
        return false
    }
}

/// Pure, fail-closed URL, domain, and sensitive-field governance policy for `browser.*` tools.
public enum BrowserGovernancePolicy {
    public static let allowedSchemes: Set<String> = ["http", "https"]

    /// Default high-risk domains blocked unless overridden by explicit policy design.
    /// Covers major SSO/identity logins, password managers, banking/brokerage, and payment portals.
    public static let defaultDeniedDomains: [String] = [
        // Identity / SSO / Account portals
        "accounts.google.com",
        "login.microsoftonline.com",
        "login.live.com",
        "account.live.com",
        "appleid.apple.com",
        "idmsa.apple.com",
        "iforgot.apple.com",
        "okta.com",
        "oktapreview.com",
        "auth0.com",
        "duosecurity.com",
        "login.yahoo.com",
        // Password managers
        "1password.com",
        "my.1password.com",
        "bitwarden.com",
        "vault.bitwarden.com",
        "lastpass.com",
        "dashlane.com",
        "keepersecurity.com",
        "nordpass.com",
        "proton.me",
        // Banking, payments, brokerage, and crypto portals
        "chase.com",
        "bankofamerica.com",
        "wellsfargo.com",
        "citi.com",
        "citibank.com",
        "capitalone.com",
        "usbank.com",
        "pnc.com",
        "americanexpress.com",
        "discover.com",
        "paypal.com",
        "venmo.com",
        "cash.app",
        "stripe.com",
        "dashboard.stripe.com",
        "schwab.com",
        "fidelity.com",
        "vanguard.com",
        "etrade.com",
        "robinhood.com",
        "coinbase.com",
        "kraken.com",
        "binance.com",
        "mercury.com",
        "brex.com",
        "wise.com",
        "revolut.com"
    ]

    public static func evaluateURL(
        _ rawURL: String,
        profile: ScopedConnectionTargetProfile?,
        allowAboutBlank: Bool = false
    ) -> BrowserDomainDecision {
        evaluateURL(
            rawURL,
            allowedDomains: profile?.allowedBrowserDomains ?? [],
            deniedDomains: profile?.deniedBrowserDomains ?? [],
            allowAboutBlank: allowAboutBlank
        )
    }

    public static func evaluateURL(
        _ rawURL: String,
        allowedDomains: [String],
        deniedDomains: [String],
        allowAboutBlank: Bool = false
    ) -> BrowserDomainDecision {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 8_192,
              !trimmed.contains("\0") else {
            return .denied(code: "BROWSER_INVALID_URL", reason: "Browser URL must be a valid non-empty HTTP or HTTPS URL.")
        }

        if allowAboutBlank && trimmed.caseInsensitiveCompare("about:blank") == .orderedSame {
            return .allowed(normalizedHost: "about:blank")
        }

        guard let components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              !rawScheme.isEmpty else {
            return .denied(code: "BROWSER_INVALID_URL", reason: "Malformed browser URL '\(trimmed)'.")
        }

        guard allowedSchemes.contains(rawScheme) else {
            return .denied(
                code: "BROWSER_SCHEME_BLOCKED",
                reason: "Blocked non-web URL scheme '\(rawScheme)': only http and https URLs are permitted."
            )
        }

        guard let rawHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty else {
            return .denied(code: "BROWSER_INVALID_URL", reason: "Browser URL is missing a valid hostname.")
        }

        // Normalize bracketed IPv6 or trailing dots cleanly.
        var host = rawHost
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else {
            return .denied(code: "BROWSER_INVALID_URL", reason: "Browser URL is missing a valid hostname.")
        }

        let effectiveDenied = defaultDeniedDomains + deniedDomains
        for pattern in effectiveDenied {
            if hostMatchesPattern(host: host, pattern: pattern) {
                return .denied(
                    code: "BROWSER_DOMAIN_DENIED",
                    reason: "Blocked navigation/inspection on sensitive or denied domain '\(host)' (matched '\(pattern)')."
                )
            }
        }

        let cleanedAllowed = allowedDomains
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let explicitlyAllowed = cleanedAllowed.contains { pattern in
            hostMatchesPattern(host: host, pattern: pattern)
        }

        // Block loopback, private RFC1918, and link-local hosts by default unless explicitly opted in.
        if isLoopbackOrPrivateHost(host) && !explicitlyAllowed {
            return .denied(
                code: "BROWSER_PRIVATE_HOST_BLOCKED",
                reason: "Blocked loopback, private, or link-local address '\(host)' by default. Explicitly add it to Allowed Browser Domains to opt in."
            )
        }

        if !cleanedAllowed.isEmpty && !explicitlyAllowed {
            return .denied(
                code: "BROWSER_DOMAIN_NOT_ALLOWED",
                reason: "Domain '\(host)' is not on Allowed Browser Domains for this connection profile."
            )
        }

        return .allowed(normalizedHost: host)
    }

    public static func isLoopbackOrPrivateHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return true
        }
        if host == "::1" || host == "::" || host == "0.0.0.0" {
            return true
        }
        if host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return true
        }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 && octets.allSatisfy({ (0...255).contains($0) }) {
            let a = octets[0], b = octets[1]
            if a == 127 || a == 10 || a == 0 { return true }
            if a == 169 && b == 254 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
        }
        return false
    }

    public static func hostMatchesPattern(host: String, pattern: String) -> Bool {
        var normHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while normHost.hasSuffix(".") { normHost.removeLast() }
        if let colonIdx = normHost.firstIndex(of: ":"), !normHost.hasPrefix("[") {
            normHost = String(normHost[..<colonIdx])
        }

        var normPat = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let schemeRange = normPat.range(of: "://") {
            normPat = String(normPat[schemeRange.upperBound...])
        }
        if let slashIdx = normPat.firstIndex(of: "/") {
            normPat = String(normPat[..<slashIdx])
        }
        if normPat.hasPrefix("*.") {
            normPat = String(normPat.dropFirst(2))
        } else if normPat.hasPrefix(".") {
            normPat = String(normPat.dropFirst())
        }
        if let colonIdx = normPat.firstIndex(of: ":"), !normPat.hasPrefix("[") {
            normPat = String(normPat[..<colonIdx])
        }
        while normPat.hasSuffix(".") { normPat.removeLast() }
        guard !normHost.isEmpty, !normPat.isEmpty else { return false }

        if normHost == normPat { return true }
        return normHost.hasSuffix("." + normPat)
    }

    private static let sensitiveInputAutocompletes: Set<String> = [
        "current-password", "new-password", "one-time-code",
        "cc-number", "cc-csc", "cc-exp", "cc-exp-month", "cc-exp-year"
    ]

    private static let sensitiveInputNameTokens: [String] = [
        "password", "passwd", "passcode", "secret", "token", "api_key", "apikey",
        "cvv", "cvc", "csc", "cardnumber", "card_number", "ssn", "pin"
    ]

    public static func isSensitiveInputField(
        type: String?,
        name: String?,
        autocomplete: String?
    ) -> Bool {
        if let t = type?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           t == "password" || t == "hidden" {
            return true
        }
        if let ac = autocomplete?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           sensitiveInputAutocompletes.contains(ac) {
            return true
        }
        if let n = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           sensitiveInputNameTokens.contains(where: { n.contains($0) }) {
            return true
        }
        return false
    }
}
