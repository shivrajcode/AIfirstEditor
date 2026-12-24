import AVFoundation
import CoreImage
import EditorCore
import ImageIO
import UniformTypeIdentifiers

extension MediaTime {
    public var cm: CMTime { CMTime(value: ticks, timescale: CMTimeScale(Self.timescale)) }
    public init(_ t: CMTime) {
        guard t.isNumeric else { self = .zero; return }
        self.init(ticks: t.convertScale(CMTimeScale(Self.timescale), method: .roundHalfAwayFromZero).value)
    }
}
extension TimeSpan { public var cm: CMTimeRange { CMTimeRange(start: start.cm, end: end.cm) } }

public enum MediaError: Error, LocalizedError {
    case unreadable(String), missing(String), noFrame, exportFailed(String), cancelled, speech(String)
    public var errorDescription: String? {
        switch self {
        case .unreadable(let n): "“\(n)” can’t be opened. Use MP4, MOV, M4V, MP3, WAV, M4A, PNG, JPG or HEIC."
        case .missing(let n): "“\(n)” has been moved or deleted. Put it back or import it again."
        case .noFrame: "There is no picture at that time."
        case .exportFailed(let m): "Export failed: \(m)"
        case .cancelled: "Cancelled."
        case .speech(let m): m
        }
    }
}

public enum AppFolders {
    /// Overridable so tests and demos never touch real projects.
    nonisolated(unsafe) public static var root: URL = {
        if let p = ProcessInfo.processInfo.environment["AIFE_HOME"] { return URL(fileURLWithPath: p) }
        return URL.applicationSupportDirectory.appending(path: "AIFirstEditor")
    }()
    public static var projects: URL { make(root.appending(path: "Projects")) }
    public static var cache: URL { make(root.appending(path: "Cache")) }
    public static func make(_ u: URL) -> URL {
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
}

/// An opened file with the few properties the timeline needs.
public struct LoadedMedia: @unchecked Sendable {
    let asset: AVURLAsset
    let video: AVAssetTrack?
    let audio: AVAssetTrack?
    let videoRange: CMTimeRange
    let audioRange: CMTimeRange
    let naturalSize: CGSize
    let transform: CGAffineTransform
}

/// Shares one opened `AVURLAsset` per file between playback, thumbnails and export.
public actor MediaCache {
    public static let shared = MediaCache()
    private var loading: [String: Task<LoadedMedia, Error>] = [:]

    public func load(_ url: URL) async throws -> LoadedMedia {
        let key = url.path
        if let t = loading[key] { return try await t.value }
        let task = Task { () throws -> LoadedMedia in
            guard FileManager.default.fileExists(atPath: key) else { throw MediaError.missing(url.lastPathComponent) }
            let a = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            do {
                let v = try await a.loadTracks(withMediaType: .video).first
                let s = try await a.loadTracks(withMediaType: .audio).first
                guard v != nil || s != nil else { throw MediaError.unreadable(url.lastPathComponent) }
                let (size, tf) = try await v?.load(.naturalSize, .preferredTransform) ?? (.zero, .identity)
                return LoadedMedia(
                    asset: a, video: v, audio: s,
                    videoRange: try await v?.load(.timeRange) ?? .zero,
                    audioRange: try await s?.load(.timeRange) ?? .zero,
                    naturalSize: size, transform: tf)
            } catch let e as MediaError { throw e } catch { throw MediaError.unreadable(url.lastPathComponent) }
        }
        loading[key] = task
        do { return try await task.value } catch {
            // Do not remember failures: the file may come back.
            loading[key] = nil
            throw error
        }
    }

    public func forget(_ url: URL) { loading[url.path] = nil }
}

public enum MediaImporter {
    public static let types: [UTType] = [.movie, .video, .mpeg4Movie, .quickTimeMovie, .audio, .mp3, .wav, .image]

    /// Reads a file's kind, length and size without decoding it.
    public static func probe(_ url: URL) async throws -> MediaAsset {
        let name = url.lastPathComponent
        guard FileManager.default.fileExists(atPath: url.path) else { throw MediaError.missing(name) }
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
            else { throw MediaError.unreadable(name) }
            let turned = (p[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
            return MediaAsset(name: name, path: url.path, kind: .image, duration: .zero, width: turned ? h : w, height: turned ? w : h)
        }
        let m = try await MediaCache.shared.load(url)
        let duration = MediaTime(try await m.asset.load(.duration))
        guard duration.ticks > 0 else { throw MediaError.unreadable(name) }
        if let v = m.video {
            guard try await v.load(.isDecodable) else { throw MediaError.unreadable(name) }
            let r = CGRect(origin: .zero, size: m.naturalSize).applying(m.transform)
            return MediaAsset(name: name, path: url.path, kind: .video, duration: duration, width: Int(r.width.rounded()), height: Int(r.height.rounded()),
                              fps: Double(try await v.load(.nominalFrameRate)), hasAudio: m.audio != nil)
        }
        return MediaAsset(name: name, path: url.path, kind: .audio, duration: duration, hasAudio: true)
    }
}

/// Still images decoded at a bounded size. A 48 MP photo would otherwise take ~190 MB.
enum StillStore {
    nonisolated(unsafe) private static let cache: NSCache<NSString, CIImage> = {
        let c = NSCache<NSString, CIImage>(); c.totalCostLimit = 128 << 20; return c
    }()
    static func image(_ path: String) -> CIImage? {
        if let i = cache.object(forKey: path as NSString) { return i }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3840, kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { return nil }
        let i = CIImage(cgImage: cg)
        cache.setObject(i, forKey: path as NSString, cost: cg.bytesPerRow * cg.height)
        return i
    }
}

/// A tiny black movie. AVFoundation only asks the compositor for frames where some video track exists,
/// so this sits under projects that contain gaps, stills or text alone.
actor BlankMovie {
    static let shared = BlankMovie()
    private var task: Task<AVURLAsset, Error>?

    func asset() async throws -> AVURLAsset {
        if let task { return try await task.value }
        let t = Task { () throws -> AVURLAsset in
            let url = AppFolders.cache.appending(path: "blank-v1.mov")
            if !FileManager.default.fileExists(atPath: url.path) { try await Self.write(url) }
            return AVURLAsset(url: url)
        }
        task = t
        do { return try await t.value } catch { task = nil; throw error }
    }

    private static func write(_ url: URL) async throws {
        let tmp = url.deletingLastPathComponent().appending(path: UUID().uuidString + ".mov")
        let w = try AVAssetWriter(outputURL: tmp, fileType: .mov)
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: nil)
        w.add(i)
        guard w.startWriting() else { throw w.error ?? MediaError.noFrame }
        w.startSession(atSourceTime: .zero)
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb else { throw MediaError.noFrame }
        CVPixelBufferLockBaseAddress(pb, [])
        memset(CVPixelBufferGetBaseAddress(pb), 0, CVPixelBufferGetDataSize(pb))
        CVPixelBufferUnlockBaseAddress(pb, [])
        for n in 0..<30 {
            while !i.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            ad.append(pb, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 30))
        }
        i.markAsFinished()
        w.endSession(atSourceTime: CMTime(value: 30, timescale: 30))
        await w.finishWriting()
        if let e = w.error { throw e }
        try? FileManager.default.moveItem(at: tmp, to: url)
    }
}
