import Foundation

struct AudioActivityTimeline: Equatable, Sendable {
    let intervals: [Range<TimeInterval>]

    init(silenceDetectionOutput: String, duration: TimeInterval) {
        let duration = max(0, duration)
        var silentIntervals: [Range<TimeInterval>] = []
        var silenceStart: TimeInterval?
        var sawSilenceMetric = false

        for line in silenceDetectionOutput.split(whereSeparator: \.isNewline) {
            let line = String(line)
            if let value = Self.metric("silence_start:", in: line) {
                sawSilenceMetric = true
                silenceStart = min(duration, max(0, value))
            } else if let value = Self.metric("silence_end:", in: line) {
                sawSilenceMetric = true
                let end = min(duration, max(0, value))
                let start = min(end, silenceStart ?? 0)
                if end > start {
                    silentIntervals.append(start ..< end)
                }
                silenceStart = nil
            }
        }

        if let silenceStart, duration > silenceStart {
            silentIntervals.append(silenceStart ..< duration)
        }

        guard sawSilenceMetric else {
            intervals = duration > 0 ? [0 ..< duration] : []
            return
        }

        var activeIntervals: [Range<TimeInterval>] = []
        var cursor: TimeInterval = 0
        for silence in silentIntervals.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let start = max(cursor, silence.lowerBound)
            if start > cursor {
                activeIntervals.append(cursor ..< start)
            }
            cursor = max(cursor, silence.upperBound)
        }
        if duration > cursor {
            activeIntervals.append(cursor ..< duration)
        }
        intervals = activeIntervals
    }

    init(samples: [Float], sampleRate: Double, thresholdDB: Double = -45) {
        guard sampleRate > 0, !samples.isEmpty else {
            intervals = []
            return
        }
        let windowSize = max(1, Int(sampleRate * 0.1))
        var activeWindows: [Range<TimeInterval>] = []
        for start in stride(from: 0, to: samples.count, by: windowSize) {
            let end = min(samples.count, start + windowSize)
            let meanSquare = samples[start ..< end].reduce(0.0) { partial, sample in
                partial + Double(sample * sample)
            } / Double(end - start)
            let decibels = meanSquare > 0 ? 10 * log10(meanSquare) : -.infinity
            if decibels > thresholdDB {
                activeWindows.append(Double(start) / sampleRate ..< Double(end) / sampleRate)
            }
        }
        var merged: [Range<TimeInterval>] = []
        for interval in activeWindows {
            if let previous = merged.last, interval.lowerBound - previous.upperBound <= 0.4 {
                merged[merged.count - 1] = previous.lowerBound ..< interval.upperBound
            } else {
                merged.append(interval)
            }
        }
        intervals = merged
    }

    func hasActivity(from startTime: TimeInterval, to endTime: TimeInterval) -> Bool {
        activityRange(from: startTime, to: endTime) != nil
    }

    func activityRange(from startTime: TimeInterval, to endTime: TimeInterval) -> Range<TimeInterval>? {
        let startTime = max(0, startTime)
        let endTime = max(startTime, endTime)
        let segmentDuration = endTime - startTime
        guard segmentDuration > 0 else { return nil }

        let requiredOverlap = min(0.12, max(0.02, segmentDuration * 0.1))
        return intervals
            .compactMap { interval -> Range<TimeInterval>? in
                let lowerBound = max(startTime, interval.lowerBound)
                let upperBound = min(endTime, interval.upperBound)
                guard upperBound - lowerBound >= requiredOverlap else { return nil }
                return lowerBound ..< upperBound
            }
            .max { lhs, rhs in
                (lhs.upperBound - lhs.lowerBound) < (rhs.upperBound - rhs.lowerBound)
            }
    }

    private static func metric(_ marker: String, in line: String) -> TimeInterval? {
        guard let markerRange = line.range(of: marker) else { return nil }
        let suffix = line[markerRange.upperBound...]
            .drop(while: \.isWhitespace)
            .prefix { $0.isNumber || $0 == "." || $0 == "-" }
        return TimeInterval(suffix)
    }
}
