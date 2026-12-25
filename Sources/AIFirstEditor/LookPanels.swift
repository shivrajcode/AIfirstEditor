import EditorCore
import EditorEngine
import SwiftUI

private struct SidePanel<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) {
            PanelHeader(title: title).padding(.horizontal, 14).padding(.vertical, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14).padding(.bottom, 20)
            }
        }
        .font(.system(size: 12)).foregroundStyle(Theme.text).tint(Theme.accent)
    }
}

struct TextPanel: View {
    let session: EditorSession
    let ui: EditorUI

    var body: some View {
        SidePanel(title: "Text") {
            Button { add(TextContent("Default text")) } label: {
                Text("Default text").frame(width: 108, height: 108)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 7))
            }.buttonStyle(.plain)
            Text("Click a preset to add it at the playhead").foregroundStyle(Theme.muted)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 2), spacing: 17) {
                ForEach(TextContent.presets, id: \.name) { item in
                    Button { add(item.text) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            preview(item.text)
                            Text(item.name)
                        }
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func add(_ text: TextContent) { Actions(s: session, ui: ui).addText(text) }

    private func preview(_ t: TextContent) -> some View {
        RoundedRectangle(cornerRadius: 7).fill(Color(white: 0.045))
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                GeometryReader { g in
                    Text(t.uppercase ? t.string.uppercased() : t.string)
                        .font(.custom(t.font, size: g.size.width * (0.045 + t.size * 0.01)))
                        .multilineTextAlignment(.center).lineLimit(2)
                        .minimumScaleFactor(0.68).foregroundStyle(Color(t.color))
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(t.background.map(Color.init) ?? .clear, in: RoundedRectangle(cornerRadius: 3))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: t.y > 0.7 ? .bottomLeading : .center)
                        .padding(7)
                }
            }.overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.line))
    }
}

