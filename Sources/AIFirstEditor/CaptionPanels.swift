import AppKit
import EditorCore
import EditorEngine
import Observation
import SwiftUI

// MARK: - Text logic
// Pure functions, kept free of views so they can be checked on their own.

enum SpeechText {
    struct Sentence: Identifiable, Hashable, Sendable {
        /// Never empty. Holding the words, not just their range, means a row can never look up a word that was cut.
        var words: [TimelineWord]
        var id: Int { words[0].index }
        var text: String { words.map(\.text).joined(separator: " ") }
    }

    /// Caption words for edited text. The same number of words keeps every word's timing;
    /// otherwise the words share the whole caption by length. Blank text gives no words.
    static func retime(_ old: [CaptionWord], to text: String, duration: MediaTime) -> [CaptionWord] {
        let parts = text.split(whereSeparator: \.isWhitespace).filter { !$0.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) }.map(String.init)
        if parts.count == old.count { return zip(old, parts).map { CaptionWord(text: $1, start: $0.start, end: $0.end) } }
        // One extra unit per word, so "a" or an emoji still gets a readable share.
        let total = Double(parts.reduce(0) { $0 + $1.count + 1 })
        var done = 0.0, start = MediaTime.zero
        return parts.map { p in
            done += Double(p.count + 1)
            let end = duration.scaled(by: done / total)
            defer { start = end }
            return CaptionWord(text: p, start: start, end: end)
        }
    }

    /// Groups words into sentences by punctuation and pauses. Speech without either is still broken into readable pieces.
    static func sentences(_ words: [TimelineWord]) -> [Sentence] {
        var out: [Sentence] = [], run: [TimelineWord] = []
        for (i, w) in words.enumerated() {
            run.append(w)
            let next = i + 1 < words.count ? words[i + 1] : nil
            let gap = next.map { ($0.span.start - w.span.end).seconds } ?? .infinity
            if gap >= 1.2 || run.count >= 40 || run.count >= 24 && (gap >= 0.3 || w.text.hasSuffix(",")) || endsSentence(w.text, next: next?.text) {
                out.append(Sentence(words: run)); run = []
            }
        }
        return out
    }

    private static let shortForms: Set<String> = ["mr", "mrs", "ms", "dr", "prof", "st", "vs", "no"]
    static func endsSentence(_ text: String, next: String?) -> Bool {
        var t = Substring(text)
        while let c = t.last, "\"'”’»)]」』".contains(c) { t.removeLast() }
        guard let last = t.last else { return false }
        if "?!…。？！؟۔।".contains(last) { return true }
        guard last == "." else { return false }
        if let c = next?.first(where: \.isLetter), c.isLowercase { return false }
        let body = t.dropLast().lowercased()
        if shortForms.contains(body) { return false }
        // "J." and "U.S." are not the end of a sentence, but "I." is.
        return body == "i" || !body.split(separator: ".").allSatisfy { $0.count == 1 && $0.first!.isLetter } || body.isEmpty
    }

    /// The form words are compared in when searching: no case, accents or surrounding punctuation.
    static func folded(_ s: String) -> String {
        s.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .punctuationCharacters)
    }

    /// Places where `query` occurs, as ranges of positions in `words` (already folded). A query of several words matches a phrase.
    static func find(_ query: String, in words: [String]) -> [Range<Int>] {
        let q = query.split(whereSeparator: \.isWhitespace).map { folded(String($0)) }.filter { !$0.isEmpty }
        guard let first = q.first, let last = q.last, words.count >= q.count else { return [] }
        if q.count == 1 { return words.indices.filter { words[$0].contains(first) }.map { $0..<$0 + 1 } }
        var out: [Range<Int>] = [], i = 0
        while i + q.count <= words.count {
            let end = i + q.count
            if words[i].hasSuffix(first), words[end - 1].hasPrefix(last), words[i + 1..<end - 1].elementsEqual(q[1..<q.count - 1]) { out.append(i..<end); i = end } else { i += 1 }
        }
        return out
    }

    /// The span being heard at `t` in spans sorted by start, held for `hold` seconds after it ends.
    static func index(at t: MediaTime, in spans: [TimeSpan], hold: Double = 0) -> Int? {
        var lo = 0, hi = spans.count
        while lo < hi { let m = (lo + hi) / 2; if spans[m].start <= t { lo = m + 1 } else { hi = m } }
        return lo > 0 && t < spans[lo - 1].end + MediaTime(seconds: hold) ? lo - 1 : nil
    }

    static func isRightToLeft(_ s: String) -> Bool {
        for u in s.unicodeScalars where u.properties.isAlphabetic {
            return (0x590...0x8FF).contains(u.value) || (0xFB1D...0xFDFF).contains(u.value) || (0xFE70...0xFEFF).contains(u.value)
        }
        return false
    }

    /// `preset` put on top of `current`. A position the user chose stays; one that only came with the old preset does not.
    static func applying(_ preset: CaptionStyle, over current: CaptionStyle) -> CaptionStyle {
        var s = preset
        if preset.name != current.name, let old = CaptionStyle.presets.first(where: { $0.name == current.name }), abs(old.y - current.y) > 0.005 { s.y = current.y }
        return s
    }

    /// "um" and "er" are ordinary words in some languages (German, Dutch, Portuguese), so they only count as filler in English.
    static func fillers(_ p: Project, words: [TimelineWord]) -> Set<Int> {
        let found = p.fillerWords
        guard !found.isEmpty else { return [] }
        let english = Set(p.tracks.flatMap(\.clips).filter { c in c.assetID.flatMap { p.transcripts[$0.uuidString] }?.language.hasPrefix("en") ?? false }.map(\.id))
        return Set(found.filter { english.contains($0.clipID) || !["um", "er"].contains(folded($0.text)) }.map(\.index))
    }
}

