import XCTest
@testable import AgentSessions

/// Amp thread parsing and discovery against the synthetic stage0 fixtures:
/// `small` is the older full format (per-message times, usage, a home-directory
/// workspace), `minimal` the newer role/content-only format, `unsupported` a
/// thread document without `messages`.
final class AmpSessionParserTests: XCTestCase {
    private static let smallID = "T-00000000-0000-4000-8000-000000000001"
    private static let minimalID = "T-00000000-0000-4000-8000-000000000002"
    private static let unsupportedID = "T-00000000-0000-4000-8000-000000000003"

    private func fixtureURL(_ directory: String, _ id: String, file: StaticString = #filePath) -> URL {
        FixturePaths.stage0FixtureURL("agents/amp/\(directory)/\(id).json", file: file)
    }

    /// Parses a fixture as if `/Users/amp-demo` were the home directory.
    private func parseFixture(_ directory: String, _ id: String, includeEvents: Bool = true) throws -> Session? {
        let url = fixtureURL(directory, id)
        let data = try Data(contentsOf: url)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return AmpSessionParser.session(from: object,
                                        fileID: id,
                                        filePath: url.path,
                                        fileSize: data.count,
                                        modified: nil,
                                        includeEvents: includeEvents,
                                        homeDirectory: "/Users/amp-demo")
    }

    func testFullFormatThreadReadsIdentityTimesModelAndTitle() throws {
        let session = try XCTUnwrap(parseFixture("small", Self.smallID))
        XCTAssertEqual(session.id, Self.smallID)
        XCTAssertEqual(session.source, .amp)
        XCTAssertEqual(session.lightweightTitle, "Write the alpha release notes")
        XCTAssertEqual(session.startTime, Date(timeIntervalSince1970: 1_787_261_000))
        XCTAssertEqual(session.endTime, Date(timeIntervalSince1970: 1_787_261_010))
        // The per-message usage model wins over the environment tag.
        XCTAssertEqual(session.model, "demo-model-1")
        XCTAssertEqual(session.surface, .cli)
    }

    /// The workspace tree is the home directory, so the project comes from the
    /// tool working directory instead.
    func testHomeWorkspaceResolvesProjectFromToolWorkdir() throws {
        let session = try XCTUnwrap(parseFixture("small", Self.smallID))
        XCTAssertEqual(session.cwd, "/Users/amp-demo/Projects/alpha")
        XCTAssertEqual(session.repoName, "alpha")
    }

    func testTranscriptRendersTurnsToolsThinkingAndInfo() throws {
        let session = try XCTUnwrap(parseFixture("small", Self.smallID))
        let events = session.events

        XCTAssertEqual(events.first?.kind, .user)
        XCTAssertEqual(events.first?.text, "Draft release notes for alpha and publish them as an artifact.")
        XCTAssertEqual(events.last?.kind, .assistant)
        XCTAssertEqual(events.last?.text, "Published the release notes artifact.")

        let thinking = try XCTUnwrap(events.first { $0.role == "thinking" })
        XCTAssertEqual(thinking.kind, .meta)
        XCTAssertEqual(thinking.text, "[thinking] Read the changelog first.")

        let info = try XCTUnwrap(events.first { $0.role == "info" })
        XCTAssertEqual(info.kind, .meta)

        let call = try XCTUnwrap(events.first { $0.kind == .tool_call && $0.toolName == "shell_command" })
        XCTAssertEqual(call.messageID, "toolu_fixture_001")
        XCTAssertTrue(call.toolInput?.contains("cat CHANGELOG.md") ?? false)

        let result = try XCTUnwrap(events.first { $0.kind == .tool_result && $0.messageID == "toolu_fixture_001" })
        XCTAssertEqual(result.toolName, "shell_command")
        XCTAssertEqual(result.toolOutput, "## 1.0\n- First release\n")

        let failed = try XCTUnwrap(events.first { $0.kind == .tool_result && $0.messageID == "toolu_fixture_002" })
        XCTAssertEqual(failed.toolOutput, "[error] File not found")

        // Every event before the first user timestamp falls back to `created`; later
        // ones inherit the latest user `sentAt`.
        XCTAssertEqual(events.last?.timestamp, Date(timeIntervalSince1970: 1_787_261_010))

        XCTAssertEqual(session.nonMetaCount, events.filter { $0.kind != .meta }.count)
        XCTAssertEqual(session.lightweightCommands, 3)
    }

    /// The artifact call keeps the published content; its result names the
    /// artifact's title, revision, access and ampcode.com URL.
    func testArtifactPublishRendersContentAndLink() throws {
        let session = try XCTUnwrap(parseFixture("small", Self.smallID))
        let call = try XCTUnwrap(session.events.first { $0.kind == .tool_call && $0.toolName == "artifact" })
        XCTAssertTrue(call.toolInput?.contains("Alpha release notes") ?? false)
        XCTAssertTrue(call.toolInput?.contains("# Alpha 1.0") ?? false)

        let result = try XCTUnwrap(session.events.first { $0.kind == .tool_result && $0.toolName == "artifact" })
        XCTAssertEqual(result.toolOutput, """
        Artifact: Alpha release notes (revision 1, private)
        https://ampcode.com/artifacts/alpha-release-notes-00000000-0000-4000-8000-0000000000aa
        Created the artifact.
        """)
    }

