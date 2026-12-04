import SwiftUI
import AppKit

extension PreferencesView {
    /// Browse-only Amp pane: no binary override, no resume action,
    /// no network work. Sessions-root override only, following the Fx/Cline
    /// storage-section shape. The enabled toggle lives in General.
    var ampTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Amp").font(.title2).fontWeight(.semibold)

            if !ampAgentEnabled {
                PreferenceCallout {
                    Text("This agent is disabled in General -> Active CLI agents.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Group {
                sectionHeader("Sessions Storage")
                VStack(alignment: .leading, spacing: 10) {
                    labeledRow("Status") {
                        let status = AgentEnablement.availabilityStatus(for: .amp)
                        HStack(spacing: 4) {
                            Image(systemName: status.isAvailable ? "checkmark.circle.fill" : "xmark.circle")
                                .foregroundColor(status.isAvailable ? .green : .secondary)
                            Text(status.statusText)
                                .font(.caption)
                        }
                    }

                    labeledRow("Default Root") {
                        Text("~/.local/share/amp/threads")
                            .font(.caption)
                            .monospaced()
                            .foregroundStyle(.secondary)
                    }

                    labeledRow("Resolved Path") {
                        Text(resolvedAmpSessionsPath)
                            .font(.caption)
                            .monospaced()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    labeledRow("Storage Root") {
                        HStack(spacing: 10) {
                            TextField("Custom root (leave empty for default)", text: $ampSessionsPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                                .onSubmit {
                                    validateAmpSessionsPath()
                                    commitAmpSessionsPathIfValid()
                                }
                                .onChange(of: ampSessionsPath) { _, _ in
                                    scheduleAmpSessionsPathValidation()
                                }
                            Button("Choose...", action: pickAmpSessionsFolder)
                                .buttonStyle(.borderedProminent)
                                .help("Select the Amp threads directory")
                        }
                    }

                    if !ampSessionsPathValid {
                        Text("Choose an existing directory.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    Text("The override wins when set. It may name the threads directory or the Amp data directory above it (~/.local/share/amp).")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                sectionHeader("Limitations")
                VStack(alignment: .leading, spacing: 10) {
                    Text("Browses and searches the thread files the Amp CLI caches locally, including artifact titles, links and published content recorded in a thread. Artifacts themselves are never fetched from ampcode.com: they are private by default and Amp documents no API for reading them. Not offered: resume in Terminal, live sessions, usage telemetry.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()
        }
        .onAppear {
            ampSessionsPath = UserDefaults.standard.string(forKey: AmpSettings.Keys.rootOverride) ?? ""
            validateAmpSessionsPath()
        }
    }

    /// The sessions root the indexer resolves from the current override, using
    /// the same `AmpSessionDiscovery` truth the refresh path reads. Path
    /// computation only — no filesystem inspection.
    var resolvedAmpSessionsPath: String {
        let override = AmpSettings.normalizedOverride(ampSessionsPath)
        return AmpSessionDiscovery(customRoot: override.isEmpty ? nil : override)
            .sessionsRoot().path
    }

    func validateAmpSessionsPath() {
        let trimmed = AmpSettings.normalizedOverride(ampSessionsPath)
        guard !trimmed.isEmpty else {
            ampSessionsPathValid = true
            return
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        ampSessionsPathValid = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
    }

    /// Persists through the single `AmpSettings.Keys.rootOverride`
    /// key the indexer already reads on its next refresh; no explicit reload
    /// call, matching the Fx/Cline root-only commit path.
    func commitAmpSessionsPathIfValid() {
        guard ampSessionsPathValid else { return }
        let trimmed = AmpSettings.normalizedOverride(ampSessionsPath)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: AmpSettings.Keys.rootOverride)
        } else {
            UserDefaults.standard.set(trimmed, forKey: AmpSettings.Keys.rootOverride)
        }
    }

    func scheduleAmpSessionsPathValidation() {
        ampSessionsPathDebounce?.cancel()
        let work = DispatchWorkItem {
            validateAmpSessionsPath()
            commitAmpSessionsPathIfValid()
        }
        ampSessionsPathDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func pickAmpSessionsFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Select Amp Threads Directory", comment: "Title in a file selection panel.")
        panel.message = String(localized: "Choose the Amp threads folder", comment: "Instructions in a file selection panel.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if !ampSessionsPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: (ampSessionsPath as NSString).expandingTildeInPath)
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/amp/threads")
        }

        if panel.runModal() == .OK, let url = panel.url {
            ampSessionsPath = url.path
            validateAmpSessionsPath()
            commitAmpSessionsPathIfValid()
        }
    }
}
