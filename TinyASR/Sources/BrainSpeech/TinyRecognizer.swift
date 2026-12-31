import Foundation
import CTinyASR

public enum TinyError: LocalizedError {
    case missing, unsupported, decode
    public var errorDescription: String? {
        switch self {
        case .missing: "TinyASR models unavailable."
        case .unsupported: "Select English, Russian or Ukrainian for TinyASR."
        case .decode: "TinyASR could not recognize speech."
        }
    }
}

/// One owner per job. Inputs are 16 kHz mono Float32. No microphone or file writer here.
public final class TinyRecognizer {
    public struct Word: Decodable, Sendable {
        public let text: String
        public let start, end: Double
    }
    private let models: OpaquePointer
    private let directory: URL
    public init(url: URL, threads: UInt32 = 2) throws {
        directory = url.deletingLastPathComponent()
        let vad = directory.appendingPathComponent("silero_vad.onnx")
        guard let handle = tinyasr_load_file(url.path, vad.path, nil, 0) else { throw TinyError.missing }
        models = handle
        tinyasr_set_threads(handle, threads)
    }
    deinit { tinyasr_free(models) }

    public func detect(_ samples: UnsafeBufferPointer<Float>) throws -> String? {
        let data = try Data(contentsOf: directory.appendingPathComponent("tinylid.bin"))
        guard let lid = data.withUnsafeBytes({ tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) else { throw TinyError.missing }
        defer { tinylid_free(lid) }
        let vad = try Data(contentsOf: directory.appendingPathComponent("silero_vad.onnx"))
        guard vad.withUnsafeBytes({ tinylid_set_vad(lid, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }) == 0 else { throw TinyError.missing }
        var code = [CChar](repeating: 0, count: 32)
        let result = tinylid_detect(lid, samples.baseAddress, samples.count, "en,ru,uk", &code, 32, nil)
        guard result >= 0 else { throw TinyError.decode }
        return result == 0 ? nil : code.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    public func recognize(_ samples: UnsafeBufferPointer<Float>, language: String = "auto") throws -> [Word] {
        guard !samples.isEmpty else { return [] }
        let code: String
        if language == "auto" {
            guard let detected = try detect(samples) else { return [] }
            code = detected
        } else { code = language }
        guard let file = tinyasr_file_new(models, code, 4, nil, 0) else { throw TinyError.unsupported }
        defer { tinyasr_file_free(file) }
        var words: [Word] = []
        func drain() throws {
            while let json = tinyasr_file_next(file) {
                try Task.checkCancellation()
                words += try JSONDecoder().decode([Word].self, from: Data(bytes: json, count: strlen(json)))
            }
        }
        for start in stride(from: 0, to: samples.count, by: 16000) {
            try Task.checkCancellation()
            tinyasr_file_push(file, samples.baseAddress!.advanced(by: start), min(samples.count - start, 16000))
            try drain()
        }
        tinyasr_file_finish(file)
        try drain()
        return words
    }

    public final class Stream {
        private let owner: TinyRecognizer
        private let session: OpaquePointer
        private var ended = false
        private var committed = [Word]()
        private var partial = [Word]()
        var words: [Word] { committed + partial }
        private struct Event: Decodable { let type: String; let words, open, tail: [Word]? }
        public init(owner: TinyRecognizer, language: String) throws {
            self.owner = owner
            guard let session = tinyasr_session_new(owner.models, language, nil, 4, 0, nil, 0) else { throw TinyError.unsupported }
            self.session = session
        }
        deinit { tinyasr_session_free(session) }
        public func push(_ pcm: UnsafeBufferPointer<Float>) throws -> String {
            guard !ended, !pcm.isEmpty else { throw TinyError.decode }
            return try consume(tinyasr_session_push(session, pcm.baseAddress, pcm.count))
        }
        public func finish() throws -> String {
            guard !ended else { throw TinyError.decode }
            ended = true
            partial.removeAll()
            return try consume(tinyasr_session_finish(session))
        }
        private func consume(_ ptr: UnsafePointer<CChar>?) throws -> String {
            guard let ptr else { throw TinyError.decode }
            for event in try JSONDecoder().decode([Event].self, from: Data(bytes: ptr, count: strlen(ptr))) {
                switch event.type {
                case "commit": committed += (event.words ?? []); partial.removeAll()
                case "replace": committed = (event.words ?? []); partial.removeAll()
                case "partial": partial = ((event.open ?? []) + (event.tail ?? []))
                default: break
                }
            }
            return words.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
