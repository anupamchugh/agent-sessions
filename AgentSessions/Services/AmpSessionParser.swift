import Foundation

/// Parses Amp (ampcode.com) thread files into `Session` values.
///
/// One `T-<uuid>.json` document per thread. Shapes verified against 652 local
/// threads written by Amp CLI builds from 2025-12 to 2026-11:
///
/// - Top level: `id`, `title` (may be empty), `created` (epoch milliseconds),
///   `env.initial.trees[0].uri` (the workspace as a `file://` URL; absent on some
///   threads), optional `env.initial.tags` (`"model:<id>"`) and `messages`.
/// - Older threads carry `meta.sentAt` (epoch ms) on user messages and a `usage`
///   object (`model`, token counts) on assistant messages. Newer threads keep only
///   `role` and `content`, so their events have no per-message time; they inherit
///   the latest earlier time, and the thread's `created` before that.
/// - `role` is `user`, `assistant` or `info` (skill text Amp injects).
/// - Content parts: `text`, `thinking`, `image` (base64), `tool_use`
///   (`id`, `name`, `input` object) and `tool_result` (`toolUseID`, `run` with
///   `status` and `result` or `error`).
///
/// Amp artifacts are documents attached to a thread on ampcode.com. They are
/// private by default and Amp documents no API or CLI for reading them, so this
/// parser never fetches one. It renders what the thread file itself holds: the
/// `artifact` tool call (its title and the content the agent published or the
/// edits it made) and the result's artifact URL, title, revision and access.
enum AmpSessionParser {
    static let defaultFullParseMaxBytes = 100 * 1024 * 1024
    private static let largePayloadBytes = 65_536

    static func parseFile(at url: URL) -> Session? {
        build(url: url, includeEvents: false, allowLargeFile: true)
    }

    static func parseFileFull(at url: URL, allowLargeFile: Bool = false) -> Session? {
        build(url: url, includeEvents: true, allowLargeFile: allowLargeFile)
    }

    // MARK: - Build

    private static func build(url: URL, includeEvents: Bool, allowLargeFile: Bool) -> Session? {
        guard let fileID = AmpSessionDiscovery.sessionID(forThreadFile: url) else { return nil }
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        if !allowLargeFile, size > defaultFullParseMaxBytes { return nil }

        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return session(from: object,
                       fileID: fileID,
                       filePath: url.path,
                       fileSize: size,
                       modified: values?.contentModificationDate,
                       includeEvents: includeEvents)
    }

