import Foundation
import CryptoKit

public enum BrainDraftError: Error, Equatable, Sendable {
    case absolutePathNotAllowed
    case pathTraversalNotAllowed
    case markdownFileRequired
}

public struct BrainChangeProposal: Equatable, Sendable {
    public let relativePath: String
    public let markdown: String
    public let approvalKey: String

    public init(relativePath: String, markdown: String, approvalKey: String) {
        self.relativePath = relativePath
        self.markdown = markdown
        self.approvalKey = approvalKey
    }
}

public enum BrainPathPolicy {
    public static func validate(relativePath: String) throws {
        let path = NSString(string: relativePath)
        guard !path.isAbsolutePath else { throw BrainDraftError.absolutePathNotAllowed }

        let components = path.pathComponents
        guard !components.contains("..") else { throw BrainDraftError.pathTraversalNotAllowed }
        guard relativePath.lowercased().hasSuffix(".md") else { throw BrainDraftError.markdownFileRequired }
    }
}

public enum BrainDraftRenderer {
    public static func proposal(for record: MeetingRecord, relativePath: String) throws -> BrainChangeProposal {
        try BrainPathPolicy.validate(relativePath: relativePath)
        try MeetingValidator.validate(record)

        let markdown = render(record)
        let digest = SHA256.hash(data: Data(markdown.utf8)).map { String(format: "%02x", $0) }.joined()
        let approvalKey = "brain:\(record.id.description):schema-\(record.schemaVersion):\(digest)"
        return BrainChangeProposal(relativePath: relativePath, markdown: markdown, approvalKey: approvalKey)
    }

    public static func render(_ record: MeetingRecord, noteID: MeetingID? = nil) -> String {
        var lines: [String] = [
            "---",
            "type: meeting",
            "brain_id: \((noteID ?? record.id).description)",
            "started: \(iso8601(record.startedAt))",
            "ended: \(record.endedAt.map(iso8601) ?? "")",
            "source: brain-local-package",
            "evidence: brain://meeting/\(record.id.description)",
            "---",
            "",
            "# \(record.title)",
            ""
        ]

        if let name = record.recognitionModel, let seconds = record.recognitionDuration {
            lines += ["*\(name) · \(String(format: "%.1f", seconds)) s*", ""]
        }
        if !record.participants.isEmpty {
            lines.append("Participants: \(record.participants.joined(separator: ", "))")
            lines.append("")
        }

        if let context = record.captureContext {
            lines += ["Context source: \(context.source). Visible participant hints are not speaker identities.", ""]
            if let warnings = context.captureWarnings, !warnings.isEmpty {
                lines += ["## Capture warnings", ""] + warnings.map { "- \($0)" } + [""]
            }
            if !context.gaps.isEmpty {
                lines += ["## Capture gaps", ""]
                for gap in context.gaps {
                    lines.append("- [\(clock(gap.start))–\(gap.end.map(clock) ?? "open")] No audio captured: \(gap.reason)")
                }
                lines.append("")
            }
        }

        if let synthesis = record.synthesis {
            lines += ["## Summary", "", synthesis.overview, ""]

            for kind in InsightKind.allCases {
                let insights = synthesis.insights.filter { $0.kind == kind }
                guard !insights.isEmpty else { continue }
                lines += ["## \(heading(for: kind))", ""]
                for insight in insights {
                    var item = "- \(insight.text)"
                    if let owner = insight.owner { item += " — @\(owner)" }
                    if let dueDate = insight.dueDate { item += " (due \(dateOnly(dueDate)))" }
                    let citations = insight.citations.map(citationLabel).joined(separator: ", ")
                    item += " [\(citations)]"
                    lines.append(item)
                }
                lines.append("")
            }
        }

        lines += [
            "## Transcript",
            ""
        ]

        if record.transcript.isEmpty {
            lines.append("No speech was transcribed.")
            lines.append("")
        } else {
            for segment in record.transcript.sorted(by: transcriptOrder) {
                let speaker = segment.speakerLabel.map { " \($0)" } ?? ""
                lines.append("- [\(clock(segment.startTime))–\(clock(segment.endTime))] \(segment.channel.rawValue)\(speaker): \(segment.text)")
            }
            lines.append("")
        }

        lines += [
            "<!-- brain:\(record.id.description) -->",
            ""
        ]
        return lines.joined(separator: "\n")
    }

    private static func heading(for kind: InsightKind) -> String {
        switch kind {
        case .decision: "Decisions"
        case .actionItem: "Actions"
        case .openQuestion: "Open questions"
        case .risk: "Risks"
        case .fact: "Facts"
        case .project: "Projects"
        }
    }

    private static func citationLabel(_ citation: TranscriptCitation) -> String {
        "\(clock(citation.startTime))–\(clock(citation.endTime))"
    }

    private static func transcriptOrder(_ lhs: TranscriptSegment, _ rhs: TranscriptSegment) -> Bool {
        if lhs.startTime == rhs.startTime { return lhs.id.uuidString < rhs.id.uuidString }
        return lhs.startTime < rhs.startTime
    }

    private static func clock(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval.rounded(.down)))
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }

    private static func iso8601(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func dateOnly(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
