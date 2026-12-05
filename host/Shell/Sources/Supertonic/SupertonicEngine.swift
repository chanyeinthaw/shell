import AVFoundation
import Foundation
import SherpaOnnx

/// Float PCM produced by Supertonic, ready to schedule on AVAudioPlayerNode.
struct RenderedAudio: Sendable {
  let samples: [Float]
  let sampleRate: Int
}

enum SupertonicSpeechError: LocalizedError {
  case missing
  case cannotGenerate

  var errorDescription: String? {
    switch self {
    case .missing: "Download the Supertonic voice pack first."
    case .cannotGenerate: "Supertonic could not generate speech for this text."
    }
  }
}

/// The ten speaker styles bundled in the Supertonic voice pack.
struct SupertonicVoice: Sendable {
  let id: Int
  let name: String

  nonisolated static let all = (0..<10).map { id in
    SupertonicVoice(id: id, name: id < 5 ? "Female \(id + 1)" : "Male \(id - 4)")
  }
}

/// Cancellation shared with sherpa-onnx's C progress callback.
final class CancellationFlag: @unchecked Sendable {
  nonisolated private let lock = NSLock()
  nonisolated(unsafe) private var cancelled = false

  nonisolated var isCancelled: Bool {
    lock.lock()
    let value = cancelled
    lock.unlock()
    return value
  }

  nonisolated func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
  }
}

/// Serializes native TTS inference; sherpa-onnx does not support concurrent use of one runtime instance.
actor SupertonicRenderer {
  static let shared = SupertonicRenderer()
  nonisolated static let languages: Set<String> = [
    "en", "ko", "ja", "ar", "bg", "cs", "da", "de", "el", "es", "et", "fi", "fr", "hi", "hr", "hu",
    "id", "it", "lt", "lv", "nl", "pl", "pt", "ro", "ru", "sk", "sl", "sv", "tr", "uk", "vi",
  ]

  private var tts: SherpaOnnxOfflineTtsWrapper?

  func unload() {
    tts = nil
  }

  func render(_ text: String, voiceID: Int, language: String, rate: Double, cancellation: CancellationFlag) throws -> RenderedAudio {
    try Task.checkCancellation()
    if tts == nil {
      let root = SupertonicModels.directory
      guard FileManager.default.fileExists(atPath: root.appending(path: "ready").path) else {
        throw SupertonicSpeechError.missing
      }
      let config = sherpaOnnxOfflineTtsSupertonicModelConfig(
        durationPredictor: root.appending(path: "duration_predictor.int8.onnx").path,
        textEncoder: root.appending(path: "text_encoder.int8.onnx").path,
        vectorEstimator: root.appending(path: "vector_estimator.int8.onnx").path,
        vocoder: root.appending(path: "vocoder.int8.onnx").path,
        ttsJson: root.appending(path: "tts.json").path,
        unicodeIndexer: root.appending(path: "unicode_indexer.bin").path,
        voiceStyle: root.appending(path: "voice.bin").path
      )
      var options = sherpaOnnxOfflineTtsConfig(
        model: sherpaOnnxOfflineTtsModelConfig(numThreads: 2, debug: 0, supertonic: config)
      )
      let loaded = SherpaOnnxOfflineTtsWrapper(config: &options)
      guard loaded.tts != nil else { throw SupertonicSpeechError.cannotGenerate }
      tts = loaded
    }
    guard let tts else { throw SupertonicSpeechError.cannotGenerate }

    let voice = SupertonicVoice.all.first { $0.id == voiceID } ?? SupertonicVoice.all[0]
    var generation = SherpaOnnxGenerationConfigSwift()
    generation.sid = voice.id
    generation.numSteps = 8
    generation.speed = Float(rate)
    generation.extra = ["lang": language]

    let callback: TtsProgressCallbackWithArg = { _, _, _, argument in
      guard let argument else { return 1 }
      let flag = Unmanaged<CancellationFlag>.fromOpaque(argument).takeUnretainedValue()
      return flag.isCancelled ? 0 : 1
    }
    let unmanaged = Unmanaged.passRetained(cancellation)
    let audio = tts.generateWithConfig(text: text, config: generation, callback: callback, arg: unmanaged.toOpaque())
    unmanaged.release()

    try Task.checkCancellation()
    if cancellation.isCancelled { throw CancellationError() }
    guard audio.audio != nil, audio.n > 0 else { throw SupertonicSpeechError.cannotGenerate }
    return RenderedAudio(samples: audio.samples, sampleRate: Int(audio.sampleRate))
  }
}

