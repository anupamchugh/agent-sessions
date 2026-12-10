import Foundation
import Combine
import SwiftUI
import AppKit

extension SessionSourceDescriptor {
    static let amp: SessionSourceDescriptor = {
        // `amp` is a short, generic binary name, so a PATH hit alone is weak
        // evidence. Require Amp's own data directory alongside it — injected,
        // never `FileManager.default`.
        let isBinaryInstalled: (AvailabilityContext) -> Bool = { ctx in
            guard ctx.detectBinary("amp") else { return false }
            let ampData = ctx.homeDirectory
                .appendingPathComponent(".local/share/amp", isDirectory: true)
            return ctx.directoryExists(ampData)
        }
        return SessionSourceDescriptor(
            source: .amp,
            telemetry: TelemetryCapabilities(
                configuration: .unavailable("Amp thread model and agent-mode history is not read yet"),
                tokens: .unavailable("Amp per-message usage records are not read yet"),
                cost: .unavailable("Amp bills in credits; no audited API-equivalent pricing identity is read"),
                weeklyQuota: .unavailable("Amp does not expose a compatible account quota feed"),
                // Amp's usage records carry one generic cacheCreationInputTokens count with no TTL.
                cacheWriteTTLVerified: false
            ),
            shortLabel: "Amp",
            badgeInitials: "AM",
            // Amp's mark is a warm red-orange; this calibrated value sits between
            // OpenClaw's orange and fx's crimson without matching either.
            brandHue: .calibrated(red: 0.93, green: 0.33, blue: 0.20),
            monochromeWhite: 0.58,
            onboardingAccent: { _ in Color(nsColor: SessionSourceRegistry.resolvedBrandAccent(for: .amp)) },
            enablementKey: AmpSettings.Keys.enabled,
            cliAvailableKey: AmpSettings.Keys.cliAvailable,
            rootOverrideKeys: [AmpSettings.Keys.rootOverride],
            includeKey: AmpSettings.Keys.include,
            binaryNames: ["amp"],
            isBinaryInstalled: isBinaryInstalled,
            isAvailable: { ctx in
                let custom = ctx.customRoot(AmpSettings.Keys.rootOverride)
                let root = AmpSessionDiscovery(customRoot: custom,
                                               fileProbe: ctx.fileProbe,
                                               homeDirectory: ctx.homeDirectory).sessionsRoot()
                return ctx.directoryExists(root) || isBinaryInstalled(ctx)
            },
            defaultEnabled: .whenAvailable,
            parseFullByPath: { url in AmpSessionParser.parseFileFull(at: url) },
            parseFullByIdentity: nil,
            searchUsesIdentityAtURL: nil,
            archive: ArchiveCapability(
                backfillURLs: { defaults in
                    var map: [String: URL] = [:]
                    let custom = defaults.string(forKey: AmpSettings.Keys.rootOverride)
                    let discovery = AmpSessionDiscovery(customRoot: custom?.isEmpty == false ? custom : nil)
                    for url in discovery.discoverSessionFiles() {
                        if let id = AmpSessionDiscovery.sessionID(forThreadFile: url) {
                            map[id] = url
                        }
                    }
                    return map
                },
                sessionForBackfill: { sessionID, upstreamURL in
                    AmpSessionParser.parseFileFull(at: upstreamURL)
                        ?? SessionArchiveBackfill.minimalSession(source: .amp, id: sessionID, url: upstreamURL)
                }
            ),
            // Browse-only for now: `amp threads continue T-…` exists, but the resume
            // stack is not wired or tested for Amp.
            supportsResume: false,
            resumeAgentLabel: nil,
            // K10: the ⌘-shortcut range is exhausted.
            otherAgentPill: PillSpec(color: Color(nsColor: SessionSourceRegistry.resolvedBrandAccent(for: .amp)),
                                     shortcut: nil)
        )
    }()
}

// MARK: - Adapter

extension SessionSourceAdapter {
    /// Descriptor + runtime factory for Amp (SPEC §3.2). Every closure captures only
    /// the local `indexer` (SPEC §3.4 retain-cycle rule).
    static let amp = SessionSourceAdapter(
        descriptor: .amp,
        makeRuntime: {
            let indexer = AmpSessionIndexer()
            return SourceRuntime(
                source: .amp,
                indexerObject: indexer,
                handle: UnifiedSessionIndexer.ProviderHandle(
                    allSessions: indexer.$allSessions.eraseToAnyPublisher(),
                    isIndexing: indexer.$isIndexing.eraseToAnyPublisher(),
                    isProcessingTranscripts: indexer.$isProcessingTranscripts.eraseToAnyPublisher(),
                    filesProcessed: indexer.$filesProcessed.eraseToAnyPublisher(),
                    totalFiles: indexer.$totalFiles.eraseToAnyPublisher(),
                    indexingError: indexer.$indexingError.eraseToAnyPublisher(),
                    launchPhase: indexer.$launchPhase.eraseToAnyPublisher(),
                    currentSessions: { indexer.allSessions },
                    currentIsIndexing: { indexer.isIndexing },
                    currentLaunchPhase: { indexer.launchPhase },
                    searchIdentitySnapshots: .notApplicable,
                    refresh: { mode, trigger, profile in
                        indexer.refresh(mode: mode, trigger: trigger, executionProfile: profile)
                    },
                    reloadFocusedSession: { id, force, trigger in
                        let reason: AmpSessionIndexer.ReloadReason
                        switch trigger {
                        case .selection: reason = .selection
                        case .monitor: reason = .focusedSessionMonitor
                        case .manual: reason = .manualRefresh
                        }
                        indexer.reloadSession(id: id, force: force, reason: reason)
                    }
                ),
                searchAdapter: .init(
                    transcriptCache: indexer.searchTranscriptCache,
                    update: { indexer.updateSession($0) },
                    parseFull: { url, _ in AmpSessionParser.parseFileFull(at: url, allowLargeFile: true) }
                )
            )
        }
    )
}
