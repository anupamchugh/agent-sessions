import Foundation

/// Discovery for Amp (ampcode.com) threads cached locally by the Amp CLI.
///
/// Layout: `~/.local/share/amp/threads/T-<uuid>.json`, one JSON document per
/// thread. The thread id is the file name without its extension and matches
/// the document's own `id` and the `https://ampcode.com/threads/T-…` URL.
final class AmpSessionDiscovery: SessionDiscovery {
    static let threadFilePrefix = "T-"
    static let threadFileExtension = "json"

    private let customRoot: String?
    private let fileProbe: any FileProbing
    private let homeDirectory: URL

    init(customRoot: String? = nil,
         fileProbe: any FileProbing = DefaultFileProbe(),
         homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.customRoot = customRoot
        self.fileProbe = fileProbe
        self.homeDirectory = homeDirectory
    }

    /// The directory holding one `T-*.json` file per thread. A custom root may name
    /// the `threads` directory itself or the Amp data directory above it.
    func sessionsRoot() -> URL {
        if let customRoot, !customRoot.isEmpty {
            let expanded = UserPathExpansion.expand(customRoot, relativeTo: homeDirectory)
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            if url.lastPathComponent == "threads" { return url }
            let threads = url.appendingPathComponent("threads", isDirectory: true)
            if fileProbe.directoryExists(atPath: threads.path) { return threads }
            return url
        }
        return homeDirectory
            .appendingPathComponent(".local", isDirectory: true)
            .appendingPathComponent("share", isDirectory: true)
            .appendingPathComponent("amp", isDirectory: true)
            .appendingPathComponent("threads", isDirectory: true)
    }

    /// `T-<uuid>` for a thread file, nil for anything else (temp files, other JSON).
    static func sessionID(forThreadFile url: URL) -> String? {
        guard url.pathExtension == threadFileExtension else { return nil }
        let id = url.deletingPathExtension().lastPathComponent
        guard id.hasPrefix(threadFilePrefix), id.count > threadFilePrefix.count else { return nil }
        return id
    }

    func discoverSessionFiles() -> [URL] {
        let root = sessionsRoot()
        let files = fileProbe.contentsOfDirectory(atPath: root.path).filter { url in
            Self.sessionID(forThreadFile: url) != nil && fileProbe.fileExists(atPath: url.path)
                && !fileProbe.directoryExists(atPath: url.path)
        }
        return files.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if a != b { return a > b }
            return $0.path > $1.path
        }
    }
}
