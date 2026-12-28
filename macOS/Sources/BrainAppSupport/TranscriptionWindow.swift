import Foundation

/// Bound long-recording decoding with neighbouring context.
/// Each segment belongs to one non-overlapping core window.
struct TranscriptionWindow: Equatable, Sendable {
    static let sampleRate = 16_000
    let inputSamples: Range<Int>
    let coreSamples: Range<Int>

    var inputStart: TimeInterval { Double(inputSamples.lowerBound) / Double(Self.sampleRate) }
    var inputEnd: TimeInterval { Double(inputSamples.upperBound) / Double(Self.sampleRate) }

    static func plan(sampleCount: Int) -> [Self] {
        guard sampleCount > 0 else { return [] }
        let coreLength = 50 * sampleRate
        let contextLength = 5 * sampleRate
        return stride(from: 0, to: sampleCount, by: coreLength).map { start in
            let end = min(sampleCount, start + coreLength)
            return Self(inputSamples: max(0, start - contextLength) ..< min(sampleCount, end + contextLength),
                        coreSamples: start ..< end)
        }
    }

    func owns(start: TimeInterval, end: TimeInterval) -> Bool {
        guard start.isFinite, end.isFinite, end > start else { return false }
        let midpoint = (start + end) / 2 * Double(Self.sampleRate)
        return midpoint >= Double(coreSamples.lowerBound) && midpoint < Double(coreSamples.upperBound)
    }
}