    /// Builds a session from an already-decoded thread document. Separate from file
    /// IO so tests can drive the format directly.
    static func session(from object: [String: Any],
                        fileID: String,
                        filePath: String,
                        fileSize: Int?,
                        modified: Date?,
                        includeEvents: Bool,
                        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Session? {
        guard let messages = object["messages"] as? [[String: Any]] else { return nil }
        let id = (object["id"] as? String).flatMap { $0.hasPrefix(AmpSessionDiscovery.threadFilePrefix) ? $0 : nil } ?? fileID
        let created = epochMillis(object["created"])

        // Tool names by call id, so results can be rendered for their tool.
        var toolNamesByID: [String: String] = [:]
        for message in messages {
            for part in parts(of: message) where part["type"] as? String == "tool_use" {
                if let callID = part["id"] as? String, let name = part["name"] as? String {
                    toolNamesByID[callID] = name
                }
            }
        }

        var events: [SessionEvent] = []
        var nonMetaCount = 0
        var commandCount = 0
        var firstPromptText: String?
        var usageModel: String?
        var latestTime = created
        var workdirCandidates: [String] = []
        var filePathCandidates: [String] = []

        for (index, message) in messages.enumerated() {
            let role = message["role"] as? String ?? "unknown"
            if let meta = message["meta"] as? [String: Any], let sent = epochMillis(meta["sentAt"]) {
                latestTime = sent
            }
            if usageModel == nil,
               let usage = message["usage"] as? [String: Any],
               let model = usage["model"] as? String, !model.isEmpty {
                usageModel = model
            }

            for part in parts(of: message) where part["type"] as? String == "tool_use" {
                collectPathCandidates(from: part["input"], workdirs: &workdirCandidates, files: &filePathCandidates)
            }

            if firstPromptText == nil, role == "user", let text = joinedText(parts(of: message)) {
                firstPromptText = text
            }

            let built = makeEvents(role: role,
                                   message: message,
                                   index: index,
                                   time: latestTime,
                                   toolNamesByID: toolNamesByID,
                                   includeRaw: includeEvents)
            nonMetaCount += built.filter { $0.kind != .meta }.count
            commandCount += built.filter { $0.kind == .tool_call }.count
            if includeEvents { events.append(contentsOf: built) }
        }

        let workspace = workspacePath(object)
        let cwd = resolveCwd(workspace: workspace,
                             workdirs: workdirCandidates,
                             files: filePathCandidates,
                             homeDirectory: homeDirectory)
        let title = nonEmpty(object["title"] as? String) ?? firstPromptText.map { String($0.prefix(200)) }
        let endTime = [latestTime, modified].compactMap { $0 }.max()

        return Session(id: id,
                       source: .amp,
                       startTime: created,
                       endTime: endTime,
                       model: usageModel ?? taggedModel(object),
                       filePath: filePath,
                       fileSizeBytes: fileSize,
                       eventCount: nonMetaCount,
                       events: events,
                       cwd: cwd,
                       repoName: cwd.map { URL(fileURLWithPath: $0).lastPathComponent },
                       lightweightTitle: title,
                       lightweightCommands: commandCount > 0 ? commandCount : nil,
                       surface: surface(object))
    }

    // MARK: - Events

    static func eventID(messageIndex: Int, suffix: String) -> String {
        "\(messageIndex)-\(suffix)"
    }

    private static func makeEvents(role: String,
                                   message: [String: Any],
                                   index: Int,
                                   time: Date?,
                                   toolNamesByID: [String: String],
                                   includeRaw: Bool) -> [SessionEvent] {
        let content = parts(of: message)
        var out: [SessionEvent] = []

        func raw(_ value: Any) -> String {
            guard includeRaw else { return "" }
            return boundedJSON(value) ?? ""
        }

        if role == "info" {
            return [meta(index: index, suffix: "info", role: "info", text: joinedText(content), time: time, raw: raw(message))]
        }

        // Text and images of one message render as a single user/assistant turn.
        if let text = joinedText(content) {
            let kind: SessionEventKind = role == "assistant" ? .assistant : (role == "user" ? .user : .meta)
            out.append(SessionEvent(id: eventID(messageIndex: index, suffix: role == "assistant" ? "a" : "u"),
                                    timestamp: time, kind: kind, role: role, text: text,
                                    toolName: nil, toolInput: nil, toolOutput: nil,
                                    messageID: nil, parentID: nil, isDelta: false, rawJSON: raw(message)))
        }

        for (partIndex, part) in content.enumerated() {
            switch part["type"] as? String {
            case "thinking":
                if let thinking = nonEmpty(part["thinking"] as? String) {
                    out.append(meta(index: index, suffix: "think\(partIndex)", role: "thinking",
                                    text: "[thinking] \(thinking)", time: time, raw: raw(part)))
                }
            case "tool_use":
                let callID = part["id"] as? String
                out.append(SessionEvent(id: eventID(messageIndex: index, suffix: "t\(partIndex)"),
                                        timestamp: time, kind: .tool_call, role: "assistant", text: nil,
                                        toolName: part["name"] as? String,
                                        toolInput: boundedJSON(part["input"]),
                                        toolOutput: nil,
                                        toolCallID: ToolCallID.from(callID),
                                        messageID: callID, parentID: nil, isDelta: false, rawJSON: raw(part)))
            case "tool_result":
                let callID = part["toolUseID"] as? String
                let toolName = callID.flatMap { toolNamesByID[$0] }
                out.append(SessionEvent(id: eventID(messageIndex: index, suffix: "r\(partIndex)"),
                                        timestamp: time, kind: .tool_result, role: "tool", text: nil,
                                        toolName: toolName, toolInput: nil,
                                        toolOutput: toolOutput(part["run"], toolName: toolName),
                                        toolCallID: ToolCallID.from(callID),
                                        messageID: callID, parentID: nil, isDelta: false, rawJSON: raw(part)))
            default:
                continue
            }
        }

        if out.isEmpty {
            out.append(meta(index: index, suffix: "m", role: role, text: nil, time: time, raw: raw(message)))
        }
        return out
    }

    private static func meta(index: Int, suffix: String, role: String?, text: String?, time: Date?, raw: String) -> SessionEvent {
        SessionEvent(id: eventID(messageIndex: index, suffix: suffix), timestamp: time, kind: .meta, role: role, text: text,
                     toolName: nil, toolInput: nil, toolOutput: nil,
                     messageID: nil, parentID: nil, isDelta: false, rawJSON: raw)
    }

    /// `run.result` is usually a string, sometimes JSON. Errors carry `run.error.message`.
    /// Artifact results are reduced to their title, URL, revision and access.
    static func toolOutput(_ value: Any?, toolName: String?) -> String? {
        guard let run = value as? [String: Any] else { return nil }
        let status = run["status"] as? String
        if let error = run["error"] as? [String: Any] {
            let message = error["message"] as? String ?? boundedJSON(error) ?? "error"
            return "[\(status ?? "error")] \(message)"
        }
        if toolName == "artifact", let summary = artifactSummary(run["result"]) {
            return summary
        }
        if let string = run["result"] as? String {
            return string
        }
        if let result = run["result"], !(result is NSNull) {
            return boundedJSON(result)
        }
        if let status, status != "done" { return "[\(status)]" }
        return nil
    }

    /// The artifact tool returns a JSON string such as
    /// `{"url":"https://ampcode.com/artifacts/<slug>","title":…,"revision":1,"access":"private",…}`.
    static func artifactSummary(_ result: Any?) -> String? {
        let object: [String: Any]?
        if let string = result as? String, let data = string.data(using: .utf8) {
            object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        } else {
            object = result as? [String: Any]
        }
        guard let object, let url = object["url"] as? String, url.contains("/artifacts/") else { return nil }
        var header = "Artifact"
        if let title = nonEmpty(object["title"] as? String) { header += ": \(title)" }
        var details: [String] = []
        if let revision = object["revision"] as? NSNumber { details.append("revision \(revision.intValue)") }
        if let access = nonEmpty(object["access"] as? String) { details.append(access) }
        if !details.isEmpty { header += " (\(details.joined(separator: ", ")))" }
        var lines = [header, url]
        if let message = nonEmpty(object["message"] as? String) { lines.append(message) }
        return lines.joined(separator: "\n")
    }

    // MARK: - Workspace

    private static func workspacePath(_ object: [String: Any]) -> String? {
        guard let env = object["env"] as? [String: Any],
              let initial = env["initial"] as? [String: Any],
              let trees = initial["trees"] as? [[String: Any]],
              let uri = trees.first?["uri"] as? String,
              let url = URL(string: uri), url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        return path.isEmpty ? nil : path
    }

    private static let workdirKeys: Set<String> = ["workdir", "working_directory", "cwd"]
    private static let filePathKeys: Set<String> = ["path", "file_path", "filePath", "content_path"]

    private static func collectPathCandidates(from input: Any?, workdirs: inout [String], files: inout [String]) {
        guard let input = input as? [String: Any] else { return }
        for (key, value) in input {
            guard let path = value as? String, path.hasPrefix("/") else { continue }
            if workdirKeys.contains(key) {
                workdirs.append(standardized(path))
            } else if filePathKeys.contains(key) {
                files.append(standardized(path))
            }
        }
    }

    /// The thread's workspace tree, unless it is the home directory (Amp started from
    /// `~`) or missing. Then the project is the most frequent tool working directory
    /// below home, or else the deepest directory shared by every file path a tool
    /// touched below home. Stays at the workspace tree when neither says more.
    static func resolveCwd(workspace: String?, workdirs: [String], files: [String], homeDirectory: String) -> String? {
        let home = standardized(homeDirectory)
        if let workspace, workspace != home { return workspace }

        func isBelowHome(_ path: String) -> Bool { path.hasPrefix(home + "/") }

        let belowHome = workdirs.filter(isBelowHome)
        if !belowHome.isEmpty {
            var counts: [String: Int] = [:]
            var firstSeen: [String: Int] = [:]
            for (i, dir) in belowHome.enumerated() {
                counts[dir, default: 0] += 1
                if firstSeen[dir] == nil { firstSeen[dir] = i }
            }
            return counts.max { a, b in
                a.value != b.value ? a.value < b.value : firstSeen[a.key]! > firstSeen[b.key]!
            }?.key
        }

        let parents = files.filter(isBelowHome).map { ($0 as NSString).deletingLastPathComponent }
        if let shared = commonDirectory(parents), isBelowHome(shared) { return shared }
        return workspace
    }

    private static func commonDirectory(_ paths: [String]) -> String? {
        guard var prefix = paths.first?.split(separator: "/", omittingEmptySubsequences: true) else { return nil }
        for path in paths.dropFirst() {
            let components = path.split(separator: "/", omittingEmptySubsequences: true)
            var shared = 0
            while shared < min(prefix.count, components.count), prefix[shared] == components[shared] { shared += 1 }
            prefix = Array(prefix.prefix(shared))
            if prefix.isEmpty { return nil }
        }
        return "/" + prefix.joined(separator: "/")
    }

    private static func standardized(_ path: String) -> String {
        var value = (path as NSString).standardizingPath
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    // MARK: - Small readers

    private static func parts(of message: [String: Any]) -> [[String: Any]] {
        message["content"] as? [[String: Any]] ?? []
    }

    /// Text parts joined in order; an image part renders as a marker.
    private static func joinedText(_ content: [[String: Any]]) -> String? {
        let chunks: [String] = content.compactMap { part in
            switch part["type"] as? String {
            case "text": return part["text"] as? String
            case "image": return "[image]"
            default: return nil
            }
        }
        return nonEmpty(chunks.joined(separator: "\n"))
    }

    private static func taggedModel(_ object: [String: Any]) -> String? {
        guard let env = object["env"] as? [String: Any],
              let initial = env["initial"] as? [String: Any],
              let tags = initial["tags"] as? [String] else { return nil }
        return tags.lazy.compactMap { tag -> String? in
            tag.hasPrefix("model:") ? nonEmpty(String(tag.dropFirst("model:".count))) : nil
        }.first
    }

    private static func surface(_ object: [String: Any]) -> SessionSurface? {
        guard let env = object["env"] as? [String: Any],
              let initial = env["initial"] as? [String: Any],
              let platform = initial["platform"] as? [String: Any],
              let clientType = platform["clientType"] as? String else { return nil }
        return clientType == "cli" ? .cli : .other
    }

    private static func epochMillis(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber, !(value is Bool) else { return nil }
        let millis = number.doubleValue
        guard millis > 0 else { return nil }
        return Date(timeIntervalSince1970: millis / 1000)
    }

    private static func boundedJSON(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String { return string }
        guard let text = ToolJSON.string(from: value, pretty: false) else { return nil }
        let byteCount = text.utf8.count
        if byteCount > largePayloadBytes {
            return "[OMITTED large JSON payload bytes=\(byteCount)]"
        }
        return text
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
}
