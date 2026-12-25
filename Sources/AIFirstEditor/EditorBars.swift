import AppKit
import EditorCore
import EditorEngine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Header

struct EditorHeader: View {
    let session: EditorSession
    @Bindable var ui: EditorUI
    var body: some View {
        HStack(spacing: 8) {
            AspectMenu(session: session)
            Button { ui.showExport.toggle() } label: { ExportLabel(job: ui.export) }
                .buttonStyle(PillStyle(strong: true)).help("Save the finished video (⌘E)")
                .popover(isPresented: $ui.showExport, arrowEdge: .bottom) {
                    ExportPanel(session: session, ui: ui).presentationBackground(Theme.panel)
                }
        }
        .fixedSize().padding(.trailing, 2)
    }
}

extension EditorCore.Canvas.Aspect {
    var title: String {
        switch self {
        case .portrait: "Vertical"
        case .landscape: "Widescreen"
        case .square: "Square"
        case .fourFive: "Portrait post"
        case .cinema: "Cinema"
        }
    }
    var icon: String {
        switch self {
        case .portrait, .fourFive: "rectangle.portrait"
        case .landscape: "rectangle"
        case .square: "square"
        case .cinema: "pano"
        }
    }
}

private struct AspectMenu: View {
    let session: EditorSession
    var body: some View {
        let now = session.project.canvas.aspect
        Menu {
            Picker("Video shape", selection: Binding { now } set: { v in session.attempt("Change shape") { $0.canvas.aspect = v } }) {
                ForEach(EditorCore.Canvas.Aspect.allCases, id: \.self) { Label("\($0.title)  \($0.rawValue)", systemImage: $0.icon) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: now.icon); Text(now.rawValue)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(.system(size: 12)).foregroundStyle(Theme.muted).padding(.horizontal, 8).frame(height: 28).contentShape(.rect)
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("Video shape: \(now.title)").accessibilityLabel("Video shape, \(now.title)")
    }
}

/// Its own view, so export progress does not redraw the header.
private struct ExportLabel: View {
    let job: ExportJob
    var body: some View {
        if let f = job.fraction { Text("Exporting \(Int(f * 100))%").monospacedDigit() }
        else { HStack(spacing: 6) { Text("Export"); Text("⌘E").fontWeight(.regular).opacity(0.5) } }
    }
}

// MARK: - Export

enum ExportMath {
    /// A name that is safe in Finder: no path separators, no leading dot, a sensible length.
    static func fileName(_ project: String) -> String {
        let clean = project.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.newlines)).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: ".-")))
        return clean.isEmpty ? "Video" : String(clean.prefix(80)).trimmingCharacters(in: .whitespaces)
    }

    /// The largest footage on the timeline, if exporting at this size would only enlarge it.
    static func enlarges(_ p: Project, shortSide: Int) -> (width: Int, height: Int)? {
        let used = Set(p.tracks.filter { $0.kind == .video && !$0.isHidden }.flatMap(\.clips).compactMap(\.assetID))
        let sizes = p.assets.filter { used.contains($0.id) && $0.width > 0 && $0.height > 0 }.map { (width: $0.width, height: $0.height) }
        let out = p.canvas.size(shortSide: shortSide), short = min(out.width, out.height), long = max(out.width, out.height)
        guard let best = sizes.max(by: { $0.width * $0.height < $1.width * $1.height }),
              sizes.allSatisfy({ min($0.width, $0.height) < short && max($0.width, $0.height) < long }) else { return nil }
        return best
    }

    static func hasSound(_ p: Project) -> Bool {
        p.tracks.contains { t in !t.isMuted && t.clips.contains { c in c.volume > 0 && (c.assetID.flatMap { p.asset($0) }.map { $0.hasAudio || $0.kind == .audio } ?? false) } }
    }
}

struct ExportPanel: View {
    let session: EditorSession
    let ui: EditorUI
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(ui.export.isRunning ? "Exporting" : "Export video").font(.system(size: 14, weight: .semibold)).padding(14).accessibilityAddTraits(.isHeader)
            Theme.line.frame(height: 1)
            if ui.export.isRunning { ExportProgress(job: ui.export, name: session.project.name) } else { ExportOptions(session: session, ui: ui, job: ui.export) }
        }
        .frame(width: 300).foregroundStyle(Theme.text).background(Theme.panel)
    }
}

