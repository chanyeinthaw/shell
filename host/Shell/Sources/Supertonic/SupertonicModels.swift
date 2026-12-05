import CryptoKit
import Foundation

/// One file in the Supertonic model pack. Large files use SHA-256; Hugging Face's small git blobs use SHA-1.
nonisolated struct DownloadedModelFile: Decodable, Sendable {
  let path: String
  let size: Int64
  let hash: String
  let sha256: Bool

  func verify(_ url: URL) throws -> Bool {
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard data.count == size else { return false }
    let digest: String
    if sha256 {
      digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    } else {
      var hash = Insecure.SHA1()
      hash.update(data: Data("blob \(data.count)\0".utf8))
      hash.update(data: data)
      digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    return digest == hash
  }
}

enum SupertonicModelError: LocalizedError {
  case invalidDownload

  var errorDescription: String? {
    switch self {
    case .invalidDownload: "The Supertonic voice pack could not be verified. Try again."
    }
  }
}

/// Installation state exposed inside the host.
enum SupertonicInstallState: Equatable, Sendable {
  case notInstalled
  case downloading(progress: Double)
  case installed
  case failed(message: String)
}

/// Bridge-wire snapshot of the model pack state. Byte counts are exact; progress is bytes / totalBytes.
struct SupertonicModelStatus: Codable, Equatable, Sendable {
  let state: String
  let progress: Double
  let bytes: Int64
  let totalBytes: Int64
  let message: String?
}

/// Tracks aggregate bytes across bounded parallel downloads without double-counting resumed files.
nonisolated private final class InstallProgress: @unchecked Sendable {
  private let lock = NSLock()
  private var completed: Int64 = 0
  private var active: [String: Int64] = [:]

  private var total: Int64 { completed + active.values.reduce(0, +) }

  func verified(size: Int64) -> Int64 {
    lock.lock()
    completed += size
    let total = total
    lock.unlock()
    return total
  }

  func update(task: String, bytes: Int64) -> Int64 {
    lock.lock()
    active[task] = bytes
    let total = total
    lock.unlock()
    return total
  }

  func finished(task: String, size: Int64) -> Int64 {
    lock.lock()
    active[task] = nil
    completed += size
    let total = total
    lock.unlock()
    return total
  }
}

nonisolated private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private let progress: InstallProgress
  private let report: @Sendable (Int64) -> Void

  init(progress: InstallProgress, report: @escaping @Sendable (Int64) -> Void) {
    self.progress = progress
    self.report = report
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    guard let task = downloadTask.originalRequest?.url?.absoluteString else { return }
    report(progress.update(task: task, bytes: totalBytesWritten))
  }
}

/// Owns the on-device Supertonic pack. Complete verified files remain in staging across launches,
/// but only the ready marker moved atomically into the final directory counts as installed.
@MainActor final class SupertonicModels: @unchecked Sendable {
  static let shared = SupertonicModels()

  nonisolated static let revision = "cca5a0e6c96e1d2c720986bf7e75fcc81dee3ae4"
  nonisolated static let totalBytes: Int64 = 145_296_838
  nonisolated static let directory = URL.applicationSupportDirectory.appending(path: "Supertonic")
  nonisolated static let stagingDirectory = URL.applicationSupportDirectory.appending(path: "Supertonic.partial")

  nonisolated static var isInstalled: Bool {
    guard let data = try? Data(contentsOf: directory.appending(path: "ready")) else { return false }
    return String(data: data, encoding: .utf8) == revision
  }

  private(set) var state: SupertonicInstallState
  private var downloadedBytes: Int64 = 0
  private var lastEmittedBytes: Int64 = 0
  private var task: Task<Void, Error>?
  private var installID = UUID()
  private var observers: [UUID: (SupertonicModelStatus) -> Void] = [:]

  private init() {
    state = Self.isInstalled ? .installed : .notInstalled
  }

  var status: SupertonicModelStatus {
    let stateName: String
    let progress: Double
    let message: String?
    switch state {
    case .notInstalled:
      stateName = "notInstalled"
      progress = 0
      message = nil
    case .downloading(let value):
      stateName = "downloading"
      progress = value
      message = nil
    case .installed:
      stateName = "installed"
      progress = 1
      message = nil
    case .failed(let failure):
      stateName = "failed"
      progress = min(1, Double(downloadedBytes) / Double(Self.totalBytes))
      message = failure
    }
    return SupertonicModelStatus(
      state: stateName,
      progress: progress,
      bytes: state == .installed ? Self.totalBytes : downloadedBytes,
      totalBytes: Self.totalBytes,
      message: message
    )
  }

  /// Starts or joins the shared install. The observer is called on the main actor until the task settles.
  func install(progress observer: ((SupertonicModelStatus) -> Void)? = nil) async throws {
    let token = UUID()
    if let observer {
      observers[token] = observer
      observer(status)
    }
    defer { observers[token] = nil }

    if case .installed = state { return }
    let operation = startInstall()
    try await operation.value
  }

