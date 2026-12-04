import Foundation

/// User-facing configuration for the read-only Amp source.
///
/// Persisted keys live with the source, not in the legacy shared preferences
/// table (K2). These strings are durable search/archive/UI contracts.
enum AmpSettings {
    enum Keys {
        static let enabled = "AgentEnabledAmp"
        static let include = "IncludeAmpSessions"
        static let rootOverride = "AmpSessionsRootOverride"
        static let cliAvailable = "AmpCLIAvailable"
    }

    static func normalizedOverride(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