// MARK: - Shared pieces

/// Reads the playhead in an empty view of its own, so 30 ticks a second never redraw a list.
private struct PlayheadWatcher: View {
    let playback: Playback
    let move: (MediaTime) -> Void
    var body: some View { Color.clear.frame(width: 0, height: 0).onChange(of: playback.time, initial: true) { move($1) }.accessibilityHidden(true) }
}

private struct EmptyPanel: View {
    let session: EditorSession
    var icon: String, title: String, detail: String
    var action: String?
    var run: () -> Void = {}
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 26, weight: .light)).foregroundStyle(Theme.muted)
                .frame(width: 60, height: 60).background(Theme.raised, in: .rect(cornerRadius: 16))
            VStack(spacing: 5) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.muted)
            }
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if let a = session.activity {
                VStack(spacing: 6) {
                    ProgressView(value: min(max(a.fraction, 0), 1)).progressViewStyle(.linear).controlSize(.small)
                    Text(a.title).font(.system(size: 12))
                    Text(a.detail).font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(2).multilineTextAlignment(.center)
                }
                .frame(maxWidth: 220)
            } else if let action {
                Button(action, action: run).buttonStyle(PillStyle(strong: true))
            }
            if action != nil {
                Label("Speech is read on this Mac.", systemImage: "lock").font(.system(size: 11)).foregroundStyle(Theme.muted)
            }
        }
        .frame(maxWidth: 280).padding(.vertical, 48).frame(maxWidth: .infinity)
    }
}

private struct Question { var title: String, detail: String, action: String, run: () -> Void }

// MARK: - Captions

struct CaptionsPanel: View {
    let session: EditorSession
    let ui: EditorUI
    @AppStorage("captionsTab") private var tab = "presets"
    @State private var question: Question?
    @State private var cursor = CaptionCursor()

    private var clips: [Clip] { session.project.tracks.filter { $0.kind == .caption }.flatMap(\.clips) }

    var body: some View {
        let clips = clips
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                    PanelHeader(title: "Captions").padding(.bottom, 10)
                    if clips.isEmpty { empty } else {
                        CaptionCard(session: session, words: clips.reduce(0) { $0 + ($1.captionWords?.count ?? 0) }, restyle: restyle, regenerate: regenerate)
                        Section { if tab == "text" { list(clips) } else { presets } } header: {
                            Tabs(selection: $tab, items: [("presets", "Presets"), ("text", "Edit text")]).padding(.vertical, 10).background(Theme.panel)
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 20)
            }
            .onChange(of: cursor.current) { _, i in
                guard let i, tab == "text", session.playback.isPlaying, clips.indices.contains(i) else { return }
                withAnimation(.easeOut(duration: 0.2)) { scroll.scrollTo(clips[i].id, anchor: .center) }
            }
        }
        .background { if tab == "text" { PlayheadWatcher(playback: session.playback) { cursor.move($0) } } }
        .onChange(of: clips.map(\.span), initial: true) { cursor.show($1, at: session.playback.time) }
        .confirmationDialog(question?.title ?? "", isPresented: Binding { question != nil } set: { if !$0 { question = nil } }, presenting: question) { q in
            Button(q.action, action: q.run)
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.detail) }
    }

    @ViewBuilder private var empty: some View {
        if session.project.dialogueAssetIDs.isEmpty {
            EmptyPanel(session: session, icon: "captions.bubble", title: "No captions yet", detail: "Add a video with speech to the timeline first.")
        } else {
            EmptyPanel(session: session, icon: "captions.bubble", title: "No captions yet", detail: "Show each word on screen as it is spoken.", action: "Create captions") {
                Actions(s: session, ui: ui).captions()
            }
        }
    }

    private var presets: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 10)], spacing: 10) {
            ForEach(CaptionStyle.presets) { p in
                PresetCard(style: p, selected: session.project.captionStyle.name == p.name).equatable()
                    .onTapGesture { restyle("Caption style", nil, SpeechText.applying(p, over: session.project.captionStyle)) }
                    .accessibilityAction { restyle("Caption style", nil, SpeechText.applying(p, over: session.project.captionStyle)) }
            }
        }
        .padding(2)
    }

    private func list(_ clips: [Clip]) -> some View {
        ForEach(Array(clips.enumerated()), id: \.element.id) { i, c in CaptionRow(session: session, cursor: cursor, index: i, clip: c) }
    }

    /// Changes the look. A new number of words per caption also needs new captions, made in the same undo step.
    private func restyle(_ name: String, _ merge: String?, _ next: CaptionStyle) {
        let old = session.project.captionStyle
        let regroup = next.maxWords != old.maxWords
        func apply() {
            var problem: Error?
            session.attempt(name, merge: merge) { p in
                let hidden = p.tracks.first { $0.kind == .caption }?.isHidden ?? false
                p.captionStyle = next
                guard regroup else { return }
                do {
                    try p.generateCaptions()
                    for i in p.tracks.indices where p.tracks[i].kind == .caption { p.tracks[i].isHidden = hidden }
                } catch { problem = error; p.captionStyle.maxWords = old.maxWords }
            }
            if let problem { session.notice = problem.localizedDescription }
        }
        guard regroup, hasEditedText else { return apply() }
        question = Question(title: "Replace your edited captions?", detail: "Showing \(next.maxWords == 1 ? "1 word" : "\(next.maxWords) words") at a time makes the captions again from the speech. Text you changed is replaced. You can undo this.", action: "Replace captions", run: apply)
    }

    private func regenerate() {
        question = Question(title: "Make the captions again?", detail: "They are made again from the speech, and any caption text you edited is replaced. You can undo this.", action: "Regenerate") { Actions(s: session, ui: ui).captions() }
    }

    private var hasEditedText: Bool { !clips.lazy.flatMap { $0.captionWords ?? [] }.map(\.text).elementsEqual(session.project.timelineWords.lazy.map(\.text)) }
}