private extension ExportJob { var isRunning: Bool { fraction != nil } }

private struct ExportProgress: View {
    let job: ExportJob
    var name: String
    var body: some View {
        let f = min(max(job.fraction ?? 0, 0), 1)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 12)
                Text(f, format: .percent.precision(.fractionLength(0))).monospacedDigit().foregroundStyle(Theme.muted)
            }
            ProgressView(value: f).progressViewStyle(.linear).controlSize(.small).tint(Theme.accent)
            Text("You can keep editing. This export will not change.").font(.system(size: 11)).foregroundStyle(Theme.muted)
            Button("Cancel export") { job.cancel() }.buttonStyle(PillStyle(wide: true))
        }
        .font(.system(size: 12)).padding(14)
    }
}

private struct ExportOptions: View {
    let session: EditorSession
    let ui: EditorUI
    @Bindable var job: ExportJob

    var body: some View {
        let p = session.project, set = job.settings, size = p.canvas.size(shortSide: set.resolution.rawValue)
        let empty = p.duration == .zero, sound = ExportMath.hasSound(p)
        VStack(spacing: 0) {
            choice("Format", $job.settings.format, ExportSettings.Format.allCases) { $0.rawValue }
            choice("Resolution", $job.settings.resolution, ExportSettings.Resolution.allCases) { $0.title }
            if set.format == .prores { row("Quality") { Text("Always the highest").foregroundStyle(Theme.muted) } }
            else { choice("Quality", $job.settings.quality, ExportSettings.Quality.allCases) { $0.rawValue } }
            row("Sound") {
                if sound || empty { Toggle("Sound", isOn: $job.settings.audio).toggleStyle(.switch).controlSize(.mini).tint(Theme.accent).labelsHidden() }
                else { Text("None in this video").foregroundStyle(Theme.muted) }
            }
            VStack(alignment: .leading, spacing: 10) {
                if !empty {
                    fact("Length", p.duration.clock)
                    fact("Picture", "\(String(size.width)) × \(String(size.height)), \(p.canvas.fps.formatted(.number.precision(.fractionLength(0...2)))) fps")
                    fact("File size", "About " + set.estimatedBytes(p).formatted(.byteCount(style: .file)))
                    if let best = ExportMath.enlarges(p, shortSide: set.resolution.rawValue) {
                        note("arrow.up.left.and.arrow.down.right", "Your sharpest footage is \(String(best.width)) × \(String(best.height)). This size makes a bigger file, not a sharper picture.")
                    }
                } else { note("film", "The timeline is empty. Add a clip to export.") }
                Button { choose() } label: { Label("Export", systemImage: "square.and.arrow.down").frame(maxWidth: .infinity) }
                    .buttonStyle(PillStyle(strong: true, wide: true)).keyboardShortcut(.defaultAction).disabled(empty)
                    .help(empty ? "Add a clip to the timeline first" : "Choose where to save the video").padding(.top, 2)
            }
            .padding(14)
        }
        .font(.system(size: 12))
    }

