import Foundation
import Observation

enum TranscriptStatus: String, Codable, Sendable, Equatable {
    case transcribing
    case completed
    case failed
}

struct TranscriptEntry: Identifiable, Codable, Sendable, Equatable {
    let id: UUID
    var status: TranscriptStatus
    var text: String
    var errorMessage: String?
    let timestamp: Date
    let targetAppName: String
    let durationSeconds: Double
    var audioFileName: String?

    var shortPreview: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        if trimmed.count <= 46 { return trimmed }
        return String(trimmed.prefix(43)) + "…"
    }

    var formattedTime: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: timestamp)
    }

    var formattedDuration: String {
        let secs = max(1, Int(durationSeconds.rounded()))
        if secs < 60 { return "\(secs)s" }
        return "\(secs / 60)m \(secs % 60)s"
    }
}

@MainActor
@Observable
final class TranscriptStore {
    private(set) var entries: [TranscriptEntry] = []

    let baseDirectory: URL
    let historyFileURL: URL
    let recordingsDirectoryURL: URL

    private let maxEntries = 50
    private let maxSavedCompletedAudioFiles = 20

    init(baseDirectory: URL? = nil) {
        let resolvedBase = baseDirectory ?? {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            return appSupport.appendingPathComponent("PersianFlow", isDirectory: true)
        }()
        self.baseDirectory = resolvedBase
        self.historyFileURL = resolvedBase.appendingPathComponent("history.json")
        self.recordingsDirectoryURL = resolvedBase.appendingPathComponent("recordings", isDirectory: true)

        try? FileManager.default.createDirectory(at: recordingsDirectoryURL, withIntermediateDirectories: true)
        loadAndRecoverOrphans()
    }

    var latestCompleted: TranscriptEntry? {
        entries.first { $0.status == .completed && !$0.text.isEmpty }
    }

    func audioURL(for entry: TranscriptEntry) -> URL? {
        guard let name = entry.audioFileName else { return nil }
        let url = recordingsDirectoryURL.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func liveCheckpointURL(for id: UUID) -> URL {
        try? FileManager.default.createDirectory(at: recordingsDirectoryURL, withIntermediateDirectories: true)
        return recordingsDirectoryURL.appendingPathComponent("\(id.uuidString).pcm")
    }

    func removeLiveCheckpoint(for id: UUID) {
        let url = recordingsDirectoryURL.appendingPathComponent("\(id.uuidString).pcm")
        try? FileManager.default.removeItem(at: url)
    }

    @discardableResult
    func savePendingRecording(
        id: UUID,
        wavData: Data,
        durationSeconds: Double,
        targetAppName: String
    ) -> TranscriptEntry {
        try? FileManager.default.createDirectory(at: recordingsDirectoryURL, withIntermediateDirectories: true)
        let fileName = "\(id.uuidString).wav"
        let fileURL = recordingsDirectoryURL.appendingPathComponent(fileName)
        do {
            try wavData.write(to: fileURL, options: .atomic)
        } catch {
            FlowLog.write("Warning: failed to persist WAV \(fileName): \(error.localizedDescription)")
        }
        removeLiveCheckpoint(for: id)

        let entry = TranscriptEntry(
            id: id,
            status: .transcribing,
            text: "",
            errorMessage: nil,
            timestamp: Date(),
            targetAppName: targetAppName,
            durationSeconds: durationSeconds,
            audioFileName: fileName
        )

        entries.insert(entry, at: 0)
        trimAndPersist()
        return entry
    }

    @discardableResult
    func saveFileTranscript(text: String, fileName: String) -> TranscriptEntry {
        let entry = TranscriptEntry(
            id: UUID(),
            status: .completed,
            text: text,
            errorMessage: nil,
            timestamp: Date(),
            targetAppName: fileName,
            durationSeconds: 0,
            audioFileName: nil
        )
        entries.insert(entry, at: 0)
        trimAndPersist()
        return entry
    }

    func markTranscribing(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].status = .transcribing
        entries[idx].errorMessage = nil
        persist()
    }

