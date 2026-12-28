import Foundation

public struct ExtractiveSummaryProvider: SummaryProvider {
    public let identifier = "brain-extractive-v2"

    public init() {}

    public func synthesize(record: MeetingRecord) async throws -> MeetingSynthesis {
        let segments = record.transcript
            .filter { $0.isFinal && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.startTime < $1.startTime }

        let spans = sentenceSpans(from: segments)
        let overview = spans.prefix(3)
            .map(\.text)
            .joined(separator: " ")

        let insights = spans.flatMap(insights(for:))
        let synthesis = MeetingSynthesis(
            overview: overview.isEmpty ? "No audible speech was transcribed." : overview,
            insights: insights,
            modelIdentifier: identifier
        )
        var validated = record
        validated.synthesis = synthesis
        try MeetingValidator.validate(validated)
        return synthesis
    }

    private func insights(for span: SentenceSpan) -> [MeetingInsight] {
        let text = span.text
        let normalized = text.lowercased()
        var kinds: [InsightKind] = []

        if containsAny(normalized, ["решили", "решено", "договорились", "decided", "decision", "we will"]) {
            kinds.append(.decision)
        }
        if containsAny(normalized, ["нужно", "надо", "подготовит", "сделает", "должен", "action", "should", "will prepare"]) {
            kinds.append(.actionItem)
        }
        if text.contains("?") || containsAny(normalized, ["вопрос", "question"]) {
            kinds.append(.openQuestion)
        }
        if containsAny(normalized, ["риск", "проблем", "блокер", "risk", "blocker"]) {
            kinds.append(.risk)
        }

        guard !kinds.isEmpty else { return [] }
        let citation = TranscriptCitation(
            segmentIDs: span.segments.map(\.id),
            startTime: span.segments.first!.startTime,
            endTime: span.segments.last!.endTime
        )
        let confidences = span.segments.compactMap(\.confidence)
        let confidence = confidences.isEmpty ? nil : confidences.reduce(0, +) / Double(confidences.count)
        return kinds.map {
            MeetingInsight(kind: $0, text: text, confidence: confidence, citations: [citation])
        }
    }

    private func sentenceSpans(from segments: [TranscriptSegment]) -> [SentenceSpan] {
        var spans: [SentenceSpan] = []
        var current: [TranscriptSegment] = []

        func flush() {
            guard !current.isEmpty else { return }
            spans.append(SentenceSpan(segments: current))
            current.removeAll(keepingCapacity: true)
        }

        for segment in segments {
            if let previous = current.last {
                let continuesSentence = previous.channel == segment.channel
                    && segment.startTime - previous.endTime <= 1.5
                    && !Self.endsSentence(previous.text)
                if !continuesSentence { flush() }
            }
            current.append(segment)
        }
        flush()
        return spans
    }

    private static func endsSentence(_ text: String) -> Bool {
        guard let last = text.trimmingCharacters(in: .whitespacesAndNewlines).last else { return true }
        return ".!?…".contains(last)
    }

    private func containsAny(_ text: String, _ needles: [String]) -> Bool {
        needles.contains(where: text.contains)
    }
}

private struct SentenceSpan {
    let segments: [TranscriptSegment]

    var text: String {
        segments
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: " ")
    }
}
