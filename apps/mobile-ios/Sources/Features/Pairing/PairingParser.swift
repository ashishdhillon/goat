import Foundation

/// Parsed host + pairing token extracted from a GOAT 2 pairing URL.
public struct ParsedPairingURL: Sendable, Equatable {
    public let host: String
    public let code: String

    public init(host: String, code: String) {
        self.host = host
        self.code = code
    }
}

/// Exact Swift port of `apps/mobile/src/features/connection/pairing.ts` so QR payloads,
/// `goat2://pair` deep links, legacy `goat://` / `t3code://` QR codes, IP literals, and
/// Pen port/confirmation-code checks behave identically across RN, iOS, and Android.
public enum PairingParser {
    /// App-link schemes whose `pair` URL wraps a `pairingUrl` query parameter.
    public static let pairingLinkSchemes: Set<String> = [
        "goat2",
        "goat2-dev",
        "goat2-preview",
        "goat2-native",
        "goat2-native-dev",
        "goat",
        "goat-dev",
        "goat-preview",
        "t3code",
        "t3code-dev",
        "t3code-preview",
    ]

    public static let mobilePairingURLParam = "pairingUrl"

    /// Exact port of `isIpLiteral` (`apps/mobile/src/features/connection/pairing.ts:17-30`).
    public static func isIPLiteral(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard let components = URLComponents(string: "http://\(trimmed)"),
              let rawHost = components.host,
              !rawHost.isEmpty else {
            return false
        }
        let unbracketed = rawHost
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if unbracketed.contains(":") {
            return true
        }
        let octets = unbracketed.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { octet in
            guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy(\.isASCII),
                  octet.allSatisfy(\.isNumber), let value = Int(octet) else {
                return false
            }
            return (0...255).contains(value)
        }
    }