    func markCompleted(id: UUID, text: String) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].status = .completed
        entries[idx].text = text
        entries[idx].errorMessage = nil
        pruneOldCompletedAudioFiles()
        persist()
    }

    func markFailed(id: UUID, error: String) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[idx].status = .failed
        entries[idx].errorMessage = error
        persist()
    }

    func removeEmptyPending(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let removed = entries.remove(at: idx)
        if let name = removed.audioFileName {
            try? FileManager.default.removeItem(at: recordingsDirectoryURL.appendingPathComponent(name))
        }
        persist()
    }

    func delete(id: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return }
        let removed = entries.remove(at: idx)
        if let name = removed.audioFileName {
            try? FileManager.default.removeItem(at: recordingsDirectoryURL.appendingPathComponent(name))
        }
        persist()
    }

    func clearAll() {
        for entry in entries {
            if let name = entry.audioFileName {
                try? FileManager.default.removeItem(at: recordingsDirectoryURL.appendingPathComponent(name))
            }
        }
        entries.removeAll()
        persist()
    }

    /// Entries whose audio exists on disk and were interrupted before finishing transcription.
    func pendingRecoveryEntries() -> [TranscriptEntry] {
        entries.filter { $0.status == .transcribing && audioURL(for: $0) != nil }
    }

    private func loadAndRecoverOrphans() {
        if let data = try? Data(contentsOf: historyFileURL) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let loaded = try? decoder.decode([TranscriptEntry].self, from: data) {
                entries = loaded
            }
        }

        // Convert any interrupted live `.pcm` checkpoints into valid `.wav` files for auto-recovery
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: recordingsDirectoryURL, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for url in files where url.pathExtension == "pcm" {
                guard let pcmData = try? Data(contentsOf: url) else {
                    try? fm.removeItem(at: url)
                    continue
                }
                let duration = Double(pcmData.count) / Double(16_000 * 2)
                if duration < 0.35 {
                    try? fm.removeItem(at: url)
                    continue
                }

                let stem = url.deletingPathExtension().lastPathComponent
                let id = UUID(uuidString: stem) ?? UUID()
                let wavName = "\(id.uuidString).wav"
                let wavURL = recordingsDirectoryURL.appendingPathComponent(wavName)
                let wavData = WAVEncoder.wrap(pcmData: pcmData, sampleRate: 16_000, channels: 1, bitsPerSample: 16)
                if (try? wavData.write(to: wavURL, options: .atomic)) != nil {
                    try? fm.removeItem(at: url)
                    if !entries.contains(where: { $0.id == id }) {
                        let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                        entries.insert(TranscriptEntry(
                            id: id,
                            status: .transcribing,
                            text: "",
                            errorMessage: nil,
                            timestamp: modDate,
                            targetAppName: "Recovered Recording",
                            durationSeconds: duration,
                            audioFileName: wavName
                        ), at: 0)
                        FlowLog.write(String(format: "Recovered interrupted live recording (%.1fs) → %@", duration, wavName))
                    }
                }
            }
        }

        // If an entry was marked .transcribing but its WAV no longer exists, mark it failed gracefully
        for idx in entries.indices where entries[idx].status == .transcribing {
            if audioURL(for: entries[idx]) == nil {
                entries[idx].status = .failed
                entries[idx].errorMessage = "Audio file missing"
            }
        }
        persist()
    }

    private func trimAndPersist() {
        while entries.count > maxEntries {
            let removed = entries.removeLast()
            if let name = removed.audioFileName {
                try? FileManager.default.removeItem(at: recordingsDirectoryURL.appendingPathComponent(name))
            }
        }
        pruneOldCompletedAudioFiles()
        persist()
    }

    private func pruneOldCompletedAudioFiles() {
        var keptCompleted = 0
        for idx in entries.indices where entries[idx].status == .completed && entries[idx].audioFileName != nil {
            keptCompleted += 1
            if keptCompleted > maxSavedCompletedAudioFiles {
                if let name = entries[idx].audioFileName {
                    try? FileManager.default.removeItem(at: recordingsDirectoryURL.appendingPathComponent(name))
                }
                entries[idx].audioFileName = nil
            }
        }
    }

    private func persist() {
        try? FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(entries) {
            try? data.write(to: historyFileURL, options: .atomic)
        }
    }
}
