import AppKit
import EditorCore
import EditorEngine
import Observation
import SwiftUI

struct TimelineView: NSViewRepresentable {
    let session: EditorSession
    let ui: EditorUI
    func makeNSView(context: Context) -> TimelineCanvas { TimelineCanvas(session, ui) }
    func updateNSView(_ v: TimelineCanvas, context: Context) {}
}

/// The whole timeline in one view. Only visible clips are drawn, and the playhead is a separate layer,
/// so playback moves a layer instead of redrawing.
final class TimelineCanvas: NSView {
    private let s: EditorSession, ui: EditorUI
    private let header: CGFloat = 148, ruler: CGFloat = 26
    private var scroll = CGPoint.zero
    private var zoom: Double
    private var levels: [UUID: AudioLevels] = [:]
    private var loading = Set<UUID>()
    private let playhead = CALayer(), knob = CALayer()

    private enum Drag {
        case scrub, marquee(from: CGPoint, base: Set<UUID>)
        case trim(UUID, Edge), move(Set<UUID>, grabbed: UUID, from: CGPoint)
    }
    private var drag: Drag?
    private var moved = false
    /// What the project would look like if the mouse were released now.
    private var ghost: Project?
    private var commit: ((inout Project) throws -> Void)?
    private var snapLine: MediaTime?
    private var marquee: CGRect?
    private var dropTime: MediaTime?

    private var project: Project { ghost ?? s.project }
    private var actions: Actions { Actions(s: s, ui: ui) }

    init(_ s: EditorSession, _ ui: EditorUI) {
        self.s = s; self.ui = ui; zoom = ui.pointsPerSecond
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
        playhead.addSublayer(knob)
        knob.cornerRadius = 5.5
        registerForDraggedTypes([.fileURL, .string])
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: ThumbnailStore.didUpdate, object: nil)
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel("Timeline")
        watchDocument(); watchTime()
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func redraw() { needsDisplay = true }

    // MARK: Following the model

