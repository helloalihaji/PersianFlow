import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let coordinator = FlowCoordinator()
    private let historyWindow = HistoryWindowController()
    private var statusItem: NSStatusItem?
    private var permissionRetryTimer: Timer?
    private var activityToken: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ProcessInfo.processInfo.disableAutomaticTermination("Global Persian dictation listener")
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Low-latency Right-Command listener for PersianFlow"
        )

        let trusted = AXHelpers.isTrusted(prompt: false)
        let micStatus = AudioRecorder.authorizationStatus
        FlowLog.write("PersianFlow launched (AXTrusted=\(trusted), Mic=\(micStatus.rawValue), SavedEntries=\(coordinator.store.entries.count))")

        setupStatusItem()

        coordinator.onStateChange = { [weak self] state in
            self?.updateStatusIcon(for: state)
        }

        coordinator.bootEngine()
        ensureMonitoringOrWaitForTrust()
        observeWorkspaceNotifications()

        if micStatus == .notDetermined {
            Task { @MainActor in
                _ = await AudioRecorder.requestPermission()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionRetryTimer?.invalidate()
        permissionRetryTimer = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        historyWindow.close()
        coordinator.shutdown()
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    private func observeWorkspaceNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(handleAppActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSystemSleep), name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSystemSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
    }

    @objc private func handleAppActivated() {
        if AXHelpers.isTrusted() {
            if !coordinator.hotkeyMonitor.isRunning {
                _ = coordinator.startMonitoring()
                updateStatusIcon(for: coordinator.state)
            }
        } else if coordinator.hotkeyMonitor.isRunning {
            coordinator.hotkeyMonitor.stop()
            ensureMonitoringOrWaitForTrust()
        }
    }

    @objc private func handleSystemSleep() {
        coordinator.handleSystemSleep()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        updateStatusIcon(for: .loadingModel)

        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
    }

    private func ensureMonitoringOrWaitForTrust() {
        if AXHelpers.isTrusted() {
            permissionRetryTimer?.invalidate()
            permissionRetryTimer = nil
            _ = coordinator.startMonitoring()
            updateStatusIcon(for: coordinator.state)
            return
        }

        _ = AXHelpers.isTrusted(prompt: true)
        updateStatusIcon(for: coordinator.state)

        permissionRetryTimer?.invalidate()
        permissionRetryTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if AXHelpers.isTrusted() {
                    FlowLog.write("Accessibility permission granted!")
                    self.permissionRetryTimer?.invalidate()
                    self.permissionRetryTimer = nil
                    _ = self.coordinator.startMonitoring()
                    self.updateStatusIcon(for: self.coordinator.state)
                }
            }
        }
    }

    private func updateStatusIcon(for state: FlowState) {
        guard let button = statusItem?.button else { return }

        let symbolName: String
        switch state {
        case .loadingModel:
            symbolName = "arrow.trianglehead.2.clockwise"
        case .idle, .notice:
            let ready = coordinator.hotkeyMonitor.isRunning && AXHelpers.isTrusted() && coordinator.whisperEngine.isReady
            symbolName = ready ? "waveform.circle.fill" : "waveform.circle"
        case .recording:
            symbolName = "mic.circle.fill"
        case .transcribing:
            symbolName = "ellipsis.circle.fill"
        case .error:
            symbolName = "exclamationmark.triangle"
        }

        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "PersianFlow")?
            .withSymbolConfiguration(config)
        image?.isTemplate = !state.isActiveRecording
        button.image = image
        button.contentTintColor = state.isActiveRecording ? .systemGreen : nil
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = coordinator.settings
        let axTrusted = AXHelpers.isTrusted()
        let micOK = AudioRecorder.authorizationStatus == .authorized
        let engineReady = coordinator.whisperEngine.isReady

        if axTrusted && !coordinator.hotkeyMonitor.isRunning {
            ensureMonitoringOrWaitForTrust()
        }

        let (statusText, dotColor): (String, NSColor)
        if !axTrusted {
            (statusText, dotColor) = ("Needs Accessibility Permission", .systemOrange)
        } else if !micOK {
            (statusText, dotColor) = ("Needs Microphone Permission", .systemOrange)
        } else if !engineReady {
            (statusText, dotColor) = ("Loading persian-v3-turbo…", .systemYellow)
        } else {
            (statusText, dotColor) = ("Ready · \(settings.triggerMode.shortHint) \(settings.triggerKey.shortSymbol)", .systemGreen)
        }

        let header = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        header.image = statusBadgeImage(color: dotColor)
        menu.addItem(header)

        if !axTrusted {
            let axItem = NSMenuItem(title: "Open Accessibility Settings…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
            axItem.target = self
            menu.addItem(axItem)
        }
        if !micOK {
            let micItem = NSMenuItem(title: "Grant / Open Microphone Settings…", action: #selector(openMicrophoneSettings), keyEquivalent: "")
            micItem.target = self
            menu.addItem(micItem)
        }

        menu.addItem(.separator())

        // MARK: Top-Level Transcript Vault (Zero-Loss Access)

        if let latest = coordinator.store.latestCompleted {
            let copyLast = NSMenuItem(
                title: "Copy Last Transcript (\(latest.text.count) chars · \(latest.formattedDuration))",
                action: #selector(copyLastTranscript),
                keyEquivalent: ""
            )
            copyLast.target = self
            copyLast.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            menu.addItem(copyLast)
        }

        let openVault = NSMenuItem(
            title: "Open Transcript History… (\(coordinator.store.entries.count))",
            action: #selector(openTranscriptHistory),
            keyEquivalent: ""
        )
        openVault.target = self
        openVault.image = NSImage(systemSymbolName: "text.alignright", accessibilityDescription: nil)
        menu.addItem(openVault)

        let recentTop = Array(coordinator.store.entries.prefix(6))
        if !recentTop.isEmpty {
            menu.addItem(.separator())
            let sectionTitle = NSMenuItem(title: "Recent Transcripts (click to copy / retry)", action: nil, keyEquivalent: "")
            sectionTitle.isEnabled = false
            menu.addItem(sectionTitle)

            for entry in recentTop {
                let item: NSMenuItem
                switch entry.status {
                case .completed:
                    item = NSMenuItem(
                        title: "[\(entry.formattedTime) · \(entry.formattedDuration)]  \(entry.shortPreview)",
                        action: #selector(copyHistoryEntry(_:)),
                        keyEquivalent: ""
                    )
                    item.representedObject = entry.text
                    item.image = statusBadgeImage(color: .systemGreen)
                case .transcribing:
                    item = NSMenuItem(
                        title: "[\(entry.formattedTime) · \(entry.formattedDuration)]  Transcribing…",
                        action: nil,
                        keyEquivalent: ""
                    )
                    item.isEnabled = false
                    item.image = statusBadgeImage(color: .systemYellow)
                case .failed:
                    item = NSMenuItem(
                        title: "[\(entry.formattedTime) · \(entry.formattedDuration)]  Audio saved · Click to Retry",
                        action: #selector(retryHistoryEntry(_:)),
                        keyEquivalent: ""
                    )
                    item.representedObject = entry.id.uuidString
                    item.image = statusBadgeImage(color: .systemOrange)
                }
                item.target = self
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let toggleTitle = coordinator.state.isActiveRecording ? "Stop Dictation & Paste" : "Start Dictation Now"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleManualDictation), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let fileItem = NSMenuItem(title: "Transcribe Audio/Video File…", action: #selector(transcribeMediaFile), keyEquivalent: "")
        fileItem.target = self
        menu.addItem(fileItem)

        menu.addItem(.separator())

        // Settings Submenu (keeps main menu clean & focused on transcripts!)
        let settingsItem = NSMenuItem(title: "Preferences", action: nil, keyEquivalent: "")
        let settingsMenu = NSMenu()

        let triggerItem = NSMenuItem(title: "Trigger Key: \(settings.triggerKey.title)", action: nil, keyEquivalent: "")
        let triggerMenu = NSMenu()
        for key in TriggerKey.allCases {
            let item = NSMenuItem(title: key.title, action: #selector(selectTriggerKey(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key.rawValue
            item.state = (key == settings.triggerKey) ? .on : .off
            triggerMenu.addItem(item)
        }
        triggerItem.submenu = triggerMenu
        settingsMenu.addItem(triggerItem)

        let modeItem = NSMenuItem(title: "Mode: \(settings.triggerMode.title)", action: nil, keyEquivalent: "")
        let modeMenu = NSMenu()
        for mode in TriggerMode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectTriggerMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == settings.triggerMode) ? .on : .off
            modeMenu.addItem(item)
        }
        modeItem.submenu = modeMenu
        settingsMenu.addItem(modeItem)

        settingsMenu.addItem(.separator())
        settingsMenu.addItem(makeToggle("Double-Tap for Hands-Free", isOn: settings.doubleTapHandsFree, action: #selector(toggleDoubleTap)))
        settingsMenu.addItem(makeToggle("Restore Previous Clipboard", isOn: settings.restoreClipboard, action: #selector(toggleRestoreClipboard)))
        settingsMenu.addItem(makeToggle("Show Floating Indicator", isOn: settings.showHUD, action: #selector(toggleShowHUD)))
        settingsMenu.addItem(makeToggle("Sound Feedback", isOn: settings.playSounds, action: #selector(togglePlaySounds)))

        settingsMenu.addItem(.separator())
        let modelInfo = NSMenuItem(title: "Model: \(coordinator.whisperEngine.activeModelName)", action: nil, keyEquivalent: "")
        modelInfo.isEnabled = false
        settingsMenu.addItem(modelInfo)

        let recordingsFolder = NSMenuItem(title: "Open Saved Recordings Folder", action: #selector(openRecordingsFolder), keyEquivalent: "")
        recordingsFolder.target = self
        settingsMenu.addItem(recordingsFolder)

        let restartItem = NSMenuItem(title: "Restart Whisper Engine", action: #selector(restartEngine), keyEquivalent: "")
        restartItem.target = self
        settingsMenu.addItem(restartItem)

        let logItem = NSMenuItem(title: "Open Debug Log", action: #selector(openDebugLog), keyEquivalent: "")
        logItem.target = self
        settingsMenu.addItem(logItem)

        settingsItem.submenu = settingsMenu
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit PersianFlow", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func makeToggle(_ title: String, isOn: Bool, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = isOn ? .on : .off
        return item
    }

    private func statusBadgeImage(color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
            .applying(.init(hierarchicalColor: color))
        return NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    // MARK: - Actions

    @objc private func copyLastTranscript() {
        guard let latest = coordinator.store.latestCompleted else { return }
        coordinator.copyTextWithConfirmation(latest.text)
    }

    @objc private func openTranscriptHistory() {
        historyWindow.show(coordinator: coordinator)
    }

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        coordinator.copyTextWithConfirmation(text)
    }

    @objc private func retryHistoryEntry(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let id = UUID(uuidString: raw) else { return }
        coordinator.retryTranscription(entryID: id)
    }

    @objc private func openRecordingsFolder() {
        NSWorkspace.shared.open(coordinator.store.recordingsDirectoryURL)
    }

    @objc private func selectTriggerKey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let key = TriggerKey(rawValue: raw) else { return }
        coordinator.settings.triggerKey = key
        coordinator.updateHotkeySettings()
    }

    @objc private func selectTriggerMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = TriggerMode(rawValue: raw) else { return }
        coordinator.settings.triggerMode = mode
        coordinator.updateHotkeySettings()
    }

    @objc private func toggleDoubleTap() {
        coordinator.settings.doubleTapHandsFree.toggle()
        coordinator.updateHotkeySettings()
    }

    @objc private func toggleRestoreClipboard() {
        coordinator.settings.restoreClipboard.toggle()
    }

    @objc private func toggleShowHUD() {
        coordinator.settings.showHUD.toggle()
        if !coordinator.settings.showHUD {
            coordinator.hud.hide()
        }
    }

    @objc private func togglePlaySounds() {
        coordinator.settings.playSounds.toggle()
    }

    @objc private func toggleManualDictation() {
        if coordinator.state.isActiveRecording {
            coordinator.stopDictationAndPaste()
        } else {
            coordinator.startDictation(handsFree: true, fromExternalMenu: true)
        }
    }

    @objc private func transcribeMediaFile() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "Choose Persian Audio or Video File"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .mpeg4Audio, .mp3, .wav]
        if panel.runModal() == .OK, let url = panel.url {
            coordinator.transcribeFileAndCopy(url: url)
        }
    }

    @objc private func restartEngine() {
        coordinator.bootEngine()
    }

    @objc private func openDebugLog() {
        if !FileManager.default.fileExists(atPath: FlowLog.logURL.path) {
            FlowLog.write("Log file opened")
        }
        NSWorkspace.shared.open(FlowLog.logURL)
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openMicrophoneSettings() {
        if AudioRecorder.authorizationStatus == .notDetermined {
            Task { @MainActor in
                _ = await AudioRecorder.requestPermission()
            }
            return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
