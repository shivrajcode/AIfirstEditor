import Foundation

/// Exact time on the timeline.
///
/// 240 000 ticks per second divides evenly by 24, 25, 30, 50 and 60 fps, by the NTSC rates
/// (23.976, 29.97, 59.94) and by 48 kHz audio, so cuts never drift the way `Double` seconds do.
public struct MediaTime: Hashable, Comparable, Codable, Sendable {
    public static let timescale: Int64 = 240_000
    public var ticks: Int64

    public init(ticks: Int64) { self.ticks = ticks }

    /// Non-finite and absurd values (which an AI tool call could contain) are clamped, never trapped on.
    public init(seconds: Double) {
        guard seconds.isFinite else { ticks = 0; return }
        let limit = 60.0 * 60 * 24 * 30
        ticks = Int64((min(max(seconds, -limit), limit) * Double(Self.timescale)).rounded())
    }

    public init(from decoder: Decoder) throws { ticks = try decoder.singleValueContainer().decode(Int64.self) }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(ticks)
    }

    public static let zero = MediaTime(ticks: 0)
    public var seconds: Double { Double(ticks) / Double(Self.timescale) }

    public static func < (a: Self, b: Self) -> Bool { a.ticks < b.ticks }
    public static func + (a: Self, b: Self) -> Self { .init(ticks: a.ticks + b.ticks) }
    public static func - (a: Self, b: Self) -> Self { .init(ticks: a.ticks - b.ticks) }
    public static func += (a: inout Self, b: Self) { a.ticks += b.ticks }
    public static func -= (a: inout Self, b: Self) { a.ticks -= b.ticks }
    public func scaled(by f: Double) -> Self { .init(ticks: Int64((Double(ticks) * f).rounded())) }

    /// Nearest frame boundary at `fps`.
    public func snapped(toFPS fps: Double) -> Self {
        guard fps > 0 else { return self }
        let frame = Double(Self.timescale) / fps
        return .init(ticks: Int64(((Double(ticks) / frame).rounded() * frame).rounded()))
    }

    public var clock: String {
        let s = max(0, Int(seconds))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    public var timecode: String {
        let ms = max(0, Int((seconds * 1000).rounded()))
        return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

public struct TimeSpan: Hashable, Codable, Sendable {
    public var start: MediaTime
    public var end: MediaTime
    public init(_ start: MediaTime, _ end: MediaTime) { self.start = start; self.end = max(start, end) }
    public init(start: Double, end: Double) { self.init(.init(seconds: start), .init(seconds: end)) }
    public var duration: MediaTime { end - start }
    public var isEmpty: Bool { end <= start }
    public func contains(_ t: MediaTime) -> Bool { t >= start && t < end }
    public func overlaps(_ o: TimeSpan) -> Bool { start < o.end && o.start < end }

    /// Sorted, non-overlapping version of `spans`.
    public static func merged(_ spans: [TimeSpan]) -> [TimeSpan] {
        var out: [TimeSpan] = []
        for s in spans.filter({ !$0.isEmpty }).sorted(by: { $0.start < $1.start }) {
            if let last = out.last, s.start <= last.end {
                out[out.count - 1].end = max(last.end, s.end)
            } else { out.append(s) }
        }
        return out
    }
}