/// One utterance playing through AVAudioEngine. Completion, pause, stop and cancellation are serialized by a lock.
final class SupertonicPlayback: @unchecked Sendable {
  nonisolated private let lock = NSLock()
  nonisolated(unsafe) private var engine: AVAudioEngine?
  nonisolated(unsafe) private var player: AVAudioPlayerNode?
  nonisolated(unsafe) private var continuation: CheckedContinuation<Void, any Error>?
  nonisolated(unsafe) private var terminated = false
  nonisolated(unsafe) private var terminalError: (any Error)?
  /// Set by a pause that arrives before `begin`; the player then starts paused.
  nonisolated(unsafe) private var paused = false

  nonisolated func play(_ audio: RenderedAudio) async throws {
    try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { continuation in
        begin(audio, continuation: continuation)
      }
    }, onCancel: {
      cancel()
    })
  }

  nonisolated func pause() {
    lock.lock()
    paused = true
    player?.pause()
    lock.unlock()
  }

  nonisolated func resume() {
    lock.lock()
    paused = false
    player?.play()
    lock.unlock()
  }

  /// Stops playback and completes the utterance normally, matching speech-synthesizer stop semantics.
  nonisolated func stop() {
    finish(stopPlayer: true)
  }

  /// Stops playback and propagates task cancellation to the awaiting caller.
  nonisolated func cancel() {
    finish(throwing: CancellationError(), stopPlayer: true)
  }

  private nonisolated func begin(_ audio: RenderedAudio, continuation: CheckedContinuation<Void, any Error>) {
    guard audio.sampleRate > 0, audio.samples.count <= Int(UInt32.max),
          let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(audio.sampleRate), channels: 1, interleaved: false),
          let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.samples.count)) else {
      continuation.resume(throwing: SupertonicSpeechError.cannotGenerate)
      return
    }
    buffer.frameLength = AVAudioFrameCount(audio.samples.count)
    if let destination = buffer.floatChannelData?[0] {
      audio.samples.withUnsafeBufferPointer { source in
        if let base = source.baseAddress { destination.update(from: base, count: audio.samples.count) }
      }
    }

    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)

    lock.lock()
    if terminated {
      let error = terminalError
      lock.unlock()
      if let error {
        continuation.resume(throwing: error)
      } else {
        continuation.resume()
      }
      return
    }
    self.engine = engine
    self.player = player
    self.continuation = continuation

    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
      self?.finish(stopPlayer: false)
    }
    do {
      try engine.start()
    } catch {
      lock.unlock()
      finish(throwing: error, stopPlayer: true)
      return
    }
    if !paused { player.play() }
    lock.unlock()
  }

  private nonisolated func finish(throwing error: (any Error)? = nil, stopPlayer: Bool) {
    lock.lock()
    if terminated {
      lock.unlock()
      return
    }
    terminated = true
    terminalError = error
    guard let continuation else {
      lock.unlock()
      return
    }
    self.continuation = nil
    let engine = self.engine
    let player = self.player
    self.engine = nil
    self.player = nil
    lock.unlock()

    if stopPlayer { player?.stop() }
    engine?.stop()
    if let error {
      continuation.resume(throwing: error)
    } else {
      continuation.resume()
    }
  }
}

/// Offline Supertonic speech engine. Synthesis is serialized on SupertonicRenderer; playback uses the
/// speech controller's audio session and does not configure AVAudioSession itself.
final class SupertonicEngine: SpeechEngine, @unchecked Sendable {
  nonisolated let id = "supertonic"

  nonisolated private let lock = NSLock()
  nonisolated(unsafe) private var activeID: UUID?
  nonisolated(unsafe) private var stopRequested = false
  nonisolated(unsafe) private var renderCancellation: CancellationFlag?
  nonisolated(unsafe) private var playback: SupertonicPlayback?
  /// Pause requested for the active utterance, possibly while it is still rendering.
  nonisolated(unsafe) private var paused = false

