import Foundation
import EditorEngine

enum SoundEffects: String, CaseIterable {
    case whoosh = "Whoosh", pop = "Pop", click = "Click", ding = "Ding"
    case riser = "Riser", impact = "Impact", glitch = "Glitch", shutter = "Camera shutter"

    @concurrent static func files() async throws -> [URL] {
        let folder = AppFolders.root.appending(path: "Sounds")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try allCases.map { effect in
            try Task.checkCancellation()
            let url = folder.appending(path: effect.rawValue + ".wav")
            if !FileManager.default.fileExists(atPath: url.path) {
                try effect.render().write(to: url, options: .atomic)
            }
            return url
        }
    }

    private func render() -> Data {
        let length: Double = switch self {
        case .whoosh: 0.78
        case .pop: 0.21
        case .click: 0.095
        case .ding: 1.85
        case .riser: 2.4
        case .impact: 1.32
        case .glitch: 0.46
        case .shutter: 0.39
        }
        let count = Int(length * 48000)
        let tau = 2 * Double.pi
        var low = 0.0, mid = 0.0, seed: UInt32 = 28371
        var samples = [Double](), weights = [Double]()
        for i in 0..<count {
            let t = Double(i) / 48000, x = Double(i) / Double(count - 1)
            seed = seed &* 1664525 &+ 1013904223
            let noise = Double(seed) / 2147483648 - 1
            low += 0.034 * (noise - low)
            mid += (0.11 + 0.32 * x) * (noise - mid)
            let band = mid - low
            func ring(_ hz: Double, _ decay: Double) -> Double {
                sin(tau * hz * t) * exp(-decay * t)
            }
            let value: Double
            switch self {
            case .whoosh:
                let swell = exp(-32 * pow(x - 0.53, 2))
                value = swell * (band + low * 2 + 0.09 * sin(tau * (380 - 190 * t) * t))
            case .pop:
                let phase = tau * (340 * t + 9 * exp(-60 * t))
                value = (sin(phase) + 0.18 * sin(2 * phase)) * exp(-28 * t)
            case .click:
                value = ring(1620, 105) + 0.55 * ring(3270, 160) + noise * exp(-220 * t)
            case .ding:
                value = ring(1046.5, 3.6) + 0.34 * ring(2097, 5) + 0.16 * ring(3190, 9)
            case .riser:
                let phase = tau * 66 * (exp(1.32 * t) - 1) / 1.32
                value = x * x * (band + 0.23 * sin(phase) + 0.12 * sin(phase * 1.506))
            case .impact:
                let body = sin(tau * (49 * t - 5 * exp(-34 * t)))
                value = body * exp(-5 * t) + low * exp(-4 * t) + band * 2 * exp(-56 * t)
            case .glitch:
                let step = Int(t * 20), beat = (t * 20).truncatingRemainder(dividingBy: 1)
                let hz = [740.0, 110, 1480, 0, 370, 185, 930, 220, 110, 0][step]
                value = sin(.pi * beat) * (tanh(4 * sin(tau * hz * t)) + band * 0.55)
            case .shutter:
                func snap(_ start: Double, _ hz: Double) -> Double {
                    let u = t - start
                    guard u > 0 else { return 0 }
                    return min(1, u * 1500) * (band * 3 + sin(tau * hz * u)) * exp(-65 * u)
                }
                value = snap(0, 690) + 0.48 * snap(0.028, 2300) + snap(0.144, 420) + 0.4 * snap(0.17, 1130)
            }
            let fade = min(1, t / 0.0015, (1 - x) * length / 0.025)
            weights.append(fade)
            samples.append(value * fade)
        }
        // Remove DC through the same envelope so both endpoints stay at zero.
        let dc = samples.reduce(0, +) / weights.reduce(0, +)
        for i in samples.indices { samples[i] -= weights[i] * dc }
        let gain = 27000 / max(0.001, samples.map { abs($0) }.max()!)
        var data = Data("RIFF".utf8)
        func write<T: FixedWidthInteger>(_ number: T) {
            withUnsafeBytes(of: number.littleEndian) { data.append(contentsOf: $0) }
        }
        write(UInt32(36 + count * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        write(UInt32(16))
        write(UInt16(1))
        write(UInt16(1))
        write(UInt32(48000))
        write(UInt32(96000))
        write(UInt16(2))
        write(UInt16(16))
        data.append(contentsOf: "data".utf8)
        write(UInt32(count * 2))
        for sample in samples { write(Int16((sample * gain).rounded())) }
        return data
    }
}
