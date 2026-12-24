import AVFoundation
import CoreMedia
import Foundation
import UrosCore
import ScreenCaptureKit

private enum SystemAudioError: LocalizedError {
    case noDisplay
    var errorDescription: String? { "Couldn't capture call audio." }
}

/// Audio playing on this Mac, as 16 kHz mono samples. The microphone is recorded separately
/// and mixed in, so a Zoom or Meet call and the user's voice land in one file.
/// Starting this asks for Screen Recording permission and macOS shows its recording indicator.
final class SystemAudioTap: NSObject, SCStreamOutput, SCStreamDelegate {
    var onSamples: (@Sendable (_ samples: [Float], _ hostTime: UInt64) -> Void)?
    var onFailure: (@Sendable (String) -> Void)?

    private var stream: SCStream?
    private let queue = DispatchQueue(label: "uros.system-audio")
    private var converter: AVAudioConverter?
    private let lock = NSLock()
    private var cancelled = false

    func start() async throws {
        if isCancelled { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        if isCancelled { return }
        guard let display = content.displays.first else {
            throw SystemAudioError.noDisplay
        }
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let config = SCStreamConfiguration()
        config.width = 64
        config.height = 64
        config.showsCursor = false
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await stream.startCapture()
        // Stop may have arrived while the permission prompt was up. Don't keep capturing.
        let stopNow = lock.withLock {
            if !cancelled { self.stream = stream }
            return cancelled
        }
        if stopNow { try? await stream.stopCapture() }
    }

    func stop() {
        let stream = lock.withLock {
            cancelled = true
            defer { self.stream = nil }
            return self.stream
        }
        Task { try? await stream?.stopCapture() }
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, !isCancelled, let buffer = Self.pcmBuffer(from: sampleBuffer) else { return }
        var converter = converter
        let samples = AudioPCM.samples16kMono(from: buffer, converter: &converter)
        self.converter = converter
        guard !samples.isEmpty else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let host = pts.isValid ? CMClockConvertHostTimeToSystemUnits(pts) : mach_absolute_time()
        onSamples?(samples, host)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !isCancelled else { return }
        onFailure?("Call audio stopped, so this recording continues with the microphone. Allow Screen Recording in System Settings › Privacy & Security to include the call.")
    }

    private static func pcmBuffer(from sampleBuffer: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description) else { return nil }
        var asbd = basic.pointee
        guard let format = AVAudioFormat(streamDescription: &asbd) else { return nil }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList)
        guard status == noErr else { return nil }
        return buffer
    }
}

/// The front window title of another app, used to tell a Meet tab from an ordinary browser window.
enum MeetingWindows {
    static func title(pid: pid_t) -> String {
        let options = CGWindowListOption([.optionOnScreenOnly, .excludeDesktopElements])
        guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return "" }
        for window in info {
            guard let owner = (window[kCGWindowOwnerPID as String] as? NSNumber)?.intValue, owner == Int(pid) else { continue }
            let layer = (window[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            if let title = window[kCGWindowName as String] as? String, !title.isEmpty { return title }
        }
        return ""
    }
}