    private func row(_ title: String, @ViewBuilder _ value: () -> some View) -> some View {
        HStack { Text(title).foregroundStyle(Theme.muted); Spacer(minLength: 12); value() }
            .padding(.horizontal, 14).frame(height: 38).contentShape(.rect)
            .overlay(alignment: .bottom) { Theme.line.frame(height: 1) }
    }
    private func choice<T: Hashable>(_ title: String, _ value: Binding<T>, _ all: [T], _ name: @escaping (T) -> String) -> some View {
        Menu {
            Picker(title, selection: value) { ForEach(all, id: \.self) { Text(name($0)) } }.pickerStyle(.inline)
        } label: {
            row(title) { HStack(spacing: 6) { Text(name(value.wrappedValue)); Image(systemName: "chevron.up.chevron.down").font(.system(size: 9)).foregroundStyle(Theme.muted) } }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).accessibilityLabel(title).accessibilityValue(name(value.wrappedValue))
    }
    private func fact(_ title: String, _ value: String) -> some View {
        HStack { Text(title).foregroundStyle(Theme.muted); Spacer(minLength: 12); Text(value).monospacedDigit() }.accessibilityElement(children: .combine)
    }
    private func note(_ icon: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) { Image(systemName: icon).foregroundStyle(.orange); Text(text).fixedSize(horizontal: false, vertical: true) }
            .font(.system(size: 11)).padding(9).frame(maxWidth: .infinity, alignment: .leading).background(Theme.raised, in: .rect(cornerRadius: 8))
    }

    private func choose() {
        let format = job.settings.format, session = session, job = job
        ui.showExport = false
        // Let the popover close first, or the sheet would open on top of it.
        DispatchQueue.main.async {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [format == .prores ? .quickTimeMovie : .mpeg4Movie]
            panel.nameFieldStringValue = ExportMath.fileName(session.project.name) + "." + format.fileExtension
            panel.canCreateDirectories = true; panel.prompt = "Export"
            let done: (NSApplication.ModalResponse) -> Void = { r in
                guard r == .OK, let url = panel.url else { return }
                guard !session.project.assets.contains(where: { $0.url.resolvingSymlinksInPath() == url.resolvingSymlinksInPath() }) else {
                    session.notice = "“\(url.lastPathComponent)” is footage in this project. Choose another name so it is not replaced."; return
                }
                job.start(session, to: url)
            }
            if let w = AppModel.shared.front?.window { panel.beginSheetModal(for: w, completionHandler: done) } else { panel.begin(completionHandler: done) }
        }
    }
}

// MARK: - Timeline toolbar

/// What the toolbar can do right now. Worked out on every tick, but the toolbar redraws only when it changes.
struct ToolState: Equatable {
    var content = false, split = false, trim = false, linked = false, detach = false, picked = false, freeze = false, marked = false, back = false, forward = false
    var speed: Double?

    init() {}
    @MainActor init(_ a: Actions) {
        let s = a.s, p = s.project, t = s.playhead, at = t.snapped(toFPS: p.canvas.fps), playing = s.playback.isPlaying
        content = p.duration > .zero
        guard content else { return }
        // While playing, a cut is not worth a one-frame flicker of the buttons.
        let slack = playing ? MediaTime.zero : p.minimumClip
        func inside(_ c: Clip) -> Bool { at - c.start >= slack && c.end - at >= slack }
        let under = s.selection.filter { p.clip($0)?.span.contains(t) ?? false }, ids = under.isEmpty ? nil : p.linked(under)
        split = p.tracks.contains { $0.clips.contains { ids?.contains($0.id) ?? true && inside($0) } }
        let target = a.target, picked = s.selection.first.flatMap { p.clip($0) }
        trim = target.map(inside) ?? false
        linked = a.isLinked; detach = a.canDetach; self.picked = a.hasSelection
        freeze = target?.assetID.flatMap { p.asset($0) }?.kind == .video
        marked = p.markers.contains { abs($0.time.seconds - t.seconds) < 0.05 }
        back = t.seconds > 0.02; forward = (p.duration - t).seconds > 0.02
        speed = (picked ?? target).flatMap { $0.assetID == nil ? nil : $0.speed }
    }
}

private struct ToolWatcher: View {
    let actions: Actions
    @Binding var state: ToolState
    var body: some View { Color.clear.onChange(of: ToolState(actions), initial: true) { state = $1 } }
}

/// Current time and length. The only text here that changes during playback.
struct PlayheadClock: View {
    let session: EditorSession
    var body: some View {
        let end = session.project.duration.clock
        // The hidden copy holds the final width, so nothing beside it shifts as the digits change.
        Text("\(end) / \(end)").hidden().overlay(alignment: .leading) {
            HStack(spacing: 0) { Text(session.playhead.clock); Text(" / \(end)").foregroundStyle(Theme.muted) }.fixedSize()
        }
        .font(.system(size: 12)).monospacedDigit().lineLimit(1).fixedSize()
        .accessibilityElement(children: .ignore).accessibilityLabel("Time").accessibilityValue("\(session.playhead.clock) of \(end)")
    }
}

