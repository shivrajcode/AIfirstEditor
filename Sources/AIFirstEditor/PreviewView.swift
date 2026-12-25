import AVFoundation
import EditorCore
import EditorEngine
import SwiftUI

/// The picture, with its sound, size and full-screen controls.
struct PreviewView: View {
    let session: EditorSession
    let ui: EditorUI
    @State private var prefs = Prefs.shared
    @State private var muted = false
    @State private var full: FullPreviewWindow?

    var body: some View {
        GeometryReader { g in
            if session.project.duration == .zero { EmptyPreview(session: session) } else { stage(g.size) }
        }
        .clipped().background(Theme.window)
        .onAppear { muted = session.playback.player.isMuted }
        .onChange(of: prefs.quality) { session.playback.quality = $1 }
        .onDisappear { full?.close() }
    }

    private func stage(_ area: CGSize) -> some View {
        let r = PreviewMath.picture(in: area, ratio: session.project.canvas.aspect.ratio, controls: CGSize(width: 92, height: 28))
        return ZStack(alignment: .topLeading) {
            Stage(session: session, editable: true, active: full == nil) { ui.panel = $0 }
                .overlay {
                    if let p = session.playback.problem { ProblemCard(reason: p) { session.playback.show(session.project, force: true) } }
                    else if full != nil { Text("Playing full screen").font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)) }
                }
                .overlay(alignment: .bottomTrailing) { if r.width > 70, r.height > 70 { mute } }
                .frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
            if area.width > 120, area.height > 120 {
                controls.padding(8).frame(width: area.width, height: area.height, alignment: .bottomTrailing)
            }
        }
    }

    private var mute: some View {
        Button { muted.toggle(); session.playback.player.isMuted = muted } label: {
            Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill").font(.system(size: 12)).foregroundStyle(.white)
                .frame(width: 30, height: 30).background(.black.opacity(0.55), in: .circle).contentShape(.circle)
        }
        .buttonStyle(.plain).padding(8)
        .help(muted ? "Turn preview sound on" : "Turn preview sound off (exports keep their sound)")
        .accessibilityLabel(muted ? "Turn preview sound on" : "Turn preview sound off")
    }

    private var controls: some View {
        HStack(spacing: 2) {
            Menu {
                Picker("Preview quality", selection: $prefs.quality) { ForEach(PreviewQuality.allCases, id: \.self) { Text($0.title) } }.pickerStyle(.inline)
            } label: {
                HStack(spacing: 4) { Text("\(String(prefs.quality.rawValue))p").monospacedDigit(); Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)) }
                    .font(.system(size: 11)).foregroundStyle(Theme.muted).padding(.leading, 8).frame(height: 26).contentShape(.rect)
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .help("Preview quality. Exports are not affected.").accessibilityLabel("Preview quality, \(prefs.quality.title)")
            IconButton("arrow.up.left.and.arrow.down.right", "Full screen (Esc to leave)", size: 26) {
                full = FullPreviewWindow(session, on: AppModel.shared.front?.window?.screen ?? .main) { full = nil }
                full?.makeKeyAndOrderFront(nil)
            }
        }
        .padding(1).background(Theme.panel, in: .rect(cornerRadius: 9)).overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line) }
    }
}

private struct EmptyPreview: View {
    let session: EditorSession
    var body: some View {
        let hasMedia = !session.project.assets.isEmpty
        VStack(spacing: 8) {
            Image(systemName: "film.stack").font(.system(size: 26, weight: .light)).foregroundStyle(Theme.muted)
            Text(hasMedia ? "Your timeline is empty" : "Add your first video").font(.system(size: 14, weight: .semibold))
            Text(hasMedia ? "Drag a clip from the library to the timeline." : "Drop files here, or pick them from your Mac.")
                .font(.system(size: 12)).foregroundStyle(Theme.muted)
            Button("Add media…") {
                let u = AppModel.shared.pickMedia()
                Task { await session.importMedia(u, place: true) }
            }
            .buttonStyle(PillStyle()).padding(.top, 6)
        }
        .multilineTextAlignment(.center).padding(12).frame(maxWidth: 280).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ProblemCard: View {
    var reason: String
    var retry: () -> Void
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 20)).foregroundStyle(.orange)
            Text("The preview can’t play").font(.system(size: 13, weight: .semibold))
            Text(reason).font(.system(size: 12)).opacity(0.75).textSelection(.enabled)
            Button("Try again", action: retry).buttonStyle(PillStyle()).padding(.top, 4)
        }
        .foregroundStyle(.white).multilineTextAlignment(.center).padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.8))
    }
}

// MARK: - Full screen

