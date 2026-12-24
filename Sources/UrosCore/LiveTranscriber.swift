import AVFoundation
import FluidAudio
import Foundation

/// A live transcript while a recording is still going. The saved transcript is still the
/// offline pass: this one is what the screen shows, and it can lag a few seconds behind.
public final class LiveTranscriber: @unchecked Sendable {
    private let model: ASRModelChoice
    private let manager: SlidingWindowAsrManager
    private let chunks: AsyncStream<[Float]>
    private let chunkContinuation: AsyncStream<[Float]>.Continuation
    private var task: Task<Void, Never>?

    public init(model: ASRModelChoice) {
        self.model = model
        let pair = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(64))
        chunks = pair.stream
        chunkContinuation = pair.continuation
        var config = SlidingWindowAsrConfig.streaming
        if model == .english { config = config.applying(tdtConfig: TdtConfig(blankId: 1024)) }
        manager = SlidingWindowAsrManager(config: config)
    }

    /// True when this speech model is already on disk, so a live transcript won't download it.
    public static func isInstalled(_ model: ASRModelChoice) -> Bool {
        let version = model.version
        return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version)
    }

    /// 16 kHz mono samples. Safe to call from the audio queue.
    public func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        chunkContinuation.yield(samples)
    }

    public func start(
        /// Called with (settled words, words the model may still revise).
        onText: @escaping @Sendable (String, String) -> Void,
        onFailure: @escaping @Sendable () -> Void = {}
    ) {
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let models = try await AsrModels.downloadAndLoad(version: self.model.version)
                try Task.checkCancellation()
                try await self.manager.loadModels(models)
                try await self.manager.startStreaming()
                var lastConfirmed = ""
                var lastVolatile = ""
                for await samples in self.chunks {
                    try Task.checkCancellation()
                    guard let buffer = AudioPCM.floatBuffer(from: samples) else { continue }
                    await self.manager.streamAudio(buffer)
                    let confirmed = await self.manager.confirmedTranscript
                    let volatileText = await self.manager.volatileTranscript
                    // Unchanged text would only make the caption redraw for nothing.
                    if confirmed != lastConfirmed || volatileText != lastVolatile, !(confirmed.isEmpty && volatileText.isEmpty) {
                        lastConfirmed = confirmed
                        lastVolatile = volatileText
                        onText(confirmed, volatileText)
                    }
                }
            } catch is CancellationError {
            } catch {
                onFailure()
            }
            await self.manager.cleanup()
        }
    }

    /// Stops streaming and waits until the speech model has been released.
    public func stop() async {
        chunkContinuation.finish()
        task?.cancel()
        await task?.value
        task = nil
    }
}
