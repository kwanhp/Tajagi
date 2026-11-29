import AppKit
import QuartzCore

/// 투명·클릭 통과 오버레이 창
func makeOverlayPanel(size: CGSize) -> NSPanel {
    let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                    backing: .buffered, defer: false)
    p.isOpaque = false
    p.backgroundColor = .clear
    p.hasShadow = false
    p.ignoresMouseEvents = true
    p.isReleasedWhenClosed = false
    p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.overlayWindow)))
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    p.contentView = NSView(frame: NSRect(origin: .zero, size: size))
    p.contentView!.wantsLayer = true
    return p
}


/// 클릭한 자리에 퍼지는 물결
final class Ripples {
    private let size = CGSize(width: 110, height: 110)
    private var pool: [NSPanel] = []
    private var next = 0

    init(count: Int = 6) {
        pool = (0..<count).map { _ in makeOverlayPanel(size: size) }
    }

    /// at: CGEvent 좌표(주 화면 왼쪽 위 원점)
    func show(at p: CGPoint, color: NSColor) {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let ns = NSPoint(x: p.x, y: primaryH - p.y)
        let panel = pool[next]; next = (next + 1) % pool.count
        panel.setFrameOrigin(NSPoint(x: ns.x - size.width / 2, y: ns.y - size.height / 2))
        let root = panel.contentView!.layer!
        root.sublayers?.forEach { $0.removeFromSuperlayer() }

        let ring = CAShapeLayer()
        ring.frame = root.bounds
        let r: CGFloat = 38
        ring.path = CGPath(ellipseIn: CGRect(x: size.width / 2 - r, y: size.height / 2 - r, width: 2 * r, height: 2 * r), transform: nil)
        ring.fillColor = color.withAlphaComponent(0.10).cgColor
        ring.strokeColor = color.cgColor
        ring.lineWidth = 2.5
        ring.shadowColor = color.cgColor
        ring.shadowRadius = 6
        ring.shadowOpacity = 0.8
        ring.shadowOffset = .zero
        ring.opacity = 0
        root.addSublayer(ring)
        panel.orderFrontRegardless()

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.15; scale.toValue = 1.0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.95; fade.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [scale, fade]
        g.duration = 0.42
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(g, forKey: "ripple")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak panel, weak ring] in
            if ring?.superlayer != nil, ring?.animation(forKey: "ripple") == nil { panel?.orderOut(nil) }
        }
    }
}
