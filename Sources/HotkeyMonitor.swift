import AppKit
import CoreGraphics
import Foundation
import QuartzCore

@MainActor
final class HotkeyMonitor {
    var triggerKey: TriggerKey
    var triggerMode: TriggerMode
    var doubleTapHandsFree: Bool
    var checkSystemActivity: Bool = true

    var onStartRecording: ((_ handsFree: Bool) -> Void)?
    var onStopRecording: (() -> Void)?
    var onCancelRecording: (() -> Void)?
    var canCancelExternally: (() -> Bool)?

    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private var isTriggerDown = false
    private var triggerDownTime: TimeInterval = 0
    private var chordUsedDuringHold = false
    private var holdStartedRecording = false
    private var handsFreeActive = false
    private var pendingHoldTask: Task<Void, Never>?
    private var lastTapReleaseTime: TimeInterval = 0

    private let doubleTapWindow: TimeInterval = 0.36
    private let maxSingleTapDuration: TimeInterval = 0.38

    init(triggerKey: TriggerKey, triggerMode: TriggerMode, doubleTapHandsFree: Bool) {
        self.triggerKey = triggerKey
        self.triggerMode = triggerMode
        self.doubleTapHandsFree = doubleTapHandsFree
    }

    var isRunning: Bool { globalFlagsMonitor != nil }

    @discardableResult
    func start() -> Bool {
        stop()

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags
            MainActor.assumeIsolated {
                self?.handleFlagsChanged(keyCode: keyCode, flags: flags)
            }
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags
            MainActor.assumeIsolated {
                self?.handleFlagsChanged(keyCode: keyCode, flags: flags)
            }
            return event
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                self?.handleKeyDown(keyCode: keyCode)
            }
        }

        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            MainActor.assumeIsolated {
                self?.handleKeyDown(keyCode: keyCode)
            }
            return event
        }

        FlowLog.write("HotkeyMonitor started for \(triggerKey.title) [mode=\(triggerMode.rawValue)]")
        return globalFlagsMonitor != nil
    }

    func stop() {
        pendingHoldTask?.cancel()
        pendingHoldTask = nil
        if let m = globalFlagsMonitor { NSEvent.removeMonitor(m); globalFlagsMonitor = nil }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m); localFlagsMonitor = nil }
        if let m = globalKeyMonitor { NSEvent.removeMonitor(m); globalKeyMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
        resetAllState()
    }

    func setHandsFreeActive(_ active: Bool) {
        handsFreeActive = active
    }

    func resetExternalStop() {
        handsFreeActive = false
        holdStartedRecording = false
        pendingHoldTask?.cancel()
        pendingHoldTask = nil
    }

    func resetAllState() {
        pendingHoldTask?.cancel()
        pendingHoldTask = nil
        isTriggerDown = false
        triggerDownTime = 0
        chordUsedDuringHold = false
        holdStartedRecording = false
        handsFreeActive = false
        lastTapReleaseTime = 0
    }

    func handleKeyDown(keyCode: UInt16) {
        let canCancel = holdStartedRecording || handsFreeActive || (canCancelExternally?() == true)
        if keyCode == 53 && canCancel {
            FlowLog.write("Escape pressed → cancel dictation")
            pendingHoldTask?.cancel()
            pendingHoldTask = nil
            holdStartedRecording = false
            handsFreeActive = false
            onCancelRecording?()
            return
        }

        if isTriggerDown {
            abortActiveHoldAsChord()
        }
    }

    func handleFlagsChanged(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        let hasOtherModifiers =
            !flags.intersection(triggerKey.disallowedModifiers).isEmpty ||
            (triggerKey.oppositeSideMask != 0 && (flags.rawValue & triggerKey.oppositeSideMask) != 0)

        let pressed = triggerKey.isPressed(flags: flags)

        if isTriggerDown && !pressed {
            if hasOtherModifiers {
                chordUsedDuringHold = true
            }
            handleTriggerUp()
            return
        }

        if hasOtherModifiers {
            if isTriggerDown {
                abortActiveHoldAsChord()
            }
            return
        }

        guard keyCode == triggerKey.keyCode else { return }

        if pressed && !isTriggerDown {
            guard !checkSystemActivity || NSEvent.pressedMouseButtons == 0 else { return }
            handleTriggerDown()
        } else if !pressed && isTriggerDown {
            handleTriggerUp()
        }
    }

    private func abortActiveHoldAsChord() {
        chordUsedDuringHold = true
        pendingHoldTask?.cancel()
        pendingHoldTask = nil
        if holdStartedRecording {
            holdStartedRecording = false
            onCancelRecording?()
        }
    }

    private func handleTriggerDown() {
        isTriggerDown = true
        triggerDownTime = CACurrentMediaTime()
        chordUsedDuringHold = false

        if handsFreeActive {
            handsFreeActive = false
            chordUsedDuringHold = true
            lastTapReleaseTime = 0
            FlowLog.write("Hands-free / Toggle STOP requested")
            onStopRecording?()
            return
        }

        if triggerMode == .singleClickToggle {
            return
        }

        let delayMs = triggerKey.holdActivationDelayMs
        pendingHoldTask?.cancel()
        pendingHoldTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled, self.isTriggerDown, !self.chordUsedDuringHold else { return }

            let holdElapsed = CACurrentMediaTime() - self.triggerDownTime
            if self.checkSystemActivity && (NSEvent.pressedMouseButtons != 0 || Self.hadNonModifierActivity(sinceHoldDuration: holdElapsed)) {
                self.chordUsedDuringHold = true
                return
            }

            self.holdStartedRecording = true
            FlowLog.write("Hold-to-Talk START (\(self.triggerKey.shortSymbol), delay=\(delayMs)ms)")
            self.onStartRecording?(false)
        }
    }

    private func handleTriggerUp() {
        let holdElapsed = CACurrentMediaTime() - triggerDownTime
        isTriggerDown = false
        pendingHoldTask?.cancel()
        pendingHoldTask = nil

        if holdStartedRecording {
            holdStartedRecording = false
            FlowLog.write("Hold-to-Talk STOP after \(Int(holdElapsed * 1000))ms")
            onStopRecording?()
            lastTapReleaseTime = 0
            return
        }

        if chordUsedDuringHold || (checkSystemActivity && Self.hadNonModifierActivity(sinceHoldDuration: holdElapsed)) {
            lastTapReleaseTime = 0
            return
        }

        if triggerMode == .singleClickToggle {
            if holdElapsed <= maxSingleTapDuration {
                handsFreeActive = true
                FlowLog.write("Single-Click Toggle START (\(triggerKey.shortSymbol))")
                onStartRecording?(true)
            }
            return
        }

        guard doubleTapHandsFree else {
            lastTapReleaseTime = 0
            return
        }

        let now = CACurrentMediaTime()
        if now - lastTapReleaseTime <= doubleTapWindow {
            lastTapReleaseTime = 0
            handsFreeActive = true
            FlowLog.write("Hands-Free START (double-tap \(triggerKey.shortSymbol))")
            onStartRecording?(true)
        } else {
            lastTapReleaseTime = now
        }
    }

    private static func hadNonModifierActivity(sinceHoldDuration holdElapsed: TimeInterval) -> Bool {
        let window = holdElapsed - 0.004
        guard window > 0 else { return false }
        let trackedTypes: [CGEventType] = [
            .keyDown,
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown,
            .scrollWheel,
        ]
        for type in trackedTypes {
            let elapsed = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type)
            if elapsed >= 0, elapsed <= window {
                return true
            }
        }
        return false
    }
}
