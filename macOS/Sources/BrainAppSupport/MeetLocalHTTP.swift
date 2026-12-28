import Foundation
import Network

struct MeetLocalRequest: Sendable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

struct MeetLocalResponse: Sendable {
    let status: Int
    let body: Data
    var headers: [String: String] = [:]
}

enum MeetLocalHTTPError: Error { case invalid, tooLarge }

/// No chunked messages, duplicate headers or pipelining. One bounded request per connection.
enum MeetLocalHTTP {
    static func decode(_ data: Data) throws -> MeetLocalRequest? {
        guard data.count <= 36_864 else { throw MeetLocalHTTPError.tooLarge }
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
            guard data.count <= 4096 else { throw MeetLocalHTTPError.tooLarge }
            return nil
        }
        guard boundary.lowerBound <= 4096,
            let head = String(data: data[..<boundary.lowerBound], encoding: .ascii)
        else {
            throw MeetLocalHTTPError.invalid
        }
        let lines = head.components(separatedBy: "\r\n")
        let start = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
        guard start.count == 3, start[2] == "HTTP/1.1", ["POST", "OPTIONS"].contains(start[0]),
            ["/pair/request", "/pair/challenge", "/pair/complete", "/session", "/context"].contains(start[1])
        else {
            throw MeetLocalHTTPError.invalid
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw MeetLocalHTTPError.invalid }
            let name = String(line[..<colon]).lowercased()
            guard !name.isEmpty,
                name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                headers[name] == nil
            else { throw MeetLocalHTTPError.invalid }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard value.utf8.allSatisfy({ $0 >= 32 && $0 < 127 }) else { throw MeetLocalHTTPError.invalid }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil else { throw MeetLocalHTTPError.invalid }
        let length = headers["content-length"] ?? "0"
        guard !length.isEmpty, length.count <= 5, length.utf8.allSatisfy({ (48...57).contains($0) }),
            let count = Int(length), count <= 32_768
        else { throw MeetLocalHTTPError.invalid }
        let body = Data(data[boundary.upperBound...])
        guard body.count <= count else { throw MeetLocalHTTPError.invalid }
        if body.count < count { return nil }
        if start[0] == "POST", headers["content-type"] != "application/json" { throw MeetLocalHTTPError.invalid }
        return MeetLocalRequest(method: String(start[0]), path: String(start[1]), headers: headers, body: body)
    }

    static func encode(_ response: MeetLocalResponse, origin: String) -> Data {
        var fields = response.headers
        fields["Content-Type"] = "application/json"
        fields["Content-Length"] = String(response.body.count)
        fields["Connection"] = "close"
        fields["Cache-Control"] = "no-store"
        fields["Access-Control-Allow-Origin"] = origin
        fields["Access-Control-Allow-Methods"] = "POST, OPTIONS"
        fields["Access-Control-Allow-Headers"] =
            "content-type, x-brain-profile, x-brain-session, x-brain-sequence, x-brain-proof"
        fields["Access-Control-Expose-Headers"] = "x-brain-proof"
        let header =
            "HTTP/1.1 \(response.status) Response\r\n"
            + fields.sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)\r\n" }.joined() + "\r\n"
        return Data(header.utf8) + response.body
    }
}

/// Network callbacks and connection bookkeeping are confined to queue. Requests
/// are handed to the router, which serializes authentication, effects and cache.
final class MeetLocalHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "brain.meet.loopback.http")
    private let listener: NWListener
    private let origin: String
    private let handler: @Sendable (MeetLocalRequest) async -> MeetLocalResponse
    private var connections: [UUID: NWConnection] = [:]

    init(
        port: UInt16, extensionID: String,
        state: @escaping @Sendable (Bool) -> Void,
        handler: @escaping @Sendable (MeetLocalRequest) async -> MeetLocalResponse
    ) throws {
        _ = try MeetLocalIdentity(profile: UUID().uuidString, extensionID: extensionID)
        guard port > 0 else { throw MeetLocalHTTPError.invalid }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = false
        listener = try NWListener(using: parameters)
        origin = "chrome-extension://" + extensionID
        self.handler = handler
        listener.stateUpdateHandler = { status in
            switch status {
            case .ready: state(true)
            case .failed, .cancelled: state(false)
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    func start() { listener.start(queue: queue) }
    func stop() {
        queue.async { [self] in
            listener.cancel()
            for connection in connections.values { connection.cancel() }
            connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 16 else {
            connection.cancel()
            return
        }
        let id = UUID()
        connections[id] = connection
        connection.start(queue: queue)
        receive(connection, id: id, previous: Data())
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in self?.connections.removeValue(forKey: id)?.cancel() }
    }

    private func receive(_ connection: NWConnection, id: UUID, previous: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self else {
                connection.cancel()
                return
            }
            let buffer = previous + (data ?? Data())
            do {
                guard let request = try MeetLocalHTTP.decode(buffer) else {
                    if complete || error != nil {
                        connections.removeValue(forKey: id)?.cancel()
                    } else {
                        receive(connection, id: id, previous: buffer)
                    }
                    return
                }
                Task {
                    let response = await handler(request)
                    queue.async { [self] in
                        guard connections[id] != nil else { return }
                        connection.send(
                            content: MeetLocalHTTP.encode(response, origin: origin),
                            completion: .contentProcessed { [weak self] _ in
                                connection.cancel()
                                self?.connections.removeValue(forKey: id)
                            })
                    }
                }
            } catch {
                connection.cancel()
                connections.removeValue(forKey: id)
            }
        }
    }
}