  nonisolated init() {}

  /// Supertonic voices are multilingual; expose each speaker for each supported language so language filtering works.
  nonisolated func voices() async throws -> [SpeechVoice] {
    SupertonicRenderer.languages.sorted().flatMap { language in
      SupertonicVoice.all.map { voice in
        SpeechVoice(
          id: "supertonic.\(language).\(voice.id)",
          name: voice.name,
          language: language,
          engine: id,
          quality: nil
        )
      }
    }
  }

  nonisolated func speak(_ utterance: SpeechUtterance) async throws {
    guard SupertonicModels.isInstalled else {
      throw NativeBridge.Failure(code: .unavailable, message: "Download the Supertonic voice pack first")
    }
    let language = String(utterance.language.prefix(2)).lowercased()
    guard SupertonicRenderer.languages.contains(language) else {
      throw NativeBridge.Failure(code: .unavailable, message: "Supertonic doesn't support \(utterance.language)")
    }

    let request = begin()
    let cancellation = CancellationFlag()
    guard installCancellation(cancellation, for: request) else { return }
    defer { clear(request) }

    do {
      let audio = try await withTaskCancellationHandler(operation: {
        try await SupertonicRenderer.shared.render(
          utterance.text,
          voiceID: speakerID(for: utterance.voice),
          language: language,
          rate: utterance.rate,
          cancellation: cancellation
        )
      }, onCancel: {
        cancellation.cancel()
      })
      try Task.checkCancellation()
      let playback = SupertonicPlayback()
      guard installPlayback(playback, for: request) else { return }
      try await playback.play(audio)
    } catch {
      if error is CancellationError, shouldSwallowCancellation(for: request) { return }
      throw error
    }
  }

  nonisolated func pause() {
    lock.lock()
    paused = true
    let playback = self.playback
    lock.unlock()
    playback?.pause()
  }

  nonisolated func resume() {
    lock.lock()
    paused = false
    let playback = self.playback
    lock.unlock()
    playback?.resume()
  }

  nonisolated func stop() {
    lock.lock()
    guard activeID != nil else {
      lock.unlock()
      return
    }
    stopRequested = true
    let cancellation = renderCancellation
    let playback = self.playback
    lock.unlock()
    cancellation?.cancel()
    playback?.stop()
  }

  /// Starting another utterance supersedes any synthesis or playback already in flight.
  private nonisolated func begin() -> UUID {
    let request = UUID()
    lock.lock()
    let oldCancellation = renderCancellation
    let oldPlayback = playback
    activeID = request
    stopRequested = false
    paused = false
    renderCancellation = nil
    playback = nil
    lock.unlock()
    oldCancellation?.cancel()
    oldPlayback?.stop()
    return request
  }

  private nonisolated func installCancellation(_ cancellation: CancellationFlag, for request: UUID) -> Bool {
    lock.lock()
    guard activeID == request else {
      lock.unlock()
      return false
    }
    renderCancellation = cancellation
    lock.unlock()
    return true
  }

  private nonisolated func installPlayback(_ playback: SupertonicPlayback, for request: UUID) -> Bool {
    lock.lock()
    guard activeID == request, !stopRequested else {
      lock.unlock()
      return false
    }
    self.playback = playback
    let paused = self.paused
    lock.unlock()
    if paused { playback.pause() }
    return true
  }

  private nonisolated func clear(_ request: UUID) {
    lock.lock()
    if activeID == request {
      activeID = nil
      stopRequested = false
      renderCancellation = nil
      playback = nil
    }
    lock.unlock()
  }

  private nonisolated func shouldSwallowCancellation(for request: UUID) -> Bool {
    lock.lock()
    let superseded = activeID != request
    let stopped = activeID == request && stopRequested
    lock.unlock()
    return superseded || stopped
  }

  /// Voice ids are `supertonic.<language>.<speaker>`; the speaker is the only part that affects synthesis.
  private nonisolated func speakerID(for voice: String?) -> Int {
    guard let voice, let suffix = voice.split(separator: ".").last, let speaker = Int(suffix),
          SupertonicVoice.all.contains(where: { $0.id == speaker }) else { return 0 }
    return speaker
  }
}
