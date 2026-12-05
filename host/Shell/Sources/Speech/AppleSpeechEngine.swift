import AVFoundation
import Foundation

/// Apple's system speech synthesizer.
final class AppleSpeechEngine: NSObject, SpeechEngine, @preconcurrency AVSpeechSynthesizerDelegate {
  let id = "apple"
  private let synthesizer = AVSpeechSynthesizer()
  private var active: (utterance: AVSpeechUtterance, continuation: CheckedContinuation<Void, any Error>)?

  override init() {
    super.init()
    synthesizer.delegate = self
  }

  func voices() async throws -> [SpeechVoice] {
    AVSpeechSynthesisVoice.speechVoices().map { voice in
      let quality: String? = switch voice.quality {
      case .default: nil
      case .enhanced: "enhanced"
      case .premium: "premium"
      default: "unknown"
      }
      return SpeechVoice(id: voice.identifier, name: voice.name, language: voice.language, engine: id, quality: quality)
    }
  }

  func speak(_ utterance: SpeechUtterance) async throws {
    stop()
    let avUtterance = AVSpeechUtterance(string: utterance.text)
    avUtterance.voice = try voice(for: utterance)
    // AVSpeechUtterance's normal rate is 0.5; Shell rates are multiples of normal speed.
    avUtterance.rate = Float(min(max(utterance.rate, 0.5), 2.0)) * AVSpeechUtteranceDefaultSpeechRate
    let activeID = ObjectIdentifier(avUtterance)

    try await withTaskCancellationHandler(operation: {
      try await withCheckedThrowingContinuation { continuation in
        active = (avUtterance, continuation)
        synthesizer.speak(avUtterance)
      }
    }, onCancel: {
      Task { @MainActor in
        if let active = self.active, ObjectIdentifier(active.utterance) == activeID { self.stop() }
      }
    })
  }

  func pause() {
    synthesizer.pauseSpeaking(at: .immediate)
  }

  func resume() {
    synthesizer.continueSpeaking()
  }

  func stop() {
    if let active {
      self.active = nil
      active.continuation.resume(throwing: CancellationError())
    }
    synthesizer.stopSpeaking(at: .immediate)
  }

  private func voice(for utterance: SpeechUtterance) throws -> AVSpeechSynthesisVoice {
    if let identifier = utterance.voice {
      guard let voice = AVSpeechSynthesisVoice(identifier: identifier) else {
        throw NativeBridge.Failure(code: .unavailable, message: "Apple voice \(identifier) isn't available")
      }
      return voice
    }
    guard let voice = AVSpeechSynthesisVoice(language: utterance.language) else {
      throw NativeBridge.Failure(code: .unavailable, message: "No Apple voice for \(utterance.language)")
    }
    return voice
  }

  private func finish(_ utterance: AVSpeechUtterance, error: (any Error)?) {
    guard let active, active.utterance === utterance else { return }
    self.active = nil
    if let error {
      active.continuation.resume(throwing: error)
    } else {
      active.continuation.resume()
    }
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    finish(utterance, error: nil)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    finish(utterance, error: CancellationError())
  }
}
