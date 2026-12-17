import AppKit
import Foundation

@MainActor
final class FlowCoordinator {
    let settings = FlowSettings()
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

    private(set) var recentTranscripts: [TranscriptEntry] = []

    private var targetApp: NSRunningApplication?
    private var transcriptionTask: Task<Void, Never>?
    private var errorDismissTask: Task<Void, Never>?
    private let maxRecentTranscripts = 10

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
            errorDismissTask?.cancel()
            try audioRecorder.start()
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

        let clip: RecordedClip
        do {
            clip = try audioRecorder.stop()
        } catch AudioRecorderError.audioTooShort {
            state = .idle
            return
        } catch {
            showTransientError(error.localizedDescription)
            return
        }

        if clip.peakLevel < 0.004 {
            FlowLog.write("Ignored silent clip (peak=\(clip.peakLevel))")
            state = .idle
            return
        }

        let capturedApp = targetApp
        let language = settings.language
        let restoreClipboard = settings.restoreClipboard
        state = .transcribing

        transcriptionTask?.cancel()
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let text = try await self.whisperEngine.transcribe(wavData: clip.wavData, language: language)
                guard !Task.isCancelled else { return }

                let outcome = await self.pasteEngine.paste(
                    text: text,
                    into: capturedApp,
                    restoreClipboard: restoreClipboard
                )

                let entry = TranscriptEntry(
                    text: text,
                    timestamp: Date(),
                    targetAppName: capturedApp?.localizedName ?? "Active App",
                    durationSeconds: clip.durationSeconds
                )
                self.recordHistory(entry)

                switch outcome {
                case .pasted:
                    self.state = .idle
                case .copiedOnly(let reason):
                    self.showTransientError(reason, durationSeconds: 2.5)
                }
            } catch is CancellationError {
                self.state = .idle
            } catch WhisperEngineError.emptyTranscript {
                self.state = .idle
            } catch {
                self.showTransientError(error.localizedDescription)
            }
        }
    }

    func cancelDictation() {
        transcriptionTask?.cancel()
        transcriptionTask = nil
        audioRecorder.cancel()
        hotkeyMonitor.resetExternalStop()
        state = .idle
        FlowLog.write("Dictation cancelled")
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

                self.pasteEngine.copyToClipboard(text)
                self.recordHistory(TranscriptEntry(
                    text: text,
                    timestamp: Date(),
                    targetAppName: url.lastPathComponent,
                    durationSeconds: 0
                ))
                self.state = .idle

                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Transcribed & Copied to Clipboard"
                alert.informativeText = String(text.prefix(600)) + (text.count > 600 ? "\n…" : "")
                alert.addButton(withTitle: "OK")
                alert.runModal()
            } catch {
                self.showTransientError(error.localizedDescription, durationSeconds: 4.0)
            }
        }
    }

    func clearHistory() {
        recentTranscripts.removeAll()
    }

    func handleSystemSleep() {
        if state.isBusy {
            cancelDictation()
        }
    }

    func shutdown() {
        transcriptionTask?.cancel()
        errorDismissTask?.cancel()
        audioRecorder.cancel()
        hotkeyMonitor.stop()
        whisperEngine.stop()
        hud.hide()
    }

    private func recordHistory(_ entry: TranscriptEntry) {
        recentTranscripts.insert(entry, at: 0)
        if recentTranscripts.count > maxRecentTranscripts {
            recentTranscripts.removeLast(recentTranscripts.count - maxRecentTranscripts)
        }
    }

    private func showTransientError(_ message: String, durationSeconds: Double = 2.8) {
        FlowLog.write("HUD notice: \(message)")
        state = .error(message)
        errorDismissTask?.cancel()
        errorDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(durationSeconds * 1000)))
            guard let self, !Task.isCancelled else { return }
            if case .error = self.state {
                self.state = self.whisperEngine.isReady ? .idle : .loadingModel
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