/// Covers the screen it opens on. Escape, or switching to another window, leaves it.
private final class FullPreviewWindow: NSWindow {
    private let session: EditorSession
    private var closed: (() -> Void)?

    init(_ s: EditorSession, on screen: NSScreen?, closed: @escaping () -> Void) {
        session = s; self.closed = closed
        super.init(contentRect: screen?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 720), styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = .mainMenu + 1
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        backgroundColor = .black
        appearance = NSAppearance(named: .darkAqua)
        title = "Full-screen preview"
        contentView = NSHostingView(rootView: FullPreview(session: s) { [weak self] in DispatchQueue.main.async { self?.close() } })
    }
    override var canBecomeKey: Bool { true }
    override func performClose(_ sender: Any?) { close() }
    override func close() {
        guard let done = closed else { return }
        closed = nil
        super.close()
        contentView = nil
        done()
    }
    override func resignKey() { super.resignKey(); DispatchQueue.main.async { [weak self] in self?.close() } }
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: close()
        case 49: session.playback.toggle()
        case 123: session.playback.step(frames: -1)
        case 124: session.playback.step(frames: 1)
        default: super.keyDown(with: e)
        }
    }
}

private struct FullPreview: View {
    let session: EditorSession
    let close: () -> Void
    @State private var moves = 0
    @State private var shown = true
    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            Stage(session: session, editable: false, active: true).aspectRatio(session.project.canvas.aspect.ratio, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 10) {
                IconButton(session.playback.isPlaying ? "pause.fill" : "play.fill", session.playback.isPlaying ? "Pause (Space)" : "Play (Space)", size: 32) { session.playback.toggle() }
                PlayheadClock(session: session)
                IconButton("arrow.down.right.and.arrow.up.left", "Leave full screen (Esc)", size: 32, action: close)
            }
            .padding(.horizontal, 8).padding(.vertical, 5).background(Theme.panel.opacity(0.9), in: .rect(cornerRadius: 12)).overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line) }
            .padding(.bottom, 28).opacity(shown ? 1 : 0).animation(.easeOut(duration: 0.2), value: shown)
        }
        .ignoresSafeArea().foregroundStyle(Theme.text)
        .onContinuousHover { if case .active = $0 { shown = true; moves += 1 } }
        .task(id: moves) {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { shown = false; NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }
}

// MARK: - The picture and what can be dragged on it

private struct Stage: NSViewRepresentable {
    let session: EditorSession
    var editable: Bool
    /// Only one view shows the player at a time, so frames are not drawn twice.
    var active: Bool
    var open: (Panel) -> Void = { _ in }
    func makeNSView(context: Context) -> StageView { StageView(session, editable: editable, open: open) }
    func updateNSView(_ v: StageView, context: Context) { v.active = active }
    static func dismantleNSView(_ v: StageView, coordinator: ()) { v.active = false }
}

private final class PlayerHost: NSView {
    let video = AVPlayerLayer()
    override func makeBackingLayer() -> CALayer { video }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
}

private final class StageOverlay: NSView {
    var outlines: [CGRect] = [] { didSet { if outlines != oldValue { needsDisplay = true } } }
    var guides: (x: CGFloat?, y: CGFloat?) = (nil, nil) { didSet { if guides != oldValue { needsDisplay = true } } }
    override var isFlipped: Bool { true }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    override func draw(_ dirty: NSRect) {
        let w = bounds.width, h = bounds.height
        for o in outlines {
            let r = CGRect(x: o.minX * w, y: o.minY * h, width: o.width * w, height: o.height * h).intersection(bounds).insetBy(dx: 0.75, dy: 0.75)
            guard !r.isEmpty else { continue }
            let p = NSBezierPath(roundedRect: r, xRadius: 2, yRadius: 2)
            // A dark edge under the line keeps it visible on bright footage.
            NSColor.black.withAlphaComponent(0.4).setStroke(); p.lineWidth = 3; p.stroke()
            Theme.nsAccent.setStroke(); p.lineWidth = 1.5; p.stroke()
        }
        Theme.nsAccent.setFill()
        if let x = guides.x { CGRect(x: x * w - 0.5, y: 0, width: 1, height: h).fill() }
        if let y = guides.y { CGRect(x: 0, y: y * h - 0.5, width: w, height: 1).fill() }
    }
}

/// Shows the player and moves text, captions and clips. It follows the playhead only while paused, so playback costs nothing here.
private final class StageView: NSView {
    private let s: EditorSession, editable: Bool, open: (Panel) -> Void
    private let host = PlayerHost(), overlay = StageOverlay()
    private var pressed: CGPoint?
    private var drag: (item: StageItem, centre: CGPoint)?
    /// What the project would look like if the mouse were released now. Only the player sees it, so a drag is one undo step.
    private var ghost: Project?

