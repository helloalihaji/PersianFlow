import AppKit
import Foundation

@MainActor
final class FlowCoordinator {
    let settings = FlowSettings()
    let store = TranscriptStore()
    let audioRecorder = AudioRecorder()
    let whisperEngine = WhisperEngine()
    let pasteEngine = PasteEngine()
    let hud = FloatingHUD()
    let hotkeyMonitor: HotkeyMonitor

    var onStateChange: ((FlowState) -> Void)?

    private(set) var state: FlowState = .loadingModel {
        didSet {
            hud.update(state: state, triggerSymbol: settings.triggerKey.shortSymbol, enabled: settings.showHUD)
            onStateChange?(state)
        }
    }

    private var activeRecordingID: UUID?
    private var targetApp: NSRunningApplication?
    private var transcriptionTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var noticeDismissTask: Task<Void, Never>?

    init() {
        hotkeyMonitor = HotkeyMonitor(
            triggerKey: settings.triggerKey,
            triggerMode: settings.triggerMode,
            doubleTapHandsFree: settings.doubleTapHandsFree
        )

        audioRecorder.onAudioLevel = { [weak self] level in
            self?.hud.updateAudioLevel(level)
        }

        whisperEngine.onReadyStateChange = { [weak self] ready, errorMsg in
            guard let self else { return }
            if ready {
                if case .loadingModel = self.state {
                    self.state = .idle
                }
                self.recoverPendingRecordingsIfNeeded()
            } else if let errorMsg, !self.state.isBusy {
                self.showTransientError(errorMsg, durationSeconds: 4.0)
            }
        }

        hotkeyMonitor.onStartRecording = { [weak self] handsFree in
            self?.startDictation(handsFree: handsFree)
        }
        hotkeyMonitor.onStopRecording = { [weak self] in
            self?.stopDictationAndPaste()
        }
        hotkeyMonitor.onCancelRecording = { [weak self] in
            self?.cancelDictation()
        }
        hotkeyMonitor.canCancelExternally = { [weak self] in
            self?.state.isBusy ?? false
        }
    }

    func bootEngine() {
        state = .loadingModel
        whisperEngine.startIfNeeded()
    }

    @discardableResult
    func startMonitoring() -> Bool {
        hotkeyMonitor.triggerKey = settings.triggerKey
        hotkeyMonitor.triggerMode = settings.triggerMode
        hotkeyMonitor.doubleTapHandsFree = settings.doubleTapHandsFree
        return hotkeyMonitor.start()
    }

    func updateHotkeySettings() {
        hotkeyMonitor.triggerKey = settings.triggerKey
        hotkeyMonitor.triggerMode = settings.triggerMode
        hotkeyMonitor.doubleTapHandsFree = settings.doubleTapHandsFree
        if hotkeyMonitor.isRunning {
            _ = hotkeyMonitor.start()
        }
    }

