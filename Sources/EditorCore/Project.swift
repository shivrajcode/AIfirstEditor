import Foundation

public struct Project: Codable, Hashable, Sendable, Identifiable {
    public var formatVersion = 1
    public var id = UUID()
    public var name: String
    public var createdAt = Date()
    public var modifiedAt = Date()
    public var canvas = Canvas()
    public var assets: [MediaAsset] = []
    /// Bottom layer first. Video tracks later in the array draw on top of earlier ones.
    public var tracks: [Track] = []
    public var markers: [Marker] = []
    public var captionStyle = CaptionStyle.presets[0]
    /// Speech transcripts in source time, keyed by `MediaAsset.id.uuidString`.
    public var transcripts: [String: Transcript] = [:]

    public init(name: String) { self.name = name }

    public var duration: MediaTime { tracks.flatMap(\.clips).map(\.end).max() ?? .zero }
    public func asset(_ id: UUID) -> MediaAsset? { assets.first { $0.id == id } }
    public func clip(_ id: UUID) -> Clip? {
        for t in tracks { if let c = t.clips.first(where: { $0.id == id }) { return c } }
        return nil
    }
    public func location(of id: UUID) -> (track: Int, clip: Int)? {
        for (i, t) in tracks.enumerated() {
            if let j = t.clips.firstIndex(where: { $0.id == id }) { return (i, j) }
        }
        return nil
    }
}

public struct Canvas: Codable, Hashable, Sendable {
    public var aspect: Aspect = .portrait
    public var fps: Double = 30
    public var background = RGBA(0, 0, 0)
    public init() {}

    public enum Aspect: String, Codable, CaseIterable, Sendable {
        case portrait = "9:16", landscape = "16:9", square = "1:1", fourFive = "4:5", cinema = "21:9"
        public var ratio: Double {
            switch self {
            case .portrait: 9.0 / 16
            case .landscape: 16.0 / 9
            case .square: 1
            case .fourFive: 4.0 / 5
            case .cinema: 21.0 / 9
            }
        }
    }

    /// Even pixel dimensions whose short side is `shortSide` (video encoders need even sizes).
    public func size(shortSide: Int) -> (width: Int, height: Int) {
        let s = Double(shortSide), r = aspect.ratio
        let w = r >= 1 ? s * r : s, h = r >= 1 ? s : s / r
        return (Int((w / 2).rounded()) * 2, Int((h / 2).rounded()) * 2)
    }
}

public struct RGBA: Codable, Hashable, Sendable {
    public var r, g, b, a: Double
    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    public static let white = RGBA(1, 1, 1), black = RGBA(0, 0, 0)

    public init?(hex: String) {
        let h = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard h.count == 6 || h.count == 8, let v = UInt64(h, radix: 16) else { return nil }
        let x = h.count == 6 ? (v << 8 | 0xFF) : v
        self.init(Double(x >> 24 & 255) / 255, Double(x >> 16 & 255) / 255, Double(x >> 8 & 255) / 255, Double(x & 255) / 255)
    }
    public var hex: String {
        func c(_ v: Double) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", c(r), c(g), c(b))
    }
}

public struct MediaAsset: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case video, audio, image }
    public var id = UUID()
    public var name: String
    public var path: String
    public var kind: Kind
    public var duration: MediaTime
    public var width: Int
    public var height: Int
    public var fps: Double
    public var hasAudio: Bool

    public init(name: String, path: String, kind: Kind, duration: MediaTime, width: Int = 0, height: Int = 0, fps: Double = 0, hasAudio: Bool = false) {
        self.name = name; self.path = path; self.kind = kind; self.duration = duration
        self.width = width; self.height = height; self.fps = fps; self.hasAudio = hasAudio
    }
    public var url: URL { URL(fileURLWithPath: path) }
}

public struct Marker: Codable, Hashable, Sendable, Identifiable {
    public var id = UUID()
    public var time: MediaTime
    public var label: String
    public init(time: MediaTime, label: String = "") { self.time = time; self.label = label }
}

public struct Track: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable { case video, audio, text, caption }
    public var id = UUID()
    public var kind: Kind
    public var name: String
    /// Always sorted by start and never overlapping; every edit operation preserves this.
    public var clips: [Clip] = []
    public var isMuted = false
    public var isHidden = false
    /// Set on tracks the user added by hand, which stay when empty. Optional so older projects still open.
    public var keepsWhenEmpty: Bool?
    public init(kind: Kind, name: String) { self.kind = kind; self.name = name }
}

