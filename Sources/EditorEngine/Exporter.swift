import AVFoundation
import EditorCore

public struct ExportSettings: Sendable, Hashable {
    public enum Format: String, CaseIterable, Sendable {
        case h264 = "MP4 (H.264)", hevc = "MP4 (HEVC)", prores = "MOV (ProRes 422)"
        public var fileExtension: String { self == .prores ? "mov" : "mp4" }
    }
    public enum Quality: String, CaseIterable, Sendable { case small = "Small file", standard = "Standard", high = "High" }
    public enum Resolution: Int, CaseIterable, Sendable {
        case hd = 720, fullHD = 1080, twoK = 1440, fourK = 2160
        public var title: String { switch self { case .hd: "720p"; case .fullHD: "1080p"; case .twoK: "2K (1440p)"; case .fourK: "4K (2160p)" } }
    }
    public var format: Format = .h264
    public var quality: Quality = .high
    public var resolution: Resolution = .fullHD
    public var audio = true
    public init() {}

    public func bitrate(width: Int, height: Int, fps: Double) -> Int {
        let bpp = switch quality { case .small: 0.05; case .standard: 0.09; case .high: 0.15 }
        return Int(Double(width * height) * fps * bpp * (format == .hevc ? 0.65 : 1))
    }
    public func estimatedBytes(_ p: Project) -> Int64 {
        let s = p.canvas.size(shortSide: resolution.rawValue)
        // ProRes 422 averages about 2.4 bits per pixel.
        let video = format == .prores ? Double(s.width * s.height) * p.canvas.fps * 2.4 : Double(bitrate(width: s.width, height: s.height, fps: p.canvas.fps))
        return Int64((video + 192_000) / 8 * p.duration.seconds)
    }
}

/// Reads finished frames from the compositor and feeds the hardware encoder.
public final class Exporter: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    public init() {}
    public func cancel() { lock.withLock { stopped = true } }
    private var isStopped: Bool { lock.withLock { stopped } }

    public func export(_ p: Project, to url: URL, settings s: ExportSettings, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard p.duration > .zero else { throw MediaError.exportFailed("the timeline is empty.") }
        for a in p.assets where p.tracks.contains(where: { $0.clips.contains { $0.assetID == a.id } }) {
            guard FileManager.default.fileExists(atPath: a.path) else { throw MediaError.missing(a.name) }
        }
        let folder = url.deletingLastPathComponent()
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           free > 0, free < s.estimatedBytes(p) + 200_000_000 { throw MediaError.exportFailed("there is not enough free disk space.") }

        let size = p.canvas.size(shortSide: s.resolution.rawValue)
        let timeline = try await Timeline(p)
        guard let vc = timeline.videoComposition(p, size: size) else { throw MediaError.exportFailed("the timeline is empty.") }

        let reader = try AVAssetReader(asset: timeline.composition)
        reader.timeRange = TimeSpan(.zero, p.duration).cm
        let vOut = AVAssetReaderVideoCompositionOutput(videoTracks: try await timeline.composition.loadTracks(withMediaType: .video),
                                                       videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vOut.videoComposition = vc
        vOut.alwaysCopiesSampleData = false
        reader.add(vOut)

        // Encode next to the destination and swap in at the end, so a failed export never leaves a broken file.
        let tmp = folder.appending(path: ".\(UUID().uuidString).\(s.format.fileExtension)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let writer = try AVAssetWriter(outputURL: tmp, fileType: s.format == .prores ? .mov : .mp4)
        writer.shouldOptimizeForNetworkUse = s.format != .prores
        var v: [String: Any] = [
            AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
        ]
        if s.format == .prores { v[AVVideoCodecKey] = AVVideoCodecType.proRes422 } else {
            v[AVVideoCodecKey] = s.format == .hevc ? AVVideoCodecType.hevc : .h264
            v[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: s.bitrate(width: size.width, height: size.height, fps: p.canvas.fps),
                AVVideoExpectedSourceFrameRateKey: Int(p.canvas.fps.rounded()),
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
            ] as [String: Any]
        }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: v)
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { throw MediaError.exportFailed("this Mac can’t encode \(s.format.rawValue) at that size.") }
        writer.add(vIn)

        var sound: (AVAssetReaderAudioMixOutput, AVAssetWriterInput)?
        let audioTracks = try await timeline.composition.loadTracks(withMediaType: .audio)
        if s.audio, !audioTracks.isEmpty {
            let o = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
            o.audioMix = timeline.audioMix(p)
            o.audioTimePitchAlgorithm = .spectral
            o.alwaysCopiesSampleData = false
            let i = AVAssetWriterInput(mediaType: .audio, outputSettings: s.format == .prores
                ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false]
                : [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])
            i.expectsMediaDataInRealTime = false
            reader.add(o); writer.add(i)
            sound = (o, i)
        }

        guard reader.startReading() else { throw MediaError.exportFailed(reader.error?.localizedDescription ?? "the timeline could not be read.") }
        guard writer.startWriting() else { throw MediaError.exportFailed(writer.error?.localizedDescription ?? "the file could not be created.") }
        writer.startSession(atSourceTime: .zero)

        let total = p.duration.seconds
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await self.pump(vOut, vIn, "export.video") { progress(min(0.99, $0 / total)) } }
            if let (o, i) = sound { g.addTask { await self.pump(o, i, "export.audio") { _ in } } }
        }
        if isStopped {
            reader.cancelReading(); writer.cancelWriting()
            throw MediaError.cancelled
        }
        guard reader.status == .completed else {
            writer.cancelWriting()
            throw MediaError.exportFailed(reader.error?.localizedDescription ?? "a frame could not be drawn.")
        }
        writer.endSession(atSourceTime: p.duration.cm)
        await writer.finishWriting()
        guard writer.status == .completed else { throw MediaError.exportFailed(writer.error?.localizedDescription ?? "the file could not be finished.") }
        if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) }
        else { try FileManager.default.moveItem(at: tmp, to: url) }
        progress(1)
    }

    private func pump(_ out: AVAssetReaderOutput, _ into: AVAssetWriterInput, _ label: String, at: @escaping @Sendable (Double) -> Void) async {
        struct Box: @unchecked Sendable { let o: AVAssetReaderOutput; let i: AVAssetWriterInput }
        let b = Box(o: out, i: into)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            nonisolated(unsafe) var finished = false
            b.i.requestMediaDataWhenReady(on: DispatchQueue(label: label, qos: .userInitiated)) {
                while b.i.isReadyForMoreMediaData && !finished {
                    let more = autoreleasepool { () -> Bool in
                        guard !self.isStopped, let s = b.o.copyNextSampleBuffer() else { return false }
                        at(CMSampleBufferGetPresentationTimeStamp(s).seconds)
                        return b.i.append(s)
                    }
                    if !more {
                        finished = true
                        b.i.markAsFinished()
                        done.resume()
                    }
                }
            }
        }
    }
}