/// Which caption is on screen now. Changes only when the caption does.
@MainActor @Observable private final class CaptionCursor {
    private(set) var current: Int?
    @ObservationIgnored private var spans: [TimeSpan] = []
    func show(_ s: [TimeSpan], at t: MediaTime) { spans = s; move(t) }
    func move(_ t: MediaTime) { let i = SpeechText.index(at: t, in: spans); if i != current { current = i } }
}

private struct Tabs: View {
    @Binding var selection: String
    var items: [(id: String, title: String)]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.id) { i in
                let on = selection == i.id
                Button { selection = i.id } label: {
                    Text(i.title).font(.system(size: 12, weight: on ? .medium : .regular)).foregroundStyle(on ? Theme.text : Theme.muted)
                        .frame(maxWidth: .infinity).padding(.vertical, 5)
                        .background(on ? Theme.selected : .clear, in: .rect(cornerRadius: 8)).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2).background(Theme.raised, in: .rect(cornerRadius: 10)).overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line) }
    }
}

private struct CaptionCard: View {
    let session: EditorSession
    let words: Int
    let restyle: (String, String?, CaptionStyle) -> Void
    let regenerate: () -> Void

    private var style: CaptionStyle { session.project.captionStyle }
    private var styleName: String {
        guard let p = CaptionStyle.presets.first(where: { $0.name == style.name }) else { return style.name }
        return p == style ? p.name : "\(p.name), edited"
    }
    private func bind<V>(_ path: WritableKeyPath<CaptionStyle, V>, _ name: String, _ key: String? = nil) -> Binding<V> {
        Binding { style[keyPath: path] } set: { var s = style; s[keyPath: path] = $0; restyle(name, key, s) }
    }
    private func color(_ path: WritableKeyPath<CaptionStyle, RGBA>, _ key: String) -> Binding<Color> {
        Binding { Color(style[keyPath: path]) } set: {
            // The colour panel reports tiny rounding differences when it opens; those are not edits.
            let c = RGBA($0)
            guard c.hex != style[keyPath: path].hex else { return }
            var s = style; s[keyPath: path] = c
            if s.singleWord { s.color = c }
            restyle("Caption colour", key, s)
        }
    }
    private var shown: Binding<Bool> {
        Binding { session.project.tracks.contains { $0.kind == .caption && !$0.isHidden } } set: { on in
            session.attempt(on ? "Show captions" : "Hide captions") { p in for i in p.tracks.indices where p.tracks[i].kind == .caption { p.tracks[i].isHidden = !on } }
        }
    }
    private var perCaption: Binding<Int> {
        Binding { style.maxWords } set: {
            var s = style; s.maxWords = $0
            // A one-word style draws only the spoken word, so asking for more words means leaving it.
            if $0 > 1 { s.singleWord = false }
            restyle("Words per caption", "captionWords", s)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(words == 1 ? "1 word" : "\(words) words").font(.system(size: 13, weight: .medium))
                    Text("Style: \(styleName)").foregroundStyle(Theme.muted).lineLimit(1).help(styleName)
                }
                Spacer(minLength: 8)
                Toggle("Show", isOn: shown).toggleStyle(.checkbox).fixedSize()
            }
            slider("Size", bind(\.size, "Caption size", "captionSize"), 3...20, style.size.formatted(.number.precision(.fractionLength(0...1))), "Percent of the picture's short side")
            slider("Position", bind(\.y, "Caption position", "captionPosition"), 0.05...0.95, "\(Int((style.y * 100).rounded()))", "0 is the top, 100 is the bottom")
            HStack {
                Text("Words per caption").foregroundStyle(Theme.muted).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(style.maxWords)").monospacedDigit()
                Stepper("Words per caption", value: perCaption, in: 1...12).labelsHidden().controlSize(.small)
            }
            Flow(spacing: 8) {
                if !style.singleWord { swatch("Text", color(\.color, "captionColor"), "Colour of the words") }
                swatch("Spoken word", color(\.highlight, "captionHighlight"), "Colour of the word being spoken")
            }
            Toggle("Uppercase", isOn: bind(\.uppercase, "Caption uppercase")).toggleStyle(.checkbox)
            buttons.buttonStyle(PillStyle())
        }
        .font(.system(size: 12)).tint(Theme.accent).padding(12)
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line) }
    }

    private func swatch(_ title: String, _ c: Binding<Color>, _ help: String) -> some View {
        ColorPicker(selection: c, supportsOpacity: false) { Text(title).foregroundStyle(Theme.muted) }.fixedSize().help(help)
    }
    private var buttons: some View {
        Flow(spacing: 6) {
            Button(action: regenerate) { Label("Regenerate", systemImage: "arrow.triangle.2.circlepath") }
                .disabled(session.activity != nil).help("Make the captions again from the speech")
            Button("Remove") { session.attempt("Remove captions") { $0.removeCaptions() } }.help("Remove all captions")
        }
    }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ shown: String, _ help: String) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(Theme.muted).frame(width: 52, alignment: .leading)
            Slider(value: Binding { min(max(value.wrappedValue, range.lowerBound), range.upperBound) } set: { value.wrappedValue = $0 }, in: range)
                .controlSize(.small).accessibilityLabel(title).accessibilityValue(shown)
            Text(shown).monospacedDigit().frame(width: 30, alignment: .trailing)
        }
        .help(help)
    }
}