public struct Clip: Codable, Hashable, Sendable, Identifiable {
    public var id = UUID()
    public var content: Content
    public var start: MediaTime
    public var duration: MediaTime
    public var speed: Double = 1
    public var volume: Double = 1
    public var fadeIn = MediaTime.zero
    public var fadeOut = MediaTime.zero
    /// Clips sharing a link move, split and delete together (video and its detached audio).
    public var linkID: UUID?
    public var look = Look()
    public var transition: Transition?

    public enum Content: Codable, Hashable, Sendable {
        case media(assetID: UUID, sourceStart: MediaTime)
        case text(TextContent)
        case caption([CaptionWord])
    }

    public init(content: Content, start: MediaTime, duration: MediaTime) {
        self.content = content; self.start = start; self.duration = duration
    }

    public var end: MediaTime { start + duration }
    public var span: TimeSpan { TimeSpan(start, end) }
    public var assetID: UUID? { if case .media(let id, _) = content { id } else { nil } }
    public var sourceStart: MediaTime { if case .media(_, let s) = content { s } else { .zero } }
    public var sourceSpan: TimeSpan { TimeSpan(sourceStart, sourceStart + duration.scaled(by: speed)) }
    public var text: TextContent? { if case .text(let t) = content { t } else { nil } }
    public var captionWords: [CaptionWord]? { if case .caption(let w) = content { w } else { nil } }

    public func sourceTime(at t: MediaTime) -> MediaTime { sourceStart + (t - start).scaled(by: speed) }
    public func timelineTime(ofSource s: MediaTime) -> MediaTime { start + (s - sourceStart).scaled(by: 1 / speed) }
}

/// A transition from the clip directly before this one on the same track.
public struct Transition: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable { case dissolve, slide, wipe }
    public var kind: Kind
    public var duration: MediaTime
    public init(kind: Kind, duration: MediaTime) { self.kind = kind; self.duration = duration }
}

/// Everything visual about a clip. Geometry is normalised to the canvas, so preview and export match at any size.
public struct Look: Codable, Hashable, Sendable {
    public enum Fit: String, Codable, CaseIterable, Sendable { case fill, fit }
    public enum Motion: String, Codable, CaseIterable, Sendable { case none, zoomIn, zoomOut, punchIn }

    /// The box the clip is shown in, 0...1 with a top-left origin. Use halves for split screen.
    public var frame = NormRect(0, 0, 1, 1)
    public var fit: Fit = .fill
    public var zoom = 1.0
    public var offsetX = 0.0
    public var offsetY = 0.0
    public var rotation = 0.0
    public var opacity = 1.0
    public var cornerRadius = 0.0
    public var motion: Motion = .none
    public var exposure = 0.0
    public var contrast = 0.0
    public var saturation = 0.0
    public var temperature = 0.0
    public var sharpness = 0.0
    public var effects: [Effect] = []
    public init() {}
}

public struct NormRect: Codable, Hashable, Sendable {
    public var x, y, w, h: Double
    public init(_ x: Double, _ y: Double, _ w: Double, _ h: Double) { self.x = x; self.y = y; self.w = w; self.h = h }
}

public struct Effect: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case blur, grain, vignette, scanlines, softGlow
        case blackAndWhite, vintage, warm, cool, highContrast, faded
        public var title: String {
            switch self {
            case .blur: "Blur"
            case .grain: "Grain"
            case .vignette: "Vignette"
            case .scanlines: "Scanlines"
            case .softGlow: "Soft glow"
            case .blackAndWhite: "Black & white"
            case .vintage: "Vintage"
            case .warm: "Warm"
            case .cool: "Cool"
            case .highContrast: "High contrast"
            case .faded: "Faded"
            }
        }
        public var isColor: Bool { [.blackAndWhite, .vintage, .warm, .cool, .highContrast, .faded].contains(self) }
    }
    public var kind: Kind
    public var amount: Double
    public init(_ kind: Kind, amount: Double = 0.6) { self.kind = kind; self.amount = amount }
}

