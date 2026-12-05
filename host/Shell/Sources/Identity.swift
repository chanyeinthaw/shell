import AuthenticationServices
import CryptoKit
import Observation
import SwiftUI

nonisolated struct ShellUser: Codable, Equatable, Sendable {
  let id: String
}

nonisolated struct AppIdentityToken: Decodable, Sendable {
  let token: String
  let expiresAt: Int
  let user: ShellUser
}

nonisolated struct LibraryApp: Codable, Sendable {
  let id: String
  let manifestURL: URL
}

/// Shell owns the login session. Mini apps receive only short-lived tokens for their own app ID.
@Observable final class Identity: NSObject, ASWebAuthenticationPresentationContextProviding {
  static let origin = URL(string: "https://shell-api.satslab.xyz")!
  private(set) var user: ShellUser?
  private(set) var signingIn = false
  private var session: Session?
  @ObservationIgnored private var browser: ASWebAuthenticationSession?
  @ObservationIgnored private var anchor = ASPresentationAnchor()

  private struct Session: Codable {
    let token: String
    let user: ShellUser
    let expiresAt: Int
  }

  enum Failure: LocalizedError {
    case signedOut, noWindow, invalidCallback, response(String)
    var errorDescription: String? {
      switch self {
      case .signedOut: "Sign in to Shell"
      case .noWindow: "No window available for sign-in"
      case .invalidCallback: "Invalid sign-in response"
      case let .response(message): message
      }
    }
  }

  override init() {
    super.init()
    do {
      if let saved = try Keychain.get(service: "shell.identity", key: "session") {
        let restored = try JSONDecoder().decode(Session.self, from: Data(saved.utf8))
        if restored.expiresAt > Int(Date().timeIntervalSince1970) {
          session = restored
          user = restored.user
        } else {
          Keychain.delete(service: "shell.identity", key: "session")
        }
      }
    } catch {
      print("Shell: couldn't restore sign-in: \(error)")
    }
  }

  func signIn() async throws {
    guard !signingIn else { return }
    guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
      .flatMap(\.windows).first(where: \.isKeyWindow) else { throw Failure.noWindow }
    anchor = window
    signingIn = true
    defer { signingIn = false; browser = nil }
    let verifier = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
    let state = UUID().uuidString
    var components = URLComponents(url: Self.origin.appending(path: "authorize"), resolvingAgainstBaseURL: false)!
    components.queryItems = [URLQueryItem(name: "code_challenge", value: challenge), URLQueryItem(name: "state", value: state)]
    let callback: URL = try await withCheckedThrowingContinuation { continuation in
      let browser = ASWebAuthenticationSession(url: components.url!, callbackURLScheme: "shell") { url, error in
        if let error { continuation.resume(throwing: error) }
        else if let url { continuation.resume(returning: url) }
        else { continuation.resume(throwing: Failure.invalidCallback) }
      }
      browser.presentationContextProvider = self
      // Skips the "Shell wants to use … to sign in" alert. Passkeys live in iCloud Keychain, not cookies,
      // so an ephemeral session loses nothing.
      browser.prefersEphemeralWebBrowserSession = true
      self.browser = browser
      if !browser.start() { continuation.resume(throwing: Failure.noWindow) }
    }
    guard callback.scheme == "shell", callback.host() == "auth", callback.path == "/callback",
          let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
          query.first(where: { $0.name == "state" })?.value == state,
          let code = query.first(where: { $0.name == "code" })?.value else { throw Failure.invalidCallback }
    let data = try await request("session/exchange", method: "POST", body: ["code": code, "verifier": verifier], authenticated: false)
    let session = try JSONDecoder().decode(Session.self, from: data)
    let encoded = String(decoding: try JSONEncoder().encode(session), as: UTF8.self)
    try Keychain.set(service: "shell.identity", key: "session", value: encoded)
    self.session = session
    user = session.user
  }

  func signOut() async throws {
    _ = try await request("v1/session", method: "DELETE")
    clear()
  }

  func token(for appID: String) async throws -> AppIdentityToken {
    let data = try await request("v1/token", method: "POST", body: ["appId": appID])
    return try JSONDecoder().decode(AppIdentityToken.self, from: data)
  }

  func library() async throws -> [LibraryApp] {
    try JSONDecoder().decode([LibraryApp].self, from: await request("v1/apps"))
  }

  func remember(_ app: InstalledApp) async throws {
    guard let url = app.manifestURL else { return }
    _ = try await request("v1/apps/\(app.id)", method: "PUT", body: ["manifestURL": url.absoluteString])
  }

  func forget(_ appID: String) async throws {
    _ = try await request("v1/apps/\(appID)", method: "DELETE")
  }

  func exchangeDocuments(appID: String, request: DocumentSyncRequest, accountID: String) async throws -> DocumentSyncReply {
    guard user?.id == accountID else { throw Failure.signedOut }
    let data = try await self.request("v1/storage/\(appID)/sync", method: "POST", rawBody: JSONEncoder().encode(request))
    guard user?.id == accountID else { throw Failure.signedOut }
    return try JSONDecoder().decode(DocumentSyncReply.self, from: data)
  }

  private func clear() {
    Keychain.delete(service: "shell.identity", key: "session")
    session = nil
    user = nil
  }

  private func request(_ path: String, method: String = "GET", body: [String: String]? = nil, rawBody: Data? = nil, authenticated: Bool = true) async throws -> Data {
    var request = URLRequest(url: Self.origin.appending(path: path))
    request.httpMethod = method
    if authenticated {
      guard let session else { throw Failure.signedOut }
      request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
    }
    if let body {
      request.httpBody = try JSONEncoder().encode(body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    if let rawBody {
      request.httpBody = rawBody
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await URLSession.shared.data(for: request)
    guard let response = response as? HTTPURLResponse else { throw Failure.response("Invalid server response") }
    if response.statusCode == 401 && authenticated { clear(); throw Failure.signedOut }
    guard (200..<300).contains(response.statusCode) else {
      struct ServerError: Decodable { let error: String }
      let message = (try? JSONDecoder().decode(ServerError.self, from: data).error) ?? "Server returned HTTP \(response.statusCode)"
      throw Failure.response(message)
    }
    return data
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { anchor }
}

private extension Data {
  var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
}
