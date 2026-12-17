import AppKit
import AVFoundation
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let coordinator = FlowCoordinator()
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
        FlowLog.write("PersianFlow launched (AXTrusted=\(trusted), Mic=\(micStatus.rawValue))")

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

        // Prompt once via system dialog on first launch so PersianFlow appears in Accessibility list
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
        case .idle:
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
            (statusText, dotColor) = ("Ready · \(settings.triggerMode.shortHint) \(settings.triggerKey.shortSymbol) (Persian Local)", .systemGreen)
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

        // Trigger Key Submenu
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
        menu.addItem(triggerItem)

        // Trigger Mode Submenu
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
        menu.addItem(modeItem)

        menu.addItem(.separator())

        menu.addItem(makeToggle("Double-Tap for Hands-Free", isOn: settings.doubleTapHandsFree, action: #selector(toggleDoubleTap)))
        menu.addItem(makeToggle("Restore Previous Clipboard", isOn: settings.restoreClipboard, action: #selector(toggleRestoreClipboard)))
        menu.addItem(makeToggle("Show Floating Indicator", isOn: settings.showHUD, action: #selector(toggleShowHUD)))
        menu.addItem(makeToggle("Sound Feedback", isOn: settings.playSounds, action: #selector(togglePlaySounds)))

        menu.addItem(.separator())

        let toggleTitle = coordinator.state.isActiveRecording ? "Stop Dictation & Paste" : "Start Dictation Now"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(toggleManualDictation), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let fileItem = NSMenuItem(title: "Transcribe Audio/Video File…", action: #selector(transcribeMediaFile), keyEquivalent: "")
        fileItem.target = self
        menu.addItem(fileItem)

        menu.addItem(.separator())

        // Recent Transcripts Submenu
        let historyItem = NSMenuItem(title: "Recent Transcripts", action: nil, keyEquivalent: "")
        let historyMenu = NSMenu()
        if coordinator.recentTranscripts.isEmpty {
            let empty = NSMenuItem(title: "No transcripts yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            historyMenu.addItem(empty)
        } else {
            let hint = NSMenuItem(title: "Click an item to copy", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            historyMenu.addItem(hint)
            historyMenu.addItem(.separator())
            for entry in coordinator.recentTranscripts {
                let item = NSMenuItem(
                    title: "\(entry.shortPreview)  (\(entry.targetAppName))",
                    action: #selector(copyHistoryEntry(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = entry.text
                historyMenu.addItem(item)
            }
            historyMenu.addItem(.separator())
            let clearItem = NSMenuItem(title: "Clear History", action: #selector(clearHistory), keyEquivalent: "")
            clearItem.target = self
            historyMenu.addItem(clearItem)
        }
        historyItem.submenu = historyMenu
        menu.addItem(historyItem)

        // Diagnostics Submenu
        let diagItem = NSMenuItem(title: "Engine & Logs", action: nil, keyEquivalent: "")
        let diagMenu = NSMenu()

        let modelInfo = NSMenuItem(title: "Model: \(coordinator.whisperEngine.activeModelName)", action: nil, keyEquivalent: "")
        modelInfo.isEnabled = false
        diagMenu.addItem(modelInfo)

        let restartItem = NSMenuItem(title: "Restart Whisper Engine", action: #selector(restartEngine), keyEquivalent: "")
        restartItem.target = self
        diagMenu.addItem(restartItem)

        let logItem = NSMenuItem(title: "Open Debug Log", action: #selector(openDebugLog), keyEquivalent: "")
        logItem.target = self
        diagMenu.addItem(logItem)

        diagItem.submenu = diagMenu
        menu.addItem(diagItem)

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

    @objc private func copyHistoryEntry(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        coordinator.pasteEngine.copyToClipboard(text)
    }

    @objc private func clearHistory() {
        coordinator.clearHistory()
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
