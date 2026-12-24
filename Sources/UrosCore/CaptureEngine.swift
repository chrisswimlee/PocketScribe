import AVFoundation
import Foundation

/// Turns microphone buffers into 16 kHz mono samples, and back into a buffer the speech model can read.
public enum AudioPCM {
    public static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0,
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, destination) {
            guard let src = from.mData, let dst = to.mData else { continue }
            dst.copyMemory(from: src, byteCount: Int(from.mDataByteSize))
        }
        return copy
    }

    public static func floatBuffer(from samples: [Float], sampleRate: Double = 16_000) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, sample) in samples.enumerated() { channel[i] = sample }
        return buffer
    }

    /// 16 kHz mono float samples. Stereo is averaged down to one channel first.
    /// `converter` is reused while the input format stays the same.
    public static func samples16kMono(from buffer: AVAudioPCMBuffer, converter: inout AVAudioConverter?) -> [Float] {
        let source = monoBuffer(buffer) ?? buffer
        if source.format.sampleRate == 16_000, source.format.channelCount == 1,
           source.format.commonFormat == .pcmFormatFloat32, let channel = source.floatChannelData {
            return Array(UnsafeBufferPointer(start: channel[0], count: Int(source.frameLength)))
        }
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { return [] }
        if converter == nil || converter?.inputFormat != source.format {
            converter = AVAudioConverter(from: source.format, to: target)
        }
        guard let converter else { return [] }
        let ratio = target.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount((Double(source.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: max(capacity, 1)) else { return [] }
        var error: NSError?
        var fed = false
        converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return source
        }
        guard error == nil, let channel = output.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }

    /// Averages every channel into a mono float buffer at the same sample rate. Nil when the
    /// buffer isn't float audio; the caller then lets `AVAudioConverter` handle it.
    private static func monoBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 1, buffer.format.commonFormat == .pcmFormatFloat32,
              let data = buffer.floatChannelData,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buffer.format.sampleRate, channels: 1, interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let channel = mono.floatChannelData?[0]
        else { return nil }
        mono.frameLength = buffer.frameLength
        let scale = 1 / Float(channels)
        for i in 0..<frames {
            var sum: Float = 0
            for c in 0..<channels { sum += data[c][i] }
            channel[i] = sum * scale
        }
        return mono
    }

    /// 0...1 from the loudness of a 16 kHz buffer, matching the meter the recorder used to show.
    public static func level(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = sqrt(sum / Float(samples.count))
        let db = 20 * log10(max(rms, 1e-8))
        return max(0, min(1, (db + 50) / 50))
    }
}

/// Mixes microphone samples with call audio on one timeline. `at` is a sample index at 16 kHz
/// from the moment recording began, so a late buffer lands where it was spoken.
/// Until call audio shows up, the microphone is held briefly and then written on its own.
struct SampleMixer {
    var mixCallAudio: Bool
    private struct Chunk {
        var start: Int
        var samples: [Float]
    }
    private var micChunks: [Chunk] = []
    private var callChunks: [Chunk] = []
    private var callSeen = false
    private var emitted = 0
    static let holdSamples = 8_000
    /// How far one side may run ahead before the other is treated as silence.
    static let maxSkew = 16_000
    /// A timestamp jump bigger than this is a bad clock, not a real pause.
    static let maxGap = 16_000 * 3

    init(mixCallAudio: Bool) { self.mixCallAudio = mixCallAudio }

    mutating func addMic(_ samples: [Float], at start: Int = 0) -> [Float] {
        let clamped = Self.clamped(samples)
        guard mixCallAudio else { return clamped }
        micChunks = Self.place(clamped, at: start, into: micChunks, emitted: emitted)
        return drain(flushing: false)
    }

    mutating func addCall(_ samples: [Float], at start: Int) -> [Float] {
        let clamped = Self.clamped(samples)
        guard mixCallAudio, !clamped.isEmpty else { return [] }
        callSeen = true
        callChunks = Self.place(clamped, at: start, into: callChunks, emitted: emitted)
        return drain(flushing: false)
    }