/// A preset drawn with its real font, colours, outline and background on simple artwork.
private struct PresetCard: View, Equatable {
    let style: CaptionStyle
    let selected: Bool
    nonisolated static func == (a: Self, b: Self) -> Bool { a.style == b.style && a.selected == b.selected }

    var body: some View {
        Canvas { g, size in
            Self.portrait(g, size)
            g.withCGContext { Self.caption(style, $0, size) }
        }
        .aspectRatio(0.8, contentMode: .fit)
        .overlay(alignment: .bottomLeading) {
            Text(style.name).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.white).lineLimit(1).padding(.horizontal, 8).padding(.bottom, 7)
        }
        .clipShape(.rect(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? Theme.strong : .clear, lineWidth: 2).padding(-3) }
        .contentShape(.rect).help(selected ? "Go back to the original \(style.name)" : style.name)
        .accessibilityElement().accessibilityLabel("\(style.name) captions").accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private static func portrait(_ g: GraphicsContext, _ s: CGSize) {
        func c(_ v: UInt32) -> Color { Color(.sRGB, red: Double(v >> 16 & 255) / 255, green: Double(v >> 8 & 255) / 255, blue: Double(v & 255) / 255) }
        func r(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> CGRect { CGRect(x: x * s.width, y: y * s.height, width: w * s.width, height: h * s.height) }
        let all = Path(CGRect(origin: .zero, size: s))
        g.fill(all, with: .linearGradient(Gradient(colors: [c(0xD9DCDD), c(0xAEB6B8)]), startPoint: .zero, endPoint: CGPoint(x: s.width, y: s.height)))
        g.fill(Path(ellipseIn: r(0.3, 0.09, 0.42, 0.4)), with: .color(c(0x2A2422)))
        g.fill(Path(roundedRect: r(0.29, 0.28, 0.44, 0.34), cornerRadius: s.width * 0.14), with: .color(c(0x2A2422)))
        g.fill(Path(roundedRect: r(0.44, 0.38, 0.14, 0.2), cornerRadius: s.width * 0.05), with: .color(c(0xB98468)))
        g.fill(Path(ellipseIn: r(0.375, 0.155, 0.27, 0.285)), with: .color(c(0xD6A285)))
        func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * s.width, y: y * s.height) }
        var fringe = Path()
        fringe.move(to: at(0.36, 0.34))
        fringe.addQuadCurve(to: at(0.5, 0.18), control: at(0.42, 0.27))
        fringe.addQuadCurve(to: at(0.66, 0.34), control: at(0.6, 0.27))
        fringe.addLine(to: at(0.66, 0.13)); fringe.addLine(to: at(0.36, 0.13))
        g.fill(fringe, with: .color(c(0x2A2422)))
        var body = Path()
        body.move(to: at(0.04, 1))
        body.addCurve(to: at(0.42, 0.52), control1: at(0.08, 0.62), control2: at(0.26, 0.6))
        body.addQuadCurve(to: at(0.6, 0.52), control: at(0.51, 0.6))
        body.addCurve(to: at(0.98, 1), control1: at(0.76, 0.6), control2: at(0.94, 0.62))
        g.fill(body, with: .color(c(0x1D2A2C)))
        g.fill(all, with: .linearGradient(Gradient(colors: [.clear, .black.opacity(0.75)]), startPoint: CGPoint(x: 0, y: s.height * 0.45), endPoint: CGPoint(x: 0, y: s.height)))
    }

    /// Follows TextRenderer: outline first, then the fill on top.
    private static func caption(_ s: CaptionStyle, _ g: CGContext, _ size: CGSize) {
        let words = (s.singleWord ? ["Count"] : ["Make", "it", "count"]).map { s.uppercase ? $0.uppercased() : $0 }
        func ns(_ c: RGBA) -> NSColor { NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a) }
        func string(_ px: Double, _ extra: (RGBA) -> [NSAttributedString.Key: Any]) -> NSAttributedString {
            let font = NSFont(name: s.font, size: px) ?? .boldSystemFont(ofSize: px), out = NSMutableAttributedString()
            for (i, w) in words.enumerated() {
                let last = i == words.count - 1
                out.append(NSAttributedString(string: last ? w : w + " ", attributes: [.font: font].merging(extra(last ? s.highlight : s.color)) { $1 }))
            }
            return out
        }
        // Presets keep their relative sizes until the line would not fit the card.
        var px = s.size / 100 * size.width * 2
        let wide = string(px) { _ in [:] }.size().width
        px *= min(1, size.width * 0.84 / wide)
        let fill = string(px) { [.foregroundColor: ns($0)] }, fit = fill.size()
        let at = CGPoint(x: (size.width - fit.width) / 2, y: size.height * 0.66 - fit.height / 2)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        if let b = s.background {
            g.setFillColor(ns(b).cgColor)
            g.addPath(CGPath(roundedRect: CGRect(origin: at, size: fit).insetBy(dx: -px * 0.4, dy: -px * 0.18), cornerWidth: px * 0.26, cornerHeight: px * 0.26, transform: nil))
            g.fillPath()
        } else { g.setShadow(offset: CGSize(width: 0, height: -px * 0.04), blur: px * 0.3, color: NSColor.black.withAlphaComponent(0.65).cgColor) }
        if let k = s.stroke {
            g.setLineJoin(.round)
            string(px) { _ in [.strokeColor: ns(k), .strokeWidth: 16] }.draw(at: at)
            g.setShadow(offset: .zero, blur: 0, color: nil)
        }
        fill.draw(at: at)
    }
}

