import AppKit
import Foundation
import IOKit.hidsystem

@main
@MainActor
enum VerifyPersianFlow {
    private static var passed = 0
    private static var failed = 0

    static func main() async {
        FlowLog.isEnabled = false
        testTriggerKeyDefinitions()
        testTranscriptCleaning()
        testWAVEncoderHeader()
        testTranscriptVaultAndCrashRecovery()
        await testHoldToTalkAndCmdFlipGuard()
        await testChordCancellation()
        await testEscapeCancelsRecording()
        testSingleClickToggleMode()

        print("\nPersianFlow verification: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }

    private static func expect(_ condition: Bool, _ label: String) {
        if condition {
            passed += 1
            print("  ✓ \(label)")
        } else {
            failed += 1
            print("  ✗ FAIL: \(label)")
        }
    }

    private static func testTriggerKeyDefinitions() {
        print("TriggerKey definitions:")
        expect(TriggerKey.rightCommand.keyCode == 54, "Right Command keyCode is 54")
        expect(TriggerKey.rightCommand.holdActivationDelayMs == 320, "Right Command hold delay is 320ms (CmdFlip-safe)")
        expect(TriggerKey.rightOption.holdActivationDelayMs == 160, "Right Option hold delay is 160ms")

        let rightCmdFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))
        let leftCmdFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICELCMDKEYMASK))
        expect(TriggerKey.rightCommand.isPressed(flags: rightCmdFlags), "Right Command mask detected")
        expect(!TriggerKey.rightCommand.isPressed(flags: leftCmdFlags), "Left Command ignored by Right Command trigger")
    }

    private static func testTranscriptCleaning() {
        print("Whisper transcript cleaning:")
        let sample = "  سلام، نمی‌دونم چرا این‌طوری می‌شه.\n [BLANK_AUDIO] (موسیقی)\n خوبه!  "
        let cleaned = WhisperEngine.cleanTranscript(sample)
        expect(cleaned == "سلام، نمی‌دونم چرا این‌طوری می‌شه. خوبه!", "Preserves Persian ZWNJ, punctuation, and strips artifacts")

        let blankOnly = WhisperEngine.cleanTranscript("  [BLANK_AUDIO]  ")
        expect(blankOnly.isEmpty, "Blank audio marker cleans to empty string")
    }

    private static func testWAVEncoderHeader() {
        print("WAV encoder:")
        let pcm = Data(repeating: 0x01, count: 3200)
        let wav = WAVEncoder.wrap(pcmData: pcm, sampleRate: 16000, channels: 1, bitsPerSample: 16)
        expect(wav.count == 44 + 3200, "WAV byte length is 44-byte header + PCM payload")
        expect(String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF", "Starts with RIFF")
        expect(String(data: wav.subdata(in: 8..<12), encoding: .ascii) == "WAVE", "Contains WAVE marker")
        expect(String(data: wav.subdata(in: 36..<40), encoding: .ascii) == "data", "Contains data chunk header")
    }

    private static func testTranscriptVaultAndCrashRecovery() {
        print("Transcript Vault & Crash Recovery:")
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("persianflow-vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = TranscriptStore(baseDirectory: tmpDir)
        let id = UUID()
        let wav = WAVEncoder.wrap(pcmData: Data(repeating: 0x02, count: 32_000), sampleRate: 16_000, channels: 1, bitsPerSample: 16)
        let pending = store.savePendingRecording(id: id, wavData: wav, durationSeconds: 1.0, targetAppName: "Notes")
        expect(pending.status == .transcribing, "New recording saved as pending before transcription")
        expect(store.audioURL(for: pending) != nil, "WAV file persisted on disk before transcription")

        // Simulate crash mid-transcription & cold restart
        let reloaded = TranscriptStore(baseDirectory: tmpDir)
        expect(reloaded.pendingRecoveryEntries().count == 1, "Reloaded store detects interrupted pending recording for auto-recovery")

        // Simulate crash mid-live-recording with leftover .pcm stream checkpoint (1 second = 32000 bytes)
        let liveID = UUID()
        let pcmURL = reloaded.liveCheckpointURL(for: liveID)
        try? Data(repeating: 0x03, count: 32_000).write(to: pcmURL)
        let recoveredStore = TranscriptStore(baseDirectory: tmpDir)
        let recoveredEntry = recoveredStore.entries.first { $0.id == liveID }
        expect(recoveredEntry != nil && recoveredEntry?.status == .transcribing, "Interrupted live .pcm checkpoint auto-converted to recoverable entry")
        expect(recoveredEntry.flatMap { recoveredStore.audioURL(for: $0) } != nil, "Recovered .pcm checkpoint converted to valid .wav on disk")

        // Mark completed and verify persistence
        recoveredStore.markCompleted(id: id, text: "سلام دنیا، تست ذخیره امن!")
        let finalStore = TranscriptStore(baseDirectory: tmpDir)
        expect(finalStore.latestCompleted?.text == "سلام دنیا، تست ذخیره امن!", "Completed transcript persisted permanently across restarts")
    }

    private static func testHoldToTalkAndCmdFlipGuard() async {
        print("Hold-to-Talk & CmdFlip-safe quick-tap guard:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .holdToTalk, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var starts = 0
        var stops = 0
        monitor.onStartRecording = { _ in starts += 1 }
        monitor.onStopRecording = { stops += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))

        // Quick tap (< 300ms): must NOT start dictation (stays free for CmdFlip)
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(120))
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 0 && stops == 0, "Quick tap (<300ms) does not start dictation")

        // Real hold (> 320ms): starts dictation, release stops dictation
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(380))
        expect(starts == 1, "Hold (>=320ms) starts dictation")
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(stops == 1, "Releasing Right Command stops dictation")
    }

    private static func testChordCancellation() async {
        print("Chord safety:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .holdToTalk, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var starts = 0
        monitor.onStartRecording = { _ in starts += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(80))
        monitor.handleKeyDown(keyCode: 8) // Right Cmd + C
        try? await Task.sleep(for: .milliseconds(320))
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 0, "Right Cmd + C chord never starts dictation")
    }

    private static func testEscapeCancelsRecording() async {
        print("Escape cancellation:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .holdToTalk, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var cancelled = 0
        monitor.onCancelRecording = { cancelled += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(380))
        monitor.handleKeyDown(keyCode: 53) // Escape
        expect(cancelled == 1, "Escape cancels active recording")
    }

    private static func testSingleClickToggleMode() {
        print("Single-Click Toggle mode:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .singleClickToggle, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var starts = 0
        var stops = 0
        monitor.onStartRecording = { _ in starts += 1 }
        monitor.onStopRecording = { stops += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))

        // First tap starts
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 1 && stops == 0, "First tap starts hands-free recording")

        // Second tap stops
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 1 && stops == 1, "Second tap stops recording without restarting")
    }
}
