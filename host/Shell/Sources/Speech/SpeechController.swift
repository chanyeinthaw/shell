import AVFoundation
import Foundation

/// One item in a native speech queue.
struct SpeechQueueItem: Decodable, Sendable {
  let id: String
  let text: String
  let language: String
  let voice: String?
  let engine: String
  let rate: Double
}

/// Queue behavior set when playback starts.
struct SpeechQueueOptions: Decodable, Sendable {
  let delayBetweenItems: Double?
  let startIndex: Int?
  let loop: Bool?
  let activity: Activity?
  struct Activity: Decodable, Sendable { let title: String }
}

/// A playback failure in the same shape as bridge errors.
struct SpeechStateError: Encodable, Sendable {
  let code: String
  let message: String
}

/// Serializable queue state for `speech.queue.state` and `speech.state` events.
struct SpeechQueueState: Encodable, Sendable {
  enum Status: String, Encodable, Sendable { case idle, playing, paused }
  private enum CodingKeys: String, CodingKey { case state, index, itemId, error }
  let state: Status
  let index: Int?
  let itemId: String?
  let error: SpeechStateError?

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(state, forKey: .state)
    if let index { try container.encode(index, forKey: .index) } else { try container.encodeNil(forKey: .index) }
    if let itemId { try container.encode(itemId, forKey: .itemId) } else { try container.encodeNil(forKey: .itemId) }
    try container.encodeIfPresent(error, forKey: .error)
  }
}

private struct SpeechFinishedEvent: Encodable {}

/// Shell's single speech playback owner. It keeps the audio session alive through native inter-item
/// delays so playback continues while the owning WebView is suspended.
@MainActor final class SpeechController {
  static let shared = SpeechController()

  private enum Kind { case idle, single, queue }
  private enum Phase { case speaking, delaying }

  private var kind = Kind.idle
  private weak var owner: MiniAppSession?
  private var items: [SpeechQueueItem] = []
  private var index = 0
  private var delayBetweenItems = 0.0
  private var loop = false
  private var activityTitle: String?
  private var paused = false
  private var phase = Phase.speaking
  private var playbackError: SpeechStateError?

  private var playbackID = UUID()
  private var actionID = UUID()
  private var currentEngine: (any SpeechEngine)?
  private var utteranceTask: Task<Void, Never>?
  private var delayTask: Task<Void, Never>?
  private var delayEndsAt: ContinuousClock.Instant?
  private var delayRemaining: Duration?
  private var singleCompletion: CheckedContinuation<Void, any Error>?

  private let audioEngine = AVAudioEngine()
  private let silence = AVAudioPlayerNode()
  private var observers: [NSObjectProtocol] = []

  private var activityID: String?
  private var activityWork: Task<Void, Never>?

  private let clock = ContinuousClock()