    var active = false { didSet { attach() } }

    init(_ s: EditorSession, editable: Bool, open: @escaping (Panel) -> Void) {
        self.s = s; self.editable = editable; self.open = open
        super.init(frame: .zero)
        host.wantsLayer = true
        host.video.backgroundColor = .black
        for v in [host, overlay] { v.autoresizingMask = [.width, .height]; addSubview(v) }
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel("Video preview"); setAccessibilityHelp("Plays or pauses the video")
        if editable { watch() }
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func accessibilityPerformPress() -> Bool { s.playback.toggle(); return true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); attach() }
    private func attach() {
        let p = active && window != nil ? s.playback.player : nil
        if host.video.player !== p { host.video.player = p }
    }

    // MARK: Following the model

    private func watch() {
        withObservationTracking {
            _ = s.project; _ = s.selection
            if !s.playback.isPlaying { _ = s.playback.time }
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { guard let self else { return }; self.refresh(); self.watch() } }
        }
    }
    private func items() -> [StageItem] {
        let p = ghost ?? s.project
        return PreviewMath.items(p, at: min(s.playback.time, max(.zero, p.duration - p.minimumClip)), canvas: bounds.size)
    }
    private func refresh() {
        // Escape clears the selection, which also abandons the drag.
        if let d = drag, !s.selection.contains(d.item.id) { endDrag(); s.playback.show(s.project) }
        overlay.outlines = s.playback.isPlaying || s.selection.isEmpty ? [] : items().filter { s.selection.contains($0.id) }.map(\.box)
        window?.invalidateCursorRects(for: self)
    }
    override func setFrameSize(_ n: NSSize) {
        super.setFrameSize(n)
        host.frame = bounds; overlay.frame = bounds
        if editable { refresh() }
    }
    override func resetCursorRects() {
        guard editable, !s.playback.isPlaying else { return }
        for i in items() where !i.isPicture || s.selection.contains(i.id) {
            addCursorRect(CGRect(x: i.box.minX * bounds.width, y: i.box.minY * bounds.height, width: i.box.width * bounds.width, height: i.box.height * bounds.height).intersection(bounds), cursor: .openHand)
        }
    }

    // MARK: Mouse

    private func unit(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x / max(bounds.width, 1), y: p.y / max(bounds.height, 1)) }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        pressed = convert(e.locationInWindow, from: nil)
    }

    override func mouseDragged(with e: NSEvent) {
        guard editable, let from = pressed else { return }
        let p = convert(e.locationInWindow, from: nil)
        if drag == nil {
            guard hypot(p.x - from.x, p.y - from.y) > 3 else { return }
            s.playback.pause()
            guard let i = PreviewMath.dragTarget(items(), at: unit(from), selection: s.selection) else { pressed = nil; return }
            if !s.selection.contains(i.id) { s.selection = [i.id] }
            drag = (i, i.centre)
        }
        guard let i = drag?.item else { return }
        NSCursor.closedHand.set()
        // Command turns snapping off for fine placement.
        let near: CGFloat = e.modifierFlags.contains(.command) ? -1 : 6
        let m = PreviewMath.moved(i, by: unit(CGPoint(x: p.x - from.x, y: p.y - from.y)), snap: unit(CGPoint(x: near, y: near)))
        drag = (i, m.centre)
        overlay.guides = (m.guideX, m.guideY)
        var g = s.project
        guard (try? PreviewMath.place(i, at: m.centre, in: &g)) != nil else { return }
        ghost = g
        s.playback.show(g)
        refresh()
    }

    override func mouseUp(with e: NSEvent) {
        defer { pressed = nil }
        if let d = drag {
            endDrag()
            let before = s.project
            s.attempt(d.item.moveName) { try PreviewMath.place(d.item, at: d.centre, in: &$0) }
            // Dropped where it started: nothing was committed, so put the real project back.
            if s.project == before { s.playback.show(before) }
            refresh()
        } else if editable, e.clickCount == 2, let i = PreviewMath.clickTarget(items(), at: unit(convert(e.locationInWindow, from: nil))) {
            // The first click may have started playback, if the words were already selected.
            s.playback.pause()
            s.selection = [i.id]; open(i.kind == .captions ? .captions : .adjust)
        } else if let p = pressed {
            if editable, !s.playback.isPlaying, let i = PreviewMath.clickTarget(items(), at: unit(p)), !s.selection.contains(i.id) { s.selection = [i.id] }
            else { s.playback.toggle() }
        }
    }

    private func endDrag() { drag = nil; ghost = nil; pressed = nil; overlay.guides = (nil, nil); NSCursor.arrow.set() }
}

