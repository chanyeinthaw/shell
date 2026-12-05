import Foundation

/// A voice exposed by one synthesis backend.
struct SpeechVoice: Codable, Hashable, Sendable { let id: String; let name: String; let language: String; let engine: String; let quality: String? }

/// One utterance to synthesize. `rate` is a multiple of normal speech speed.
struct SpeechUtterance: Sendable { let text: String; let language: String; let voice: String?; let rate: Double /* 0.5...2.0, 1 = normal */ }

/// One synthesis backend ("apple", "supertonic"). speak returns when the utterance finishes; task cancellation or stop() ends it early.
protocol SpeechEngine: AnyObject {
  var id: String { get }
  func voices() async throws -> [SpeechVoice]
  func speak(_ utterance: SpeechUtterance) async throws
  func pause()
  func resume()
  func stop()
}

/// Registered synthesis backends. Supertonic registration happens at launch in its own module.
@MainActor enum SpeechEngines {
  static var all: [String: any SpeechEngine] = ["apple": AppleSpeechEngine()]
}
