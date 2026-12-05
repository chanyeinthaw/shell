import UIKit
import VisionKit

/// Full-screen VisionKit scanner that resolves with the first QR payload, or `nil` on Cancel.
final class QRScanner: NSObject, DataScannerViewControllerDelegate {
  private var continuation: CheckedContinuation<String?, Never>?
  private let scanner = DataScannerViewController(
    recognizedDataTypes: [.barcode(symbologies: [.qr])],
    qualityLevel: .balanced,
    isHighlightingEnabled: true
  )

  static func scan(in session: MiniAppSession) async -> String? {
    let qr = QRScanner()
    return await withCheckedContinuation { continuation in
      qr.continuation = continuation
      qr.scanner.delegate = qr
      qr.scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { _ in
        qr.finish(nil)
      })
      let nav = UINavigationController(rootViewController: qr.scanner)
      nav.modalPresentationStyle = .fullScreen
      session.present(nav) { try? qr.scanner.startScanning() }
    }
  }

  func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
    for case let .barcode(code) in addedItems {
      if let payload = code.payloadStringValue { return finish(payload) }
    }
  }

  private func finish(_ payload: String?) {
    guard let continuation else { return }
    self.continuation = nil
    scanner.stopScanning()
    scanner.navigationItem.leftBarButtonItem = nil // releases the self-retaining Cancel action
    scanner.dismiss(animated: true)
    continuation.resume(returning: payload)
  }
}
