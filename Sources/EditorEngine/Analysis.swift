import Accelerate
import AVFoundation
import CryptoKit
import EditorCore
import Speech

private func fileKey(_ path: String) -> String {
    let a = try? FileManager.default.attributesOfItem(atPath: path)
    let s = "\(path)|\(a?[.size] ?? 0)|\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    return SHA256.hash(data: Data(s.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
}

/// Reads a file's sound as mono samples, a small buffer at a time, so an hour-long file costs no more memory than a short one.
private func readMono(_ m: LoadedMedia, rate: Double, _ body: (UnsafeBufferPointer<Float>) throws -> Void) throws {
    guard let track = m.audio else { return }
    let r = try AVAssetReader(asset: m.asset)
    let o = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
    ])
    o.alwaysCopiesSampleData = false
    r.add(o)
    guard r.startReading() else { throw r.error ?? MediaError.noFrame }
    var more = true
    while more {
        try autoreleasepool {
            try Task.checkCancellation()
            guard let s = o.copyNextSampleBuffer() else { more = false; return }
            guard let b = CMSampleBufferGetDataBuffer(s) else { return }
            try b.withContiguousStorage { try $0.withMemoryRebound(to: Float.self) { try body($0) } }
        }
    }
    if r.status == .failed { throw r.error ?? MediaError.noFrame }
}

public actor LevelStore {
    public static let shared = LevelStore()
    private var tasks: [String: Task<AudioLevels, Error>] = [:]

    public func levels(for a: MediaAsset) async throws -> AudioLevels {
        let key = fileKey(a.path)
        if let t = tasks[key] { return try await t.value }
        let url = a.url
        let t = Task.detached(priority: .utility) { () throws -> AudioLevels in
            let file = AppFolders.make(AppFolders.cache.appending(path: "Levels")).appending(path: key + ".plist")
            if let d = try? Data(contentsOf: file), let l = try? PropertyListDecoder().decode(AudioLevels.self, from: d) { return l }
            let l = try Self.measure(try await MediaCache.shared.load(url))
            let e = PropertyListEncoder(); e.outputFormat = .binary
            try? e.encode(l).write(to: file, options: .atomic)
            return l
        }
        tasks[key] = t
        do { return try await t.value } catch { tasks[key] = nil; throw error }
    }

    private static func measure(_ m: LoadedMedia) throws -> AudioLevels {
        let rate = 16_000.0, bucket = 320   // 50 per second
        var peaks: [Float] = [], loud: [Float] = [], rest: [Float] = []
        // Keep levels aligned with the file's clock when its sound starts late.
        let lead = max(0, Int(m.audioRange.start.seconds * rate) / bucket)
        peaks = Array(repeating: 0, count: lead); loud = Array(repeating: -100, count: lead)
        func add(_ p: UnsafePointer<Float>, _ n: Int) {
            var peak: Float = 0, rms: Float = 0
            vDSP_maxmgv(p, 1, &peak, vDSP_Length(n)); vDSP_rmsqv(p, 1, &rms, vDSP_Length(n))
            peaks.append(min(peak, 1)); loud.append(max(-100, 20 * log10(max(rms, 1e-5))))
        }
        try readMono(m, rate: rate) { s in
            rest.append(contentsOf: s)
            var i = 0
            rest.withUnsafeBufferPointer { b in
                while i + bucket <= b.count { add(b.baseAddress! + i, bucket); i += bucket }
            }
            rest.removeFirst(i)
        }
        if !rest.isEmpty { rest.withUnsafeBufferPointer { add($0.baseAddress!, $0.count) } }
        return AudioLevels(rate: rate / Double(bucket), peaks: peaks, loudness: loud)
    }
}

/// On-device speech recognition with word timings. Audio never leaves the Mac.
public enum Transcriber {
    public static func languages() async -> [Locale] {
        await SpeechTranscriber.supportedLocales.sorted { $0.identifier < $1.identifier }
    }

