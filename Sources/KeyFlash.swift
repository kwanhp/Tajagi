import AppKit
import QuartzCore

/// macOS의 리퀴드 글래스(NSGlassEffectView, macOS 26+)를 쓰고, 없으면 HUD 반투명 재질로 대신한다.
/// 빌드 SDK에 클래스가 없어도 되도록 런타임에 찾아서 만든다.
private func makeGlass(cornerRadius r: CGFloat, content: NSView) -> NSView {
    if let cls = NSClassFromString("NSGlassEffectView") as? NSView.Type {
        let g = cls.init(frame: .zero)
        g.setValue(r, forKey: "cornerRadius")
        g.setValue(content, forKey: "contentView")
        return g
    }
    let v = NSVisualEffectView()
    v.material = .hudWindow
    v.blendingMode = .behindWindow
    v.state = .active
    v.wantsLayer = true
    v.layer!.cornerRadius = r
    v.layer!.masksToBounds = true
    v.layer!.borderWidth = 0.5
    v.layer!.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
    content.frame = v.bounds
    content.autoresizingMask = [.width, .height]
    v.addSubview(content)
    return v
}

/// 창 바탕 뷰: 마우스로 끌기, 두 번 클릭하면 원래 자리
private final class GrabView: NSView {
    var onDown: ((NSEvent) -> Void)?
    var onDrag: (() -> Void)?
    var onUp: (() -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { onDown?(e) }
    override func mouseDragged(with e: NSEvent) { onDrag?() }
    override func mouseUp(with e: NSEvent) { onUp?() }
}

/// 화면 아래 가운데의 작은 유리 동그라미. 키를 치면 살짝 눌리며 가운데 점이 톡 튄다. 어떤 키인지는 절대 표시하지 않는다.
/// 한/영 전환 때는 캡슐로 늘어나 '한국어' / 'ABC'를 잠깐 보여 주고 다시 동그라미로 돌아간다.
/// 평소에는 클릭이 그대로 통과하고, 유리 위에 마우스가 올라와 있을 때만 잡아서 옮길 수 있다.
final class KeyFlash {
    private let H: CGFloat = 56                                  // 동그라미 지름 = 캡슐 높이
    private let size = CGSize(width: 300, height: 130)
    private var anchor: CGPoint { CGPoint(x: size.width / 2, y: 52) }   // 창 안에서 동그라미 중심
    private let posKey = "keyFlashPosition"                      // [가로 비율, 세로 비율] (화면 visibleFrame 기준)
    private let dotD: CGFloat = 24

    private let panel: NSPanel
    private let root: GrabView
    private let box = NSView()          // 유리 모양(동그라미 ↔ 캡슐)
    private let content = NSView()
    private let wash = CALayer()        // 누를 때 유리 안에 잠깐 스미는 색
    private let dot = CALayer()
    private let text = NSTextField(labelWithString: "")
    private let hintBox = NSView()

    private var hideWork: DispatchWorkItem?
    private var modeWork: DispatchWorkItem?
    private var modeGen = 0
    private var showingMode = false
    private var tracker: Timer?
    private var hovering = false
    private var arranging = false
    private var dragging = false
    private var dragStartMouse = NSPoint.zero
    private var dragStartOrigin = NSPoint.zero
    private var lastClickUp: TimeInterval = 0
    private var morphTimer: Timer?
    private var showGen = 0             // 사라지는 중에 다시 나타나면, 끝난 '사라짐'이 창을 내리지 않게

    // 타자 속도(타/분): 잠깐 쉬기 전까지 이어 친 키들로 잰다
    private var keyTimes: [TimeInterval] = []
    private var speedShown = false      // 캡슐에 속도가 떠 있는지
    private var lastKpm = 0
    private var lastSpeedDraw: TimeInterval = 0
    private var speedWork: DispatchWorkItem?

    var theme: Theme { didSet { applyTheme() } }

