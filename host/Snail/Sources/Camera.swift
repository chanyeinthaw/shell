@preconcurrency import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import WebKit

/// Live camera beneath a mini app's web view (`snail.camera.*`).
///
/// `CameraController` lives on the main actor with the preview, region conversion and web view
/// transparency. `CaptureSession` owns the AVFoundation objects and only touches them on its serial
/// queue. Only one controller runs at a time across all apps because iOS allows one capture session.
@MainActor final class CameraController {
  enum Failure: Error {
    case notStarted, denied, unavailable(String), failed(String)
  }

  /// Where the region goes: whole preview, nowhere (paused), or a rect in preview-layer points.
  enum Region {
    case full, paused, rect(CGRect)
  }

  private static weak var running: CameraController?

  let preview = CameraPreviewView()
  /// Photos for this app only; served at `/__snail/files/`, deleted on `tearDown`.
  let filesDir: URL
  private let appID: String
  private weak var webView: WKWebView?
  private let emit: (String, [String: String]) -> Void
  private var capture: CaptureSession?
  private var region = Region.full
  private var visible = true

  var isActive: Bool { capture != nil }

  nonisolated static func filesDir(for appID: String) -> URL {
    URL.temporaryDirectory.appending(path: "snail-files/\(appID)")
  }

  init(appID: String, webView: WKWebView, emit: @escaping (String, [String: String]) -> Void) {
    self.appID = appID
    self.webView = webView
    self.emit = emit
    filesDir = Self.filesDir(for: appID)
    try? FileManager.default.removeItem(at: filesDir) // leftovers from a crash
    preview.isHidden = true
  }

  /// Idempotent: calling it while running only applies the new options, without restarting.
  func start(facing: AVCaptureDevice.Position, detect: [AVMetadataObject.ObjectType], region: CGRect?) async throws {
    guard visible else { throw Failure.unavailable("App is in the background") }
    try await Self.requestAccess()
    guard visible else { throw Failure.unavailable("App is in the background") }
    if let other = Self.running, other !== self { await other.stop(notify: true) }
    let fresh = capture == nil
    let capture = self.capture ?? CaptureSession { [weak self] value, symbology in
      Task { @MainActor in self?.emit("camera.code", ["value": value, "symbology": symbology]) }
    }
    if fresh {
      // Attach the preview before the session starts: attaching it to a running session makes
      // AVFoundation reconfigure the pipeline, which shows as a long black or white wait.
      preview.videoLayer.session = capture.session
      preview.isHidden = false
      webView?.setTransparent(true)
    }
    do {
      try await capture.start(facing: facing, detect: detect)
    } catch {
      if fresh { await MainActor.run { tearDownPreview() } }
      throw error
    }
    await MainActor.run {
      self.capture = capture
      Self.running = self
      capture.setRunning(visible)
    }
    await setRegion(region.map { $0.isEmpty ? .paused : .rect($0) } ?? .full)
  }

  /// Pause capture while another mini app or the home screen is visible, preserving camera options.
  func setVisible(_ visible: Bool) {
    self.visible = visible
    capture?.setRunning(visible)
  }

  /// `notify` tells the app when the host stopped the camera on its own (lifecycle, another app).
  func stop(notify: Bool = false) async {
    guard let capture else { return }
    self.capture = nil
    if Self.running === self { Self.running = nil }
    await capture.stop()
    // Explicit hop: after awaiting the capture queue this has resumed off the main thread on device
    // (crash in setBackgroundColor from tearDownPreview), and UIKit must only run on main.
    await MainActor.run {
      tearDownPreview()
      if notify { emit("camera.stopped", [:]) }
    }
  }

  private func tearDownPreview() {
    preview.videoLayer.session = nil
    preview.isHidden = true
    webView?.setTransparent(false)
  }

  func setRegion(_ region: Region) async {
    // The preview layer is UIKit/Core Animation state; read it on main (see `stop`).
    let target: (CaptureSession, CGRect?)? = await MainActor.run {
      self.region = region
      guard let capture else { return nil }
      let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
      let interest: CGRect? = switch region {
      case .full: unit
      case .paused: nil
      // CSS px == points: the web view and the preview share the same frame.
      case let .rect(rect): Self.validInterest(preview.videoLayer.metadataOutputRectConverted(fromLayerRect: rect), within: unit)
      }
      return (capture, interest)
    }
    guard let target else { return }
    await target.0.setRectOfInterest(target.1)
  }