    public static func transcribe(_ a: MediaAsset, language: Locale, progress: @escaping @Sendable (String, Double) -> Void) async throws -> Transcript {
        guard SpeechTranscriber.isAvailable else { throw MediaError.speech("This Mac does not support on-device transcription.") }
        var pick = await SpeechTranscriber.supportedLocale(equivalentTo: language)
        if pick == nil { pick = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US")) }
        guard let locale = pick else { throw MediaError.speech("No speech model is available for this language.") }

        let t = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            progress("Downloading the speech model (first time only)", 0)
            let p = req.progress
            let watch = Task { while !Task.isCancelled { progress("Downloading the speech model (first time only)", p.fractionCompleted); try await Task.sleep(for: .milliseconds(300)) } }
            defer { watch.cancel() }
            try await req.downloadAndInstall()
        }
        progress("Listening to \(a.name)", 0)

        let media = try await MediaCache.shared.load(a.url)
        guard media.audio != nil else { return Transcript(language: locale.identifier, words: []) }
        let tmp = AppFolders.cache.appending(path: "speech-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await Task.detached { try writePCM(media, to: tmp) }.value

        let file = try AVAudioFile(forReading: tmp)
        let offset = media.audioRange.start.seconds, total = max(a.duration.seconds, 0.1)
        let analyzer = SpeechAnalyzer(modules: [t])
        let collect = Task { () throws -> [Transcript.Word] in
            var words: [Transcript.Word] = []
            for try await r in t.results where r.isFinal {
                for run in r.text.runs {
                    let text = String(r.text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, let range = run.audioTimeRange, range.start.isNumeric, range.duration.isNumeric else { continue }
                    let s = MediaTime(seconds: range.start.seconds + offset), e = MediaTime(seconds: range.end.seconds + offset)
                    // Punctuation can arrive as its own run; attach it to the word before.
                    if text.allSatisfy(\.isPunctuation), !words.isEmpty { words[words.count - 1].text += text; continue }
                    // A run may hold several words; share its time by length.
                    let parts = text.split(whereSeparator: \.isWhitespace).map(String.init), n = Double(parts.reduce(0) { $0 + $1.count })
                    var c = s
                    for p in parts {
                        let d = (e - s).scaled(by: Double(p.count) / max(n, 1))
                        words.append(.init(text: p, start: c, end: c + d)); c += d
                    }
                }
                progress("Listening to \(a.name)", min(1, (r.range.end.seconds + offset) / total))
            }
            return words
        }
        do {
            if let end = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: end) }
            else { await analyzer.cancelAndFinishNow() }
            return Transcript(language: locale.identifier, words: try await collect.value.sorted { $0.start < $1.start })
        } catch { collect.cancel(); throw error }
    }

    private static func writePCM(_ m: LoadedMedia, to url: URL) throws {
        let f = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        try readMono(m, rate: 16_000) { s in
            guard s.count > 0, let b = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(s.count)) else { return }
            b.frameLength = AVAudioFrameCount(s.count)
            b.floatChannelData![0].update(from: s.baseAddress!, count: s.count)
            try file.write(from: b)
        }
    }
}

/// Small frames for timeline clips and library tiles, decoded one at a time and kept in a capped cache.
@MainActor public final class ThumbnailStore {
    public static let shared = ThumbnailStore()
    public static let didUpdate = Notification.Name("ThumbnailStore.didUpdate")
    private let cache: NSCache<NSString, CGImage> = { let c = NSCache<NSString, CGImage>(); c.totalCostLimit = 64 << 20; return c }()
    private var waiting: [(key: NSString, asset: MediaAsset, second: Int)] = []
    private var failed = Set<NSString>()
    private var running = false
    private var generators: [(path: String, g: AVAssetImageGenerator)] = []

    /// Returns the cached frame, or nil after queuing it. `didUpdate` is posted when new frames arrive.
    public func image(_ a: MediaAsset, second: Double) -> CGImage? {
        guard a.kind != .audio else { return nil }
        let s = a.kind == .image ? 0 : max(0, Int(second))
        let key = "\(a.path)#\(s)" as NSString
        if let i = cache.object(forKey: key) { return i }
        guard !failed.contains(key), !waiting.contains(where: { $0.key == key }) else { return nil }
        waiting.append((key, a, s))
        // Requests that scrolled away long ago are not worth decoding.
        if waiting.count > 120 { waiting.removeFirst(waiting.count - 120) }
        if !running { running = true; Task { await drain() } }
        return nil
    }

    private func drain() async {
        while let next = waiting.popLast() {
            if let i = await make(next.asset, next.second) { cache.setObject(i, forKey: next.key, cost: i.bytesPerRow * i.height) } else { failed.insert(next.key) }
            NotificationCenter.default.post(name: Self.didUpdate, object: nil)
        }
        running = false
    }

    private func make(_ a: MediaAsset, _ s: Int) async -> CGImage? {
        if a.kind == .image {
            return await Task.detached { () -> CGImage? in
                guard let src = CGImageSourceCreateWithURL(a.url as CFURL, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 320] as CFDictionary)
            }.value
        }
        let g: AVAssetImageGenerator
        if let e = generators.first(where: { $0.path == a.path }) { g = e.g } else {
            guard let m = try? await MediaCache.shared.load(a.url) else { return nil }
            g = AVAssetImageGenerator(asset: m.asset)
            g.appliesPreferredTrackTransform = true
            g.maximumSize = CGSize(width: 320, height: 320)
            g.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 1)
            g.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 1)
            generators.append((a.path, g))
            if generators.count > 4 { generators.removeFirst() }
        }
        return try? await g.image(at: CMTime(value: CMTimeValue(s), timescale: 1)).image
    }
}
