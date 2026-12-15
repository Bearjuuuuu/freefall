import Foundation

/// Opt-in local-only mode, shared by the app and the tests. The brain enforces
/// the same rules in `freefall.local_only` when it is started with the flag.
public enum LocalOnly {
    public static let refusedBrain =
        "Local-only mode: the brain must be on this Mac (127.0.0.1). Change the brain URL in Settings."

    /// ~/.freefall/brain-token, written by the brain (mode 0600) while the mode is on.
    public static var tokenURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".freefall/brain-token")
    }

    public static func token() -> String? {
        guard let s = try? String(contentsOf: tokenURL, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// True when the URL's host is loopback. Same rule as `Disclosure.isLoopback`.
    public static func isLocal(_ url: URL) -> Bool {
        guard let host = url.host, !host.isEmpty else { return false }
        return Disclosure.isLoopback(host: host)
    }

    /// Top-level `local_only = true` in a TOML config. A table cannot set it.
    /// Used only to seed the switch the first time the app launches.
    public static func requestsLocalOnly(configText: String) -> Bool {
        for raw in configText.split(whereSeparator: \.isNewline) {
            let code = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
                .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
            if code.isEmpty { continue }
            if code.hasPrefix("[") { break }
            let parts = code.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0] == "local_only" else { continue }
            let value = parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            return ["true", "1", "yes", "on"].contains(value.lowercased())
        }
        return false
    }
}
