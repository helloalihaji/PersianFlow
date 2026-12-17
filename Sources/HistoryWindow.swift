import AppKit
import SwiftUI

private struct TranscriptCardView: View {
    let entry: TranscriptEntry
    let hasAudio: Bool
    let isCopied: Bool
    let onCopy: () -> Void
    let onRetry: () -> Void
    let onRevealAudio: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                statusBadge
                Text(entry.formattedTime)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                if entry.durationSeconds > 0 {
                    Text("· \(entry.formattedDuration)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Text("· \(entry.targetAppName)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer()

                if entry.status == .completed {
                    Button(action: onCopy) {
                        Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(isCopied ? .green : nil)
                }

                if hasAudio && entry.status != .transcribing {
                    Button(action: onRetry) {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(entry.status == .failed ? .orange : nil)
                }

                if hasAudio {
                    Button(action: onRevealAudio) {
                        Image(systemName: "waveform")
                            .font(.system(size: 11.5))
                    }
                    .buttonStyle(.borderless)
                    .help("Show saved WAV recording in Finder")
                }

                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Delete entry")
            }

            switch entry.status {
            case .completed:
                Text(entry.text)
                    .font(.system(size: 13.5))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .environment(\.layoutDirection, .rightToLeft)
                    .fixedSize(horizontal: false, vertical: true)
            case .transcribing:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Transcribing saved recording…")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            case .failed:
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(entry.errorMessage ?? "Transcription failed — audio is safely saved, click Retry.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                }
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch entry.status {
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.green)
        case .transcribing:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 12, height: 12)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
        }
    }
}

private struct HistoryRootView: View {
    var store: TranscriptStore
    let onCopy: (String) -> Void
    let onRetry: (UUID) -> Void
    let onRevealAudio: (TranscriptEntry) -> Void
    let onOpenFolder: () -> Void
    let onClearAll: () -> Void

    @State private var searchText = ""
    @State private var copiedID: UUID?

    private var filteredEntries: [TranscriptEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty { return store.entries }
        return store.entries.filter {
            $0.text.localizedCaseInsensitiveContains(query) ||
            $0.targetAppName.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search saved Persian transcripts…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
            }
            .padding(12)

            Divider()

            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform.circle")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(store.entries.isEmpty ? "No recordings yet" : "No matching transcripts")
                        .font(.system(size: 14, weight: .medium))
                    Text("Every recording is saved to disk before transcription so nothing is ever lost.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(filteredEntries) { entry in
                            TranscriptCardView(
                                entry: entry,
                                hasAudio: store.audioURL(for: entry) != nil,
                                isCopied: copiedID == entry.id,
                                onCopy: {
                                    onCopy(entry.text)
                                    copiedID = entry.id
                                    Task { @MainActor in
                                        try? await Task.sleep(for: .seconds(1.5))
                                        if copiedID == entry.id { copiedID = nil }
                                    }
                                },
                                onRetry: { onRetry(entry.id) },
                                onRevealAudio: { onRevealAudio(entry) },
                                onDelete: { store.delete(id: entry.id) }
                            )
                        }
                    }
                    .padding(12)
                }
            }

            Divider()

            HStack {
                Text("\(store.entries.count) saved · Audio vault protects last 20 recordings")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Recordings Folder", action: onOpenFolder)
                    .buttonStyle(.link)
                    .font(.system(size: 11.5))
                if !store.entries.isEmpty {
                    Button("Clear All", role: .destructive, action: onClearAll)
                        .buttonStyle(.borderless)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.red)
                        .padding(.leading, 8)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .frame(minWidth: 520, minHeight: 420)
    }
}

@MainActor
final class HistoryWindowController {
    private var window: NSWindow?

    func show(coordinator: FlowCoordinator) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let root = HistoryRootView(
            store: coordinator.store,
            onCopy: { text in
                coordinator.copyTextWithConfirmation(text)
            },
            onRetry: { id in
                coordinator.retryTranscription(entryID: id)
            },
            onRevealAudio: { entry in
                if let url = coordinator.store.audioURL(for: entry) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            },
            onOpenFolder: {
                NSWorkspace.shared.open(coordinator.store.recordingsDirectoryURL)
            },
            onClearAll: {
                coordinator.clearHistory()
            }
        )

        let hosting = NSHostingView(rootView: root)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        w.title = "PersianFlow · Transcript Vault"
        w.contentView = hosting
        w.center()
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    func close() {
        window?.close()
    }
}