private struct ValueRow: View {
    let title: String
    let value: Double
    let range: ClosedRange<Double>
    let initial: Double
    var unit = "%"
    var scale = 100.0
    var mixed = false
    let change: (Double) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1).minimumScaleFactor(0.85)
                .frame(width: 76, alignment: .leading)
                .onTapGesture(count: 2) { change(initial) }.help("Double-click to reset")
            Slider(value: Binding(get: { min(range.upperBound, max(range.lowerBound, value)) },
                                  set: change), in: range)
                .controlSize(.small).accessibilityLabel(title)
            Text(mixed ? "Mixed" : (value * scale).formatted(.number.precision(.fractionLength(0...(scale == 1 ? 2 : 0)))) + unit)
                .monospacedDigit().font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: 49, height: 23).background(Theme.raised, in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

struct EffectsPanel: View {
    let session: EditorSession
    let ui: EditorUI
    @State private var previews: [Effect.Kind: CGImage] = [:]
    /// Where playback started. The panel stays on that clip while playing, instead of redrawing at every cut.
    @State private var started = MediaTime.zero
    private var now: MediaTime { session.playback.isPlaying ? started : session.playhead }

    private var videos: [Clip] { session.project.tracks.filter { $0.kind == .video }.flatMap(\.clips) }
    private var footage: Clip? {
        let t = now
        let visible = session.project.tracks.filter { $0.kind == .video && !$0.isHidden }.flatMap(\.clips)
        return visible.first { session.selection.contains($0.id) && $0.span.contains(t) }
            ?? visible.first { $0.span.contains(t) }
    }
    private var targets: [Clip] {
        let selected = videos.filter { session.selection.contains($0.id) }
        if !selected.isEmpty { return selected }
        guard let i = session.project.mainTrackIndex,
              let main = session.project.tracks[i].clips.first(where: { $0.span.contains(now) }) else { return [] }
        return [main]
    }

    var body: some View {
        let clips = targets
        SidePanel(title: "Effects") {
            if clips.isEmpty {
                Text("Select a video or picture clip, or move the playhead over the main video.").foregroundStyle(Theme.muted)
            }
            ForEach([false, true], id: \.self) { color in
                let kinds = Effect.Kind.allCases.filter { $0.isColor == color }
                Text(color ? "Color" : "Texture & finish").foregroundStyle(Theme.muted)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 80), spacing: 6)], spacing: 6) {
                    ForEach(kinds, id: \.self) { kind in
                        tile(kind, clips)
                    }
                }
                ForEach(kinds, id: \.self) { kind in
                    let amounts = clips.compactMap { $0.look.effects.first { $0.kind == kind }?.amount }
                    if let amount = amounts.first {
                        ValueRow(title: kind.title, value: amount, range: 0...1, initial: Effect(kind).amount,
                                 mixed: amounts.count != clips.count || amounts.contains { $0 != amount }) { v in
                            update(clips, kind, v, merge: true)
                        }
                    }
                }
            }
            if let effects = clips.first?.look.effects, videos.count > 1,
               videos.contains(where: { $0.look.effects != effects }) {
                if clips.contains(where: { $0.look.effects != effects }) {
                    Text("Uses the first selected clip’s effects.").foregroundStyle(Theme.muted)
                }
                Button(effects.isEmpty ? "Clear effects on all clips" : "Apply to all clips") {
                    let ids = Set(videos.map(\.id))
                    session.attempt("Apply effects to all clips") { try $0.update(ids) { $0.look.effects = effects } }
                }.buttonStyle(PillStyle(wide: true))
            }
        }
        .task(id: footage?.id) { await render() }
        .onChange(of: session.playback.isPlaying, initial: true) { started = session.playhead }
    }

    private func tile(_ kind: Effect.Kind, _ clips: [Clip]) -> some View {
        let count = clips.filter { $0.look.effects.contains { $0.kind == kind } }.count
        let all = count == clips.count
        let shape = RoundedRectangle(cornerRadius: 11)
        return Button {
            update(clips, kind, all ? nil : Effect(kind).amount)
        } label: {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let image = previews[kind] {
                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                    } else { artwork(kind) }
                }
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.88)], startPoint: .center, endPoint: .bottom))
                .overlay(alignment: .bottomLeading) {
                    Text(kind.title).font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                        .lineLimit(1).minimumScaleFactor(0.8).padding(7)
                }
                .clipShape(shape)
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        shape.strokeBorder(Theme.accent, lineWidth: 2)
                        Image(systemName: all ? "checkmark.circle.fill" : "minus.circle.fill")
                            .symbolRenderingMode(.palette).foregroundStyle(Theme.onStrong, Theme.accent).padding(6)
                    }
                }
        }.buttonStyle(.plain).disabled(clips.isEmpty)
            .accessibilityLabel(kind.title).accessibilityValue(count == 0 ? "Off" : all ? "On" : "Mixed")
    }

    private func artwork(_ k: Effect.Kind) -> some View {
        LinearGradient(colors: [.indigo, .pink, .orange], startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Image(systemName: "mountain.2.fill").resizable().scaledToFit().padding(10).foregroundStyle(.white.opacity(0.8))
                if k == .scanlines || k == .grain {
                    SwiftUI.Canvas { context, size in
                        for i in 0..<500 {
                            let r = CGRect(x: k == .grain ? CGFloat(i * 71 % 157) / 157 * size.width : 0,
                                           y: k == .grain ? CGFloat(i * 37 % 113) / 113 * size.height : CGFloat(i * 4),
                                           width: k == .grain ? 1 : size.width, height: 1)
                            context.fill(Path(r), with: .color(.black.opacity(0.4)))
                        }
                    }
                }
                if k == .vignette { RadialGradient(colors: [.clear, .black], center: .center, startRadius: 10, endRadius: 65) }
            }
            .colorMultiply(k == .warm ? .orange : k == .cool ? .cyan : k == .vintage ? .yellow : .white)
            .saturation(k == .blackAndWhite ? 0 : k == .vintage ? 0.5 : 1)
            .contrast(k == .highContrast ? 2 : k == .faded ? 0.5 : 1)
            .brightness(k == .softGlow ? 0.22 : 0).blur(radius: k == .blur ? 5 : k == .softGlow ? 2 : 0)
    }

    private func update(_ clips: [Clip], _ kind: Effect.Kind, _ value: Double?, merge: Bool = false) {
        let ids = Set(clips.map(\.id))
        session.attempt(kind.title, merge: merge ? kind.rawValue + clips.map(\.id.uuidString).joined() : nil) { p in
            try p.update(ids) { c in
                if let value {
                    if let i = c.look.effects.firstIndex(where: { $0.kind == kind }) {
                        if merge { c.look.effects[i].amount = value }
                    } else { c.look.effects.append(Effect(kind, amount: value)) }
                } else { c.look.effects.removeAll { $0.kind == kind } }
            }
        }
    }

    private func render() async {
        previews = [:]
        var copy = session.project
        let time = now
        guard let clip = footage, let asset = clip.assetID.flatMap(copy.asset),
              FileManager.default.fileExists(atPath: asset.path) else { return }
        // Isolate the sampled layer so overlays cannot hide the effect.
        var track = Track(kind: .video, name: "")
        track.clips = [clip]
        copy.tracks = [track]
        for kind in Effect.Kind.allCases {
            guard !Task.isCancelled else { return }
            copy.tracks[0].clips[0].look.effects = [Effect(kind)]
            if let image = try? await FrameGrabber.image(copy, at: time, maxSide: 180, clean: true),
               !Task.isCancelled { previews[kind] = image }
        }
    }
}

