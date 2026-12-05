import UIKit

/// Holds the camera preview (full bounds, fixed to the screen) beneath the web view.
///
/// When the keyboard opens, the web view is shortened to end at the keyboard's top instead of
/// staying full height. WebKit then sees no obscured area and doesn't scroll the page up to reveal
/// the focused field; the viewport just gets shorter, so fixed bottom UI sits above the keyboard.
final class MiniAppContainer: UIView {
  let webView: UIView
  private var keyboardOverlap: CGFloat = 0

  init(webView: UIView) {
    self.webView = webView
    super.init(frame: .zero)
    addSubview(webView)
    NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChange), name: UIResponder.keyboardWillHideNotification, object: nil)
  }

  required init?(coder: NSCoder) { fatalError() }

  /// Places `view` beneath the web view at full size.
  func insertBackground(_ view: UIView) {
    insertSubview(view, belowSubview: webView)
    setNeedsLayout()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    // A retained app can miss the keyboard's hide notification after leaving the window.
    if window == nil {
      keyboardOverlap = 0
      setNeedsLayout()
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    for view in subviews where view !== webView { view.frame = bounds }
    webView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height - keyboardOverlap)
  }

  @objc private func keyboardWillChange(_ note: Notification) {
    guard let window, let info = note.userInfo, let end = info[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
    let hiding = note.name == UIResponder.keyboardWillHideNotification
    let keyboard = convert(window.convert(end, from: nil), from: window)
    let overlap = hiding ? 0 : max(0, bounds.maxY - keyboard.minY)
    guard overlap != keyboardOverlap else { return }
    keyboardOverlap = overlap

    let duration = info[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
    let curve = info[UIResponder.keyboardAnimationCurveUserInfoKey] as? UInt ?? 7
    UIView.animate(withDuration: duration, delay: 0, options: UIView.AnimationOptions(rawValue: curve << 16)) {
      self.setNeedsLayout()
      self.layoutIfNeeded()
    }
  }
}