    mutating func flush() -> [Float] {
        drain(flushing: true)
    }

    private static func place(_ samples: [Float], at start: Int, into chunks: [Chunk], emitted: Int) -> [Chunk] {
        var start = start
        var samples = samples
        var chunks = chunks
        if start < emitted {
            let drop = min(samples.count, emitted - start)
            samples.removeFirst(drop)
            start += drop
        }
        guard !samples.isEmpty else { return chunks }
        if let last = chunks.last {
            let lastEnd = last.start + last.samples.count
            if start > lastEnd + maxGap { start = lastEnd }
        } else if start > emitted + maxGap {
            start = emitted
        }
        chunks.append(Chunk(start: start, samples: samples))
        return chunks
    }

    private mutating func drain(flushing: Bool) -> [Float] {
        let micEnd = micChunks.map { $0.start + $0.samples.count }.max() ?? emitted
        let callEnd = callChunks.map { $0.start + $0.samples.count }.max() ?? emitted
        let target: Int
        if !callSeen {
            guard flushing || micEnd - emitted >= Self.holdSamples else { return [] }
            target = micEnd
        } else if flushing {
            target = max(micEnd, callEnd)
        } else {
            let both = min(micEnd, callEnd)
            let ahead = max(micEnd, callEnd)
            if both > emitted {
                target = both
            } else if ahead - emitted > Self.maxSkew {
                target = ahead
            } else {
                return []
            }
        }
        let capped = min(target, emitted + Self.maxGap)
        guard capped > emitted else { return [] }
        var out: [Float] = []
        out.reserveCapacity(capped - emitted)
        for index in emitted..<capped {
            let mic = Self.value(micChunks, at: index)
            let call = Self.value(callChunks, at: index)
            switch (mic, call) {
            case let (mic?, call?): out.append(Self.clamp(0.5 * mic + 0.5 * call))
            case let (mic?, nil): out.append(mic)
            case let (nil, call?): out.append(call)
            case (nil, nil): out.append(0)
            }
        }
        emitted = flushing && target > capped ? target : capped
        micChunks = Self.trim(micChunks, emitted: emitted)
        callChunks = Self.trim(callChunks, emitted: emitted)
        return out
    }

    private static func value(_ chunks: [Chunk], at index: Int) -> Float? {
        for chunk in chunks where index >= chunk.start && index < chunk.start + chunk.samples.count {
            return chunk.samples[index - chunk.start]
        }
        return nil
    }

    private static func trim(_ chunks: [Chunk], emitted: Int) -> [Chunk] {
        var chunks = chunks.filter { $0.start + $0.samples.count > emitted }
        for i in chunks.indices where chunks[i].start < emitted {
            let drop = emitted - chunks[i].start
            if drop < chunks[i].samples.count {
                chunks[i].samples.removeFirst(drop)
                chunks[i].start = emitted
            }
        }
        return chunks
    }

    private static func clamped(_ samples: [Float]) -> [Float] { samples.map(clamp) }
    private static func clamp(_ sample: Float) -> Float { min(1, max(-1, sample)) }
}

public enum CaptureError: LocalizedError {
    case microphoneUnavailable

    public var errorDescription: String? {
        switch self {
        case .microphoneUnavailable: return "Couldn't start the microphone."
        }
    }
}

/// Records the microphone to a CAF file and, on the Mac, mixes in call audio fed from outside.
/// Each buffer of what was written is handed to `onSamples` for the live transcript.
public final class CaptureEngine: @unchecked Sendable {
    public var onLevel: (@Sendable (Float) -> Void)?
    public var onSamples: (@Sendable ([Float]) -> Void)?
    /// The microphone went away and no other input could be opened. Called on the main thread.
    /// What was recorded so far is kept; the app should stop or tell the user.
    public var onInputLost: (@Sendable (String) -> Void)?