    func startDictation(handsFree: Bool, fromExternalMenu: Bool = false) {
        guard !state.isBusy else { return }

        if !whisperEngine.isReady {
            whisperEngine.startIfNeeded()
            hotkeyMonitor.resetExternalStop()
            showTransientError("persian-v3-turbo is loading… try again in a moment")
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        targetApp = (frontApp?.bundleIdentifier == Bundle.main.bundleIdentifier) ? nil : frontApp

        if AudioRecorder.authorizationStatus == .notDetermined {
            hotkeyMonitor.resetExternalStop()
            Task { @MainActor [weak self] in
                let granted = await AudioRecorder.requestPermission()
                guard let self else { return }
                if !granted {
                    self.showTransientError("Microphone permission denied (enable in System Settings)")
                } else if fromExternalMenu {
                    self.startDictation(handsFree: true, fromExternalMenu: false)
                }
            }
            return
        }

        if AudioRecorder.authorizationStatus != .authorized {
            hotkeyMonitor.resetExternalStop()
            showTransientError("Enable Microphone access for PersianFlow in System Settings")
            return
        }

        do {
            noticeDismissTask?.cancel()
            let recordingID = UUID()
            let checkpointURL = store.liveCheckpointURL(for: recordingID)
            try audioRecorder.start(checkpointURL: checkpointURL)
            activeRecordingID = recordingID
            hotkeyMonitor.setHandsFreeActive(handsFree)
            state = .recording(handsFree: handsFree)
            playCue(named: "Pop", volume: 0.22)
        } catch {
            hotkeyMonitor.resetExternalStop()
            showTransientError(error.localizedDescription)
        }
    }

    func stopDictationAndPaste() {
        guard state.isActiveRecording else { return }

        hotkeyMonitor.resetExternalStop()
        playCue(named: "Tink", volume: 0.20)

        let recordingID = activeRecordingID ?? UUID()
        activeRecordingID = nil

        let clip: RecordedClip
        do {
            clip = try audioRecorder.stop()
        } catch AudioRecorderError.audioTooShort {
            store.removeLiveCheckpoint(for: recordingID)
            state = .idle
            return
        } catch {
            store.removeLiveCheckpoint(for: recordingID)
            showTransientError(error.localizedDescription)
            return
        }

        if clip.peakLevel < 0.004 {
            FlowLog.write("Ignored silent clip (peak=\(clip.peakLevel))")
            store.removeLiveCheckpoint(for: recordingID)
            state = .idle
            return
        }

        let capturedApp = targetApp
        let appName = capturedApp?.localizedName ?? NSWorkspace.shared.frontmostApplication?.localizedName ?? "Active App"
        let language = settings.language
        let restoreClipboard = settings.restoreClipboard

        // Persist the WAV to disk BEFORE calling Whisper so audio can NEVER be lost on crash/restart
        let pending = store.savePendingRecording(
            id: recordingID,
            wavData: clip.wavData,
            durationSeconds: clip.durationSeconds,
            targetAppName: appName
        )

        state = .transcribing
        transcriptionTask?.cancel()
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let text = try await self.whisperEngine.transcribeWithAutoRetry(wavData: clip.wavData, language: language)
                guard !Task.isCancelled else { return }

                // Save transcript permanently to Vault BEFORE attempting paste
                self.store.markCompleted(id: pending.id, text: text)

                let outcome = await self.pasteEngine.paste(
                    text: text,
                    into: capturedApp,
                    restoreClipboard: restoreClipboard
                )

                switch outcome {
                case .pasted:
                    self.state = .idle
                case .copiedOnly(let reason):
                    self.showTransientNotice(reason, durationSeconds: 2.5)
                }
            } catch is CancellationError {
                // Keep WAV on disk as failed/retryable if cancelled during long transcription
                self.store.markFailed(id: pending.id, error: "Cancelled — audio saved, click Retry anytime")
                self.state = .idle
            } catch WhisperEngineError.emptyTranscript {
                self.store.removeEmptyPending(id: pending.id)
                self.state = .idle
            } catch {
                self.store.markFailed(id: pending.id, error: error.localizedDescription)
                self.showTransientError("Audio saved safely — click Menu Bar to retry", durationSeconds: 4.0)
            }
        }
    }

    func cancelDictation() {
        let wasRecording = state.isActiveRecording
        transcriptionTask?.cancel()
        transcriptionTask = nil
        if wasRecording {
            audioRecorder.cancel()
            if let id = activeRecordingID {
                store.removeLiveCheckpoint(for: id)
                activeRecordingID = nil
            }
        }
        hotkeyMonitor.resetExternalStop()
        state = .idle
        FlowLog.write("Dictation cancelled")
    }

    func retryTranscription(entryID: UUID) {
        guard let entry = store.entries.first(where: { $0.id == entryID }),
              let audioURL = store.audioURL(for: entry),
              let wavData = try? Data(contentsOf: audioURL) else {
            showTransientError("Saved audio file not found")
            return
        }

        let language = settings.language
        store.markTranscribing(id: entryID)
        if !state.isBusy {
            state = .transcribing
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let text = try await self.whisperEngine.transcribeWithAutoRetry(wavData: wavData, language: language)
                self.store.markCompleted(id: entryID, text: text)
                self.pasteEngine.copyToClipboard(text)
                self.showTransientNotice("Transcribed & copied to clipboard", durationSeconds: 2.6)
            } catch {
                self.store.markFailed(id: entryID, error: error.localizedDescription)
                self.showTransientError("Retry failed — audio still saved", durationSeconds: 3.5)
            }
        }
    }

    func recoverPendingRecordingsIfNeeded() {
        let pending = store.pendingRecoveryEntries()
        guard !pending.isEmpty else { return }
        guard recoveryTask == nil else { return }

        FlowLog.write("Auto-recovering \(pending.count) interrupted recording(s) from vault…")
        let language = settings.language

        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.recoveryTask = nil }

            var recoveredCount = 0
            var latestRecoveredText: String?

            for entry in pending {
                guard let url = self.store.audioURL(for: entry),
                      let wavData = try? Data(contentsOf: url) else {
                    self.store.markFailed(id: entry.id, error: "Audio file missing")
                    continue
                }
                do {
                    let text = try await self.whisperEngine.transcribeWithAutoRetry(wavData: wavData, language: language)
                    self.store.markCompleted(id: entry.id, text: text)
                    recoveredCount += 1
                    latestRecoveredText = text
                    FlowLog.write("Recovered recording \(entry.id.uuidString) (\(text.count) chars)")
                } catch WhisperEngineError.emptyTranscript {
                    self.store.removeEmptyPending(id: entry.id)
                } catch {
                    self.store.markFailed(id: entry.id, error: error.localizedDescription)
                }
            }

            if recoveredCount > 0, let text = latestRecoveredText {
                self.pasteEngine.copyToClipboard(text)
                if !self.state.isBusy {
                    self.showTransientNotice("Recovered \(recoveredCount) recording & copied", durationSeconds: 3.5)
                }
            }
        }
    }

    func copyTextWithConfirmation(_ text: String) {
        pasteEngine.copyToClipboard(text)
        if !state.isBusy {
            showTransientNotice("Copied to clipboard", durationSeconds: 1.6)
        }
    }

    func transcribeFileAndCopy(url: URL) {
        guard !state.isBusy else { return }
        if !whisperEngine.isReady {
            whisperEngine.startIfNeeded()
            showTransientError("persian-v3-turbo is loading…")
            return
        }

        let language = settings.language
        state = .transcribing
        transcriptionTask?.cancel()
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let text = try await self.whisperEngine.transcribeMediaFile(url: url, language: language)
                guard !Task.isCancelled else { return }

                self.store.saveFileTranscript(text: text, fileName: url.lastPathComponent)
                self.pasteEngine.copyToClipboard(text)
                self.state = .idle

                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Transcribed & Saved to Vault"
                alert.informativeText = String(text.prefix(600)) + (text.count > 600 ? "\n…" : "")
                alert.addButton(withTitle: "OK")
                alert.runModal()
            } catch {
                self.showTransientError(error.localizedDescription, durationSeconds: 4.0)
            }
        }
    }

    func clearHistory() {
        store.clearAll()
    }

    func handleSystemSleep() {
        if state.isActiveRecording {
            // Preserve spoken audio instead of discarding it if the lid closes mid-recording!
            stopDictationAndPaste()
        }
    }

    func shutdown() {
        transcriptionTask?.cancel()
        recoveryTask?.cancel()
        noticeDismissTask?.cancel()
        audioRecorder.cancel()
        hotkeyMonitor.stop()
        whisperEngine.stop()
        hud.hide()
    }

    private func showTransientNotice(_ message: String, durationSeconds: Double = 2.0) {
        state = .notice(message)
        scheduleDismiss(after: durationSeconds)
    }

    private func showTransientError(_ message: String, durationSeconds: Double = 2.8) {
        FlowLog.write("HUD notice: \(message)")
        state = .error(message)
        scheduleDismiss(after: durationSeconds)
    }

    private func scheduleDismiss(after durationSeconds: Double) {
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(durationSeconds * 1000)))
            guard let self, !Task.isCancelled else { return }
            switch self.state {
            case .error, .notice:
                self.state = self.whisperEngine.isReady ? .idle : .loadingModel
            default:
                break
            }
        }
    }

    private func playCue(named name: String, volume: Float) {
        guard settings.playSounds else { return }
        if let sound = NSSound(named: NSSound.Name(name)) {
            sound.volume = volume
            sound.play()
        }
    }
}