/// Something visible at the playhead. Positions are fractions of the canvas from its top left, like the project's own.
struct StageItem {
    enum Kind { case text, captions, picture }
    var id: UUID
    var kind: Kind
    /// On the main track, where a click plays instead of selecting.
    var isMain = false
    var centre: CGPoint
    /// Where the guides are: the middle of the canvas, or of the box a clip is shown in.
    var home = CGPoint(x: 0.5, y: 0.5)
    var box: CGRect
    /// How far `centre` may go from `home`, so nothing can be lost off the edge.
    var reach = CGSize(width: 0.5, height: 0.5)
    var isPicture: Bool { kind == .picture }
    var moveName: String { switch kind { case .text: "Move text"; case .captions: "Move captions"; case .picture: "Move picture" } }
}

/// The arithmetic of the preview. It mirrors `Compositor.place` and `TextRenderer`, so change them together.
enum PreviewMath {
    /// Where the picture goes. The controls sit in the free space beside or under it, and get their own strip if there is none.
    static func picture(in area: CGSize, ratio: Double, margin: CGFloat = 12, controls: CGSize) -> CGRect {
        func fit(_ strip: CGFloat) -> CGSize {
            let w = max(area.width - 2 * margin, 1), h = max(area.height - 2 * margin - strip, 1)
            return w / h > ratio ? CGSize(width: h * ratio, height: h) : CGSize(width: w, height: w / ratio)
        }
        var s = fit(0), strip: CGFloat = 0
        if (area.width - s.width) / 2 < controls.width + 16, (area.height - s.height) / 2 < controls.height + 16 { strip = controls.height + 4; s = fit(strip) }
        return CGRect(x: ((area.width - s.width) / 2).rounded(), y: max(0, (area.height - strip - s.height) / 2).rounded(), width: s.width, height: s.height)
    }

    /// The whole picture of a clip before its box crops it, in the same units as `canvas`.
    static func placed(_ k: Look, source: CGSize, motion: Double = 1, canvas: CGSize) -> CGRect {
        let box = CGRect(x: k.frame.x * canvas.width, y: k.frame.y * canvas.height, width: k.frame.w * canvas.width, height: k.frame.h * canvas.height)
        guard source.width > 0, source.height > 0 else { return box }
        let sx = box.width / source.width, sy = box.height / source.height
        let s = (k.fit == .fill ? max(sx, sy) : min(sx, sy)) * max(k.zoom, 0.01) * motion
        let w = source.width * s, h = source.height * s
        return CGRect(x: box.midX + k.offsetX * canvas.width - w / 2, y: box.midY + k.offsetY * canvas.height - h / 2, width: w, height: h)
    }

    static func motion(_ c: Clip, at t: MediaTime) -> Double {
        let p = min(max(c.duration.ticks > 0 ? (t - c.start).seconds / c.duration.seconds : 0, 0), 1)
        return switch c.look.motion {
        case .none: 1
        case .zoomIn: 1 + 0.12 * p
        case .zoomOut: 1.12 - 0.12 * p
        case .punchIn: 1 + 0.15 * min(1, (t - c.start).seconds / 0.18)
        }
    }