private struct CaptionRow: View {
    let session: EditorSession
    let cursor: CaptionCursor
    let index: Int
    let clip: Clip
    @State private var draft: String?
    @FocusState private var focused: Bool

    private var saved: String { clip.captionWords?.map(\.text).joined(separator: " ") ?? "" }

    var body: some View {
        let on = cursor.current == index
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(clip.start.clock).font(.system(size: 11)).monospacedDigit().foregroundStyle(on ? Theme.accent : Theme.muted).frame(minWidth: 28, alignment: .leading)
            // The draft exists only while it differs from the project, so undo and AI edits show up at once.
            TextField("Caption text", text: Binding { draft ?? saved } set: { draft = $0 == saved ? nil : $0 }, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...4).focused($focused)
                .environment(\.layoutDirection, SpeechText.isRightToLeft(saved) ? .rightToLeft : .leftToRight)
                .onSubmit { commit(); focused = false }
                .onExitCommand { draft = nil; focused = false }
                .accessibilityLabel("Caption at \(clip.start.clock)")
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(focused ? Theme.raised : on ? Theme.selected : .clear, in: .rect(cornerRadius: 8))
        .overlay { if focused { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.accent) } }
        .contentShape(.rect).onTapGesture { seek() }
        .contextMenu { Button("Delete caption") { draft = nil; session.attempt("Delete caption") { try $0.delete([clip.id], ripple: false) } } }
        .onChange(of: focused) { _, now in if now { session.playback.pause(); seek() } else { commit() } }
        // Lazy rows and closed panels must not lose what was typed.
        .onDisappear(perform: commit)
    }

    private func seek() { session.playback.seek(clip.start) }

    private func commit() {
        guard let text = draft else { return }
        draft = nil
        guard let c = session.project.clip(clip.id) else { return }
        let words = SpeechText.retime(c.captionWords ?? [], to: text, duration: c.duration)
        session.attempt(words.isEmpty ? "Delete caption" : "Edit caption") { p in
            if words.isEmpty { try p.delete([c.id], ripple: false) } else { try p.update([c.id]) { $0.content = .caption(words) } }
        }
    }
}

// MARK: - Transcript

struct TranscriptPanel: View {
    let session: EditorSession
    let ui: EditorUI
    @State private var model = TranscriptModel()

    /// Sound on the timeline that ensureTranscripts() would still read.
    private var unread: Int {
        let p = session.project, noPicture = !p.tracks.contains { $0.kind == .video && !$0.clips.isEmpty }
        return p.assets.count { a in
            a.hasAudio && p.transcripts[a.id.uuidString] == nil && p.tracks.contains { t in
                (t.kind == .video || noPicture || t.clips.contains { $0.linkID != nil }) && t.clips.contains { $0.assetID == a.id && $0.volume > 0 }
            }
        }
    }

    var body: some View {
        let source = TranscriptModel.Source(session.project)
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Transcript") { if !model.content.words.isEmpty { CopyButton(model: model) } }
            if !model.content.words.isEmpty {
                SearchBar(session: session, model: model)
                tools
                WordList(session: session, model: model, cut: cut).padding(.horizontal, -14)
            } else if model.loaded { empty; Spacer(minLength: 0) }
        }
        .padding(.horizontal, 14).padding(.top, 14)
        .background { PlayheadWatcher(playback: session.playback) { model.move($0) } }
        .background { KeyTarget(model: model, session: session, cut: cut).frame(width: 0, height: 0).accessibilityHidden(true) }
        .task(id: source) { await model.load(session.project, source) }
        // Selecting a clip makes Delete mean that clip, so the words must let go.
        .onChange(of: session.selection) { if !$1.isEmpty { model.clear() } }
    }

    private var tools: some View {
        Flow(spacing: 6) {
            let n = model.content.fillers.count
            if n > 0 {
                Button(n == 1 ? "Remove 1 filler word" : "Remove \(n) filler words") { cutWords(model.content.fillers) }.help("Cuts words like “um” and “uh” out of the video")
            }
            Button("Cut pauses") { Actions(s: session, ui: ui).cutPauses() }.disabled(session.activity != nil).help("Cuts long silences out of the video")
            if unread > 0 {
                Button(unread == 1 ? "Read 1 more file" : "Read \(unread) more files", action: read).disabled(session.activity != nil).help("Some sound on the timeline has not been read yet")
            }
        }
        .buttonStyle(PillStyle())
    }

    @ViewBuilder private var empty: some View {
        if unread > 0 {
            EmptyPanel(session: session, icon: "text.quote", title: "Edit video like text", detail: "See every spoken word. Delete words here and they are cut from the video.", action: "Read the words", run: read)
        } else if session.project.dialogueAssetIDs.isEmpty {
            EmptyPanel(session: session, icon: "text.quote", title: "No speech yet", detail: "Add a video with speech to the timeline first.")
        } else {
            EmptyPanel(session: session, icon: "text.quote", title: "No words found", detail: "No speech was heard in the clips on the timeline.")
        }
    }

    private func read() { Task { do { try await session.ensureTranscripts() } catch { session.notice = error.localizedDescription } } }

    private func cut() {
        model.sync(session.project)
        guard let s = model.selection else { return }
        cutWords(Set(s))
    }

    private func cutWords(_ w: Set<Int>) {
        model.sync(session.project)
        let words = model.content.words
        guard let first = w.min(), let last = w.max(), words.indices.contains(first), words.indices.contains(last) else { return }
        // A selection continues from where it was cut; scattered filler words leave the playhead alone.
        let at = words[first].span.start, contiguous = last - first + 1 == w.count
        Actions(s: session, ui: ui).removeWords(w)
        model.clear()
        model.sync(session.project)
        if contiguous { session.playback.seek(at) }
    }
}