    /// Newer threads keep only role and content: no per-message time, an empty
    /// title, a non-home workspace, JSON array tool results and image parts.
    func testMinimalFormatThread() throws {
        let session = try XCTUnwrap(parseFixture("minimal", Self.minimalID))
        XCTAssertEqual(session.lightweightTitle, "List the beta sources.\n[image]")
        XCTAssertEqual(session.cwd, "/Users/amp-demo/Projects/beta")
        XCTAssertEqual(session.repoName, "beta")
        XCTAssertNil(session.model)
        XCTAssertNil(session.surface)
        XCTAssertTrue(session.events.allSatisfy { $0.timestamp == Date(timeIntervalSince1970: 1_787_262_000) })

        let result = try XCTUnwrap(session.events.first { $0.kind == .tool_result })
        XCTAssertEqual(result.toolName, "glob")
        XCTAssertEqual(result.toolOutput, "[\"Sources/Beta.swift\"]")
        XCTAssertEqual(session.events.map(\.kind), [.user, .tool_call, .tool_result, .assistant])
    }

    func testLightweightParseMatchesFullParseMetadata() throws {
        let light = try XCTUnwrap(parseFixture("small", Self.smallID, includeEvents: false))
        let full = try XCTUnwrap(parseFixture("small", Self.smallID))
        XCTAssertTrue(light.events.isEmpty)
        XCTAssertEqual(light.messageCount, full.nonMetaCount)
        XCTAssertEqual(light.cwd, full.cwd)
        XCTAssertEqual(light.lightweightTitle, full.lightweightTitle)
    }

    func testThreadWithoutMessagesIsRejected() throws {
        XCTAssertNil(try parseFixture("unsupported", Self.unsupportedID))
        XCTAssertNil(AmpSessionParser.parseFileFull(at: fixtureURL("unsupported", Self.unsupportedID)))
    }

    func testParseFileFullReadsFromDisk() throws {
        let session = try XCTUnwrap(AmpSessionParser.parseFileFull(at: fixtureURL("minimal", Self.minimalID)))
        XCTAssertEqual(session.id, Self.minimalID)
        XCTAssertEqual(session.events.count, 4)
    }

    func testResolveCwdFallsBackToSharedFileDirectory() {
        let cwd = AmpSessionParser.resolveCwd(
            workspace: "/Users/demo",
            workdirs: ["/Users/demo"],
            files: ["/Users/demo/Projects/gamma/Sources/A.swift", "/Users/demo/Projects/gamma/README.md"],
            homeDirectory: "/Users/demo")
        XCTAssertEqual(cwd, "/Users/demo/Projects/gamma")
        XCTAssertEqual(AmpSessionParser.resolveCwd(workspace: "/Users/demo", workdirs: [], files: [],
                                                   homeDirectory: "/Users/demo"), "/Users/demo")
        XCTAssertNil(AmpSessionParser.resolveCwd(workspace: nil, workdirs: [], files: [], homeDirectory: "/Users/demo"))
    }

    func testArtifactSummaryIgnoresNonArtifactResults() {
        XCTAssertNil(AmpSessionParser.artifactSummary("{\"action\":\"list\",\"artifacts\":[]}"))
        XCTAssertNil(AmpSessionParser.artifactSummary("not json"))
    }

    // MARK: - Discovery

    func testDiscoveryFindsOnlyThreadFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amp-discovery-\(UUID().uuidString)", isDirectory: true)
        let threads = root.appendingPathComponent("threads", isDirectory: true)
        try FileManager.default.createDirectory(at: threads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for name in ["\(Self.smallID).json", "\(Self.minimalID).json", "T-.json", "notes.json",
                     "\(Self.smallID).json.amptmp"] {
            try Data("{}".utf8).write(to: threads.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(at: threads.appendingPathComponent("T-dir.json"),
                                                withIntermediateDirectories: true)

        // The custom root may name the Amp data directory or the threads directory.
        for custom in [root.path, threads.path] {
            let discovery = AmpSessionDiscovery(customRoot: custom)
            XCTAssertEqual(discovery.sessionsRoot().standardizedFileURL, threads.standardizedFileURL)
            let ids = Set(discovery.discoverSessionFiles().compactMap(AmpSessionDiscovery.sessionID(forThreadFile:)))
            XCTAssertEqual(ids, [Self.smallID, Self.minimalID])
        }
    }

    func testDefaultRootIsUnderLocalShareAmp() {
        let home = URL(fileURLWithPath: "/Users/amp-demo", isDirectory: true)
        let discovery = AmpSessionDiscovery(homeDirectory: home)
        XCTAssertEqual(discovery.sessionsRoot().path, "/Users/amp-demo/.local/share/amp/threads")
    }

    // MARK: - Registration

    func testVersionIntroducedAndProviderHighlight() {
        XCTAssertEqual(SessionSource.amp.versionIntroduced, "6.6")
        XCTAssertEqual(SessionSource.amp.rawValue, "amp")
        let items = WhatsNewCatalog.providerHighlights(for: "6.6")
        XCTAssertEqual(items.map { String(localized: $0.title) }, ["New: Amp"])
        XCTAssertNotNil(WhatsNewCatalog.teaser(for: "6.6"))
    }

    func testDescriptorIsBrowseOnly() {
        let descriptor = SessionSourceRegistry.descriptor(for: .amp)
        XCTAssertFalse(descriptor.supportsResume)
        XCTAssertNil(descriptor.resumeAgentLabel)
        XCTAssertNotNil(descriptor.parseFullByPath)
        XCTAssertNil(descriptor.parseFullByIdentity)
        XCTAssertEqual(descriptor.binaryNames, ["amp"])
    }
}