    static func textSize(_ s: String, font: String, percent: Double, widest: Double, boxed: Bool, canvas: CGSize) -> CGSize {
        let px = percent / 100 * min(canvas.width, canvas.height)
        guard px >= 1, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .zero }
        let para = NSMutableParagraphStyle()
        para.lineHeightMultiple = 0.95
        let r = NSAttributedString(string: s, attributes: [.font: NSFont(name: font, size: px) ?? .boldSystemFont(ofSize: px), .paragraphStyle: para])
            .boundingRect(with: NSSize(width: widest * canvas.width, height: 1e5), options: [.usesLineFragmentOrigin, .usesFontLeading])
        let dx = px * (boxed ? 0.336 : 0.15), dy = px * (boxed ? 0.147 : 0)
        return CGSize(width: min(r.width, widest * canvas.width) + 2 * dx, height: r.height + 2 * dy)
    }

    /// Everything drawn at `t`, front first.
    static func items(_ p: Project, at t: MediaTime, canvas: CGSize) -> [StageItem] {
        guard canvas.width > 1, canvas.height > 1 else { return [] }
        func unit(_ r: CGRect) -> CGRect { CGRect(x: r.minX / canvas.width, y: r.minY / canvas.height, width: r.width / canvas.width, height: r.height / canvas.height) }
        func words(_ c: CGPoint, _ size: CGSize) -> CGRect { unit(CGRect(x: c.x * canvas.width - size.width / 2, y: c.y * canvas.height - size.height / 2, width: size.width, height: size.height)) }
        let main = p.mainTrackIndex
        return p.tracks.indices.reversed().compactMap { i -> StageItem? in
            let track = p.tracks[i]
            guard track.kind != .audio, !track.isHidden, let c = track.clips.first(where: { $0.span.contains(t) }) else { return nil }
            switch c.content {
            case .text(let x):
                let size = textSize(x.uppercase ? x.string.uppercased() : x.string, font: x.font, percent: x.size, widest: 0.9, boxed: x.background != nil, canvas: canvas)
                let at = CGPoint(x: x.x, y: x.y)
                return size == .zero ? nil : StageItem(id: c.id, kind: .text, centre: at, box: words(at, size))
            case .caption(let w):
                let y = p.captionStyle, now = t - c.start
                guard let active = w.last(where: { $0.start <= now }) ?? w.first else { return nil }
                var string = y.singleWord ? active.text.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:")) : w.map(\.text).joined(separator: " ")
                if y.uppercase { string = string.uppercased() }
                let size = textSize(string, font: y.font, percent: y.size, widest: 0.86, boxed: y.background != nil, canvas: canvas)
                let at = CGPoint(x: 0.5, y: y.y)
                return size == .zero ? nil : StageItem(id: c.id, kind: .captions, centre: at, box: words(at, size))
            case .media(let id, _):
                let k = c.look, a = p.asset(id)
                let frame = CGRect(x: k.frame.x, y: k.frame.y, width: k.frame.w, height: k.frame.h)
                let whole = unit(placed(k, source: CGSize(width: a?.width ?? 0, height: a?.height ?? 0), motion: motion(c, at: t), canvas: canvas))
                // A turned picture has no upright outline, so its box stands in.
                let seen = k.rotation == 0 ? whole.intersection(frame) : frame
                return StageItem(id: c.id, kind: .picture, isMain: i == main, centre: CGPoint(x: frame.midX + k.offsetX, y: frame.midY + k.offsetY),
                                 home: CGPoint(x: frame.midX, y: frame.midY), box: seen.isEmpty ? frame : seen,
                                 reach: CGSize(width: (whole.width + frame.width) * 0.45, height: (whole.height + frame.height) * 0.45))
            }
        }
    }

    /// Words under the pointer come first, because a full-frame clip is under every point. Otherwise the selection moves.
    static func dragTarget(_ items: [StageItem], at p: CGPoint, selection: Set<UUID>) -> StageItem? {
        let over = items.filter { !$0.isPicture && $0.box.contains(p) }
        return over.first { selection.contains($0.id) } ?? over.first ?? items.first { selection.contains($0.id) }
    }
    static func clickTarget(_ items: [StageItem], at p: CGPoint) -> StageItem? { items.first { !$0.isMain && $0.box.contains(p) } }

    /// The new centre after dragging by `d`. Offsets are fractions of the whole canvas whatever the clip's box, zoom, fit or
    /// rotation, so the picture always stays under the pointer.
    static func moved(_ i: StageItem, by d: CGPoint, snap: CGPoint) -> (centre: CGPoint, guideX: CGFloat?, guideY: CGFloat?) {
        func axis(_ from: CGFloat, _ d: CGFloat, _ home: CGFloat, _ reach: CGFloat, _ snap: CGFloat) -> (CGFloat, CGFloat?) {
            // Something already further out may stay there, but goes no further.
            let far = max(reach, abs(from - home)), v = min(max(from + d, home - far), home + far)
            return abs(v - home) <= snap ? (home, home) : (v, nil)
        }
        let x = i.kind == .captions ? (i.centre.x, nil) : axis(i.centre.x, d.x, i.home.x, i.reach.width, snap.x)
        let y = axis(i.centre.y, d.y, i.home.y, i.reach.height, snap.y)
        return (CGPoint(x: x.0, y: y.0), x.1, y.1)
    }

    static func place(_ i: StageItem, at c: CGPoint, in p: inout Project) throws {
        guard c != i.centre else { return }
        switch i.kind {
        case .captions: p.captionStyle.y = c.y
        case .text: try p.update([i.id]) { if case .text(var x) = $0.content { x.x = c.x; x.y = c.y; $0.content = .text(x) } }
        case .picture: try p.update([i.id]) { $0.look.offsetX = c.x - i.home.x; $0.look.offsetY = c.y - i.home.y }
        }
    }
}