    init(theme: Theme) {
        self.theme = theme
        panel = makeOverlayPanel(size: size)
        root = GrabView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        panel.contentView = root
        panel.becomesKeyOnlyIfNeeded = true

        content.wantsLayer = true
        content.layer!.cornerRadius = H / 2
        content.layer!.masksToBounds = true
        wash.opacity = 0
        content.layer!.addSublayer(wash)
        dot.bounds = CGRect(x: 0, y: 0, width: dotD, height: dotD)
        dot.cornerRadius = dotD / 2
        dot.position = CGPoint(x: H / 2, y: H / 2)
        content.layer!.addSublayer(dot)
        text.font = .systemFont(ofSize: 15, weight: .semibold)
        text.textColor = .labelColor
        text.alignment = .left
        text.alphaValue = 0
        content.addSubview(text)

        let glass = makeGlass(cornerRadius: H / 2, content: content)
        box.wantsLayer = true
        box.layer!.shadowColor = NSColor.black.cgColor
        box.layer!.shadowOpacity = 0.18
        box.layer!.shadowRadius = 11
        box.layer!.shadowOffset = CGSize(width: 0, height: -3)
        box.frame = boxFrame(width: H)
        glass.frame = box.bounds
        glass.autoresizingMask = [.width, .height]
        box.addSubview(glass)
        root.addSubview(box)
        wash.frame = CGRect(x: 0, y: 0, width: H, height: H)

        // 안내: 위치 옮기기 메뉴를 눌렀거나 마우스를 올렸을 때만
        let hintContent = NSView()
        let hint = NSTextField(labelWithString: "드래그해서 이동 · 더블클릭하면 원래 자리")
        hint.font = .systemFont(ofSize: 11, weight: .medium)
        hint.textColor = .secondaryLabelColor
        hint.sizeToFit()
        let hw = hint.frame.width + 24, hh: CGFloat = 24
        hint.frame.origin = NSPoint(x: 12, y: (hh - hint.frame.height) / 2)
        hintContent.addSubview(hint)
        let hintGlass = makeGlass(cornerRadius: hh / 2, content: hintContent)
        hintBox.frame = NSRect(x: (size.width - hw) / 2, y: anchor.y + H / 2 + 12, width: hw, height: hh)
        hintGlass.frame = hintBox.bounds
        hintGlass.autoresizingMask = [.width, .height]
        hintBox.addSubview(hintGlass)
        hintBox.alphaValue = 0
        root.addSubview(hintBox)

        root.onDown = { [weak self] e in self?.mouseDown(e) }
        root.onDrag = { [weak self] in self?.mouseDragged() }
        root.onUp = { [weak self] in self?.mouseUp() }

        panel.alphaValue = 0
        applyTheme()
    }

    private func applyTheme() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if !showingMode { dot.backgroundColor = theme.accent.cgColor}
        wash.backgroundColor = theme.accent.cgColor
        CATransaction.commit()
    }

    private func boxFrame(width w: CGFloat) -> NSRect {
        NSRect(x: anchor.x - w / 2, y: anchor.y - H / 2, width: w, height: H)
    }

    /// 누름·들림 효과: 동그라미 중심을 기준으로 유리 전체를 키우고 줄인다
    private func scaleTransform(_ s: CGFloat) -> CATransform3D {
        guard let l = root.layer else { return CATransform3DIdentity }
        let ap = CGPoint(x: l.anchorPoint.x * l.bounds.width, y: l.anchorPoint.y * l.bounds.height)
        let dx = anchor.x - ap.x, dy = anchor.y - ap.y
        var t = CATransform3DMakeTranslation(dx, dy, 0)
        t = CATransform3DScale(t, s, s, 1)
        return CATransform3DTranslate(t, -dx, -dy, 0)
    }

    // MARK: 위치

    private func defaultCenter(in vf: NSRect) -> NSPoint { NSPoint(x: vf.midX, y: vf.minY + 64) }

    private func savedCenter(in vf: NSRect) -> NSPoint? {
        guard let a = UserDefaults.standard.array(forKey: posKey) as? [Double], a.count == 2 else { return nil }
        return NSPoint(x: vf.minX + CGFloat(a[0]) * vf.width, y: vf.minY + CGFloat(a[1]) * vf.height)
    }

    private func clamp(_ p: NSPoint, to vf: NSRect) -> NSPoint {
        let mx: CGFloat = 85, my = H / 2 + 6    // 캡슐로 늘어나도 화면 밖으로 안 나가게
        return NSPoint(x: min(max(p.x, vf.minX + mx), vf.maxX - mx), y: min(max(p.y, vf.minY + my), vf.maxY - my))
    }

