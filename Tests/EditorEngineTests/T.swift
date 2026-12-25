@preconcurrency import AVFoundation
import EditorCore
import Foundation
import Testing
@testable import EditorEngine

private let home: URL = {
    let u = FileManager.default.temporaryDirectory.appending(path: "aife-tests-\(ProcessInfo.processInfo.processIdentifier)")
    AppFolders.root = u
    return AppFolders.make(u)
}()

/// A 2560x1440 test clip: red for the first half, blue for the second, with a tone from 1 s to 2 s.
private func makeClip(_ name: String, seconds: Int = 4, width: Int = 2560, height: Int = 1440, transform: CGAffineTransform = .identity) async throws -> URL {
    let url = home.appending(path: name)
    try? FileManager.default.removeItem(at: url)
    let w = try AVAssetWriter(outputURL: url, fileType: .mov)
    let v = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height])
    v.transform = transform
    let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: v, sourcePixelBufferAttributes: nil)
    let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
    w.add(v); w.add(a)
    try #require(w.startWriting())
    w.startSession(atSourceTime: .zero)
    func frame(_ bgra: UInt32) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        CVPixelBufferLockBaseAddress(pb!, [])
        var c = bgra
        memset_pattern4(CVPixelBufferGetBaseAddress(pb!)!, &c, CVPixelBufferGetDataSize(pb!))
        CVPixelBufferUnlockBaseAddress(pb!, [])
        return pb!
    }
    let red = frame(0xFFE0_2020), blue = frame(0xFF20_20E0)
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    // Both tracks are fed independently: the writer may refuse one until it has more of the other.
    async let video: Void = {
        for n in 0..<(seconds * 30) {
            while !v.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            ad.append(n < seconds * 15 ? red : blue, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30))
        }
        v.markAsFinished()
    }()
    async let audio: Void = {
        for n in 0..<(seconds * 30) {
            let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1600)!
            b.frameLength = 1600
            for i in 0..<1600 { let t = Double(n * 1600 + i) / 48_000; b.floatChannelData![0][i] = (1..<2).contains(t) ? Float(sin(t * 2764)) * 0.5 : 0 }
            var s: CMSampleBuffer?
            CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt.formatDescription, sampleCount: 1600, sampleTimingEntryCount: 1,
                                 sampleTimingArray: [CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: CMTime(value: CMTimeValue(n * 1600), timescale: 48_000), decodeTimeStamp: .invalid)],
                                 sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &s)
            CMSampleBufferSetDataBufferFromAudioBufferList(s!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, bufferList: b.audioBufferList)
            while !a.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            a.append(s!)
        }
        a.markAsFinished()
    }()
    _ = try await (video, audio)
    await w.finishWriting()
    return url
}

private func pixel(_ i: CGImage, _ x: Double, _ y: Double) -> (r: Int, g: Int, b: Int) {
    var px = [UInt8](repeating: 0, count: 4)
    let g = CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    g.draw(i, in: CGRect(x: -x * Double(i.width), y: -(1 - y) * Double(i.height), width: Double(i.width), height: Double(i.height)))
    return (Int(px[0]), Int(px[1]), Int(px[2]))
}
private func s(_ v: Double) -> MediaTime { .init(seconds: v) }
private func isRed(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.r > 150 && p.b < 90 }
private func isBlue(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.b > 150 && p.r < 90 }
private func isBlack(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.r + p.g + p.b < 30 }