struct TimelineToolbar: View {
    let session: EditorSession
    let ui: EditorUI
    @State private var can = ToolState()
    private var act: Actions { Actions(s: session, ui: ui) }

    /// Each step moves the least used controls into the More menu.
    private enum Room: Int, CaseIterable, Comparable {
        case full, noSlider, compact, tight, bare
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) { ForEach(Room.allCases, id: \.self) { row($0) } }
            .padding(.horizontal, 12).frame(maxWidth: .infinity).frame(height: 40).clipped()
            .background { ToolWatcher(actions: act, state: $can) }
    }

    private func row(_ r: Room) -> some View {
        HStack(spacing: 14) {
            left(r).fixedSize().frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                IconButton("backward.end", "Previous cut (↑)") { act.jump(false) }.disabled(!can.back)
                PlayButton(playback: session.playback).disabled(!can.content)
                IconButton("forward.end", "Next cut (↓)") { act.jump(true) }.disabled(!can.forward)
            }
            right(r).fixedSize().frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func left(_ r: Room) -> some View {
        let all = r <= .noSlider
        return HStack(spacing: 2) {
            PlayheadClock(session: session)
            divider
            SplitButton(titled: r < .bare) { act.split() }.disabled(!can.split).padding(.trailing, r < .bare ? 4 : 0)
            if r < .tight {
                IconButton("align.horizontal.left", "Trim start to playhead (Q)") { act.trim(.start) }.disabled(!can.trim)
                IconButton("align.horizontal.right", "Trim end to playhead (W)") { act.trim(.end) }.disabled(!can.trim)
            }
            if all {
                IconButton("link", linkTitle + " (⌘L)", on: can.linked) { act.toggleLink() }.disabled(!can.linked && !can.detach)
                IconButton("plus.square.on.square", "Duplicate (⌘D)") { act.duplicate() }.disabled(!can.picked)
                IconButton("snowflake", "Freeze frame (F)") { act.freeze() }.disabled(!can.freeze)
            }
            IconButton("trash", "Delete (⌫)") { act.delete() }.disabled(!can.picked)
            if all {
                divider
                IconButton(can.marked ? "bookmark.fill" : "bookmark", markerTitle + " (M)", on: can.marked) { act.marker() }.disabled(!can.content)
                Menu { speeds } label: { MenuIcon(icon: "gauge.with.dots.needle.67percent") }
                    .modifier(IconMenu(help: "Speed")).disabled(can.speed == nil)
            } else {
                Menu { more(r) } label: { MenuIcon(icon: "ellipsis") }.modifier(IconMenu(help: "More tools"))
            }
        }
    }

    private func right(_ r: Room) -> some View {
        HStack(spacing: 2) {
            IconButton("align.horizontal.center", ui.snapping ? "Snapping is on (N)" : "Snapping is off (N)", on: ui.snapping) { ui.snapping.toggle() }
            IconButton("arrow.right.and.line.vertical.and.arrow.left", ui.ripple ? "Closing gaps is on (R)" : "Closing gaps is off (R)", on: ui.ripple) { ui.ripple.toggle() }
            ZoomControls(ui: ui, slider: r == .full).disabled(!can.content).padding(.leading, 6)
            if r < .tight { IconButton("arrow.left.and.right.square", "Fit the whole project (⌘0)") { ui.fitRequested = true }.disabled(!can.content) }
        }
    }

    @ViewBuilder private func more(_ r: Room) -> some View {
        if r >= .tight {
            Button("Trim start to playhead") { act.trim(.start) }.disabled(!can.trim)
            Button("Trim end to playhead") { act.trim(.end) }.disabled(!can.trim)
            Divider()
        }
        Button(linkTitle) { act.toggleLink() }.disabled(!can.linked && !can.detach)
        Button("Duplicate") { act.duplicate() }.disabled(!can.picked)
        Button("Freeze frame") { act.freeze() }.disabled(!can.freeze)
        Menu("Speed") { speeds }.disabled(can.speed == nil)
        Divider()
        Button(markerTitle) { act.marker() }.disabled(!can.content)
        if r >= .tight { Button("Fit the whole project") { ui.fitRequested = true }.disabled(!can.content) }
    }

    private var linkTitle: String { can.linked ? "Unlink sound from picture" : "Detach sound" }
    private var markerTitle: String { can.marked ? "Remove marker" : "Add marker" }
    private var speeds: some View {
        ForEach([0.25, 0.5, 0.75, 1, 1.25, 1.5, 2, 4], id: \.self) { v in
            Toggle(v == 1 ? "1× (normal)" : "\(v.formatted())×", isOn: Binding { can.speed == v } set: { _ in act.speed(v) })
        }
    }
    private var divider: some View { Theme.line.frame(width: 1, height: 16).padding(.horizontal, 7) }
}

