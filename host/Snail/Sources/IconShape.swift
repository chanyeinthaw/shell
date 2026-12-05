import SwiftUI

/// App icon outline: a superellipse (|x|ⁿ + |y|ⁿ = 1) with flat sides and long, smooth corners,
/// rather than a rounded rectangle. Every place that draws an app icon uses it.
nonisolated struct Squircle: InsettableShape {
  /// Higher is squarer; 4 matches the soft icon shape of World App's launcher.
  var exponent: Double = 4
  var inset: CGFloat = 0

  func path(in rect: CGRect) -> Path {
    let box = rect.insetBy(dx: inset, dy: inset)
    let (a, b) = (box.width / 2, box.height / 2)
    let center = CGPoint(x: box.midX, y: box.midY)
    let power = 2 / exponent
    var path = Path()
    let steps = 120
    for step in 0...steps {
      let t = Double(step) / Double(steps) * 2 * .pi
      let (c, s) = (cos(t), sin(t))
      let point = CGPoint(
        x: center.x + a * CGFloat(copysign(pow(abs(c), power), c)),
        y: center.y + b * CGFloat(copysign(pow(abs(s), power), s))
      )
      if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    path.closeSubpath()
    return path
  }

  func inset(by amount: CGFloat) -> Squircle {
    var shape = self
    shape.inset += amount
    return shape
  }
}

extension View {
  /// Sizes and clips content to an app icon. `border` draws a hairline, for icons that would
  /// otherwise dissolve into the background; apps opt in with `iconBorder` in their manifest.
  func appIconShape(size: CGFloat, border: Bool = false) -> some View {
    frame(width: size, height: size)
      .clipShape(Squircle())
      .overlay {
        if border { Squircle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1 / 3) }
      }
  }
}
