/// Always attempt to finalize completed audio buffers, even when stream shutdown
/// fails. Kept separate so interruption ordering is testable without real capture.
enum AudioCaptureFinalization {
    static func finish<Value>(
        isolation: isolated (any Actor)? = #isolation,
        stopStream: () async throws -> Void,
        finishWriter: () async throws -> Value
    ) async throws -> (value: Value, stopFailed: Bool) {
        var stopFailed = false
        do { try await stopStream() } catch { stopFailed = true }
        return (try await finishWriter(), stopFailed)
    }
}