  /// AVFoundation throws (crashes) on a non-finite or out-of-range `rectOfInterest`. Before the
  /// preview has been laid out the conversion yields NaN, so fall back to the whole frame then.
  private static func validInterest(_ rect: CGRect, within unit: CGRect) -> CGRect? {
    let finite = [rect.origin.x, rect.origin.y, rect.width, rect.height].allSatisfy(\.isFinite)
    guard finite else { return unit }
    let clipped = rect.standardized.intersection(unit)
    return clipped.isNull || clipped.isEmpty ? nil : clipped
  }

  func capturePhoto(quality: Double) async throws -> [String: Any] {
    let capture = try started()
    let photo = try await capture.capture(quality: quality)
    try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
    let name = "\(UUID().uuidString.lowercased()).jpg"
    try photo.data.write(to: filesDir.appending(path: name))
    return [
      "url": "\(SchemeHandler.scheme)://\(appID)/__snail/files/\(name)",
      "width": photo.width,
      "height": photo.height,
    ]
  }

  func setFacing(_ facing: AVCaptureDevice.Position) async throws {
    try await started().setFacing(facing)
    await setRegion(region) // the conversion differs per camera
  }

  func setTorch(_ on: Bool) async throws { try await started().setTorch(on) }
  func setZoom(_ factor: Double) async throws { try await started().setZoom(factor) }

  /// Stops the camera and deletes this app's photos.
  func tearDown() {
    Task { await stop() }
    try? FileManager.default.removeItem(at: filesDir)
  }

  private func started() throws -> CaptureSession {
    guard let capture else { throw Failure.notStarted }
    return capture
  }

  private static func requestAccess() async throws {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: return
    case .notDetermined:
      guard await AVCaptureDevice.requestAccess(for: .video) else { throw Failure.denied }
    default: throw Failure.denied
    }
  }
}

/// Sits beneath the web view and fills the same frame. Fixed to the screen, not the page.
final class CameraPreviewView: UIView {
  override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
  var videoLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    videoLayer.videoGravity = .resizeAspectFill
  }

  required init?(coder: NSCoder) { fatalError() }
}

extension WKWebView {
  /// Clear while the camera runs so the preview beneath shows through transparent page areas.
  func setTransparent(_ transparent: Bool) {
    isOpaque = !transparent
    backgroundColor = transparent ? .clear : nil
    scrollView.backgroundColor = transparent ? .clear : nil
  }
}

// MARK: - Capture session (serial queue)

