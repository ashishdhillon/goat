import Foundation

/// Feed-link destinations, separated from the action that presents them.
enum ThreadFeedLink: Equatable {
    case file(path: String, line: Int?)
    case web(URL)
    case unsupported

    static func classify(_ raw: String) -> Self {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: value), let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" { return .web(url) }
        guard !value.isEmpty, !value.hasPrefix("#"), !value.hasPrefix("//") else { return .unsupported }
        let expression = try? NSRegularExpression(pattern: #"^(.*?)(?::([0-9]+)(?::[0-9]+|-[0-9]+)?|#L([0-9]+)(?:C[0-9]+|-L?[0-9]+)?)?$"#, options: .caseInsensitive)
        let range = NSRange(value.startIndex..., in: value)
        guard let match = expression?.firstMatch(in: value, range: range),
              let pathRange = Range(match.range(at: 1), in: value) else { return .unsupported }
        let path = String(value[pathRange]).removingPercentEncoding ?? String(value[pathRange])
        let lineRange = Range(match.range(at: 2), in: value) ?? Range(match.range(at: 3), in: value)
        let line = lineRange.flatMap { Int(value[$0]) }.flatMap { $0 > 0 ? $0 : nil }
        guard !path.contains(":"), !path.contains("?"), !path.contains("#"),
              path.hasPrefix("/") || path.hasPrefix("./") || path.hasPrefix("../") || path.contains("/") || path.contains(".") else {
            return .unsupported
        }
        if path.hasPrefix("/") { return .file(path: path, line: line) }
        var parts: [Substring] = []
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                guard !parts.isEmpty else { return .unsupported }
                parts.removeLast()
            } else { parts.append(part) }
        }
        guard !parts.isEmpty else { return .unsupported }
        return .file(path: parts.joined(separator: "/"), line: line)
    }
}