@MainActor @Observable private final class TranscriptModel {
    /// The parts of a project that decide its spoken words. Caption and text edits do not change it.
    /// Unchanged arrays share storage, so comparing two of these is cheap.
    struct Source: Equatable, Sendable {
        var transcripts: [String: Transcript], assets: [MediaAsset], tracks: [Track]
        init(_ p: Project) { transcripts = p.transcripts; assets = p.assets; tracks = p.tracks.filter { $0.kind == .video || $0.kind == .audio } }
    }
    struct Content: Sendable {
        var words: [TimelineWord] = [], sentences: [SpeechText.Sentence] = [], fillers = Set<Int>(), folded: [String] = [], spans: [TimeSpan] = []
        init() {}
        init(_ p: Project) {
            words = p.timelineWords
            sentences = SpeechText.sentences(words)
            fillers = SpeechText.fillers(p, words: words)
            folded = words.map { SpeechText.folded($0.text) }
            spans = words.map(\.span)
        }
    }

    private(set) var content = Content()
    private(set) var loaded = false
    private(set) var selection: ClosedRange<Int>?
    /// The word being spoken, and its sentence. Rows watch the sentence; only that one row watches the word.
    private(set) var current: Int?
    private(set) var currentSentence: Int?
    private(set) var matches: [Range<Int>] = []
    private(set) var matched = Set<Int>()
    private(set) var match = 0
    /// Sentence to bring into view. The count makes a repeated jump to the same place count as a change.
    private(set) var jump: (sentence: Int, count: Int)?

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var time = MediaTime.zero
    /// Where the last click was; Shift-click selects from here.
    @ObservationIgnored var anchor: Int?
    @ObservationIgnored var rows: [ObjectIdentifier: RowFrames] = [:]
    @ObservationIgnored weak var keys: KeyTextView?

    func load(_ p: Project, _ s: Source) async {
        guard s != source else { return }
        // A clip being dragged on the timeline changes the project many times a second.
        if loaded { try? await Task.sleep(for: .milliseconds(80)) }
        guard !Task.isCancelled else { return }
        let c = await Task.detached(priority: .userInitiated) { Content(p) }.value
        if !Task.isCancelled { install(c, s) }
    }
    /// Before cutting: word numbers must belong to the project as it is now.
    func sync(_ p: Project) { let s = Source(p); if s != source { install(Content(p), s) } }

    private func install(_ c: Content, _ s: Source) {
        if c.words.map(\.text) != content.words.map(\.text) { clear(); anchor = nil }
        source = s; content = c; loaded = true
        search(query, jump: false)
        move(time)
    }

    func move(_ t: MediaTime) {
        time = t
        // Hold the last word through short gaps so the highlight does not blink.
        let i = SpeechText.index(at: t, in: content.spans, hold: 0.4), s = i.flatMap(sentence)
        if i != current { current = i }
        if s != currentSentence { currentSentence = s }
    }
    func sentence(of word: Int) -> Int? {
        var lo = 0, hi = content.sentences.count
        while lo < hi { let m = (lo + hi) / 2; if content.sentences[m].id <= word { lo = m + 1 } else { hi = m } }
        return lo > 0 ? content.sentences[lo - 1].id : nil
    }

    func select(_ a: Int, _ b: Int) {
        let r = min(a, b)...max(a, b)
        if r != selection { selection = r }
        keys?.focus()
    }
    func clear() { if selection != nil { selection = nil }; keys?.release() }

    func search(_ q: String, jump go: Bool = true) {
        query = q
        let found = SpeechText.find(q, in: content.folded)
        guard found != matches else { return }
        matches = found; matched = Set(found.joined()); match = 0
        if go, let f = found.first { show(f.lowerBound) }
    }
    /// Goes to another match and returns the time it is spoken.
    func step(_ d: Int) -> MediaTime? {
        guard !matches.isEmpty else { return nil }
        match = (match + d + matches.count) % matches.count
        let i = matches[match].lowerBound
        show(i)
        return content.words[i].span.start
    }
    private func show(_ word: Int) { if let s = sentence(of: word) { jump = (s, (jump?.count ?? 0) + 1) } }

    /// The word under a point, or the closest one that is laid out.
    func word(at p: CGPoint, nearest: Bool) -> Int? {
        var best: (Int, CGFloat)?
        for r in rows.values {
            for (i, f) in r.frames where i < content.words.count {
                if f.contains(p) { return i }
                let dx = max(f.minX - p.x, 0, p.x - f.maxX), dy = max(f.minY - p.y, 0, p.y - f.maxY), d = dy * 1000 + dx
                if nearest, d < best?.1 ?? .infinity { best = (i, d) }
            }
        }
        return best?.0
    }

    var allText: String { content.sentences.map(\.text).joined(separator: "\n") }
    var selectedText: String { selection.map { content.words[$0].map(\.text).joined(separator: " ") } ?? "" }
    func copy(_ s: String) { guard !s.isEmpty else { return }; NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string) }
}

/// Where one row's words are, for hit testing a drag that crosses rows. Not observed: layout writes it, the mouse reads it.
@MainActor private final class RowFrames { var frames: [Int: CGRect] = [:] }