private struct InspectorSection<Content: View>: View {
    let name: String
    let reset: () -> Void
    let content: Content
    @AppStorage private var expanded: Bool

    init(_ name: String, reset: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.name = name
        self.reset = reset
        self.content = content()
        _expanded = AppStorage(wrappedValue: true, "adjust.expanded." + name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Theme.line.frame(height: 1)
            HStack {
                Button { expanded.toggle() } label: {
                    HStack {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).frame(width: 11)
                        Text(name).fontWeight(.semibold)
                        Spacer()
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                IconButton("arrow.counterclockwise", "Reset " + name.lowercased(), size: 22, action: reset)
            }
            if expanded { content }
        }
    }
}

private extension Clip {
    var lettering: TextContent {
        get { text ?? TextContent("") }
        set { content = .text(newValue) }
    }
}

private let layouts: [(name: String, rect: NormRect)] = [
    ("Full", NormRect(0, 0, 1, 1)), ("Top half", NormRect(0, 0, 1, 0.5)),
    ("Bottom half", NormRect(0, 0.5, 1, 0.5)), ("Left half", NormRect(0, 0, 0.5, 1)),
    ("Right half", NormRect(0.5, 0, 0.5, 1)), ("Picture in picture", NormRect(0.62, 0.62, 0.34, 0.34))
]

struct AdjustPanel: View {
    let session: EditorSession
    let ui: EditorUI

    var body: some View {
        let selected = session.project.tracks.flatMap(\.clips).filter { session.selection.contains($0.id) }
        SidePanel(title: "Adjust") {
            if let first = selected.first {
                let media = selected.filter { $0.assetID != nil }
                let pictures = media.filter { asset($0)?.kind != .audio }
                let sound = media.filter { c in
                    guard let a = asset(c) else { return false }
                    if a.kind == .audio { return true }
                    return a.hasAudio && !(c.volume == 0 && c.linkID != nil && media.contains {
                        $0.linkID == c.linkID && asset($0)?.kind == .audio
                    })
                }
                let text = selected.filter { $0.text != nil }
                Text(selected.count > 1 ? "\(selected.count) clips selected" :
                        asset(first)?.name ?? first.text?.string ?? "Caption")
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.muted)
                if selected.count > 1 && [media, pictures, sound, text].contains(where: { !$0.isEmpty && $0.count != selected.count }) {
                    Text("Each setting applies to compatible clips only.").foregroundStyle(Theme.muted)
                }
                if let c = media.first { speed(media, c) }
                if !sound.isEmpty { audio(sound) }
                if let c = pictures.first {
                    layout(pictures)
                    colour(pictures)
                    if let limit = pictures.compactMap(transitionLimit).min(),
                       pictures.allSatisfy({ transitionLimit($0) != nil }) {
                        transition(pictures, c, limit)
                    }
                }
                if let c = text.first { typography(text, c) }
                if selected.contains(where: { $0.captionWords != nil }) {
                    Button("Open Captions") { ui.panel = .captions }.buttonStyle(PillStyle(wide: true))
                }
            } else { projectSettings }
        }.id(session.selection)
    }

    private func asset(_ clip: Clip) -> MediaAsset? { clip.assetID.flatMap(session.project.asset) }

    private func edit(_ clips: [Clip], _ title: String, merge: Bool = false, _ body: (inout Clip) -> Void) {
        let ids = Set(clips.map(\.id))
        session.attempt(title, merge: merge ? title + clips.map(\.id.uuidString).joined() : nil) {
            try $0.update(ids, body)
        }
    }

