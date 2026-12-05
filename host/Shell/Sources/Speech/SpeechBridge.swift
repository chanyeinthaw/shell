import Foundation

/// Handles `speech.*` bridge methods for the calling mini app.
func handleSpeech(_ method: String, _ params: NativeBridge.Params, _ session: MiniAppSession) async throws -> Any? {
  switch method {
  case "speech.voices":
    struct P: Decodable { var engine: String? }
    let engineID = try params.decode(P.self).engine
    if let engineID {
      guard let engine = SpeechEngines.all[engineID] else {
        throw NativeBridge.Failure(code: .unavailable, message: "Speech engine \(engineID) isn't available")
      }
      return try speechReply(try await engine.voices())
    }
    // Discovery reports only backends that can currently enumerate voices.
    var voices: [SpeechVoice] = []
    for engine in SpeechEngines.all.values {
      if let available = try? await engine.voices() { voices.append(contentsOf: available) }
    }
    return try speechReply(voices)

  case "speech.speak":
    struct P: Decodable { var text: String; var language: String; var voice: String?; var engine: String?; var rate: Double? }
    let p: P = try params.decode()
    try requireSpeechText(p.text, language: p.language)
    let rate = p.rate ?? 1
    try requireSpeechRate(rate)
    do {
      try await SpeechController.shared.speak(
        SpeechUtterance(text: p.text, language: p.language, voice: p.voice, rate: rate),
        engineID: p.engine ?? "apple",
        session: session
      )
      return nil
    } catch is CancellationError {
      throw NativeBridge.Failure(code: .cancelled, message: "Speech cancelled")
    }

  case "speech.stop":
    SpeechController.shared.stop()
    return nil

  case "speech.queue.play":
    struct P: Decodable { var items: [SpeechQueueItem]; var options: SpeechQueueOptions? }
    let p: P = try params.decode()
    let options = p.options ?? SpeechQueueOptions(delayBetweenItems: nil, startIndex: nil, loop: nil, activity: nil)
    try validateSpeechQueue(items: p.items, options: options)
    try SpeechController.shared.playQueue(items: p.items, options: options, session: session)
    return nil

  case "speech.queue.pause":
    SpeechController.shared.pauseQueue()
    return nil

  case "speech.queue.resume":
    try SpeechController.shared.resumeQueue()
    return nil

  case "speech.queue.stop":
    SpeechController.shared.stopQueue()
    return nil

  case "speech.queue.next":
    SpeechController.shared.next()
    return nil

  case "speech.queue.previous":
    SpeechController.shared.previous()
    return nil

  case "speech.queue.state":
    return try speechReply(SpeechController.shared.queueState)

  default:
    throw NativeBridge.Failure(code: .unavailable, message: "Unknown method \(method)")
  }
}

private func speechReply(_ value: some Encodable) throws -> Any {
  try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
}

private func requireSpeechText(_ text: String, language: String) throws {
  guard !text.isEmpty, !language.isEmpty else {
    throw NativeBridge.Failure(code: .failed, message: "Speech text and language must not be empty")
  }
}

private func requireSpeechRate(_ rate: Double) throws {
  guard rate.isFinite, (0.5...2.0).contains(rate) else {
    throw NativeBridge.Failure(code: .failed, message: "Speech rate must be between 0.5 and 2")
  }
}

private func validateSpeechQueue(items: [SpeechQueueItem], options: SpeechQueueOptions) throws {
  guard !items.isEmpty else {
    throw NativeBridge.Failure(code: .failed, message: "Speech queue needs at least one item")
  }
  for item in items {
    guard !item.id.isEmpty else {
      throw NativeBridge.Failure(code: .failed, message: "Speech queue item IDs must not be empty")
    }
    try requireSpeechText(item.text, language: item.language)
    guard !item.engine.isEmpty else {
      throw NativeBridge.Failure(code: .failed, message: "Speech queue item engine must not be empty")
    }
    try requireSpeechRate(item.rate)
  }
  if let delay = options.delayBetweenItems, !delay.isFinite || !(0...86_400).contains(delay) {
    throw NativeBridge.Failure(code: .failed, message: "delayBetweenItems must be between 0 and 86400 seconds")
  }
  if let startIndex = options.startIndex, !(0..<items.count).contains(startIndex) {
    throw NativeBridge.Failure(code: .failed, message: "startIndex is outside the speech queue")
  }
  if options.activity?.title.isEmpty == true {
    throw NativeBridge.Failure(code: .failed, message: "Speech activity title must not be empty")
  }
}
