import Foundation
import Testing
@testable import EditorCore

private func s(_ v: Double) -> MediaTime { .init(seconds: v) }

private func sample() -> (Project, UUID) {
    var p = Project(name: "t")
    let a = MediaAsset(name: "a.mp4", path: "/a.mp4", kind: .video, duration: s(10), width: 1920, height: 1080, fps: 30, hasAudio: true)
    p.assets = [a]
    let id = try! p.append(a)
    return (p, id)
}

/// Invariants that every edit must keep.
private func check(_ p: Project, _ note: Comment = "") {
    for t in p.tracks {
        for c in t.clips {
            #expect(c.duration.ticks > 0, note)
            #expect(c.start.ticks >= 0, note)
            if let a = c.assetID.flatMap({ p.asset($0) }), a.kind != .image {
                #expect(c.sourceStart.ticks >= 0, note)
                #expect(c.sourceSpan.end.ticks <= a.duration.ticks + 48 /* rounding across many speed changes, 0.2 ms */, note)
            }
        }
        for (x, y) in zip(t.clips, t.clips.dropFirst()) { #expect(x.end <= y.start, note) }
    }
}

@Test func timeIsExactForNTSC() {
    let frame = MediaTime(ticks: MediaTime.timescale * 1001 / 24000)
    #expect(frame.ticks * 24000 == MediaTime.timescale * 1001)
    #expect(MediaTime(seconds: .nan) == .zero)
    #expect(MediaTime(seconds: .infinity) == .zero)
    #expect(s(3725.5).timecode == "01:02:05.500")
}

@Test func splitKeepsSourceContinuous() throws {
    var (p, id) = sample()
    let right = try p.split(at: s(4), ids: [id])
    let r = try #require(p.clip(right[0]))
    #expect(p.clip(id)?.duration == s(4))
    #expect(r.sourceStart == s(4)); #expect(r.duration == s(6))
    #expect(throws: EditError.self) { try p.split(at: s(4)) }
    check(p)
}

@Test func splitWithSpeed() throws {
    var (p, id) = sample()
    try p.setSpeed(id, 2)
    #expect(p.duration == s(5))
    let r = try p.split(at: s(2))
    #expect(p.clip(r[0])?.sourceStart == s(4))
    check(p)
}

@Test func rippleDeleteMovesOverlaysButKeepsMusicWhole() throws {
    var (p, id) = sample()
    let song = MediaAsset(name: "m", path: "/m", kind: .audio, duration: s(60), hasAudio: true)
    p.assets.append(song)
    let music = try p.append(song)
    let label = try p.add(Clip(content: .text(TextContent("x")), start: s(7), duration: s(1)), kind: .text)
    p.markers = [Marker(time: s(3)), Marker(time: s(8))]
    p.removeRanges([TimeSpan(start: 2, end: 5)])
    #expect(p.clip(id)?.duration == s(2))
    #expect(p.clip(label)?.start == s(4))
    #expect(p.clip(music)?.span == TimeSpan(start: 0, end: 7))
    #expect(p.markers.map(\.time) == [s(5)])
    check(p)
}

@Test func dropOnClipPushesInsteadOfOverlapping() throws {
    var (p, id) = sample()
    let r = try p.split(at: s(5))[0]
    try p.move([r], by: s(-5))
    #expect(p.clip(r)?.start == .zero)
    #expect(p.clip(id)?.start == s(5))
    check(p)
}

@Test func trimStopsAtMediaAndNeighbours() throws {
    var (p, id) = sample()
    let r = try p.split(at: s(5))[0]
    try p.trim(r, edge: .start, to: s(6))
    try p.trim(id, edge: .end, to: s(9))
    #expect(p.clip(id)?.end == s(6))
    try p.trim(r, edge: .end, to: s(99))
    #expect(p.clip(r)?.end == s(10))
    try p.trim(id, edge: .start, to: s(-5))
    #expect(p.clip(id)?.start == .zero)
    check(p)
}

@Test func detachedAudioStaysLinked() throws {
    var (p, id) = sample()
    try p.detachAudio(id)
    #expect(p.clip(id)?.volume == 0)
    let r = try p.split(at: s(3), ids: [id])
    #expect(r.count == 2)
    try p.delete([r[0]], ripple: false)
    #expect(p.tracks.flatMap(\.clips).count == 2)
    #expect(throws: EditError.self) { try p.detachAudio(id) }
    check(p)
}

@Test func freezeFrameOpensGap() throws {
    var (p, id) = sample()
    let img = MediaAsset(name: "f", path: "/f.png", kind: .image, duration: .zero)
    try p.insertFreeze(of: id, image: img, at: s(4), duration: s(2))
    #expect(p.duration == s(12)); #expect(p.tracks[0].clips.count == 3)
    check(p)
}

@Test func silenceRemovalAndCaptions() throws {
    var (p, id) = sample()
    // Speech at 1-3 s and 6-8 s, room tone elsewhere.
    let loud: [Float] = (0..<500).map { i in (50..<150).contains(i) || (300..<400).contains(i) ? -15 : -70 }
    let a = p.assets[0].id
    let gaps = p.silences(levels: [a: AudioLevels(rate: 50, peaks: [], loudness: loud)])
    #expect(gaps.count == 3)
    func w(_ t: String, _ x: Double, _ y: Double) -> Transcript.Word { .init(text: t, start: s(x), end: s(y)) }
    p.transcripts[a.uuidString] = Transcript(language: "en", words: [w("Hello", 1, 1.5), w("um", 1.6, 1.9), w("there.", 2, 2.9), w("Bye", 6, 7.8)])
    p.removeRanges(gaps)
    #expect(abs(p.duration.seconds - 4.4) < 0.1)
    #expect(p.timelineWords.map(\.text) == ["Hello", "um", "there.", "Bye"])
    #expect(try p.generateCaptions() == 2)
    #expect(p.fillerWords.count == 1)
    try p.removeWords([1])
    #expect(p.timelineWords.map(\.text) == ["Hello", "there.", "Bye"])
    #expect(!p.tracks.flatMap(\.clips).compactMap(\.captionWords).flatMap { $0 }.contains { $0.text == "um" })
    #expect(p.clip(id) != nil)
    check(p)
}

@Test func saveRoundTrip() throws {
    var (p, _) = sample()
    try p.add(Clip(content: .text(TextContent("héllo")), start: s(1), duration: s(2)), kind: .text)
    let e = JSONEncoder(), d = JSONDecoder()
    #expect(try d.decode(Project.self, from: e.encode(p)) == p)
}

/// Thousands of random edits: nothing may trap, overlap, or run past its source media.
@Test(arguments: 0..<20) func randomEditsKeepInvariants(seed: Int) throws {
    var rng = SplitMix(state: UInt64(seed) &* 7919 &+ 1)
    var (p, _) = sample()
    let song = MediaAsset(name: "m", path: "/m", kind: .audio, duration: s(30), hasAudio: true)
    let img = MediaAsset(name: "i", path: "/i.png", kind: .image, duration: .zero)
    p.assets += [song, img]
    for step in 0..<300 {
        let all = p.tracks.flatMap(\.clips).map(\.id)
        let id = all.randomElement(using: &rng) ?? UUID()
        let t = s(Double.random(in: -2...20, using: &rng))
        switch Int.random(in: 0..<14, using: &rng) {
        case 0: _ = try? p.split(at: t)
        case 1: if all.count > 3 { try? p.delete([id], ripple: .random(using: &rng)) }
        case 2: p.removeRanges([TimeSpan(t, t + s(.random(in: 0...1, using: &rng)))])
        case 3: try? p.trim(id, edge: .start, to: t)
        case 4: try? p.trim(id, edge: .end, to: t)
        case 5: try? p.move([id], by: t - s(9), toTrack: Int.random(in: 0..<4, using: &rng))
        case 6: if all.count < 40 { _ = try? p.duplicate([id]) }
        case 7: try? p.setSpeed(id, .random(in: 0.25...4, using: &rng))
        case 8: try? p.detachAudio(id)
        case 9: if all.count < 40 { _ = try? p.append(p.assets.randomElement(using: &rng)!) }
        case 10: _ = try? p.add(Clip(content: .text(TextContent("t")), start: t, duration: s(1)), kind: .text)
        case 11: try? p.trimToPlayhead(id, edge: .start, at: t, ripple: true)
        case 12: try? p.insertFreeze(of: id, image: MediaAsset(name: "f", path: "/f", kind: .image, duration: .zero), at: t, duration: s(0.5))
        default: try? p.unlink([id])
        }
        check(p, "seed \(seed) step \(step)")
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

/// Cuts and speed changes move captions; they never rewrite wording the person edited or show captions they hid.
@Test func handEditedCaptionsSurviveCutsAndSpeed() throws {
    var (p, id) = sample()
    let a = p.assets[0].id
    func w(_ t: String, _ x: Double, _ y: Double) -> Transcript.Word { .init(text: t, start: s(x), end: s(y)) }
    p.transcripts[a.uuidString] = Transcript(language: "en", words: [w("Helo", 1, 2), w("um", 2, 3), w("there.", 3, 4), w("Bye", 6, 8)])
    #expect(try p.generateCaptions() == 2)
    let ti = try #require(p.tracks.firstIndex { $0.kind == .caption })
    var words = try #require(p.tracks[ti].clips[0].captionWords)
    words[0].text = "Hello"
    p.tracks[ti].clips[0].content = .caption(words)
    p.tracks[ti].isHidden = true
    func text() -> [[String]] { p.tracks[ti].clips.map { $0.captionWords!.map(\.text) } }

    try p.removeWords([1])
    #expect(text() == [["Hello", "there."], ["Bye"]])
    #expect(p.tracks[ti].clips[0].span == TimeSpan(start: 1, end: 3))
    #expect(p.tracks[ti].clips[1].span == TimeSpan(start: 5, end: 7))

    // The main clip is now two pieces, 0-2 s and 2-9 s.
    try p.setSpeed(id, 2)
    #expect(text() == [["Hello", "there."], ["Bye"]])
    #expect(p.tracks[ti].clips[0].span == TimeSpan(start: 0.5, end: 2))
    #expect(p.tracks[ti].clips[0].captionWords?.map(\.start) == [s(0), s(0.5)])
    #expect(p.tracks[ti].clips[1].span == TimeSpan(start: 4, end: 6))
    #expect(p.tracks[ti].isHidden)
    check(p)
}