    /// Exact port of `looksLikeGoat2Pairing` (`apps/mobile/src/features/connection/pairing.ts:46-50`).
    public static func looksLikeGoat2Pairing(host: String, code: String) -> Bool {
        let trimmedCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let digitsOnly = trimmedCode.replacingOccurrences(of: " ", with: "")
        if digitsOnly.count == 6 && digitsOnly.allSatisfy(\.isNumber) {
            if trimmedCode.count == 6 || (trimmedCode.count == 7 && trimmedCode[trimmedCode.index(trimmedCode.startIndex, offsetBy: 3)] == " ") {
                return true
            }
        }
        let hostPrefix = host.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == "?" || $0 == "#" })
            .first
            .map(String.init) ?? ""
        let cleaned = hostPrefix.hasSuffix("/") ? String(hostPrefix.dropLast()) : hostPrefix
        if let colonIdx = cleaned.lastIndex(of: ":") {
            let port = String(cleaned[cleaned.index(after: colonIdx)...])
            if port == "47021" || port == "47022" {
                return true
            }
        }
        return false
    }

    /// Exact port of `extractPairingUrlFromQrPayload` (`apps/mobile/src/features/connection/pairing.ts:97-114`).
    public static func extractPairingURLFromQRPayload(_ payload: String) throws -> String {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw GoatCoreError.invalidPairingInput(reason: "Scanned QR code did not contain a pairing URL.")
        }

        if let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           pairingLinkSchemes.contains(scheme) {
            let wrapped = components.queryItems?
                .first(where: { $0.name == mobilePairingURLParam })?
                .value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let wrapped, !wrapped.isEmpty {
                return wrapped
            }
        }

        return trimmed
    }

    /// Exact port of `parsePairingUrl` (`apps/mobile/src/features/connection/pairing.ts:69-95`).
    public static func parsePairingURL(_ rawURL: String) -> ParsedPairingURL {
        parsePairingURL(rawURL, remainingUnwrapDepth: 1)
    }

    private static func parsePairingURL(_ rawURL: String, remainingUnwrapDepth: Int) -> ParsedPairingURL {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ParsedPairingURL(host: "", code: "") }

        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty else {
            return ParsedPairingURL(host: trimmed, code: "")
        }

        // Unwrap nested app-link wrapper (`goat2://pair?pairingUrl=...`) with bounded depth 1.
        if remainingUnwrapDepth > 0,
           pairingLinkSchemes.contains(scheme),
           let nested = components.queryItems?
            .first(where: { $0.name == mobilePairingURLParam })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !nested.isEmpty,
           nested != trimmed {
            return parsePairingURL(nested, remainingUnwrapDepth: remainingUnwrapDepth - 1)
        }

        let hashToken = extractParam(named: "token", fromQueryString: components.percentEncodedFragment)
        let queryToken = components.queryItems?.first(where: { $0.name == "token" })?.value
        let code = (hashToken?.isEmpty == false ? hashToken : nil)
            ?? (queryToken?.isEmpty == false ? queryToken : nil)
            ?? ""

        components.fragment = nil
        components.query = nil
        if scheme == "http" || scheme == "https" {
            components.path = "/"
        }
        let hostString = (components.string ?? trimmed).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return ParsedPairingURL(host: hostString, code: code)
    }

    /// Exact port of `buildPairingUrl` (`apps/mobile/src/features/connection/pairing.ts:52-67`).
    public static func buildPairingURL(host: String, code: String) -> String {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return "" }
        guard !c.isEmpty else { return h }

        let prefixed = h.contains("://") ? h : "\(isIPLiteral(h) ? "http" : "https")://\(h)"
        guard var components = URLComponents(string: prefixed) else {
            return "\(h)#token=\(c)"
        }
        components.query = nil
        var queryBuilder = URLComponents()
        queryBuilder.queryItems = [URLQueryItem(name: "token", value: c)]
        components.fragment = queryBuilder.percentEncodedQuery
        return components.string ?? "\(prefixed)#token=\(c)"
    }

    /// Validates a `PairingMethodInput` before dispatch, matching `pairing.ts` rules.
    public static func validate(_ input: PairingMethodInput, urlScheme: String) -> String? {
        switch input {
        case .qrPayload(let raw):
            do {
                let extracted = try extractPairingURLFromQRPayload(raw)
                return validatePairingURLString(
                    extracted,
                    fallbackMessage: "QR payload must contain a valid GOAT pairing URL."
                )
            } catch {
                return error.localizedDescription
            }
        case .pairingURI(let uri):
            return validatePairingURLString(
                uri,
                fallbackMessage: "Enter a valid pairing link (e.g. \(urlScheme)://pair/...)."
            )
        case .manualCode(let code):
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count < 6 {
                return "Pairing code must be at least 6 characters."
            }
            return nil
        }
    }

    private static func validatePairingURLString(_ raw: String, fallbackMessage: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains("\\"),
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              components.user == nil,
              components.password == nil,
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty else {
            return fallbackMessage
        }
        if scheme == "http" {
            let lowerHost = host.lowercased()
            let allowedPlaintext = isIPLiteral(lowerHost)
                || lowerHost == "localhost"
                || lowerHost.hasSuffix(".local")
                || lowerHost.hasSuffix(".ts.net")
            return allowedPlaintext
                ? nil
                : "Public pairing hosts must use https:// (http:// is allowed only on LAN/Tailnet)."
        }
        if scheme == "https" {
            return nil
        }
        guard pairingLinkSchemes.contains(scheme) else {
            return fallbackMessage
        }
        if let nested = components.queryItems?.first(where: { $0.name == mobilePairingURLParam || $0.name == "url" })?.value {
            let nestedTrimmed = nested.trimmingCharacters(in: .whitespacesAndNewlines)
            if !nestedTrimmed.isEmpty {
                guard !nestedTrimmed.contains("\n"),
                      !nestedTrimmed.contains("\r"),
                      !nestedTrimmed.contains("\\"),
                      let nestedComp = URLComponents(string: nestedTrimmed),
                      let nestedScheme = nestedComp.scheme?.lowercased(),
                      (nestedScheme == "https" || nestedScheme == "http"),
                      nestedComp.user == nil,
                      nestedComp.password == nil,
                      let nestedHost = nestedComp.host?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !nestedHost.isEmpty else {
                    return "Embedded pairing URL must be a valid http(s) host link."
                }
                if nestedScheme == "http" {
                    let lh = nestedHost.lowercased()
                    guard isIPLiteral(lh) || lh == "localhost" || lh.hasSuffix(".local") || lh.hasSuffix(".ts.net") else {
                        return "Public pairing hosts must use https://."
                    }
                }
            }
        }
        return nil
    }

    private static func extractParam(named name: String, fromQueryString raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var holder = URLComponents()
        holder.percentEncodedQuery = raw
        return holder.queryItems?.first(where: { $0.name == name })?.value
    }
}