public struct TextContent: Codable, Hashable, Sendable {
    public enum Animation: String, Codable, CaseIterable, Sendable { case none, fade, pop, slideUp }
    public var string: String
    public var font = "HelveticaNeue-Bold"
    /// Percent of the canvas's short side.
    public var size = 8.0
    public var color = RGBA.white
    public var background: RGBA?
    public var stroke: RGBA?
    public var shadow = true
    public var uppercase = false
    /// Centre of the text, 0...1 with a top-left origin.
    public var x = 0.5
    public var y = 0.5
    public var animation: Animation = .fade
    public init(_ string: String) { self.string = string }

    public static let presets: [(name: String, text: TextContent)] = {
        func make(_ s: String, _ edit: (inout TextContent) -> Void) -> TextContent { var t = TextContent(s); edit(&t); return t }
        return [
            ("Title", make("Your title") { $0.size = 12; $0.font = "AvenirNext-Heavy"; $0.y = 0.4; $0.animation = .pop }),
            ("Subtitle", make("A short line that sets the scene") { $0.size = 5; $0.font = "HelveticaNeue"; $0.y = 0.5 }),
            ("Lower third", make("Name\nRole, Company") { $0.size = 4.6; $0.background = RGBA(0.05, 0.58, 0.53); $0.x = 0.32; $0.y = 0.8; $0.shadow = false; $0.animation = .slideUp }),
            ("Big word", make("WOW") { $0.size = 22; $0.font = "Impact"; $0.color = RGBA(1, 0.83, 0.25); $0.animation = .pop }),
            ("Quote", make("“Make it simple,\nbut significant.”") { $0.size = 7; $0.font = "Didot" }),
            ("Label", make("Key idea") { $0.size = 5; $0.color = .black; $0.background = .white; $0.shadow = false; $0.y = 0.2; $0.animation = .pop }),
        ]
    }()
}

public struct CaptionWord: Codable, Hashable, Sendable {
    public var text: String
    /// Relative to the start of the caption clip.
    public var start: MediaTime
    public var end: MediaTime
    public init(text: String, start: MediaTime, end: MediaTime) { self.text = text; self.start = start; self.end = end }
}

public struct CaptionStyle: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var font: String
    public var size: Double
    public var color: RGBA
    public var highlight: RGBA
    public var stroke: RGBA?
    public var background: RGBA?
    public var uppercase: Bool
    public var maxWords: Int
    /// Vertical centre, 0 (top) ... 1 (bottom).
    public var y: Double
    /// Show only the word being spoken instead of the whole phrase.
    public var singleWord: Bool
    public var id: String { name }

    public static let presets: [CaptionStyle] = [
        .init(name: "Classic", font: "AvenirNext-Heavy", size: 7.5, color: .white, highlight: RGBA(1, 0.92, 0.23), stroke: .black, background: nil, uppercase: true, maxWords: 3, y: 0.78, singleWord: false),
        .init(name: "One word", font: "AvenirNext-Heavy", size: 11, color: RGBA(1, 0.92, 0.23), highlight: RGBA(1, 0.92, 0.23), stroke: .black, background: nil, uppercase: true, maxWords: 1, y: 0.75, singleWord: true),
        .init(name: "Clean", font: "HelveticaNeue-Medium", size: 5.4, color: .white, highlight: .white, stroke: nil, background: RGBA(0, 0, 0, 0.62), uppercase: false, maxWords: 6, y: 0.85, singleWord: false),
        .init(name: "Teal pop", font: "AvenirNext-Heavy", size: 8, color: .white, highlight: RGBA(0.2, 0.95, 0.85), stroke: .black, background: nil, uppercase: false, maxWords: 4, y: 0.75, singleWord: false),
        .init(name: "Punch", font: "Impact", size: 10, color: .white, highlight: RGBA(1, 0.27, 0.23), stroke: .black, background: nil, uppercase: true, maxWords: 3, y: 0.7, singleWord: false),
        .init(name: "Editorial", font: "Didot-Bold", size: 7, color: .white, highlight: RGBA(1, 0.85, 0.62), stroke: nil, background: nil, uppercase: false, maxWords: 5, y: 0.8, singleWord: false),
    ]
}

public struct Transcript: Codable, Hashable, Sendable {
    public struct Word: Codable, Hashable, Sendable {
        public var text: String
        public var start: MediaTime
        public var end: MediaTime
        public init(text: String, start: MediaTime, end: MediaTime) { self.text = text; self.start = start; self.end = end }
    }
    public var language: String
    public var words: [Word]
    public init(language: String, words: [Word]) { self.language = language; self.words = words }
}