/// Takes Delete and Escape while words are selected.
///
/// The app's key monitor (Keys in App.swift) sees every key before any view does and gives Delete and Escape to the
/// timeline, so .onKeyPress and .onDeleteCommand here would never run. A second monitor would depend on the order AppKit
/// calls monitors in, which is not documented. The monitor's own rule is that it stands aside while an NSTextView has the
/// keyboard. So a selection of words is held by an invisible text view: it is first responder exactly as long as words are
/// selected, handles Delete, Escape and the Edit menu for them, and hands every other key back to Keys. When anything
/// else takes the keyboard the selection is cleared, so what is highlighted is always what Delete will cut.
private struct KeyTarget: NSViewRepresentable {
    let model: TranscriptModel
    let session: EditorSession
    let cut: () -> Void
    func makeNSView(context: Context) -> KeyTextView {
        let v = KeyTextView(frame: .zero)
        v.isEditable = false; v.isSelectable = false; v.drawsBackground = false; v.setAccessibilityElement(false)
        model.keys = v
        return v
    }
    func updateNSView(_ v: KeyTextView, context: Context) { v.model = model; v.session = session; v.cutWords = cut }
    static func dismantleNSView(_ v: KeyTextView, coordinator: ()) { v.release() }
}

private final class KeyTextView: NSTextView {
    weak var model: TranscriptModel?
    weak var session: EditorSession?
    var cutWords: () -> Void = {}
    private var handingOver = false

    override var acceptsFirstResponder: Bool { true }
    func focus() { if window?.firstResponder !== self { window?.makeFirstResponder(self) } }
    func release() { if window?.firstResponder === self { window?.makeFirstResponder(nil) } }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok, !handingOver { DispatchQueue.main.async { [weak self] in if let self, self.window?.firstResponder !== self { self.model?.clear() } } }
        return ok
    }

    override func keyDown(with e: NSEvent) {
        let plain = e.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
        switch e.keyCode {
        case 51 where plain, 117 where plain: cutWords()
        case 53: model?.clear()
        default:
            // Step out of the way for a moment so the usual shortcuts (Space, arrows, S …) still work.
            handingOver = true
            window?.makeFirstResponder(nil)
            let used = Keys.handle(e)
            if model?.selection != nil { window?.makeFirstResponder(self) }
            handingOver = false
            if !used { nextResponder?.keyDown(with: e) }
        }
    }
    override func copy(_ sender: Any?) { if let model { model.copy(model.selectedText) } }
    override func cut(_ sender: Any?) { copy(sender); cutWords() }
    override func delete(_ sender: Any?) { cutWords() }
    override func selectAll(_ sender: Any?) { if let m = model, !m.content.words.isEmpty { m.select(0, m.content.words.count - 1) } }
    @objc func undo(_ sender: Any?) { session?.undo() }
    @objc func redo(_ sender: Any?) { session?.redo() }
}

private struct CopyButton: View {
    let model: TranscriptModel
    @State private var done = 0
    @State private var shown = false
    var body: some View {
        IconButton(shown ? "checkmark" : "doc.on.doc", shown ? "Copied" : "Copy transcript") { model.copy(model.allText); done += 1 }
            .task(id: done) { guard done > 0 else { return }; shown = true; try? await Task.sleep(for: .seconds(1.4)); if !Task.isCancelled { shown = false } }
    }
}

private struct SearchBar: View {
    let session: EditorSession
    let model: TranscriptModel
    @State private var query = ""
    var body: some View {
        HStack(spacing: 2) {
            SearchField(prompt: "Search words", text: $query)
                .onSubmit { go(NSEvent.modifierFlags.contains(.shift) ? -1 : 1) }
                .onExitCommand { query = "" }
                .onChange(of: query) { model.search($1) }
                // The count sits inside the field, so the row does not jump while typing.
                .overlay(alignment: .trailing) {
                    if !query.isEmpty {
                        Text(model.matches.isEmpty ? "None" : "\(model.match + 1) of \(model.matches.count)").font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(Theme.muted).padding(.leading, 6).background(Theme.raised).padding(.trailing, 8).allowsHitTesting(false)
                    }
                }
            if !model.matches.isEmpty {
                IconButton("chevron.up", "Previous match", size: 24) { go(-1) }
                IconButton("chevron.down", "Next match", size: 24) { go(1) }
            }
        }
    }
    private func go(_ d: Int) { if let t = model.step(d) { session.playback.seek(t) } }
}