    public private(set) var url: URL?
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "uros.capture")
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var mixer = SampleMixer(mixCallAudio: false)
    private var running = false
    private var originHost: UInt64?
    private var writeError: Error?
    private var configurationObserver: NSObjectProtocol?

    public init() {}

    public func start(url: URL, mixCallAudio: Bool) throws {
        if running { try stop() }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.microphoneUnavailable }
        guard let fileFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        else { throw CaptureError.microphoneUnavailable }
        let audioFile = try AVAudioFile(forWriting: url, settings: fileFormat.settings)
        file = audioFile
        self.url = url
        mixer = SampleMixer(mixCallAudio: mixCallAudio)
        converter = nil
        originHost = nil
        writeError = nil
        running = true
        installMicTap(format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            running = false
            file = nil
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        // AirPods connecting, a USB mic unplugged, a headset disconnecting on iPhone: the engine
        // stops itself when its input changes. Reopen the new input and keep writing the same file.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.reopenInput()
        }
    }

    private func installMicTap(format: AVAudioFormat) {
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, time in
            guard let self, let copy = AudioPCM.copy(buffer) else { return }
            let host = time.hostTime
            self.queue.async { self.consumeMic(copy, hostTime: host) }
        }
    }

    /// Runs on the main thread, like `start` and `stop`. The converter follows the new input
    /// format by itself, and the gap while switching is written as silence.
    private func reopenInput() {
        guard running, file != nil else { return }
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        engine.stop()
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onInputLost?("The microphone was disconnected. Everything up to that moment was kept.")
            return
        }
        installMicTap(format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            onInputLost?("The microphone changed and couldn't be reopened. Everything up to that moment was kept.")
        }
    }

    /// 16 kHz mono samples of audio playing on this Mac, timestamped with a mach host time.
    /// Ignored unless the recording asked to mix call audio in.
    public func addCallAudio(_ samples: [Float], at hostTime: UInt64) {
        queue.async {
            guard self.file != nil else { return }
            self.write(self.mixer.addCall(samples, at: self.sampleIndex(for: hostTime)))
        }
    }

    public func stop() throws {
        guard running || file != nil else { return }
        if let observer = configurationObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationObserver = nil
        }
        if engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        queue.sync {
            write(mixer.flush())
            file = nil
            running = false
        }
        if let writeError { throw writeError }
    }

    private func consumeMic(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) {
        guard file != nil else { return }
        let samples = AudioPCM.samples16kMono(from: buffer, converter: &converter)
        write(mixer.addMic(samples, at: sampleIndex(for: hostTime)))
    }

    private func sampleIndex(for hostTime: UInt64) -> Int {
        if originHost == nil { originHost = hostTime }
        let seconds = AVAudioTime.seconds(forHostTime: hostTime) - AVAudioTime.seconds(forHostTime: originHost!)
        return Int((seconds * 16_000).rounded())
    }

    private func write(_ samples: [Float]) {
        guard !samples.isEmpty, let file else { return }
        let format = file.processingFormat
        guard format.commonFormat == .pcmFormatFloat32,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (i, sample) in samples.enumerated() { channel[i] = sample }
        do {
            try file.write(from: buffer)
        } catch {
            if writeError == nil { writeError = error }
            return
        }
        onSamples?(samples)
        reportLevel(AudioPCM.level(of: samples))
    }

    /// The loudest level since the last report, sent at most `levelInterval` apart so the meter
    /// doesn't redraw for every buffer (mixed call audio adds many small ones). Runs on `queue`.
    private func reportLevel(_ level: Float) {
        peakLevel = max(peakLevel, level)
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastLevelReport >= Self.levelInterval else { return }
        lastLevelReport = now
        let peak = peakLevel
        peakLevel = 0
        onLevel?(peak)
    }

    static let levelInterval: TimeInterval = 1.0 / 15
    private var peakLevel: Float = 0
    private var lastLevelReport: TimeInterval = 0
}
