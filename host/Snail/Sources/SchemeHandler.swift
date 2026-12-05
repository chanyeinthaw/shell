import UniformTypeIdentifiers
import WebKit

/// Serves `miniapp://<id>/…` from the app's bundle directory and `/_snail/…` from the host's Runtime folder.
/// Extensionless paths that don't exist fall back to the entry file so client-side routing works.
final class SchemeHandler: NSObject, WKURLSchemeHandler {
  static let scheme = "miniapp"

  private let bundleDir: URL
  private let entry: String
  private let runtimeDir = Bundle.main.resourceURL!.appending(path: "Runtime")

  init(bundleDir: URL, entry: String) {
    self.bundleDir = bundleDir
    self.entry = entry
  }

  func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
    guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
    guard let file = resolve(url.path(percentEncoded: false)), let data = try? Data(contentsOf: file) else {
      task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
      return task.didFinish()
    }
    let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    let headers = ["Content-Type": mime, "Content-Length": "\(data.count)", "Cache-Control": "no-cache"]
    task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
    task.didReceive(data)
    task.didFinish()
  }

  func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

  private func resolve(_ path: String) -> URL? {
    let (base, relative) = path.hasPrefix("/_snail/")
      ? (runtimeDir, String(path.dropFirst("/_snail/".count)))
      : (bundleDir, String(path.drop { $0 == "/" }))
    let candidate = base.appending(path: relative).standardizedFileURL
    // Keep `..` from escaping the bundle into another app's files.
    guard candidate.path.hasPrefix(base.standardizedFileURL.path) else { return nil }

    var isDir: ObjCBool = false
    if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir) {
      return isDir.boolValue ? candidate.appending(path: "index.html") : candidate
    }
    return candidate.pathExtension.isEmpty && base == bundleDir ? bundleDir.appending(path: entry) : nil
  }
}
