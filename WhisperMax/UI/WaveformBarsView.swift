import AppKit

@MainActor
func drawRecorderMeter(at origin: CGPoint, level: CGFloat, listeningTime: Double, transitionTime: Double,
                       rippling: Bool, fromLevel: CGFloat, reduced: Bool, color: NSColor) {
    let weights: [CGFloat] = [0.5, 0.8, 1, 0.8, 0.5]
    for (index, weight) in weights.enumerated() {
        let index = CGFloat(index)
        let settle = min(1, transitionTime / 0.15)
        let wave = reduced || !rippling ? 0 : max(0, sin((transitionTime - 0.15) * 2 * .pi - index * 0.9))
        let signal = rippling ? fromLevel * (1 - settle) : level
        let shimmer = 0.86 + 0.14 * sin(listeningTime * 9 + index * 1.7)
        let h = 3.5 + 13 * weight * (reduced ? (rippling ? 0 : 0.65) : signal * shimmer)
        color.withAlphaComponent(rippling ? 1 - settle * (0.66 - 0.66 * wave) : 1).setFill()
        let rect = CGRect(x: origin.x + index * 6.5, y: origin.y - h / 2 - 1.5 * wave * settle,
                          width: 3.5, height: h)
        NSBezierPath(roundedRect: rect, xRadius: 1.75, yRadius: 1.75).fill()
    }
}

@MainActor
func drawRecorderTick(in rect: CGRect, progress: Double, color: NSColor) {
    guard progress > 0 else { return }
    let start = CGPoint(x: rect.minX + 3, y: rect.minY + 8)
    let bend = CGPoint(x: start.x + 3, y: start.y + 3)
    let path = NSBezierPath()
    path.move(to: start)
    let first = min(1, progress / 0.32)
    path.line(to: CGPoint(x: start.x + 3 * first, y: start.y + 3 * first))
    if first == 1 {
        let second = (progress - 0.32) / 0.68
        path.line(to: CGPoint(x: bend.x + 5.5 * second, y: bend.y - 6 * second))
    }
    path.lineWidth = 1.7
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    color.setStroke()
    path.stroke()
}
