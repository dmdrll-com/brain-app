import Foundation

public enum SpeechModel: String, Sendable {
    case tiny
    public static var selected: Self { .tiny }
    public var title: String { "Telegram TinyASR" }
    public func url() throws -> URL {
        guard let model = Bundle.main.url(forResource: "en-ru-uk", withExtension: "tzf") else { throw TinyError.missing }
        return model
    }
}

public enum SpeechWindows {
    // Cut long 16 kHz inputs near a low-energy pause in the last five seconds.
    public static func cut(_ samples: UnsafeBufferPointer<Float>) -> Int {
        guard samples.count >= 480_000 else { return samples.count }
        var best = 480_000
        var minimum = Float.greatestFiniteMagnitude
        for start in stride(from: 400_000, through: 478_400, by: 800) {
            var sum: Float = 0
            for i in start..<(start + 1600) { sum += samples[i] * samples[i] }
            if sum <= minimum { best = start + 800; minimum = sum }
        }
        return best
    }

    public static func ranges(_ samples: [Float]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + 480_000)
            let count = end == samples.count ? end - start : samples[start..<end].withUnsafeBufferPointer { cut($0) }
            ranges.append(start..<(start + count))
            start += count
        }
        return ranges
    }
}