    private func field<T>(_ clips: [Clip], _ path: WritableKeyPath<Clip, T>, _ title: String) -> Binding<T> {
        Binding(get: { clips[0][keyPath: path] }, set: { v in
            edit(clips, title, merge: true) { $0[keyPath: path] = v }
        })
    }

    private func row(_ clips: [Clip], _ title: String, _ path: WritableKeyPath<Clip, Double>,
                     _ range: ClosedRange<Double>, _ initial: Double = 0, unit: String = "%") -> some View {
        let binding = field(clips, path, title)
        return ValueRow(title: title, value: binding.wrappedValue, range: range, initial: initial,
                        unit: unit, scale: unit == "%" ? 100 : 1,
                        mixed: clips.contains { $0[keyPath: path] != binding.wrappedValue }) {
            binding.wrappedValue = $0
        }
    }

    private func speed(_ clips: [Clip], _ first: Clip) -> some View {
        func set(_ value: Double) {
            session.attempt("Speed", merge: "speed" + clips.map(\.id.uuidString).joined()) { p in
                var handled = Set<UUID>()
                for c in clips where !handled.contains(c.id) {
                    handled.formUnion(p.linked([c.id]))
                    try p.setSpeed(c.id, value)
                }
            }
        }
        return InspectorSection("Playback", reset: { set(1) }) {
            ValueRow(title: "Speed", value: first.speed, range: 0.1...10, initial: 1, unit: "×", scale: 1,
                     mixed: clips.contains { $0.speed != first.speed }, change: set)
            HStack(spacing: 4) {
                ForEach([0.5, 1, 1.5, 2, 4], id: \.self) { v in
                    Button { set(v) } label: {
                        Text(v.formatted() + "×").font(.system(size: 11))
                            .frame(maxWidth: .infinity, minHeight: 24)
                            .background(clips.allSatisfy { $0.speed == v } ? Theme.selected : Theme.raised,
                                        in: RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func audio(_ clips: [Clip]) -> some View {
        let limit = clips.map { $0.duration.seconds / 2 }.min() ?? 0
        return InspectorSection("Audio", reset: {
            edit(clips, "Reset audio") { $0.volume = 1; $0.fadeIn = .zero; $0.fadeOut = .zero }
        }) {
            row(clips, "Volume", \.volume, 0...1, 1)
            if limit > 0 {
                fade(clips, "Fade in", \.fadeIn, limit)
                fade(clips, "Fade out", \.fadeOut, limit)
            }
        }
    }

    private func fade(_ clips: [Clip], _ title: String, _ path: WritableKeyPath<Clip, MediaTime>, _ limit: Double) -> some View {
        let binding = field(clips, path, title)
        return ValueRow(title: title, value: binding.wrappedValue.seconds, range: 0...limit, initial: 0,
                        unit: " s", scale: 1, mixed: clips.contains { $0[keyPath: path] != binding.wrappedValue }) {
            binding.wrappedValue = MediaTime(seconds: $0)
        }
    }

    private func layout(_ clips: [Clip]) -> some View {
        InspectorSection("Layout", reset: {
            edit(clips, "Reset layout") { c in
                c.look.frame = Look().frame
                c.look.fit = .fill
                c.look.zoom = 1
                c.look.offsetX = 0
                c.look.offsetY = 0
                c.look.rotation = 0
                c.look.opacity = 1
                c.look.cornerRadius = 0
                c.look.motion = .none
            }
        }) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 6)) {
                ForEach(layouts, id: \.name) { item in
                    let r = item.rect
                    let on = clips.allSatisfy { $0.look.frame == r }
                    Button { edit(clips, item.name) { $0.look.frame = r } } label: {
                        RoundedRectangle(cornerRadius: 5).fill(on ? Theme.selected : Theme.raised)
                            .frame(height: 34)
                            .overlay {
                                RoundedRectangle(cornerRadius: 2).stroke(Theme.muted)
                                    .overlay(alignment: .topLeading) {
                                        Rectangle().fill(on ? Theme.accent : Theme.muted)
                                            .frame(width: 18 * r.w, height: 14 * r.h)
                                            .offset(x: 18 * r.x, y: 14 * r.y)
                                    }.frame(width: 18, height: 14)
                            }
                    }.buttonStyle(.plain).help(item.name).accessibilityLabel(item.name)
                        .accessibilityValue(on ? "Selected" : "")
                }
            }
            Picker("Scaling", selection: field(clips, \.look.fit, "Scaling")) {
                Text("Fill").tag(Look.Fit.fill)
                Text("Fit").tag(Look.Fit.fit)
            }.labelsHidden().pickerStyle(.segmented).fixedSize(horizontal: false, vertical: true)
            row(clips, "Zoom", \.look.zoom, 0.01...5, 1)
            row(clips, "Position X", \.look.offsetX, -1...1)
            row(clips, "Position Y", \.look.offsetY, -1...1)
            row(clips, "Rotation", \.look.rotation, -180...180, unit: "°")
            row(clips, "Opacity", \.look.opacity, 0...1, 1)
            row(clips, "Corner radius", \.look.cornerRadius, 0...1)
            Picker("Motion", selection: field(clips, \.look.motion, "Motion")) {
                Text("None").tag(Look.Motion.none)
                Text("Zoom in").tag(Look.Motion.zoomIn)
                Text("Zoom out").tag(Look.Motion.zoomOut)
                Text("Punch in").tag(Look.Motion.punchIn)
            }
        }
    }

    private func colour(_ clips: [Clip]) -> some View {
        InspectorSection("Color", reset: {
            edit(clips, "Reset color") { c in
                c.look.exposure = 0
                c.look.contrast = 0
                c.look.saturation = 0
                c.look.temperature = 0
                c.look.sharpness = 0
            }
        }) {
            row(clips, "Exposure", \.look.exposure, -1...1)
            row(clips, "Contrast", \.look.contrast, -1...1)
            row(clips, "Saturation", \.look.saturation, -1...1)
            row(clips, "Temperature", \.look.temperature, -1...1)
            row(clips, "Sharpness", \.look.sharpness, 0...1)
        }
    }

    // Match Timeline.transitionLength, including spare source frames after the cut.
    private func transitionLimit(_ clip: Clip) -> Double? {
        guard let l = session.project.location(of: clip.id), l.clip > 0 else { return nil }
        let before = session.project.tracks[l.track].clips[l.clip - 1]
        guard before.end == clip.start else { return nil }
        let limit = min(clip.duration.seconds / 2, before.duration.seconds)
        guard let a = asset(before), a.kind != .image else { return limit }
        return min(limit, max(0, (a.duration - before.sourceSpan.end).seconds / before.speed))
    }

    private func transition(_ clips: [Clip], _ first: Clip, _ limit: Double) -> some View {
        let initial = min(0.5, limit)
        return InspectorSection("Transition", reset: {
            edit(clips, "Reset transition") { $0.transition = nil }
        }) {
            if limit <= 0 {
                Text("Trim the end of the previous clip to leave room for a transition.").foregroundStyle(Theme.muted)
            } else {
                Picker("From previous", selection: Binding(get: { first.transition?.kind }, set: { kind in
                    edit(clips, "Transition") { c in
                        let d = min(limit, c.transition?.duration.seconds ?? initial)
                        c.transition = kind.map { EditorCore.Transition(kind: $0, duration: MediaTime(seconds: d)) }
                    }
                })) {
                    Text("None").tag(nil as EditorCore.Transition.Kind?)
                    ForEach(EditorCore.Transition.Kind.allCases, id: \.self) { Text($0.rawValue.capitalized).tag(Optional($0)) }
                }
                if let tr = first.transition, limit > 0.01 {
                    ValueRow(title: "Duration", value: min(limit, tr.duration.seconds), range: 0.01...limit,
                             initial: initial, unit: " s", scale: 1) { d in
                        edit(clips, "Transition duration", merge: true) { $0.transition?.duration = MediaTime(seconds: d) }
                    }
                }
            }
        }
    }

    private static let fonts = [
        "HelveticaNeue", "HelveticaNeue-Bold", "AvenirNext-Medium", "AvenirNext-Heavy",
        "Futura-Bold", "GillSans", "Impact", "Didot", "Georgia", "Georgia-Italic",
        "Baskerville-Bold", "AmericanTypewriter", "Menlo-Bold", "Noteworthy-Bold", "SnellRoundhand"
    ].compactMap { NSFont(name: $0, size: 14) }

    private func typography(_ clips: [Clip], _ first: Clip) -> some View {
        let t = first.lettering
        return InspectorSection("Text", reset: {
            edit(clips, "Reset text style") { $0.lettering = TextContent($0.lettering.string) }
        }) {
            if clips.count == 1 {
                TextField("Text", text: field(clips, \.lettering.string, "Edit text"), axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.plain).padding(8)
                    .background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
            }
            Menu {
                ForEach(Self.fonts, id: \.fontName) { font in
                    Button { edit(clips, "Font") { $0.lettering.font = font.fontName } } label: {
                        Text(font.displayName ?? font.fontName).font(Font(font))
                    }
                }
            } label: {
                Text(NSFont(name: t.font, size: 14)?.displayName ?? t.font)
                    .font(.custom(t.font, size: 14)).lineLimit(1)
            }.accessibilityLabel("Font")
            row(clips, "Size", \.lettering.size, 1...40, 8, unit: " %")
            ColorPicker("Color", selection: swatch(field(clips, \.lettering.color, "Text color")))
            optionalColour(clips, "Background", \.lettering.background)
            optionalColour(clips, "Outline", \.lettering.stroke)
            Flow(spacing: 12) {
                Toggle("Shadow", isOn: field(clips, \.lettering.shadow, "Shadow"))
                Toggle("Uppercase", isOn: field(clips, \.lettering.uppercase, "Uppercase"))
            }
            Picker("Animation", selection: field(clips, \.lettering.animation, "Animation")) {
                Text("None").tag(TextContent.Animation.none)
                Text("Fade").tag(TextContent.Animation.fade)
                Text("Pop").tag(TextContent.Animation.pop)
                Text("Slide up").tag(TextContent.Animation.slideUp)
            }
            row(clips, "Position X", \.lettering.x, 0...1, 0.5)
            row(clips, "Position Y", \.lettering.y, 0...1, 0.5)
        }
    }

    private func optionalColour(_ clips: [Clip], _ title: String, _ path: WritableKeyPath<Clip, RGBA?>) -> some View {
        let b = field(clips, path, title)
        return HStack {
            Toggle(title, isOn: Binding(get: { b.wrappedValue != nil }, set: { b.wrappedValue = $0 ? .black : nil }))
            Spacer()
            if b.wrappedValue != nil {
                ColorPicker(title, selection: Binding(get: { Color(b.wrappedValue ?? .black) },
                                                      set: { b.wrappedValue = RGBA($0) })).labelsHidden()
            }
        }
    }

    private func swatch(_ b: Binding<RGBA>) -> Binding<Color> {
        Binding(get: { Color(b.wrappedValue) }, set: { b.wrappedValue = RGBA($0) })
    }

    private func projectField<T>(_ path: WritableKeyPath<Project, T>, _ name: String) -> Binding<T> {
        Binding(get: { session.project[keyPath: path] }, set: { value in
            session.attempt(name, merge: name) { $0[keyPath: path] = value }
        })
    }

    private var projectSettings: some View {
        let p = session.project
        let rates = Set([23.976, 24, 25, 29.97, 30, 50, 59.94, 60, p.canvas.fps]).sorted()
        return InspectorSection("Project settings", reset: {
            session.attempt("Reset canvas") { $0.canvas = EditorCore.Canvas() }
        }) {
            TextField("Project name", text: projectField(\.name, "Rename project"))
                .textFieldStyle(.plain).padding(8).background(Theme.raised, in: RoundedRectangle(cornerRadius: 6))
            Picker("Shape", selection: projectField(\.canvas.aspect, "Shape")) {
                ForEach(EditorCore.Canvas.Aspect.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            Picker("Frame rate", selection: projectField(\.canvas.fps, "Frame rate")) {
                ForEach(rates, id: \.self) { rate in Text(rate.formatted() + " fps").tag(rate) }
            }
            ColorPicker("Background", selection: swatch(projectField(\.canvas.background, "Canvas color")), supportsOpacity: false)
            Theme.line.frame(height: 1).padding(.vertical, 4)
            Group {
                LabeledContent("Duration", value: p.duration.clock)
                LabeledContent("Tracks", value: String(p.tracks.count))
                LabeledContent("Clips", value: String(p.tracks.flatMap(\.clips).count))
                LabeledContent("Media files", value: String(p.assets.count))
            }.labeledContentStyle(TotalStyle())
        }
    }
}

private struct TotalStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label.foregroundStyle(Theme.muted)
            Spacer()
            configuration.content.monospacedDigit()
        }
    }
}