  func cancel() {
    task?.cancel()
  }

  /// Removes the installed pack and any staged files. An active download must be cancelled first.
  func remove() async throws {
    guard task == nil else {
      throw NativeBridge.Failure(code: .failed, message: "Cancel the Supertonic download before removing it")
    }
    await SupertonicRenderer.shared.unload()
    let manager = FileManager.default
    if manager.fileExists(atPath: Self.directory.path) { try manager.removeItem(at: Self.directory) }
    if manager.fileExists(atPath: Self.stagingDirectory.path) { try manager.removeItem(at: Self.stagingDirectory) }
    downloadedBytes = 0
    lastEmittedBytes = 0
    state = .notInstalled
    emit()
  }

  private func startInstall() -> Task<Void, Error> {
    if let task { return task }

    let request = UUID()
    installID = request
    downloadedBytes = 0
    lastEmittedBytes = 0
    state = .downloading(progress: 0)
    emit()

    let operation = Task {
      do {
        try await Self.installFiles { bytes in
          Task { @MainActor in
            self.updateProgress(bytes: bytes, install: request)
          }
        }
        installSucceeded(install: request)
      } catch {
        installFailed(error, install: request)
        throw error
      }
    }
    task = operation
    return operation
  }

  private func installSucceeded(install request: UUID) {
    guard request == installID else { return }
    downloadedBytes = Self.totalBytes
    lastEmittedBytes = Self.totalBytes
    state = .installed
    task = nil
    emit()
  }

  private func installFailed(_ error: Error, install request: UUID) {
    guard request == installID else { return }
    if error is CancellationError {
      downloadedBytes = 0
      lastEmittedBytes = 0
      state = .notInstalled
    } else {
      state = .failed(message: error.localizedDescription)
    }
    task = nil
    emit()
  }

  private func updateProgress(bytes: Int64, install request: UUID) {
    guard request == installID, task != nil else { return }
    downloadedBytes = max(downloadedBytes, bytes)
    let progress = min(1, Double(downloadedBytes) / Double(Self.totalBytes))
    state = .downloading(progress: progress)
    if downloadedBytes - lastEmittedBytes >= 256 * 1024 || downloadedBytes == Self.totalBytes {
      lastEmittedBytes = downloadedBytes
      emit()
    }
  }

  private func emit() {
    let snapshot = status
    for observer in observers.values { observer(snapshot) }
  }

  /// Downloads every manifest file with bounded parallelism, verifies hashes, then moves the staging directory atomically.
  private nonisolated static func installFiles(report: @escaping @Sendable (Int64) -> Void) async throws {
    guard let manifest = Bundle.main.url(forResource: "SupertonicFiles", withExtension: "json") else {
      throw SupertonicModelError.invalidDownload
    }
    let files = try JSONDecoder().decode([DownloadedModelFile].self, from: Data(contentsOf: manifest))
    let manager = FileManager.default
    try manager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var staging = stagingDirectory
    try staging.setResourceValues(values)

    let progress = InstallProgress()
    let delegate = DownloadProgress(progress: progress, report: report)
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 60
    configuration.timeoutIntervalForResource = 1800
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }

    try await withThrowingTaskGroup(of: Void.self) { group in
      var iterator = files.makeIterator()
      func enqueue(_ file: DownloadedModelFile) {
        group.addTask {
          let manager = FileManager.default
          try Task.checkCancellation()
          let target = stagingDirectory.appending(path: file.path)
          if try file.verify(target) {
            report(progress.verified(size: file.size))
            return
          }
          try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
          guard let source = URL(string: "https://huggingface.co/csukuangfj2/sherpa-onnx-supertonic-3-tts-int8-2026-05-11/resolve/\(revision)/\(file.path)") else {
            throw SupertonicModelError.invalidDownload
          }
          let (temporary, response) = try await session.download(from: source, delegate: delegate)
          defer { try? manager.removeItem(at: temporary) }
          guard (response as? HTTPURLResponse)?.statusCode == 200, try file.verify(temporary) else {
            throw SupertonicModelError.invalidDownload
          }
          try Task.checkCancellation()
          if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
          try manager.moveItem(at: temporary, to: target)
          report(progress.finished(task: source.absoluteString, size: file.size))
        }
      }
      for _ in 0..<4 {
        if let file = iterator.next() { enqueue(file) }
      }
      while try await group.next() != nil {
        if let file = iterator.next() { enqueue(file) }
      }
    }

    try Task.checkCancellation()
    try revision.write(to: stagingDirectory.appending(path: "ready"), atomically: true, encoding: .utf8)
    if manager.fileExists(atPath: directory.path) { try manager.removeItem(at: directory) }
    try manager.moveItem(at: stagingDirectory, to: directory)
    var installed = directory
    try installed.setResourceValues(values)
  }
}