/// The one named tool, because it is the edit people reach for first.
private struct SplitButton: View {
    var titled: Bool
    var action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        if titled {
            Button(action: action) {
                HStack(spacing: 5) { Image(systemName: "scissors"); Text("Split").fontWeight(.medium) }
                    .font(.system(size: 12)).foregroundStyle(Theme.text).padding(.horizontal, 9).frame(height: 28)
                    .background(hover && enabled ? Theme.selected : Theme.raised, in: .rect(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.line) }.contentShape(.rect)
            }
            .buttonStyle(.plain).opacity(enabled ? 1 : 0.4).onHover { hover = $0 }.help("Split at the playhead (S)").accessibilityLabel("Split")
        } else { IconButton("scissors", "Split at the playhead (S)", action: action) }
    }
}

private struct PlayButton: View {
    let playback: Playback
    var body: some View {
        IconButton(playback.isPlaying ? "pause.fill" : "play.fill", playback.isPlaying ? "Pause (Space)" : "Play (Space)", size: 32) { playback.toggle() }
    }
}

/// `IconButton`'s look for a menu, which cannot use a button.
private struct MenuIcon: View {
    var icon: String
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Image(systemName: icon).font(.system(size: 13)).foregroundStyle(hover ? Theme.text : Theme.muted)
            .frame(width: 28, height: 28).background(hover && enabled ? Theme.raised : .clear, in: .rect(cornerRadius: 7)).contentShape(.rect)
            .opacity(enabled ? 1 : 0.35).onHover { hover = $0 }
    }
}
private struct IconMenu: ViewModifier {
    var help: String
    func body(content: Content) -> some View {
        content.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help(help).accessibilityLabel(help)
    }
}

/// Zoom steps feel even because the slider moves through powers, not points.
enum ZoomScale {
    static let range = 0.5...400.0
    static func position(_ pps: Double) -> Double { log(min(max(pps, range.lowerBound), range.upperBound) / range.lowerBound) / log(range.upperBound / range.lowerBound) }
    static func pointsPerSecond(_ position: Double) -> Double { range.lowerBound * pow(range.upperBound / range.lowerBound, min(max(position, 0), 1)) }
    static func stepped(_ pps: Double, by f: Double) -> Double { min(max(pps * f, range.lowerBound), range.upperBound) }
}

private struct ZoomControls: View {
    let ui: EditorUI
    var slider: Bool
    var body: some View {
        let z = ui.pointsPerSecond
        HStack(spacing: 2) {
            IconButton("minus.magnifyingglass", "Zoom out (⌘−)", size: 26) { ui.pointsPerSecond = ZoomScale.stepped(z, by: 1 / 1.4) }.disabled(z <= ZoomScale.range.lowerBound)
            if slider {
                Slider(value: Binding { ZoomScale.position(z) } set: { ui.pointsPerSecond = ZoomScale.pointsPerSecond($0) }, in: 0...1)
                    .controlSize(.mini).tint(Theme.text).frame(width: 96).help("Timeline zoom").accessibilityLabel("Timeline zoom")
            }
            IconButton("plus.magnifyingglass", "Zoom in (⌘=)", size: 26) { ui.pointsPerSecond = ZoomScale.stepped(z, by: 1.4) }.disabled(z >= ZoomScale.range.upperBound)
        }
        .padding(.horizontal, 2).frame(height: 28).overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line) }
    }
}
