import SwiftUI

/// Gate shown until the user signs in. The web sheet it opens offers sign-in or account creation with a passkey.
struct SignInView: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    VStack(spacing: 32) {
      Image("Shell")
        .resizable()
        .scaledToFit()
        .foregroundStyle(.black)
        .padding(12)
        .background(.white)
        .appIconShape(size: 96)
        .accessibilityLabel("Shell")

      VStack(spacing: 12) {
        // Matches @shell/ui's primary Button: gray-900 capsule, 56pt, 16pt semibold Geist label.
        Button { Task { await model.signIn() } } label: {
          ZStack {
            Text("Sign In").opacity(model.identity.signingIn ? 0 : 1)
            if model.identity.signingIn { ProgressView().tint(.white) }
          }
          .font(.custom("Geist", size: 16).weight(.semibold))
          .frame(maxWidth: .infinity, minHeight: 56)
          .foregroundStyle(.white)
          .background(Color(red: 24 / 255, green: 24 / 255, blue: 24 / 255), in: .capsule)
        }
        .disabled(model.identity.signingIn)

        if let error = model.error {
          Text(error)
            .font(.custom("Geist", size: 14))
            .foregroundStyle(.red)
            .multilineTextAlignment(.center)
        }
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .animation(.snappy, value: model.error)
  }
}