/// AVFoundation state, confined to `queue`. Public methods hop onto it and resume on the caller.
nonisolated final class CaptureSession: NSObject, @unchecked Sendable {
  struct Photo: Sendable {
    var data: Data
    var width: Int
    var height: Int
  }

  let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "dev.chan.snail.camera")
  private let photoOutput = AVCapturePhotoOutput()
  private let metadataOutput = AVCaptureMetadataOutput()
  private let onCode: @Sendable (String, String) -> Void
  private var input: AVCaptureDeviceInput?
  private var paused = false
  /// Last time each `symbology:value` was seen; a code fires again only after it's been gone a second.
  private var lastSeen: [String: Date] = [:]
  private var pendingPhotos: [Int64: (CheckedContinuation<Photo, any Error>, Double)] = [:]

  init(onCode: @escaping @Sendable (String, String) -> Void) {
    self.onCode = onCode
  }

  func start(facing: AVCaptureDevice.Position, detect: [AVMetadataObject.ObjectType]) async throws {
    try await onQueue { [self] in
      session.beginConfiguration()
      defer { session.commitConfiguration() }
      if session.sessionPreset != .photo { session.sessionPreset = .photo }
      if input?.device.position != facing { try useCamera(facing) }
      if session.outputs.isEmpty {
        guard session.canAddOutput(photoOutput), session.canAddOutput(metadataOutput) else {
          throw CameraController.Failure.failed("Can't configure the camera")
        }
        session.addOutput(photoOutput)
        session.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: queue)
      }
      metadataOutput.metadataObjectTypes = detect.filter(metadataOutput.availableMetadataObjectTypes.contains)
      lockPortrait()
    }
    // A running session keeps running; backgrounding only interrupts it and iOS resumes it.
    try await onQueue { [self] in if !session.isRunning { session.startRunning() } }
  }

  func setRunning(_ running: Bool) {
    queue.async { [self] in
      if running {
        if !session.isRunning { session.startRunning() }
      } else {
        session.stopRunning()
        lastSeen = [:]
      }
    }
  }

  func stop() async {
    _ = try? await onQueue { [self] in
      session.stopRunning()
      lastSeen = [:]
    }
  }

  /// `nil` pauses detection; otherwise a rect in metadata-output coordinates (0–1).
  func setRectOfInterest(_ rect: CGRect?) async {
    _ = try? await onQueue { [self] in
      paused = rect == nil
      if let rect { metadataOutput.rectOfInterest = rect } else { lastSeen = [:] }
    }
  }

  func setFacing(_ facing: AVCaptureDevice.Position) async throws {
    try await onQueue { [self] in
      session.beginConfiguration()
      defer { session.commitConfiguration() }
      try useCamera(facing)
      lockPortrait()
    }
  }

  func setTorch(_ on: Bool) async throws {
    try await onQueue { [self] in
      guard let device = input?.device, device.position == .back, device.hasTorch, device.isTorchAvailable else {
        throw CameraController.Failure.unavailable("No torch on this camera")
      }
      try device.lockForConfiguration()
      device.torchMode = on ? .on : .off
      device.unlockForConfiguration()
    }
  }

  func setZoom(_ factor: Double) async throws {
    try await onQueue { [self] in
      guard let device = input?.device else { throw CameraController.Failure.notStarted }
      try device.lockForConfiguration()
      device.videoZoomFactor = min(max(factor, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
      device.unlockForConfiguration()
    }
  }

  func capture(quality: Double) async throws -> Photo {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        pendingPhotos[settings.uniqueID] = (continuation, min(max(quality, 0), 1))
        photoOutput.capturePhoto(with: settings, delegate: self)
      }
    }
  }

  // MARK: Queue-confined helpers

  private func onQueue<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { continuation.resume(with: Result { try body() }) }
    }
  }

  private func useCamera(_ facing: AVCaptureDevice.Position) throws {
    guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: facing) else {
      throw CameraController.Failure.unavailable("No \(facing == .front ? "front" : "back") camera")
    }
    let next = try AVCaptureDeviceInput(device: device)
    if let input { session.removeInput(input) }
    guard session.canAddInput(next) else {
      if let input { session.addInput(input) }
      throw CameraController.Failure.failed("Can't use this camera")
    }
    session.addInput(next)
    input = next
  }

  /// The host is portrait-only, so photos are tagged portrait (EXIF orientation).
  private func lockPortrait() {
    if let connection = photoOutput.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
      connection.videoRotationAngle = 90
    }
  }

  /// Re-encodes at `quality`, keeping the capture metadata (including EXIF orientation).
  private static func encode(_ photo: AVCapturePhoto, quality: Double) throws -> Photo {
    guard let source = photo.fileDataRepresentation().flatMap({ CGImageSourceCreateWithData($0 as CFData, nil) }),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
      throw CameraController.Failure.failed("Couldn't read the photo")
    }
    var properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
    properties[kCGImageDestinationLossyCompressionQuality] = quality
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
      throw CameraController.Failure.failed("Couldn't encode the photo")
    }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw CameraController.Failure.failed("Couldn't encode the photo") }

    // Orientations 5–8 are rotated 90°, so the displayed size is transposed.
    let orientation = properties[kCGImagePropertyOrientation] as? UInt32 ?? 1
    let rotated = (5...8).contains(orientation)
    return Photo(data: data as Data, width: rotated ? image.height : image.width, height: rotated ? image.width : image.height)
  }
}

nonisolated extension CaptureSession: AVCapturePhotoCaptureDelegate {
  /// Called on AVFoundation's queue; encodes here, then settles the request on `queue`.
  func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
    let id = photo.resolvedSettings.uniqueID
    guard let quality = queue.sync(execute: { pendingPhotos[id]?.1 }) else { return }
    let result = Result {
      if let error { throw error }
      return try Self.encode(photo, quality: quality)
    }
    queue.async { [self] in pendingPhotos.removeValue(forKey: id)?.0.resume(with: result) }
  }
}

nonisolated extension CaptureSession: AVCaptureMetadataOutputObjectsDelegate {
  private static let symbologies: [AVMetadataObject.ObjectType: String] = [.qr: "qr", .ean13: "ean13", .code128: "code128", .pdf417: "pdf417"]

  /// Delivered on `queue`.
  func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
    guard !paused else { return }
    let now = Date()
    for case let code as AVMetadataMachineReadableCodeObject in objects {
      guard let value = code.stringValue, let symbology = Self.symbologies[code.type] else { continue }
      let key = "\(symbology):\(value)"
      if lastSeen[key].map({ now.timeIntervalSince($0) > 1 }) ?? true { onCode(value, symbology) }
      lastSeen[key] = now
    }
  }

  static func types(_ names: [String]) -> [AVMetadataObject.ObjectType] {
    names.compactMap { name in symbologies.first { $0.value == name }?.key }
  }
}