    private func watchDocument() {
        withObservationTracking {
            _ = s.project; _ = s.selection; _ = ui.pointsPerSecond; _ = ui.fitRequested
        } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { guard let self else { return }; self.documentChanged(); self.watchDocument() } }
        }
    }
    private func watchTime() {
        withObservationTracking { _ = s.playback.time } onChange: { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { guard let self else { return }; self.timeChanged(); self.watchTime() } }
        }
    }
    private func documentChanged() {
        fitIfNeeded()
        if ui.pointsPerSecond != zoom {
            let px = x(s.playhead)
            setZoom(ui.pointsPerSecond, anchor: px >= header && px <= bounds.width ? px : (header + bounds.width) / 2)
        }
        clampScroll(); placePlayhead(); needsDisplay = true
    }
    private func timeChanged() {
        if s.playback.isPlaying, drag == nil {
            let px = x(s.playhead)
            if px > bounds.width - 40 || px < header { scroll.x += px - header - 40; clampScroll(); needsDisplay = true }
        }
        placePlayhead()
    }
    private func fitIfNeeded() {
        guard ui.fitRequested, bounds.width > header + 100, s.project.duration > .zero else { return }
        ui.fitRequested = false
        scroll.x = 0
        zoom = min(200, max(0.5, Double(bounds.width - header - 60) / s.project.duration.seconds))
        ui.pointsPerSecond = zoom
    }
    override func setFrameSize(_ n: NSSize) { super.setFrameSize(n); fitIfNeeded(); clampScroll(); placePlayhead(); needsDisplay = true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true; placePlayhead() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if playhead.superlayer == nil { layer?.addSublayer(playhead) }; placePlayhead() }

    // MARK: Geometry

    private func x(_ t: MediaTime) -> CGFloat { header + CGFloat(t.seconds * zoom) - scroll.x }
    private func time(_ x: CGFloat) -> MediaTime { MediaTime(seconds: max(0, Double(x - header + scroll.x) / zoom)).snapped(toFPS: s.project.canvas.fps) }

    private func height(_ k: Track.Kind) -> CGFloat { switch k { case .video: 56; case .audio: 42; case .text: 26; case .caption: 26 } }

    /// Top layer first, sound at the bottom.
    private func rows(_ p: Project) -> [(track: Int, y: CGFloat, h: CGFloat)] {
        let order = p.tracks.indices.filter { p.tracks[$0].kind != .audio }.reversed() + p.tracks.indices.filter { p.tracks[$0].kind == .audio }
        var y = ruler + 8 - scroll.y
        return order.map { i in let h = height(p.tracks[i].kind); defer { y += h + 5 }; return (i, y, h) }
    }
    private func clampScroll() {
        let w = CGFloat(s.project.duration.seconds * zoom) + 300, h = rows(s.project).reduce(0) { $0 + $1.h + 5 } + 40
        scroll.x = min(max(0, scroll.x), max(0, w - (bounds.width - header)))
        scroll.y = min(max(0, scroll.y), max(0, h - (bounds.height - ruler)))
    }
    private func setZoom(_ z: Double, anchor: CGFloat) {
        let new = min(400, max(0.5, z)), t = Double(anchor - header + scroll.x) / zoom
        zoom = new
        scroll.x = CGFloat(t * new) - (anchor - header)
        if ui.pointsPerSecond != new { ui.pointsPerSecond = new }
        clampScroll(); placePlayhead(); needsDisplay = true
    }
    private func rect(_ c: Clip, _ y: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x(c.start), y: y, width: max(2, CGFloat(c.duration.seconds * zoom) - 1), height: h) }

    private func hit(_ p: CGPoint) -> (track: Int, clip: Clip, rect: CGRect)? {
        guard p.x >= header, p.y >= ruler else { return nil }
        for r in rows(s.project) where p.y >= r.y && p.y < r.y + r.h {
            if let c = s.project.tracks[r.track].clips.first(where: { rect($0, r.y, r.h).insetBy(dx: -1, dy: 0).contains(p) }) { return (r.track, c, rect(c, r.y, r.h)) }
        }
        return nil
    }
    private func edge(_ p: CGPoint, _ r: CGRect) -> Edge? {
        let zone = min(8, r.width / 4)
        return p.x < r.minX + zone ? .start : p.x > r.maxX - zone ? .end : nil
    }

    private func placePlayhead() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let px = x(s.playhead)
        playhead.isHidden = px < header - 0.5 || px > bounds.width
        playhead.frame = CGRect(x: px - 0.75, y: ruler - 12, width: 1.5, height: max(0, bounds.height - ruler + 12))
        knob.frame = CGRect(x: -4.75, y: -1, width: 11, height: 11)
        effectiveAppearance.performAsCurrentDrawingAppearance { playhead.backgroundColor = Theme.nsText.cgColor; knob.backgroundColor = Theme.nsText.cgColor }
        CATransaction.commit()
    }

    // MARK: Drawing

    override func draw(_ dirty: NSRect) {
        let p = project
        Theme.nsPanel.setFill(); bounds.fill()
        NSGraphicsContext.saveGraphicsState()
        CGRect(x: header, y: ruler, width: bounds.width - header, height: bounds.height - ruler).clip()
        let list = rows(p)
        for r in list {
            let t = p.tracks[r.track]
            Theme.nsWindow.withAlphaComponent(0.45).setFill()
            CGRect(x: header, y: r.y, width: bounds.width - header, height: r.h).fill(using: .sourceOver)
            for c in t.clips {
                let b = rect(c, r.y, r.h)
                if b.maxX < header { continue }
                if b.minX > bounds.width { break }
                draw(c, t, b, p)
            }
        }
        for m in p.markers { Theme.nsAccent.withAlphaComponent(0.5).setFill(); CGRect(x: x(m.time) - 0.5, y: ruler, width: 1, height: bounds.height).fill() }
        if let l = snapLine ?? dropTime { NSColor.systemYellow.setFill(); CGRect(x: x(l) - 0.5, y: ruler, width: 1, height: bounds.height).fill() }
        if let m = marquee { Theme.nsAccent.withAlphaComponent(0.15).setFill(); m.fill(using: .sourceOver); Theme.nsAccent.setStroke(); NSBezierPath(rect: m).stroke() }
        NSGraphicsContext.restoreGraphicsState()
        drawRuler(p)
        drawHeaders(p, list)
        if s.project.duration == .zero {
            text("Drop video, sound or pictures here", CGRect(x: header, y: bounds.midY - 8, width: bounds.width - header, height: 18), 13, Theme.nsMuted, center: true)
        }
    }

    private func draw(_ c: Clip, _ t: Track, _ r: CGRect, _ p: Project) {
        let selected = s.selection.contains(c.id)
        let dim: CGFloat = t.isHidden || (t.kind == .audio && t.isMuted) ? 0.35 : 1
        let shape = NSBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), xRadius: min(6, r.width / 3), yRadius: min(6, r.width / 3))
        let fill = switch t.kind { case .video: Theme.nsVideo; case .audio: Theme.nsAudio; case .text: Theme.nsText2; case .caption: Theme.nsCaption }
        fill.withAlphaComponent(dim).setFill(); shape.fill()
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        let seen = r.intersection(CGRect(x: header, y: 0, width: bounds.width - header, height: bounds.height))
        if let a = c.assetID.flatMap({ p.asset($0) }) {
            if t.kind == .video { filmstrip(c, a, CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height), seen, dim) }
            if a.hasAudio, c.volume > 0, r.width > 6 {
                let h: CGFloat = t.kind == .video ? 16 : r.height - 16
                waveform(c, a, CGRect(x: r.minX, y: r.maxY - h, width: r.width, height: h), seen, t.kind == .video ? NSColor.white.withAlphaComponent(t.isMuted ? 0.25 : 0.75) : Theme.nsText.withAlphaComponent(0.6 * dim))
            }
            if r.width > 34 {
                let label = c.speed == 1 ? a.name : "\(a.name)  \(c.speed.formatted(.number.precision(.fractionLength(0...2))))×"
                // Names sit on footage in both themes, so they carry their own backing there.
                if t.kind == .video {
                    let w = min(size(label, 10) + 10, r.width - 4)
                    NSColor.black.withAlphaComponent(0.55).setFill()
                    NSBezierPath(roundedRect: CGRect(x: max(r.minX, header) + 2, y: r.minY + 2, width: w, height: 15), xRadius: 4, yRadius: 4).fill()
                    text(label, CGRect(x: max(r.minX, header) + 7, y: r.minY + 3, width: w - 8, height: 13), 10, .white)
                } else { text(label, CGRect(x: max(r.minX, header) + 6, y: r.minY + 2, width: r.width - 10, height: 13), 10, Theme.nsText) }
            }
        } else if r.width > 14 {
            let string = c.text?.string.replacingOccurrences(of: "\n", with: " ") ?? c.captionWords?.map(\.text).joined(separator: " ") ?? "Missing file"
            text(string, CGRect(x: r.minX + 6, y: r.midY - 7, width: r.width - 10, height: 14), 11, Theme.nsText)
        }
        if c.transition != nil, let d = c.transition?.duration {
            NSColor.white.withAlphaComponent(0.25).setFill()
            CGRect(x: r.minX, y: r.minY, width: min(r.width, CGFloat(d.seconds * zoom)), height: r.height).fill(using: .sourceOver)
        }
        NSGraphicsContext.restoreGraphicsState()
        (selected ? Theme.nsText : t.kind == .video ? Theme.nsVideoLine.withAlphaComponent(0.7 * dim) : NSColor.clear).setStroke()
        shape.lineWidth = selected ? 2 : 1
        shape.stroke()
    }

    private func filmstrip(_ c: Clip, _ a: MediaAsset, _ r: CGRect, _ seen: CGRect, _ dim: CGFloat) {
        guard let g = NSGraphicsContext.current?.cgContext, r.width > 8 else { return }
        let ratio = a.width > 0 && a.height > 0 ? CGFloat(a.width) / CGFloat(a.height) : 16 / 9
        let w = max(24, min(110, r.height * ratio))
        var i = max(0, ((seen.minX - r.minX) / w).rounded(.down))
        while r.minX + i * w < seen.maxX {
            let tile = CGRect(x: r.minX + i * w, y: r.minY, width: w, height: r.height)
            let at = c.sourceStart.seconds + Double(i * w) / zoom * c.speed
            if let image = ThumbnailStore.shared.image(a, second: at) {
                let k = max(tile.width / CGFloat(image.width), tile.height / CGFloat(image.height))
                let iw = CGFloat(image.width) * k, ih = CGFloat(image.height) * k
                g.saveGState()
                g.clip(to: tile); g.setAlpha(0.9 * dim)
                g.translateBy(x: 0, y: tile.midY * 2); g.scaleBy(x: 1, y: -1)
                g.draw(image, in: CGRect(x: tile.midX - iw / 2, y: tile.midY - ih / 2, width: iw, height: ih))
                g.restoreGState()
            }
            i += 1
        }
    }

    private func waveform(_ c: Clip, _ a: MediaAsset, _ r: CGRect, _ seen: CGRect, _ color: NSColor) {
        guard let l = levels[a.id] else { loadLevels(a); return }
        let path = CGMutablePath(), step: CGFloat = 3
        var px = r.minX + ((max(seen.minX, r.minX) - r.minX) / step).rounded(.down) * step
        let perPoint = c.speed / zoom * l.rate, from = c.sourceStart.seconds * l.rate
        while px < min(seen.maxX, r.maxX) {
            let i = Int(from + Double(px - r.minX) * perPoint), j = max(i + 1, Int(from + Double(px - r.minX + step) * perPoint))
            var peak: Float = 0
            if i < l.peaks.count { for k in i..<min(j, l.peaks.count) { peak = max(peak, l.peaks[k]) } }
            let h = max(1, r.height * CGFloat(min(1, Double(peak) * c.volume)).squareRoot())
            path.addRect(CGRect(x: px, y: r.maxY - h, width: 2, height: h))
            px += step
        }
        guard let g = NSGraphicsContext.current?.cgContext else { return }
        g.addPath(path); g.setFillColor(color.cgColor); g.fillPath()
    }
    private func loadLevels(_ a: MediaAsset) {
        guard loading.insert(a.id).inserted else { return }
        Task { [weak self] in
            guard let l = try? await LevelStore.shared.levels(for: a) else { return }
            self?.levels[a.id] = l; self?.needsDisplay = true
        }
    }

    private func drawRuler(_ p: Project) {
        Theme.nsPanel.setFill(); CGRect(x: 0, y: 0, width: bounds.width, height: ruler).fill()
        let steps: [Double] = [0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800, 3600]
        let step = steps.first { $0 * zoom >= 64 } ?? 7200
        var i = (Double(scroll.x) / zoom / step).rounded(.down)
        while true {
            let t = i * step, px = header + CGFloat(t * zoom) - scroll.x
            if px > bounds.width { break }
            if px >= header - 1 {
                let label = t >= 60 ? MediaTime(seconds: t).clock : step < 1 ? String(format: "%.2gs", t) : "\(Int(t))s"
                text(label, CGRect(x: px + 3, y: 6, width: 60, height: 13), 10, Theme.nsMuted)
            }
            for k in 0..<5 {
                let sx = px + CGFloat(Double(k) * step / 5 * zoom)
                if sx >= header { Theme.nsLine.setFill(); CGRect(x: sx, y: ruler - (k == 0 ? 8 : 4), width: 1, height: k == 0 ? 8 : 4).fill() }
            }
            i += 1
        }
        for m in p.markers where x(m.time) >= header {
            Theme.nsAccent.setFill()
            NSBezierPath(roundedRect: CGRect(x: x(m.time) - 4, y: ruler - 11, width: 8, height: 10), xRadius: 2, yRadius: 2).fill()
        }
    }

    private func drawHeaders(_ p: Project, _ list: [(track: Int, y: CGFloat, h: CGFloat)]) {
        Theme.nsPanel.setFill(); CGRect(x: 0, y: ruler, width: header, height: bounds.height).fill()
        for r in list where r.y + r.h > ruler {
            let t = p.tracks[r.track]
            let icon = switch t.kind { case .video: "video"; case .audio: "music.note"; case .text: "textformat"; case .caption: "captions.bubble" }
            symbol(icon, CGPoint(x: 18, y: r.y + r.h / 2), Theme.nsMuted)
            text(t.name, CGRect(x: 32, y: r.y + r.h / 2 - 8, width: header - 86, height: 15), 12, Theme.nsText)
            for b in buttons(t, r.y, r.h) { symbol(b.icon, CGPoint(x: b.rect.midX, y: b.rect.midY), b.on ? Theme.nsMuted : Theme.nsAccent) }
        }
        Theme.nsPanel.setFill(); CGRect(x: 0, y: 0, width: header, height: ruler).fill()
        for b in addButtons {
            Theme.nsRaised.setFill(); NSBezierPath(roundedRect: b.rect, xRadius: 6, yRadius: 6).fill()
            text(b.title, b.rect.insetBy(dx: 2, dy: 3), 11, Theme.nsText, center: true)
        }
        Theme.nsLine.setFill(); CGRect(x: header - 1, y: 0, width: 1, height: bounds.height).fill()
    }
    /// Always visible above the track names.
    private let addButtons: [(title: String, kind: Track.Kind, rect: CGRect)] = [
        ("+ Video", .video, CGRect(x: 10, y: 3, width: 62, height: 20)), ("+ Audio", .audio, CGRect(x: 77, y: 3, width: 62, height: 20)),
    ]
    private func buttons(_ t: Track, _ y: CGFloat, _ h: CGFloat) -> [(icon: String, on: Bool, rect: CGRect, eye: Bool)] {
        var out: [(icon: String, on: Bool, rect: CGRect, eye: Bool)] = []
        if t.kind != .audio { out.append((t.isHidden ? "eye.slash" : "eye", !t.isHidden, CGRect(x: header - 26, y: y + h / 2 - 11, width: 22, height: 22), true)) }
        if t.kind == .audio || t.kind == .video {
            out.append((t.isMuted ? "speaker.slash" : "speaker.wave.2", !t.isMuted, CGRect(x: header - (t.kind == .audio ? 26 : 48), y: y + h / 2 - 11, width: 22, height: 22), false))
        }
        return out
    }

    private func attributes(_ size: CGFloat, _ color: NSColor, _ center: Bool = false) -> [NSAttributedString.Key: Any] {
        let s = NSMutableParagraphStyle(); s.lineBreakMode = .byTruncatingTail; s.alignment = center ? .center : .natural
        return [.font: NSFont.systemFont(ofSize: size), .foregroundColor: color, .paragraphStyle: s]
    }
    private func text(_ s: String, _ r: CGRect, _ size: CGFloat, _ color: NSColor, center: Bool = false) { if r.width > 4 { (s as NSString).draw(with: r, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes(size, color, center)) } }
    private func size(_ s: String, _ f: CGFloat) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: f)]).width) }
    private func symbol(_ name: String, _ c: CGPoint, _ color: NSColor) {
        guard let i = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 11.5, weight: .regular).applying(.init(paletteColors: [color]))) else { return }
        i.draw(in: CGRect(x: c.x - i.size.width / 2, y: c.y - i.size.height / 2, width: i.size.width, height: i.size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    // MARK: Mouse

    /// The nearest cut, marker, playhead or start within reach, if snapping is on.
    private func snap(_ t: MediaTime, ignoring: Set<UUID>, playhead: Bool = true) -> MediaTime? {
        guard ui.snapping != NSEvent.modifierFlags.contains(.command) else { return nil }
        let p = s.project
        var points = p.tracks.filter { $0.kind != .caption }.flatMap { $0.clips.filter { !ignoring.contains($0.id) }.flatMap { [$0.start, $0.end] } } + p.markers.map(\.time) + [.zero]
        if playhead { points.append(s.playhead) }
        guard let best = points.min(by: { abs($0.ticks - t.ticks) < abs($1.ticks - t.ticks) }) else { return nil }
        return abs(best.seconds - t.seconds) * zoom < 8 ? best : nil
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        let p = convert(e.locationInWindow, from: nil)
        moved = false
        if p.x < header { clickHeader(p); return }
        if p.y < ruler {
            s.playback.pause(); drag = .scrub
            s.playback.seek(s.project.markers.first { abs(x($0.time) - p.x) < 6 }?.time ?? time(p.x))
            return
        }
        let add = e.modifierFlags.contains(.shift) || e.modifierFlags.contains(.command)
        guard let h = hit(p) else {
            if !add { s.selection = [] }
            drag = .marquee(from: p, base: s.selection)
            return
        }
        if add { if s.selection.contains(h.clip.id) { s.selection.remove(h.clip.id) } else { s.selection.insert(h.clip.id) }; return }
        if !s.selection.contains(h.clip.id) { s.selection = [h.clip.id] }
        if e.clickCount == 2 { ui.panel = h.clip.captionWords != nil ? .captions : .adjust; return }
        if let edge = edge(p, h.rect) { drag = .trim(h.clip.id, edge) } else { drag = .move(s.selection, grabbed: h.clip.id, from: p) }
    }

    private func clickHeader(_ p: CGPoint) {
        if p.y < ruler {
            guard let b = addButtons.first(where: { $0.rect.contains(p) }) else { return }
            actions.addTrack(b.kind)
            if b.kind == .audio { scroll.y = .greatestFiniteMagnitude } else { scroll.y = 0 }
            clampScroll()
            return
        }
        for r in rows(s.project) where p.y >= max(r.y, ruler) && p.y < r.y + r.h {
            let t = s.project.tracks[r.track]
            for b in buttons(t, r.y, r.h) where b.rect.insetBy(dx: -2, dy: -4).contains(p) {
                s.attempt(b.eye ? "Show or hide track" : "Mute track") { p in
                    guard let i = p.tracks.firstIndex(where: { $0.id == t.id }) else { return }
                    if b.eye { p.tracks[i].isHidden.toggle() } else { p.tracks[i].isMuted.toggle() }
                }
                return
            }
            s.selection = Set(t.clips.map(\.id))
        }
    }

    override func mouseDragged(with e: NSEvent) {
        guard let drag else { return }
        let p = convert(e.locationInWindow, from: nil)
        if p.x > bounds.width - 20 { scroll.x += 12 } else if p.x < header + 10, scroll.x > 0 { scroll.x -= 12 }
        clampScroll()
        switch drag {
        case .scrub: s.playback.seek(time(p.x)); needsDisplay = true; return
        case .marquee(let from, let base):
            if !moved, hypot(p.x - from.x, p.y - from.y) < 3 { return }
            moved = true
            let m = CGRect(x: min(p.x, from.x), y: min(p.y, from.y), width: abs(p.x - from.x), height: abs(p.y - from.y))
            marquee = m
            s.selection = base.union(rows(s.project).flatMap { r in s.project.tracks[r.track].clips.filter { rect($0, r.y, r.h).intersects(m) }.map(\.id) })
        case .trim(let id, let edge):
            moved = true
            let hit = snap(time(p.x), ignoring: [id]); snapLine = hit
            let t = hit ?? time(p.x)
            propose { try $0.trim(id, edge: edge, to: t) }
        case .move(let ids, let grabbed, let from):
            if !moved, hypot(p.x - from.x, p.y - from.y) < 3 { return }
            moved = true
            guard let c = s.project.clip(grabbed) else { return }
            var d = MediaTime(seconds: Double(p.x - from.x) / zoom).snapped(toFPS: s.project.canvas.fps)
            if p.x < from.x { d = .zero - MediaTime(seconds: Double(from.x - p.x) / zoom).snapped(toFPS: s.project.canvas.fps) }
            snapLine = nil
            let all = s.project.linked(ids)
            if let a = snap(c.start + d, ignoring: all) { d = a - c.start; snapLine = a } else if let b = snap(c.end + d, ignoring: all) { d = b - c.end; snapLine = b }
            let list = rows(s.project), own = s.project.location(of: grabbed)?.track
            let over = list.first { p.y >= $0.y && p.y < $0.y + $0.h + 5 }?.track
            // Dragging a picture above the top video row makes a new layer.
            let top = list.first { s.project.tracks[$0.track].kind == .video }
            let lift = ids.count == 1 && own.map { s.project.tracks[$0].kind == .video } == true && top.map { p.y < $0.y - 4 } == true
            propose { q in
                try q.move(ids, by: d, toTrack: lift ? q.addTrack(.video) : over)
            }
        }
        needsDisplay = true
    }
    private func propose(_ change: @escaping (inout Project) throws -> Void) {
        var p = s.project
        do { try change(&p); ghost = p; commit = change } catch { ghost = nil; commit = nil }
    }

    override func mouseUp(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if case .marquee = drag, !moved { s.playback.pause(); s.playback.seek(time(p.x)) }
        if case .move(let ids, let grabbed, _) = drag, !moved, ids.count > 1 { s.selection = [grabbed] }
        var name = "Move"
        if case .trim = drag { name = "Trim" }
        if moved, let commit { s.attempt(name) { try commit(&$0); $0.dropEmptyTracks() } }
        drag = nil; ghost = nil; commit = nil; snapLine = nil; marquee = nil
        clampScroll(); placePlayhead(); needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect, .cursorUpdate], owner: self))
    }
    override func cursorUpdate(with e: NSEvent) { mouseMoved(with: e) }
    override func mouseMoved(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let h = hit(p), edge(p, h.rect) != nil { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
    }

    override func scrollWheel(with e: NSEvent) {
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.option) {
            setZoom(zoom * exp(Double(e.scrollingDeltaY) * (e.hasPreciseScrollingDeltas ? 0.01 : 0.1)), anchor: max(header, convert(e.locationInWindow, from: nil).x))
            return
        }
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 12
        // A plain mouse wheel scrolls through time when there is nothing to scroll vertically.
        let tall = rows(s.project).reduce(0) { $0 + $1.h + 5 } + 40 > bounds.height - ruler
        if e.scrollingDeltaX == 0, !e.hasPreciseScrollingDeltas, !tall { scroll.x -= e.scrollingDeltaY * k } else { scroll.x -= e.scrollingDeltaX * k; scroll.y -= e.scrollingDeltaY * k }
        clampScroll(); placePlayhead(); needsDisplay = true
    }
    override func magnify(with e: NSEvent) { setZoom(zoom * (1 + Double(e.magnification)), anchor: max(header, convert(e.locationInWindow, from: nil).x)) }

    // MARK: Context menu

    override func menu(for e: NSEvent) -> NSMenu? {
        let p = convert(e.locationInWindow, from: nil), m = NSMenu(), a = actions
        func add(_ title: String, _ run: @escaping () -> Void) { m.addItem(ClosureItem(title, run)) }
        if p.x < header {
            if p.y >= ruler, let r = rows(s.project).first(where: { p.y >= $0.y && p.y < $0.y + $0.h }) {
                let t = s.project.tracks[r.track]
                add("Rename Track…") { a.renameTrack(t.id) }
                add(t.clips.isEmpty ? "Delete Track" : "Delete Track and Its Clips") { a.deleteTrack(t.id) }
                m.addItem(.separator())
            }
            add("Add Video Track") { a.addTrack(.video) }; add("Add Audio Track") { a.addTrack(.audio) }; add("Add Text Track") { a.addTrack(.text) }
            return m
        }
        if p.y < ruler, let k = s.project.markers.first(where: { abs(x($0.time) - p.x) < 6 }) {
            add("Remove Marker") { [s] in s.attempt("Remove marker") { $0.markers.removeAll { $0.id == k.id } } }
            return m
        }
        guard let h = hit(p) else {
            if a.canPaste { add("Paste at Playhead") { a.paste() } }
            add("Zoom to Fit") { [ui] in ui.fitRequested = true }
            return m
        }
        if !s.selection.contains(h.clip.id) { s.selection = [h.clip.id] }
        add("Split at Playhead") { a.split() }
        add("Cut") { a.cut() }; add("Copy") { a.copy() }; add("Duplicate") { a.duplicate() }
        m.addItem(.separator())
        if h.clip.assetID != nil {
            let speeds = NSMenu()
            for v in [0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 4] { let i = ClosureItem("\(v.formatted())×") { a.speed(v) }; i.state = h.clip.speed == v ? .on : .off; speeds.addItem(i) }
            let i = NSMenuItem(title: "Speed", action: nil, keyEquivalent: ""); i.submenu = speeds; m.addItem(i)
        }
        if a.isLinked { add("Unlink Audio") { a.toggleLink() } } else if a.canDetach { add("Detach Audio") { a.toggleLink() } }
        if s.project.tracks[h.track].kind == .video { add("Freeze Frame at Playhead") { a.freeze() } }
        m.addItem(.separator())
        add("Delete") { [s] in s.attempt("Delete") { try $0.delete(s.selection, ripple: false) } }
        add("Delete and Close Gap") { [s] in s.attempt("Delete") { try $0.delete(s.selection, ripple: true) } }
        return m
    }

    // MARK: Drops from Finder and the library

    override func draggingEntered(_ i: NSDraggingInfo) -> NSDragOperation { draggingUpdated(i) }
    override func draggingUpdated(_ i: NSDraggingInfo) -> NSDragOperation {
        let t = time(convert(i.draggingLocation, from: nil).x)
        dropTime = snap(t, ignoring: []) ?? t; needsDisplay = true
        return .copy
    }
    override func draggingExited(_ i: NSDraggingInfo?) { dropTime = nil; needsDisplay = true }
    override func performDragOperation(_ i: NSDraggingInfo) -> Bool {
        let p = convert(i.draggingLocation, from: nil), at = dropTime ?? time(p.x)
        dropTime = nil; needsDisplay = true
        let row = rows(s.project).first { p.y >= $0.y && p.y < $0.y + $0.h }?.track
        func track(_ a: MediaAsset) -> Int? { row.flatMap { s.project.tracks[$0].kind == (a.kind == .audio ? .audio : .video) ? $0 : nil } }
        let b = i.draggingPasteboard
        if let string = b.string(forType: .string), string.hasPrefix("asset:"), let id = UUID(uuidString: String(string.dropFirst(6))), let a = s.project.asset(id) {
            actions.place(a, at: at, track: track(a)); return true
        }
        guard let urls = b.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        Task {
            var at = at
            for id in await s.importMedia(urls, place: false) {
                guard let a = s.project.asset(id) else { continue }
                actions.place(a, at: at, track: track(a))
                if a.kind != .audio { at += s.project.makeClip(a, at: .zero).duration }
            }
        }
        return true
    }

    // MARK: Accessibility

    override func accessibilityChildren() -> [Any]? {
        let add = addButtons.map { b -> NSAccessibilityElement in
            let e = ClipElement(); e.press = { [weak self] in self?.actions.addTrack(b.kind) }
            e.setAccessibilityRole(.button); e.setAccessibilityParent(self)
            e.setAccessibilityLabel(b.kind == .audio ? "Add audio track" : "Add video track")
            e.setAccessibilityFrameInParentSpace(CGRect(x: b.rect.minX, y: bounds.height - b.rect.maxY, width: b.rect.width, height: b.rect.height))
            return e
        }
        return add + rows(s.project).flatMap { r -> [NSAccessibilityElement] in
            s.project.tracks[r.track].clips.compactMap { c -> NSAccessibilityElement? in
                let b = rect(c, r.y, r.h).intersection(bounds)
                guard !b.isEmpty else { return nil }
                let what = c.assetID.flatMap { s.project.asset($0)?.name } ?? c.text?.string ?? c.captionWords?.map(\.text).joined(separator: " ") ?? ""
                let e = ClipElement(); e.press = { [weak self] in self?.s.selection = [c.id] }
                e.setAccessibilityRole(.button); e.setAccessibilityParent(self)
                e.setAccessibilityLabel("\(s.project.tracks[r.track].name): \(what), \(c.start.clock) to \(c.end.clock)")
                e.setAccessibilityFrameInParentSpace(CGRect(x: b.minX, y: bounds.height - b.maxY, width: b.width, height: b.height))
                return e
            }
        }
    }
    private final class ClipElement: NSAccessibilityElement {
        var press: (() -> Void)?
        override func accessibilityPerformPress() -> Bool { press?(); return true }
    }
}

final class ClosureItem: NSMenuItem {
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) { self.run = run; super.init(title: title, action: #selector(fire), keyEquivalent: ""); target = self }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}
