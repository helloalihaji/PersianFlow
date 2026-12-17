import AVFoundation
import Foundation

struct RecordedClip: Sendable {
    let wavData: Data
    let durationSeconds: Double
    let peakLevel: Float
}

enum AudioRecorderError: LocalizedError {
    case permissionDenied
    case invalidInputFormat
    case converterInitFailed
    case audioTooShort

    var errorDescription: String? {
        switch self {
        case .permissionDenied: "Microphone permission required"
        case .invalidInputFormat: "No active microphone input found"
        case .converterInitFailed: "Audio format converter failed"
        case .audioTooShort: "Recording too short"
        }
    }
}

private final class PCMBufferStore: @unchecked Sendable {
    private let lock = NSLock()
    private var samples = Data()
    private var pendingFlush = Data()
    private var peak: Float = 0
    private var lastLevelReportTime: TimeInterval = 0
    private let checkpointURL: URL?
    private let flushQueue = DispatchQueue(label: "dev.persianflow.pcm-flush", qos: .utility)
    private let flushThresholdBytes = 48_000 // ~1.5s of 16kHz 16-bit mono PCM

    init(checkpointURL: URL? = nil) {
        self.checkpointURL = checkpointURL
    }

    func reset() {
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        pendingFlush.removeAll(keepingCapacity: true)
        peak = 0
        lastLevelReportTime = 0
        lock.unlock()
    }

    func append(int16Ptr: UnsafePointer<Int16>, frameCount: Int) -> (rms: Float, shouldReport: Bool) {
        let byteCount = frameCount * MemoryLayout<Int16>.size
        var sumSq: Double = 0
        var localPeak: Float = 0

        for i in 0..<frameCount {
            let normalized = Float(int16Ptr[i]) / 32768.0
            let absVal = abs(normalized)
            if absVal > localPeak { localPeak = absVal }
            sumSq += Double(normalized * normalized)
        }
        let rms = frameCount > 0 ? Float(sqrt(sumSq / Double(frameCount))) : 0

        let rawPtr = UnsafeRawPointer(int16Ptr).assumingMemoryBound(to: UInt8.self)
        var chunkToFlush: Data?

        lock.lock()
        samples.append(rawPtr, count: byteCount)
        if checkpointURL != nil {
            pendingFlush.append(rawPtr, count: byteCount)
            if pendingFlush.count >= flushThresholdBytes {
                chunkToFlush = pendingFlush
                pendingFlush = Data()
            }
        }
        if localPeak > peak { peak = localPeak }
        let now = ProcessInfo.processInfo.systemUptime
        let shouldReport = (now - lastLevelReportTime) >= 0.04
        if shouldReport {
            lastLevelReportTime = now
        }
        lock.unlock()

        if let chunk = chunkToFlush, let url = checkpointURL {
            flushQueue.async {
                Self.appendToDisk(chunk, url: url)
            }
        }

        return (rms, shouldReport)
    }

    func finalizeWav(sampleRate: UInt32 = 16000) -> RecordedClip {
        lock.lock()
        let pcm = samples
        let peakVal = peak
        samples.removeAll(keepingCapacity: false)
        pendingFlush.removeAll(keepingCapacity: false)
        lock.unlock()

        if let url = checkpointURL {
            flushQueue.sync {
                try? FileManager.default.removeItem(at: url)
            }
        }

        let duration = Double(pcm.count) / Double(sampleRate * 2)
        let wav = WAVEncoder.wrap(pcmData: pcm, sampleRate: sampleRate, channels: 1, bitsPerSample: 16)
        return RecordedClip(wavData: wav, durationSeconds: duration, peakLevel: peakVal)
    }

    func discardCheckpoint() {
        reset()
        if let url = checkpointURL {
            flushQueue.sync {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func appendToDisk(_ data: Data, url: URL) {
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}

enum WAVEncoder {
    static func wrap(pcmData: Data, sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        var header = Data(capacity: 44 + pcmData.count)
        header.append(contentsOf: "RIFF".utf8)
        header.append(littleEndian: chunkSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: UInt16(1))
        header.append(littleEndian: channels)
        header.append(littleEndian: sampleRate)
        header.append(littleEndian: byteRate)
        header.append(littleEndian: blockAlign)
        header.append(littleEndian: bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.append(littleEndian: dataSize)
        header.append(pcmData)
        return header
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}

/// Nonisolated audio capture session so Swift 6 never injects `@MainActor`
/// isolation checks into CoreAudio's realtime tap callback.
private final class AudioCaptureSession: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let store: PCMBufferStore
    let inputSampleRate: Double

    init(checkpointURL: URL?, onLevel: @escaping @Sendable (Float) -> Void) throws {
        self.store = PCMBufferStore(checkpointURL: checkpointURL)
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioRecorderError.invalidInputFormat
        }
        self.inputSampleRate = inputFormat.sampleRate

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw AudioRecorderError.converterInitFailed
        }

        let bufferStore = self.store
        let ratio = 16_000.0 / inputFormat.sampleRate

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
                return
            }

            var provided = false
            var convError: NSError?
            let status = converter.convert(to: converted, error: &convError) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard status != .error, convError == nil, converted.frameLength > 0,
                  let int16Data = converted.int16ChannelData?[0] else {
                return
            }

            let (rms, shouldReport) = bufferStore.append(int16Ptr: int16Data, frameCount: Int(converted.frameLength))
            if shouldReport {
                onLevel(min(1.0, rms * 6.5))
            }
        }

        engine.prepare()
        try engine.start()
    }

    func stopAndFinalize() -> RecordedClip {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        return store.finalizeWav()
    }

    func cancel() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        store.discardCheckpoint()
    }
}

@MainActor
final class AudioRecorder {
    var onAudioLevel: ((Float) -> Void)?

    private var session: AudioCaptureSession?
    private(set) var isRecording = false

    static var authorizationStatus: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    func start(checkpointURL: URL? = nil) throws {
        guard Self.authorizationStatus == .authorized else {
            throw AudioRecorderError.permissionDenied
        }

        cancel()

        let capturedSession = try AudioCaptureSession(checkpointURL: checkpointURL) { [weak self] level in
            Task { @MainActor [weak self] in
                self?.onAudioLevel?(level)
            }
        }
        session = capturedSession
        isRecording = true
        FlowLog.write("AudioRecorder started (input=\(Int(capturedSession.inputSampleRate))Hz → 16kHz mono)")
    }

    func stop() throws -> RecordedClip {
        guard let active = session else {
            isRecording = false
            onAudioLevel?(0)
            throw AudioRecorderError.audioTooShort
        }
        session = nil
        isRecording = false
        onAudioLevel?(0)

        let clip = active.stopAndFinalize()
        FlowLog.write(String(format: "AudioRecorder stopped (duration=%.2fs, peak=%.3f, bytes=%d)",
                             clip.durationSeconds, clip.peakLevel, clip.wavData.count))
        if clip.durationSeconds < 0.25 {
            throw AudioRecorderError.audioTooShort
        }
        return clip
    }

    func cancel() {
        session?.cancel()
        session = nil
        isRecording = false
        onAudioLevel?(0)
    }
}
