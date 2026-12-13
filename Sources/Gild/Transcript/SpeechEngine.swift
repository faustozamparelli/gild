import FluidAudio
import Foundation

/// Parakeet TDT 0.6B v3 (25 European languages, Italian and English
/// included) through FluidAudio. Loads the model on first use from FluidAudio's
/// shared model folder, never downloading on its own, and unloads it after a
/// while without work.
actor SpeechEngine {
    static let modelName = "parakeet-tdt-0.6b-v3"

    /// `~/Library/Application Support/FluidAudio/Models/parakeet-tdt-0.6b-v3`,
    /// shared with other apps that use FluidAudio: only ever read here, and
    /// written only by an explicit download when it is missing.
    static var modelFolder: URL { AsrModels.defaultCacheDirectory(for: .v3) }

    static var isModelInstalled: Bool { AsrModels.modelsExist(at: modelFolder, version: .v3) }

    struct Timing {
        var loadSeconds: Double?  // nil when the model was already loaded
        var transcribeSeconds: Double
    }

    private var manager: AsrManager?
    private var lastUse = Date()

    var isLoaded: Bool { manager != nil }

    func transcribe(_ samples: [Float]) async throws -> (ASRResult, Timing) {
        var loadSeconds: Double?
        if manager == nil {
            guard Self.isModelInstalled else { throw TranscriptError.modelMissing }
            let start = Date()
            let models = try AsrModels.loadLocal(from: Self.modelFolder, version: .v3)
            manager = AsrManager(models: models)
            loadSeconds = Date().timeIntervalSince(start)
        }
        guard let manager else { throw TranscriptError.modelMissing }
        let start = Date()
        var state = TdtDecoderState.make()
        // The language hint only limits the decoder to Latin script (both
        // Italian and English); it does not force one language.
        let result = try await manager.transcribe(samples, decoderState: &state, language: .italian)
        lastUse = Date()
        return (result, Timing(loadSeconds: loadSeconds, transcribeSeconds: Date().timeIntervalSince(start)))
    }

    /// Frees the model if it has not been used for `idle` seconds.
    func unloadIfIdle(after idle: TimeInterval) async {
        guard let toClean = manager, Date().timeIntervalSince(lastUse) >= idle else { return }
        self.manager = nil
        await toClean.cleanup()
    }

    /// Downloads the model into the shared folder (about 600 MB).
    static func download() async throws {
        try await AsrModels.download(version: .v3)
    }
}