  private init() {
    observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.interruptPlayback() }
    })
    observers.append(NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
      let unplugged = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
      if unplugged { Task { @MainActor in self?.interruptPlayback() } }
    })
  }

  /// Speaks one utterance, replacing any current speech or queue, and returns when it finishes.
  func speak(_ utterance: SpeechUtterance, engineID: String, session: MiniAppSession) async throws {
    guard SpeechEngines.all[engineID] != nil else {
      throw NativeBridge.Failure(code: .unavailable, message: "Speech engine \(engineID) isn't available")
    }
    if kind != .idle { finishPlayback(finished: false) }
    try beginAudio()

    owner = session
    kind = .single
    items = [SpeechQueueItem(id: UUID().uuidString, text: utterance.text, language: utterance.language, voice: utterance.voice, engine: engineID, rate: utterance.rate)]
    index = 0
    delayBetweenItems = 0
    loop = false
    activityTitle = nil
    paused = false
    phase = .speaking
    playbackError = nil
    playbackID = UUID()
    actionID = UUID()
    let startedPlaybackID = playbackID

    do {
      try await withTaskCancellationHandler(operation: {
        try await withCheckedThrowingContinuation { continuation in
          singleCompletion = continuation
          startCurrentItem()
        }
      }, onCancel: {
        Task { @MainActor in
          if self.playbackID == startedPlaybackID { self.stop() }
        }
      })
    } catch {
      if playbackID == startedPlaybackID, kind == .single { finishPlayback(finished: false) }
      throw error
    }
  }

  /// Starts a queue, replacing speech owned by any app.
  func playQueue(items newItems: [SpeechQueueItem], options: SpeechQueueOptions, session: MiniAppSession) throws {
    for item in newItems where SpeechEngines.all[item.engine] == nil {
      throw NativeBridge.Failure(code: .unavailable, message: "Speech engine \(item.engine) isn't available")
    }
    if kind != .idle { finishPlayback(finished: false) }
    try beginAudio()

    owner = session
    kind = .queue
    items = newItems
    index = options.startIndex ?? 0
    delayBetweenItems = options.delayBetweenItems ?? 0
    loop = options.loop ?? false
    activityTitle = options.activity?.title
    paused = false
    phase = .speaking
    playbackError = nil
    playbackID = UUID()
    actionID = UUID()

    if let activityTitle {
      startActivity(appID: session.app.id, title: activityTitle, playbackID: playbackID)
    }
    startCurrentItem()
  }

  func pauseQueue() {
    guard kind == .queue, !paused else { return }
    paused = true
    if phase == .delaying {
      delayTask?.cancel()
      delayTask = nil
      if let delayEndsAt {
        let remaining = delayEndsAt - clock.now
        delayRemaining = remaining > .zero ? remaining : .zero
      }
      self.delayEndsAt = nil
    } else {
      currentEngine?.pause()
    }
    stopAudio()
    emitState()
    updateActivity()
  }

  func resumeQueue() throws {
    guard kind == .queue, paused else { return }
    try beginAudio()
    paused = false
    playbackError = nil
    if phase == .delaying {
      scheduleDelay(delayRemaining ?? .seconds(delayBetweenItems))
    } else if utteranceTask == nil {
      startCurrentItem()
    } else {
      currentEngine?.resume()
      emitState()
      updateActivity()
    }
  }

  /// Stops a queue only when the current playback is one.
  func stopQueue() {
    guard kind == .queue else { return }
    finishPlayback(finished: false)
  }

  /// Stops any current speech playback.
  func stop() {
    guard kind != .idle else { return }
    finishPlayback(finished: false)
  }

  /// Stops playback when its owning session is closing.
  func stopIfOwned(by session: MiniAppSession) {
    guard owner === session else { return }
    stop()
  }

  func next() {
    guard kind == .queue else { return }
    cancelCurrentWork()
    playbackError = nil
    if index + 1 >= items.count {
      if loop {
        index = 0
      } else {
        finishPlayback(finished: true)
        return
      }
    } else {
      index += 1
    }
    if paused {
      emitState()
      updateActivity()
    } else {
      startCurrentItem()
    }
  }

  func previous() {
    guard kind == .queue else { return }
    cancelCurrentWork()
    playbackError = nil
    index = max(0, index - 1)
    if paused {
      emitState()
      updateActivity()
    } else {
      startCurrentItem()
    }
  }

  var queueState: SpeechQueueState {
    guard kind == .queue, items.indices.contains(index) else {
      return SpeechQueueState(state: .idle, index: nil, itemId: nil, error: nil)
    }
    return SpeechQueueState(state: paused ? .paused : .playing, index: index, itemId: items[index].id, error: playbackError)
  }

  // MARK: - Playback state machine

  private func startCurrentItem() {
    guard kind != .idle, !paused, items.indices.contains(index) else { return }
    guard owner != nil else {
      finishPlayback(finished: false)
      return
    }
    phase = .speaking
    playbackError = nil
    emitState()
    updateActivity()

    let item = items[index]
    guard let engine = SpeechEngines.all[item.engine] else {
      playbackFailed(NativeBridge.Failure(code: .unavailable, message: "Speech engine \(item.engine) isn't available"))
      return
    }
    currentEngine = engine
    let action = actionID
    let utterance = SpeechUtterance(text: item.text, language: item.language, voice: item.voice, rate: item.rate)
    utteranceTask = Task { [weak self] in
      guard let self else { return }
      do {
        try await engine.speak(utterance)
        utteranceFinished(actionID: action)
      } catch {
        utteranceFailed(actionID: action, error: error)
      }
    }
  }

  private func utteranceFinished(actionID action: UUID) {
    guard action == actionID, kind != .idle else { return }
    guard owner != nil else {
      finishPlayback(finished: false)
      return
    }
    utteranceTask = nil
    currentEngine = nil
    if kind == .single {
      finishPlayback(finished: true)
      return
    }

    if index + 1 == items.count && !loop {
      finishPlayback(finished: true)
    } else if delayBetweenItems > 0 {
      scheduleDelay(.seconds(delayBetweenItems))
    } else {
      advanceIndex()
      startCurrentItem()
    }
  }

  private func utteranceFailed(actionID action: UUID, error: any Error) {
    guard action == actionID, kind != .idle else { return }
    utteranceTask = nil
    currentEngine = nil
    if kind == .single {
      finishPlayback(finished: false, error: error)
    } else {
      playbackFailed(error)
    }
  }

  /// A queue item failure pauses playback; apps can inspect `error`, stop, or resume to retry it.
  private func playbackFailed(_ error: any Error) {
    playbackError = speechError(error)
    paused = true
    stopAudio()
    emitState()
    updateActivity()
  }

  private func scheduleDelay(_ delay: Duration) {
    guard kind == .queue else { return }
    phase = .delaying
    delayRemaining = delay
    let endsAt = clock.now.advanced(by: delay)
    delayEndsAt = endsAt
    emitState()
    updateActivity()
    let action = actionID
    delayTask = Task { [weak self] in
      guard let self else { return }
      do { try await Task.sleep(until: endsAt, clock: clock) }
      catch { return }
      delayFinished(actionID: action)
    }
  }

  private func delayFinished(actionID action: UUID) {
    guard action == actionID, kind == .queue, phase == .delaying else { return }
    guard owner != nil else {
      finishPlayback(finished: false)
      return
    }
    delayTask = nil
    delayEndsAt = nil
    delayRemaining = nil
    advanceIndex()
    startCurrentItem()
  }

  private func advanceIndex() {
    index = index + 1 == items.count ? 0 : index + 1
  }

  private func cancelCurrentWork() {
    actionID = UUID()
    phase = .speaking
    utteranceTask?.cancel()
    utteranceTask = nil
    delayTask?.cancel()
    delayTask = nil
    delayEndsAt = nil
    delayRemaining = nil
    currentEngine?.stop()
    currentEngine = nil
  }

  private func finishPlayback(finished: Bool, error: (any Error)? = nil) {
    let previousOwner = owner
    let wasQueue = kind == .queue
    let wasSingle = kind == .single
    let completion = singleCompletion
    singleCompletion = nil

    cancelCurrentWork()
    kind = .idle
    owner = nil
    items = []
    index = 0
    paused = false
    playbackError = nil
    activityTitle = nil
    playbackID = UUID()
    stopAudio()
    endActivity()

    if wasQueue, let previousOwner {
      previousOwner.emit("speech.state", SpeechQueueState(state: .idle, index: nil, itemId: nil, error: nil))
      if finished { previousOwner.emit("speech.finished", SpeechFinishedEvent()) }
    }
    if let completion {
      let completionError: (any Error)?
      if let error {
        completionError = error
      } else if wasSingle && !finished {
        completionError = CancellationError()
      } else {
        completionError = nil
      }
      if let completionError {
        completion.resume(throwing: completionError)
      } else {
        completion.resume()
      }
    }
  }

  private func interruptPlayback() {
    switch kind {
    case .idle: break
    case .single: stop()
    case .queue: pauseQueue()
    }
  }

  private func emitState() {
    guard kind == .queue, let owner, items.indices.contains(index) else { return }
    owner.emit("speech.state", SpeechQueueState(state: paused ? .paused : .playing, index: index, itemId: items[index].id, error: playbackError))
  }

  private func speechError(_ error: any Error) -> SpeechStateError {
    if let failure = error as? NativeBridge.Failure {
      return SpeechStateError(code: failure.code.rawValue, message: failure.message)
    }
    return SpeechStateError(code: "failed", message: error.localizedDescription)
  }

  // MARK: - Audio session

  private func beginAudio() throws {
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .spokenAudio)
      try session.setActive(true)
      try startSilence()
    } catch {
      throw NativeBridge.Failure(code: .failed, message: "Couldn't start audio playback: \(error.localizedDescription)")
    }
  }

  /// A looping silent buffer keeps the playback audio session active across speech gaps.
  private func startSilence() throws {
    if !audioEngine.attachedNodes.contains(silence) {
      audioEngine.attach(silence)
      audioEngine.connect(silence, to: audioEngine.mainMixerNode, format: nil)
    }
    guard !silence.isPlaying else { return }
    let format = audioEngine.mainMixerNode.outputFormat(forBus: 0)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else {
      throw NativeBridge.Failure(code: .failed, message: "Couldn't allocate silence buffer")
    }
    buffer.frameLength = buffer.frameCapacity
    if let channels = buffer.floatChannelData {
      for channel in 0..<Int(format.channelCount) {
        channels[channel].initialize(repeating: 0, count: Int(buffer.frameLength))
      }
    }
    silence.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
    if !audioEngine.isRunning { try audioEngine.start() }
    silence.play()
  }

  private func stopAudio() {
    silence.stop()
    if audioEngine.isRunning { audioEngine.stop() }
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  // MARK: - Live Activity

  private func enqueueActivity(_ work: @escaping @MainActor @Sendable () async -> Void) {
    let previous = activityWork
    activityWork = Task { @MainActor in
      await previous?.value
      await work()
    }
  }

  private func startActivity(appID: String, title: String, playbackID: UUID) {
    guard items.indices.contains(index) else { return }
    let content = ShellActivityContent(
      title: title,
      subtitle: items[index].text,
      progress: Double(index) / Double(items.count),
      status: .playing,
      deadline: nil
    )
    enqueueActivity {
      guard let id = try? await ShellActivities.start(appID: appID, content: content) else { return }
      guard self.playbackID == playbackID, self.kind == .queue else {
        await ShellActivities.end(id: id)
        return
      }
      self.activityID = id
    }
  }

  private func updateActivity() {
    guard kind == .queue, let activityTitle, items.indices.contains(index) else { return }
    let content = ShellActivityContent(
      title: activityTitle,
      subtitle: items[index].text,
      progress: Double(index) / Double(items.count),
      status: paused ? .paused : .playing,
      deadline: nil
    )
    let playbackID = playbackID
    enqueueActivity {
      guard self.playbackID == playbackID, let id = self.activityID else { return }
      await ShellActivities.update(id: id, content: content)
    }
  }

  private func endActivity() {
    let id = activityID
    activityID = nil
    enqueueActivity {
      if let id { await ShellActivities.end(id: id) }
    }
  }
}