private struct WordList: View {
    let session: EditorSession
    let model: TranscriptModel
    let cut: () -> Void
    @State private var press: Press?
    private struct Press { var word: Int?; var from: Int?; var selecting: Bool }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    let long = (model.content.spans.last?.end.seconds ?? 0) >= 3600
                    ForEach(model.content.sentences) { SentenceRow(session: session, model: model, sentence: $0, timeWidth: long ? 46 : 32) }
                }
                .padding(.horizontal, 14).padding(.bottom, 16)
                .contentShape(.rect).coordinateSpace(.named("transcript"))
                .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("transcript")).onChanged { drag($0, scroll) }.onEnded { _ in lift() })
            }
            .onChange(of: model.jump?.count) { if let j = model.jump { withAnimation(.easeOut(duration: 0.2)) { scroll.scrollTo(j.sentence, anchor: .center) } } }
            .onChange(of: model.currentSentence) { _, s in
                guard let s, session.playback.isPlaying, model.selection == nil else { return }
                withAnimation(.easeOut(duration: 0.25)) { scroll.scrollTo(s, anchor: .center) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { SelectionBar(model: model, cut: cut) }
    }

    private func drag(_ g: DragGesture.Value, _ scroll: ScrollViewProxy) {
        guard let p = press else { return down(g) }
        guard p.selecting || hypot(g.translation.width, g.translation.height) > 3, let from = p.from, let to = model.word(at: g.location, nearest: true) else { return }
        press?.selecting = true
        select(from, to)
        // Near an edge this row is partly out of view, so the list follows the drag.
        if let s = model.sentence(of: to), s != model.sentence(of: from) { scroll.scrollTo(s) }
    }

    private func down(_ g: DragGesture.Value) {
        let w = model.word(at: g.startLocation, nearest: false)
        let e = NSApp.currentEvent, clicks = e.map { [.leftMouseDown, .leftMouseDragged].contains($0.type) ? $0.clickCount : 1 } ?? 1
        if let w, NSEvent.modifierFlags.contains(.shift) {
            let from = model.anchor ?? model.current ?? w
            select(from, w); model.anchor = from
            press = Press(word: w, from: from, selecting: true)
        } else if let w, clicks == 2 {
            select(w, w); press = Press(word: w, from: w, selecting: true)
        } else {
            press = Press(word: w, from: w ?? model.word(at: g.startLocation, nearest: true), selecting: false)
            model.anchor = press?.from
        }
    }

    private func lift() {
        defer { press = nil }
        guard let p = press, !p.selecting else { return }
        model.clear()
        // Leaves the search field too, so Space plays instead of typing a space.
        model.keys?.window?.makeFirstResponder(nil)
        if let w = p.word, model.content.words.indices.contains(w) { session.playback.seek(model.content.words[w].span.start) }
    }

    private func select(_ a: Int, _ b: Int) {
        if !session.selection.isEmpty { session.selection = [] }
        model.select(a, b)
    }
}

private struct SentenceRow: View {
    let session: EditorSession
    let model: TranscriptModel
    let sentence: SpeechText.Sentence
    let timeWidth: CGFloat
    @State private var frames = RowFrames()

    var body: some View {
        let on = model.currentSentence == sentence.id, current = on ? model.current : nil
        let selection = model.selection, found = model.matched, match = model.matches.isEmpty ? nil : model.matches[model.match], fillers = model.content.fillers
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(sentence.words[0].span.start.clock).font(.system(size: 10.5)).monospacedDigit().foregroundStyle(on ? Theme.accent : Theme.muted).frame(width: timeWidth, alignment: .leading)
            Flow(spacing: 0) {
                ForEach(sentence.words) { w in
                    let i = w.index
                    WordView(text: w.text, spoken: i == current, selected: selection?.contains(i) ?? false, filler: fillers.contains(i), found: match?.contains(i) ?? false ? 2 : found.contains(i) ? 1 : 0)
                        .equatable()
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("transcript")) } action: { frames.frames[i] = $0 }
                }
            }
            .environment(\.layoutDirection, SpeechText.isRightToLeft(sentence.text) ? .rightToLeft : .leftToRight)
        }
        .onAppear { model.rows[ObjectIdentifier(frames)] = frames }
        .onDisappear { model.rows[ObjectIdentifier(frames)] = nil }
        .onChange(of: sentence.words.count) { let keep = sentence.id..<sentence.id + $1; frames.frames = frames.frames.filter { keep.contains($0.key) } }
        // One element per sentence: a thousand separate words would be unusable with VoiceOver.
        .accessibilityElement(children: .ignore).accessibilityLabel(sentence.text).accessibilityValue(sentence.words[0].span.start.clock)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { session.playback.seek(sentence.words[0].span.start) }
        .accessibilityAction(named: "Select sentence") { session.selection = []; model.select(sentence.id, sentence.id + sentence.words.count - 1) }
    }
}

private struct WordView: View, Equatable {
    var text: String, spoken: Bool, selected: Bool, filler: Bool
    /// 0 no match, 1 a match, 2 the match being shown.
    var found: Int
    nonisolated static func == (a: Self, b: Self) -> Bool { a.text == b.text && a.spoken == b.spoken && a.selected == b.selected && a.filler == b.filler && a.found == b.found }
    var body: some View {
        Text(text).underline(filler, pattern: .dot, color: .orange).font(.system(size: 13))
            .foregroundStyle(spoken ? Theme.onStrong : filler ? Theme.muted : Theme.text)
            .padding(.horizontal, 2).padding(.vertical, 2.5)
            .background {
                if spoken { RoundedRectangle(cornerRadius: 4).fill(Theme.accent) }
                // Square, so neighbouring words join into one band.
                else if selected { Theme.accent.opacity(0.32) }
                else if found > 0 { RoundedRectangle(cornerRadius: 4).fill(.yellow.opacity(found == 2 ? 0.6 : 0.25)) }
            }
    }
}

private struct SelectionBar: View {
    let model: TranscriptModel
    let cut: () -> Void
    var body: some View {
        if let s = model.selection, model.content.words.indices.contains(s.upperBound) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(s.count == 1 ? "1 word" : "\(s.count) words").fontWeight(.medium)
                    Text("\((model.content.words[s.upperBound].span.end - model.content.words[s.lowerBound].span.start).seconds, format: .number.precision(.fractionLength(1))) s")
                        .font(.system(size: 11)).foregroundStyle(Theme.muted)
                }
                .monospacedDigit().lineLimit(1)
                Spacer(minLength: 4)
                IconButton("xmark", "Clear selection (Escape)", size: 24) { model.clear() }
                Button("Cut words", action: cut).buttonStyle(PillStyle(strong: true)).help("Cut these words from the video (Delete)")
            }
            .font(.system(size: 12)).padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 7)
            .background(Theme.raised, in: .rect(cornerRadius: 11)).overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Theme.line) }
            .shadow(color: .black.opacity(0.25), radius: 8, y: 3).padding(.horizontal, 10).padding(.bottom, 10)
        }
    }
}