@Suite(.serialized) @MainActor struct EngineTests {
    @Test func cutsLayoutGapsAndTextRenderWhereTheyShould() async throws {
        let a = try await MediaImporter.probe(try await makeClip("a.mov"))
        #expect(a.width == 2560 && a.height == 1440 && a.hasAudio && abs(a.fps - 30) < 0.1)
        var p = Project(name: "t")
        p.assets = [a]
        let id = try p.append(a)
        let right = try p.split(at: s(1))[0]
        try p.trim(right, edge: .start, to: s(3))         // 0-1 red, gap 1-3, 3-4 blue
        #expect(isRed(pixel(try await FrameGrabber.image(p, at: s(0.5), maxSide: 640), 0.5, 0.5)))
        #expect(isBlack(pixel(try await FrameGrabber.image(p, at: s(2), maxSide: 640), 0.5, 0.5)))
        #expect(isBlue(pixel(try await FrameGrabber.image(p, at: s(3.5), maxSide: 640), 0.5, 0.5)))

        // Split screen: blue on the top half over red on the bottom half.
        var top = p.makeClip(a, at: .zero, source: TimeSpan(start: 2.5, end: 3.5))
        top.look.frame = NormRect(0, 0, 1, 0.5)
        try p.add(top, kind: .video, overlay: true)
        try p.update([id]) { $0.look.frame = NormRect(0, 0.5, 1, 0.5) }
        let split = try await FrameGrabber.image(p, at: s(0.5), maxSide: 640)
        #expect(isBlue(pixel(split, 0.5, 0.25))); #expect(isRed(pixel(split, 0.5, 0.75)))

        // Text sits at the requested place.
        var x = TextContent("████"); x.y = 0.25; x.x = 0.5; x.size = 20; x.animation = .none; x.shadow = false
        try p.add(Clip(content: .text(x), start: s(2), duration: s(1)), kind: .text)
        let text = try await FrameGrabber.image(p, at: s(2.5), maxSide: 640)
        #expect(pixel(text, 0.5, 0.25).g > 200); #expect(isBlack(pixel(text, 0.5, 0.75)))
    }

    @Test func rotatedPhoneFootageIsUpright() async throws {
        // Stored 640x360 with a 90° turn, as phones record portrait video.
        let url = try await makeClip("r.mov", seconds: 1, width: 640, height: 360, transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 360, ty: 0))
        let a = try await MediaImporter.probe(url)
        #expect(a.width == 360 && a.height == 640)
        var p = Project(name: "t"); p.assets = [a]; try p.append(a)
        let i = try await FrameGrabber.image(p, at: s(0.2), maxSide: 640)
        for (x, y) in [(0.02, 0.02), (0.98, 0.02), (0.02, 0.98), (0.98, 0.98)] { #expect(isRed(pixel(i, x, y))) }
    }