    private func origin(forCenter p: NSPoint) -> NSPoint { NSPoint(x: p.x - anchor.x, y: p.y - anchor.y) }
    private var centerOnScreen: NSPoint { NSPoint(x: panel.frame.minX + anchor.x, y: panel.frame.minY + anchor.y) }

    /// 맨 앞 앱의 키 입력 창 가운데(AppKit 좌표). 손쉬운 사용 권한이 켜져 있을 때만 읽힌다.
    private func focusedWindowCenter() -> NSPoint? {
        guard AXIsProcessTrusted(), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid() else { return nil }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.1)          // 멈춘 앱 때문에 기다리지 않게
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &win) == .success,
              let w = win, CFGetTypeID(w) == AXUIElementGetTypeID() else { return nil }
        var pv: CFTypeRef?, sv: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w as! AXUIElement, kAXPositionAttribute as CFString, &pv) == .success,
              AXUIElementCopyAttributeValue(w as! AXUIElement, kAXSizeAttribute as CFString, &sv) == .success else { return nil }
        var pos = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &pos), AXValueGetValue(sv as! AXValue, .cgSize, &sz) else { return nil }
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        return NSPoint(x: pos.x + sz.width / 2, y: primaryH - pos.y - sz.height / 2)   // 왼쪽 위 원점 → 왼쪽 아래 원점
    }

    /// 지금 타자 치는 모니터.
    /// 1) 손쉬운 사용 권한이 있으면 키 입력 창이 있는 모니터
    /// 2) 창 목록(화면 기록 권한이 없으면 다른 앱 창이 거의 안 나온다)
    /// 3) macOS가 키 입력을 받는 화면으로 보는 곳(NSScreen.main), 4) 마우스가 있는 모니터
    private func typingScreen() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        let byMouse = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]
        if let c = focusedWindowCenter(), let s = NSScreen.screens.first(where: { $0.frame.contains(c) }) { return s }
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return byMouse }
        for w in list {   // 앞에 있는 창부터
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == app.processIdentifier,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b), r.width > 80, r.height > 60 else { continue }
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            let c = NSPoint(x: r.midX, y: primaryH - r.midY)      // CG(왼쪽 위 원점) → AppKit(왼쪽 아래 원점)
            return NSScreen.screens.first { $0.frame.contains(c) } ?? byMouse
        }
        // 창 목록이 막혀 있으면(화면 기록 권한 없음) macOS가 지금 키 입력을 받는 화면으로 보는 곳
        return NSScreen.main ?? byMouse
    }

    private func place() {
        let vf = typingScreen().visibleFrame
        panel.setFrameOrigin(origin(forCenter: clamp(savedCenter(in: vf) ?? defaultCenter(in: vf), to: vf)))
    }

    private func savePosition() {
        let c = centerOnScreen
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(c) }) ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let p = clamp(c, to: vf)
        if p != c {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().setFrame(NSRect(origin: origin(forCenter: p), size: size), display: true) }
        }
        UserDefaults.standard.set([Double((p.x - vf.minX) / vf.width), Double((p.y - vf.minY) / vf.height)], forKey: posKey)
    }

    /// 원래 자리(화면 아래 가운데)로
    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: posKey)
        let c = centerOnScreen
        let screen = NSScreen.screens.first { $0.frame.contains(c) } ?? NSScreen.main ?? NSScreen.screens[0]
        let o = origin(forCenter: defaultCenter(in: screen.visibleFrame))
        if panel.isVisible {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.4
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                panel.animator().setFrame(NSRect(origin: o, size: size), display: true)
            }
        } else {
            panel.setFrameOrigin(o)
        }
    }

    // MARK: 보이기 / 숨기기

    private func appear() {
        hideWork?.cancel()
        showGen += 1
        if panel.alphaValue < 1 || !panel.isVisible {
            let fresh = !panel.isVisible || panel.alphaValue == 0
            if fresh { place() }
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
            if fresh { settle(from: 0.88) }
            startTracking()
        }
        scheduleHide(after: arranging ? 6 : 1.4)
    }

    private func scheduleHide(after t: TimeInterval) {
        hideWork?.cancel()
        guard !hovering, !dragging else { return }
        let w = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + t, execute: w)
    }

    private func hide() {
        let gen = showGen
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.35; panel.animator().alphaValue = 0 },
                                             completionHandler: { [weak self] in
            guard let self, gen == self.showGen else { return }
            self.panel.orderOut(nil)
            self.stopTracking()
            self.resetToCircle()
            self.arranging = false
            self.setHint(false)
        })
    }

    /// 메뉴에서 '키캡 위치 옮기기': 잠시 띄워 두고 끌어서 옮기게 한다
    func arrange() {
        arranging = true
        appear()
        setHint(true)
        pulse(heavy: true)
    }

    // MARK: 마우스 — 유리 모양 위에서만 잡는다

    private func startTracking() {
        guard tracker == nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.track() }
        RunLoop.main.add(t, forMode: .common)
        tracker = t
    }

    private func stopTracking() {
        tracker?.invalidate(); tracker = nil
        panel.ignoresMouseEvents = true
        hovering = false
    }

    private func track() {
        guard !dragging else { return }
        let m = NSEvent.mouseLocation
        let r = box.frame.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY).insetBy(dx: -2, dy: -2)
        let inside = panel.alphaValue > 0.3 && r.contains(m)
        if panel.ignoresMouseEvents == inside { panel.ignoresMouseEvents = !inside }
        guard inside != hovering else { return }
        hovering = inside
        if inside {
            hideWork?.cancel()
            if panel.alphaValue < 1 {
                NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
            }
            setHint(true)
        } else {
            if !arranging { setHint(false) }
            scheduleHide(after: arranging ? 2.5 : 1.0)
        }
    }

    private func setHint(_ on: Bool) {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; hintBox.animator().alphaValue = on ? 1 : 0 }
    }

    private func mouseDown(_ e: NSEvent) {
        // 두 번 클릭: macOS 클릭 수에 기대지 않고 직접 잰다(앱이 뒤에 있으면 clickCount가 1로만 올 때가 있다)
        if e.clickCount >= 2 || ProcessInfo.processInfo.systemUptime - lastClickUp < NSEvent.doubleClickInterval {
            lastClickUp = 0
            resetPosition()
            return
        }
        dragging = true
        hideWork?.cancel()
        dragStartMouse = NSEvent.mouseLocation
        dragStartOrigin = panel.frame.origin
        animateScale(to: 1.08, duration: 0.16)
    }

    private func mouseDragged() {
        guard dragging else { return }
        let m = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(x: dragStartOrigin.x + m.x - dragStartMouse.x,
                                     y: dragStartOrigin.y + m.y - dragStartMouse.y))
    }

    private func mouseUp() {
        guard dragging else { return }
        dragging = false
        settle(from: 1.08)
        let moved = hypot(panel.frame.minX - dragStartOrigin.x, panel.frame.minY - dragStartOrigin.y)
        if moved > 2 { savePosition(); lastClickUp = 0 } else { lastClickUp = ProcessInfo.processInfo.systemUptime }
        if !hovering { scheduleHide(after: 1.4) }
    }

    private func animateScale(to s: CGFloat, duration: CFTimeInterval) {
        guard let l = root.layer else { return }
        let a = CABasicAnimation(keyPath: "sublayerTransform")
        a.fromValue = l.presentation()?.sublayerTransform ?? l.sublayerTransform
        a.toValue = scaleTransform(s)
        a.duration = duration
        a.timingFunction = CAMediaTimingFunction(name: .easeOut)
        l.sublayerTransform = scaleTransform(s)
        l.add(a, forKey: "scale")
    }

    /// 탄력 있게 원래 크기로 돌아온다(살짝만 출렁)
    private func settle(from s: CGFloat) {
        guard let l = root.layer else { return }
        let a = CASpringAnimation(keyPath: "sublayerTransform")
        a.fromValue = scaleTransform(s)
        a.toValue = CATransform3DIdentity
        a.mass = 0.6
        a.stiffness = 380
        a.damping = 19
        a.duration = a.settlingDuration
        l.sublayerTransform = CATransform3DIdentity
        l.add(a, forKey: "scale")
    }

    // MARK: 키 입력

    /// 키 하나 — heavy는 리턴/스페이스처럼 큰 키
    func pulse(heavy: Bool = false, color: NSColor? = nil) {
        appear()
        guard !dragging else { return }
        let color = color ?? theme.accent
        settle(from: heavy ? 0.92 : 0.95)

        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = heavy ? 1.35 : 1.2
        pop.toValue = 1
        pop.mass = 0.5
        pop.stiffness = 300
        pop.damping = 16
        pop.duration = pop.settlingDuration
        dot.add(pop, forKey: "pop")

        CATransaction.begin(); CATransaction.setDisableActions(true)
        wash.backgroundColor = color.cgColor
        CATransaction.commit()
        let w = CABasicAnimation(keyPath: "opacity")
        w.fromValue = heavy ? 0.28 : 0.18
        w.toValue = 0
        w.duration = heavy ? 0.5 : 0.32
        w.timingFunction = CAMediaTimingFunction(name: .easeOut)
        wash.add(w, forKey: "wash")
    }

    /// 한/영 전환 표시: 동그라미가 캡슐로 늘어나며 이름을 보여 준다
    func showMode(korean: Bool) {
        showBadge(korean ? "한국어" : "ABC", color: korean ? theme.hangul : theme.english)
    }

    /// Caps Lock 표시: 켜지면 색 원, 꺼지면 속이 빈 회색 원
    func showCapsLock(on: Bool) {
        showBadge(on ? "Caps Lock" : "Caps Lock 끔", color: on ? theme.alt : .secondaryLabelColor, hollow: !on)
    }

    /// 동그라미가 캡슐로 늘어나며 이름을 잠깐 보여 준다
    private func showBadge(_ name: String, color: NSColor, hollow: Bool = false) {
        modeWork?.cancel()
        modeGen += 1
        let gen = modeGen
        showingMode = true
        text.attributedStringValue = NSAttributedString(string: name, attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.labelColor])
        text.sizeToFit()
        let tw = ceil(text.frame.width)
        let w = 16 + dotD + 10 + tw + 22
        text.frame.origin = NSPoint(x: 16 + dotD + 10, y: (H - text.frame.height) / 2)

        appear()
        morph(to: w, dotX: 16 + dotD / 2, dotColor: color, textAlpha: 1, hollow: hollow)
        pulse(heavy: true, color: color)
        hideWork?.cancel()

        let back = DispatchWorkItem { [weak self] in
            guard let self, gen == self.modeGen else { return }
            self.showingMode = false
            if self.speedShown, let last = self.keyTimes.last, ProcessInfo.processInfo.systemUptime - last < 1.5 {
                self.drawSpeed(self.lastKpm, morphing: true)      // 아직 치는 중이면 속도로 돌아간다
            } else {
                self.speedShown = false
                self.morph(to: self.H, dotX: self.H / 2, dotColor: self.theme.accent, textAlpha: 0)
            }
            self.scheduleHide(after: 1.2)
        }
        modeWork = back
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: back)
    }

    // MARK: 타자 속도

    /// 글자를 치는 키 하나(지우기·방향키·단축키는 빼고). 한글은 자모 하나가 한 타 — 흔히 말하는 '타수'와 같다.
    /// 1.2초 넘게, 5타 넘게 이어 치면 동그라미가 캡슐로 늘어나 분당 타수를 보여 준다.
    func countKey() {
        let now = ProcessInfo.processInfo.systemUptime
        if let last = keyTimes.last, now - last > 2 { keyTimes.removeAll() }   // 2초 쉬면 새로 잰다
        keyTimes.append(now)
        keyTimes.removeAll { now - $0 > 6 }                                      // 최근 6초만
        guard keyTimes.count >= 5, let first = keyTimes.first, now - first >= 1.2 else { return }
        lastKpm = Int((Double(keyTimes.count - 1) / (now - first) * 60).rounded())

        // 손을 떼면(마우스를 올려 두어 안 사라질 때도) 동그라미로 돌아간다
        speedWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.speedShown, !self.showingMode else { return }
            self.speedShown = false
            self.morph(to: self.H, dotX: self.H / 2, dotColor: self.theme.accent, textAlpha: 0)
        }
        speedWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: w)

        guard !showingMode, !dragging else { return }     // 한/영 표시가 먼저 — 끝나면 속도로 돌아온다
        if !speedShown { drawSpeed(lastKpm, morphing: true) }
        else if now - lastSpeedDraw >= 0.25 { drawSpeed(lastKpm, morphing: false) }   // 숫자가 너무 바쁘게 안 바뀌게
    }

    private func speedString(_ s: String) -> NSAttributedString {
        let a = NSMutableAttributedString(string: s, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.labelColor])
        a.append(NSAttributedString(string: " 타/분", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor]))
        return a
    }

    private func drawSpeed(_ kpm: Int, morphing: Bool) {
        lastSpeedDraw = ProcessInfo.processInfo.systemUptime
        let digits = String(kpm)
        // 폭은 자릿수로만 정한다(최소 세 자리) — 숫자가 바뀔 때마다 캡슐이 들썩이지 않게
        let tw = ceil(speedString(String(repeating: "8", count: max(3, digits.count))).size().width) + 2
        text.attributedStringValue = speedString(digits)
        text.sizeToFit()
        text.frame = NSRect(x: 16 + dotD + 10, y: (H - text.frame.height) / 2, width: tw, height: text.frame.height)
        let w = 16 + dotD + 10 + tw + 20
        if morphing || !speedShown || abs(box.frame.width - w) > 0.5 && morphTimer == nil {
            speedShown = true
            morph(to: w, dotX: 16 + dotD / 2, dotColor: theme.accent, textAlpha: 1)
        }
    }

    /// 다 사라진 뒤에는 다음에 동그라미로 나타나게 바로 되돌려 둔다
    private func resetToCircle() {
        morphTimer?.invalidate(); morphTimer = nil
        speedWork?.cancel()
        speedShown = false
        keyTimes.removeAll()
        box.frame = boxFrame(width: H)
        text.alphaValue = 0
        CATransaction.begin(); CATransaction.setDisableActions(true)
        dot.position = CGPoint(x: H / 2, y: H / 2)
        wash.frame = CGRect(x: 0, y: 0, width: H, height: H)
        if !showingMode { dot.backgroundColor = theme.accent.cgColor; dot.borderWidth = 0 }
        CATransaction.commit()
    }

    /// 동그라미 ↔ 캡슐. 뷰 프레임 애니메이션(animator)은 연결된 모니터에 따라 중간에 멈출 때가 있어서,
    /// 타이머로 한 프레임씩 직접 그린다. 살짝만 출렁이는 스프링(감쇠비 0.8).
    private func morph(to w: CGFloat, dotX: CGFloat, dotColor: NSColor, textAlpha: CGFloat, hollow: Bool = false) {
        morphTimer?.invalidate()
        let fromW = box.frame.width, fromDot = dot.position.x, fromA = text.alphaValue
        let start = CACurrentMediaTime()
        let dur = 0.45, fade = textAlpha > 0 ? 0.22 : 0.12, fadeDelay = textAlpha > 0 ? 0.08 : 0
        let zeta = 0.8, w0 = 14.0, wd = w0 * (1 - zeta * zeta).squareRoot()
        func spring(_ t: Double) -> CGFloat {
            CGFloat(1 - exp(-zeta * w0 * t) * (cos(wd * t) + zeta * w0 / wd * sin(wd * t)))
        }
        CATransaction.begin(); CATransaction.setAnimationDuration(0.2)
        dot.backgroundColor = hollow ? NSColor.clear.cgColor : dotColor.cgColor
        dot.borderColor = dotColor.cgColor
        dot.borderWidth = hollow ? 2.5 : 0
        CATransaction.commit()

        let step = { [weak self] (done: Bool) in
            guard let self else { return }
            let t = CACurrentMediaTime() - start
            let p = done ? 1 : spring(t)
            let cw = max(self.H, fromW + (w - fromW) * p)
            self.box.frame = self.boxFrame(width: cw)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.dot.position = CGPoint(x: fromDot + (dotX - fromDot) * p, y: self.H / 2)
            self.wash.frame = CGRect(x: 0, y: 0, width: cw, height: self.H)
            CATransaction.commit()
            let ap = done ? 1 : CGFloat(min(1, max(0, (t - fadeDelay) / fade)))
            self.text.alphaValue = fromA + (textAlpha - fromA) * ap
        }
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] tm in
            let finished = CACurrentMediaTime() - start >= dur
            step(finished)
            if finished { tm.invalidate(); if self?.morphTimer === tm { self?.morphTimer = nil } }
        }
        RunLoop.main.add(timer, forMode: .common)
        morphTimer = timer
        step(false)
    }
}