    @Test func everyEffectAndTransitionDraws() async throws {
        let a = try await MediaImporter.probe(try await makeClip("fx.mov", width: 640, height: 360))
        var p = Project(name: "t"); p.assets = [a]
        let id = try p.append(a)
        for k in Effect.Kind.allCases {
            try p.update([id]) { $0.look.effects = [Effect(k, amount: 0.8)] }
            #expect(!isBlack(pixel(try await FrameGrabber.image(p, at: s(0.5), maxSide: 320), 0.5, 0.5)), "\(k)")
        }
        try p.update([id]) { $0.look.effects = [Effect(.blackAndWhite, amount: 1)] }
        let g = pixel(try await FrameGrabber.image(p, at: s(0.5), maxSide: 320), 0.5, 0.5)
        #expect(abs(g.r - g.b) < 12)
        try p.update([id]) { $0.look = Look() }
        // Cut out the middle so red meets blue, then dissolve between them.
        p.removeRanges([TimeSpan(start: 1, end: 2.5)])
        let second = p.tracks[0].clips[1].id
        for k in Transition.Kind.allCases {
            try p.update([second]) { $0.transition = Transition(kind: k, duration: s(0.6)) }
            let m = pixel(try await FrameGrabber.image(p, at: s(1.3), maxSide: 320), 0.5, 0.5)
            #expect(!isBlack(m), "\(k)")
            if k == .dissolve { #expect(m.r > 60 && m.b > 60) }
        }
    }

    @Test func exports2KWithAudioAtTheRightLength() async throws {
        let a = try await MediaImporter.probe(try await makeClip("e.mov"))
        var p = Project(name: "t"); p.assets = [a]; p.canvas.aspect = .landscape
        let id = try p.append(a)
        try p.setSpeed(id, 2)
        p.captionStyle = .presets[0]
        for f in ExportSettings.Format.allCases {
            var set = ExportSettings(); set.resolution = .twoK; set.format = f
            let out = home.appending(path: "out-\(f).\(f.fileExtension)")
            try await Exporter().export(p, to: out, settings: set) { _ in }
            let r = try await MediaImporter.probe(out)
            #expect(r.width == 2560 && r.height == 1440, "\(f)")
            #expect(abs(r.duration.seconds - 2) < 0.05, "\(f) \(r.duration.seconds)")
            #expect(r.hasAudio)
            var q = Project(name: "q"); q.canvas.aspect = .landscape; q.assets = [r]; try q.append(r)
            #expect(isRed(pixel(try await FrameGrabber.image(q, at: s(0.5), maxSide: 320), 0.5, 0.5)), "\(f)")
            #expect(isBlue(pixel(try await FrameGrabber.image(q, at: s(1.5), maxSide: 320), 0.5, 0.5)), "\(f)")
        }
        let cancelled = Exporter(); cancelled.cancel()
        let out = home.appending(path: "never.mp4")
        await #expect(throws: MediaError.self) { try await cancelled.export(p, to: out, settings: ExportSettings()) { _ in } }
        #expect(!FileManager.default.fileExists(atPath: out.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix(".") && $0.hasSuffix(".mp4") }.isEmpty)
    }

    @Test func findsSilenceFromRealAudio() async throws {
        let a = try await MediaImporter.probe(try await makeClip("s.mov", width: 320, height: 180))
        let l = try await LevelStore.shared.levels(for: a)
        #expect(abs(Double(l.peaks.count) / l.rate - 4) < 0.1)
        var p = Project(name: "t"); p.assets = [a]; try p.append(a)
        let gaps = p.silences(levels: [a.id: l])
        #expect(gaps.count == 2)
        #expect(abs(gaps[0].end.seconds - 0.9) < 0.08); #expect(abs(gaps[1].start.seconds - 2.1) < 0.08)
    }

    @Test func sessionUndoSaveAndRecover() async throws {
        let url = try await makeClip("u.mov", width: 320, height: 180)
        let s1 = ProjectStore.shared.create(name: "Undo")
        await s1.importMedia([url, home.appending(path: "nope.mp4")], place: true)
        #expect(s1.notice != nil)
        #expect(s1.project.duration == s(4))
        for v in 1...5 { s1.attempt("Opacity", merge: "opacity") { p in try p.update([p.tracks[0].clips[0].id]) { $0.look.opacity = Double(v) / 10 } } }
        #expect(s1.undo()); #expect(s1.project.tracks[0].clips[0].look.opacity == 1)
        #expect(s1.redo()); #expect(s1.project.tracks[0].clips[0].look.opacity == 0.5)
        let clip = s1.project.tracks[0].clips[0].id
        try await s1.freezeFrame(clip: clip, at: s(1), duration: s(2))
        #expect(s1.project.duration == s(6))
        s1.saveNow(); s1.saveNow()
        // A damaged file must not lose the project.
        try Data("{ broken".utf8).write(to: ProjectStore.folder(s1.id).appending(path: "project.json"))
        #expect(try ProjectStore.read(s1.id).duration == s(6))
        // Media that disappears must not stop the project from opening.
        try FileManager.default.removeItem(at: url)
        await MediaCache.shared.forget(url)
        _ = try await FrameGrabber.image(s1.project, at: s(0.5), maxSide: 320)
        ProjectStore.shared.close(s1.id)
    }

    @Test func homeDrawsCoversWithoutClosingTheProject() async throws {
        let url = try await makeClip("cover.mov", width: 320, height: 180)
        let s1 = ProjectStore.shared.create(name: "Cover")
        await s1.importMedia([url], place: true)
        s1.appear(); s1.disappear()
        #expect(ProjectStore.posterIsOld(s1.id))
        await ProjectStore.shared.refresh()
        for _ in 0..<100 where ProjectStore.posterIsOld(s1.id) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(!ProjectStore.posterIsOld(s1.id))
        ProjectStore.shared.close(s1.id)
    }
}
