#if os(macOS) || os(iOS) || os(watchOS)
import Foundation
import CryptoKit

/// One grant per device. Google credentials never go to the trigger service.
actor DriveRemote {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data,HTTPURLResponse)
    private let transport: Transport
    private let id: UUID
    private var tokens: DriveOAuth.Tokens?
    private var expires = Date.distantPast
    private var stopped = false
    init(id: UUID, tokens: DriveOAuth.Tokens? = nil, transport: @escaping Transport = { request in
        let (data,response) = try await DriveOAuth.http.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DriveFailure.unavailable }
        return (data,http)
    }) {
        self.id = id
        self.transport = transport
        self.tokens = tokens
        if let tokens { expires = Date().addingTimeInterval(TimeInterval(tokens.expires_in) - 60) }
    }
    func cancel() { stopped = true; tokens = nil }
    func liveAccess() async throws -> (String, Date) {
        let token = try await access(minimumLife: 600)
        return (token, expires)
    }
    private func access(minimumLife: TimeInterval = 0) async throws -> String {
        try Task.checkCancellation()
        guard !stopped else { throw DriveFailure.cancelled }
        if let tokens, expires.timeIntervalSinceNow > minimumLife { return tokens.access_token }
        #if os(watchOS)
        // The phone never sends a refresh token to Watch.
        throw DriveFailure.signIn
        #else
        let new = try await DriveOAuth.exchange(["grant_type":"refresh_token","refresh_token":DriveOAuth.refreshToken(id)])
        try Task.checkCancellation()
        guard !stopped else { throw DriveFailure.cancelled }
        if let next = new.refresh_token { try DriveOAuth.save(next,id:id) }
        tokens = new
        expires = Date().addingTimeInterval(TimeInterval(new.expires_in) - 60)
        return new.access_token
        #endif
    }
    private func call(_ path: String, query: [String:String], method: String = "GET",
                      body: Data? = nil, type: String = "application/json", match: String? = nil,
                      allow: Set<Int> = [200]) async throws -> (Data,HTTPURLResponse) {
        try Task.checkCancellation()
        guard !stopped else { throw DriveFailure.cancelled }
        var url = URLComponents(string:"https://www.googleapis.com/" + path)!
        url.queryItems = query.map { URLQueryItem(name:$0.key,value:$0.value) }
        var request = URLRequest(url:url.url!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:25)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue(type,forHTTPHeaderField:"Content-Type") }
        if let match { request.setValue(match,forHTTPHeaderField:"If-Match") }
        let bearer = try await access()
        try Task.checkCancellation()
        guard !stopped else { throw DriveFailure.cancelled }
        request.setValue("Bearer " + bearer,forHTTPHeaderField:"Authorization")
        let result = try await transport(request)
        try Task.checkCancellation()
        guard !stopped else { throw DriveFailure.cancelled }
        switch result.1.statusCode {
        case 401: tokens = nil; throw DriveFailure.signIn
        case 412: throw DriveFailure.remoteChanged
        case let code where allow.contains(code): return result
        default: throw DriveFailure.unavailable
        }
    }

    private static func valid(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
    private struct File: Decodable {
        let id: String
        let trashed: Bool
        let mimeType: String
        let ownedByMe: Bool
        let shared: Bool
        let parents: [String]?
        let sha256Checksum, size: String?
        let appProperties: [String:String]?
        var privateFolder: Bool {
            DriveRemote.valid(id) && !trashed && ownedByMe && !shared && mimeType == "application/vnd.google-apps.folder"
                && appProperties?["brainDrive"] == "v1"
        }
    }
    private static let fields = "id,trashed,ownedByMe,shared,mimeType,parents,sha256Checksum,size,appProperties"
    func folder(existing: String? = nil) async throws -> String {
        let data = try await call("drive/v3/files",query:[
            "q":"trashed = false and mimeType = 'application/vnd.google-apps.folder' and 'me' in owners and appProperties has { key='brainDrive' and value='v1' }",
            "fields":"files(" + Self.fields + ")", "spaces":"drive", "orderBy":"createdTime"
        ]).0
        struct List: Decodable { let files:[File] }
        let found = try JSONDecoder().decode(List.self,from:data).files
        if let file = found.first(where:{ $0.privateFolder && (existing == nil || existing == $0.id) }) { return file.id }
        guard existing == nil else { throw DriveFailure.remoteChanged }
        let metadata = try JSONSerialization.data(withJSONObject:["name":"Brain","mimeType":"application/vnd.google-apps.folder",
                                                                 "appProperties":["brainDrive":"v1"]] as [String:Any])
        let response = try await call("drive/v3/files",query:["fields":Self.fields],method:"POST",body:metadata)
        let folder = try JSONDecoder().decode(File.self,from:response.0)
        guard folder.privateFolder else { throw DriveFailure.remoteChanged }
        return folder.id
    }

    struct Receipt: Codable {
        let fileID: String
        var confirmedHash: String?
        var number = 0
    }
    func reserve() async throws -> Receipt {
        struct IDs: Decodable { let ids: [String] }
        let data = try await call("drive/v3/files/generateIds",query:["count":"1","space":"drive"]).0
        guard let file = try JSONDecoder().decode(IDs.self,from:data).ids.first, Self.valid(file) else { throw DriveFailure.unavailable }
        return Receipt(fileID:file)
    }
    static func checksum(_ bytes: Data) -> String {
        SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
    }

    /// An upload response, a local write or a timer alone is never a receipt.
    func confirm(_ bytes: Data, name: String, folder: String, previous: Receipt,
                 session: UUID, part: Int) async throws -> Receipt {
        let fileID = previous.fileID, sid = session.uuidString.lowercased()
        guard Self.valid(folder), Self.valid(fileID), !bytes.isEmpty, part > previous.number else { throw DriveFailure.unconfirmed }
        let hash = Self.checksum(bytes)
        // Refresh credentials once, then overlap the two preflight reads.
        // Both checks must still pass before any upload.
        _ = try await access()
        let path = "drive/v3/files/" + fileID
        async let existing = call(path,query:["fields":Self.fields],allow:[200,404])
        let info = try await call("drive/v3/files/" + folder,query:["fields":Self.fields]).0
        let parent = try JSONDecoder().decode(File.self,from:info)
        guard parent.id == folder, parent.privateFolder else { throw DriveFailure.remoteChanged }
        func check(_ data: Data) throws -> File {
            let file = try JSONDecoder().decode(File.self,from:data)
            guard file.id == fileID, !file.trashed, file.ownedByMe, !file.shared, file.parents == [folder],
                  file.mimeType == "text/plain", file.appProperties?["brainSession"] == sid
            else { throw DriveFailure.remoteChanged }
            return file
        }
        func confirmed(_ file: File) -> Bool { file.sha256Checksum == hash && file.size == String(bytes.count) }
        let receipt = Receipt(fileID:fileID,confirmedHash:hash,number:part)
        let (current,http) = try await existing
        if http.statusCode == 404 {
            guard previous.number == 0 else { throw DriveFailure.remoteChanged }
            let meta = try JSONSerialization.data(withJSONObject:[
                "id":fileID,"name":name,"mimeType":"text/plain","parents":[folder],"appProperties":["brainSession":sid]
            ] as [String:Any])
            let boundary = UUID().uuidString
            var data = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
            data += meta
            data += Data("\r\n--\(boundary)\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n".utf8)
            data += bytes
            data += Data("\r\n--\(boundary)--\r\n".utf8)
            _ = try await call("upload/drive/v3/files",query:["uploadType":"multipart","fields":"id"],method:"POST",
                               body:data,type:"multipart/related; boundary=" + boundary,allow:[200,201,409])
        } else {
            let file = try check(current)
            if confirmed(file) { return receipt } // A previous upload lost its HTTP response.
            guard let last = previous.confirmedHash, file.sha256Checksum == last else { throw DriveFailure.remoteChanged }
            _ = try await call("upload/" + path,query:["uploadType":"media","fields":"id"],method:"PATCH",
                               body:bytes,type:"text/plain",match:http.value(forHTTPHeaderField:"ETag"))
        }
        let readback = try await call(path,query:["fields":Self.fields])
        guard try confirmed(check(readback.0)) else { throw DriveFailure.unconfirmed }
        return receipt
    }
}

/// Only the receipt can leave the active Watch stream. It contains no credentials.
public struct WatchDriveProof: Codable, Sendable, Equatable {
    let file: String
    let digest: String
    public let alerted: Bool
    public let verifiedAt: Date

    public func confirmsAlert(for other: WatchDriveProof) -> Bool {
        alerted && file == other.file && digest == other.digest && verifiedAt == other.verifiedAt
    }
}

/// A previously handed-off writer can be resumed only at the exact
/// prefix for which iPhone has already saved a Drive confirmation.
struct WatchDriveCursor: Codable, Sendable, Equatable {
    let count: Int
    let digest: String
}

public struct WatchDrivePrefix: Sendable {
    let session: UUID
    let started: Date
    fileprivate var bytes = Data()
    public private(set) var count = 0

    public init(session: UUID, started: Date) {
        self.session = session
        self.started = started
    }

    public mutating func record(index: Int, text: String, final: Bool, from: Date?, to: Date?) {
        precondition(index == count)
        bytes += DriveWatchPhrase(id: session, started: started, index: index, text: text,
                                  final: final, from: from, to: to).line
        count += 1
    }

    fileprivate var cursor: WatchDriveCursor? {
        count == 0 ? nil : WatchDriveCursor(count: count, digest: DriveRemote.checksum(bytes))
    }

    public func request(file: String?) -> WatchDriveRequest {
        var request = WatchDriveRequest(session: session, started: started, renewing: file)
        request.resume = cursor
        return request
    }
}

/// Request/reply on the paired WCSession only. Never enqueue or persist the reply.
public struct WatchDriveRequest: Codable, Sendable {
    public let session: UUID
    public let started: Date
    public let renewing: String?
    var resume: WatchDriveCursor?
    public init(session: UUID, started: Date, renewing: String? = nil) {
        self.session = session
        self.started = started
        self.renewing = renewing
    }
}

public struct WatchDriveGrant: Codable, Sendable {
    let session: UUID
    let started: Date
    let folder: String
    public let file: String
    let access: String
    public let expires: Date
    var signalKey: String?
    var sandbox = false
    var resume: WatchDriveCursor?

    public func matches(_ request: WatchDriveRequest) -> Bool {
        session == request.session && started == request.started && expires > Date() && resume == request.resume &&
            (request.renewing == nil || request.renewing == file)
    }
}

/// The deadline includes queued time. Cancelling the group cancels the
/// underlying URLSession request; never abandon an untracked Drive writer.
public enum WatchDeliveryBudget {
    public static func run<T: Sendable>(until deadline: ContinuousClock.Instant,
                                        _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard deadline > .now else { throw URLError(.timedOut) }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw URLError(.timedOut)
            }
            group.addTask {
                try Task.checkCancellation()
                return try await operation()
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            return value
        }
    }
}

/// Only created after Google verified this exact revision. It can be
/// signalled independently of the writer for the next phrase.
public struct WatchDriveCommit: Sendable {
    public let proof: WatchDriveProof
    fileprivate let signal: @Sendable () async throws -> Bool

    public func notifying(until deadline: ContinuousClock.Instant) async -> WatchDriveProof {
        guard (try? await WatchDeliveryBudget.run(until: deadline, signal)) == true else { return proof }
        return WatchDriveProof(file: proof.file, digest: proof.digest, alerted: true, verifiedAt: proof.verifiedAt)
    }
}

/// One writer at a time. A handoff requires a verified prefix to resume.
public actor WatchDriveStream {
    private var grant: WatchDriveGrant
    private var api: DriveRemote
    private var receipt: DriveRemote.Receipt
    private var bytes = Data()
    private var closed = false
    private var writing = false
    private let transport: DriveRemote.Transport

    private static func remote(_ grant: WatchDriveGrant, _ transport: @escaping DriveRemote.Transport) -> DriveRemote {
        DriveRemote(id: grant.session, tokens: .init(access_token: grant.access, refresh_token: nil,
                    expires_in: Int(grant.expires.timeIntervalSinceNow) + 60), transport: transport)
    }

    public init(_ grant: WatchDriveGrant) {
        self.init(grant, transport: { request in
            let (data, response) = try await DriveOAuth.http.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw DriveFailure.unavailable }
            return (data, http)
        })
    }

    init(_ grant: WatchDriveGrant, transport: @escaping DriveRemote.Transport) {
        self.grant = grant
        self.transport = transport
        self.api = Self.remote(grant, transport)
        self.receipt = DriveRemote.Receipt(fileID: grant.file)
    }

    public func resume(_ prefix: WatchDrivePrefix) throws {
        guard !writing, !closed, receipt.number == 0, prefix.session == grant.session,
              prefix.started == grant.started, let cursor = prefix.cursor,
              cursor == grant.resume else { throw DriveFailure.unconfirmed }
        bytes = prefix.bytes
        receipt = DriveRemote.Receipt(fileID: grant.file, confirmedHash: cursor.digest, number: cursor.count)
    }

    public func renew(_ next: WatchDriveGrant) throws {
        guard !closed, next.session == grant.session, next.started == grant.started,
              next.folder == grant.folder, next.file == grant.file,
              next.expires > Date() else { throw DriveFailure.cancelled }
        grant = next
        api = Self.remote(next, transport)
    }

    public func cancel() async {
        closed = true
        await api.cancel()
    }

    public func append(index: Int, text: String, final: Bool, from: Date?, to: Date?) async throws -> WatchDriveProof {
        let commit = try await write(index: index, text: text, final: final, from: from, to: to)
        return await commit.notifying(until: .now + .seconds(2))
    }

    public func write(index: Int, text: String, final: Bool, from: Date?, to: Date?) async throws -> WatchDriveCommit {
        try Task.checkCancellation()
        guard !writing, !closed, index == receipt.number, index >= (grant.resume?.count ?? 0), grant.expires > Date(), text.utf8.count < 48000,
              final || !text.isEmpty else { throw DriveFailure.cancelled }
        writing = true
        defer { writing = false }
        let part = DriveWatchPhrase(id: grant.session, started: grant.started, index: index, text: text,
                                    final: final, from: from, to: to)
        bytes += part.line
        do {
            let confirmed: DriveRemote.Receipt
            do { confirmed = try await confirm(part) }
            catch where !closed && (error is URLError || (error as? DriveFailure) == .unavailable) {
                // Retry only this exact prefix. A lost ACK is resolved by readback.
                try await Task.sleep(for: .milliseconds(250))
                guard !closed else { throw DriveFailure.cancelled }
                confirmed = try await confirm(part)
            }
            guard !closed, let digest = confirmed.confirmedHash else { throw DriveFailure.unconfirmed }
            receipt = confirmed
            try Task.checkCancellation()
            let proof = WatchDriveProof(file: grant.file, digest: digest, alerted: false, verifiedAt: Date())
            closed = closed || final
            return WatchDriveCommit(proof: proof) { [grant, transport] in
                try await Self.notify(index + 1, final, grant: grant, transport: transport)
            }
        } catch {
            closed = true
            throw error
        }
    }

    private func confirm(_ part: DriveWatchPhrase) async throws -> DriveRemote.Receipt {
        try await api.confirm(bytes, name: part.filename, folder: grant.folder, previous: receipt,
                              session: grant.session, part: part.index + 1)
    }

    private static func notify(_ number: Int, _ final: Bool, grant: WatchDriveGrant, transport: DriveRemote.Transport) async throws -> Bool {
        guard let key = grant.signalKey, grant.expires > Date() else { return false }
        let prefix = grant.sandbox ? "testflight/" : ""
        let url = URL(string: "https://brain.dmdrll.com/api/trigger/" + prefix + "watch-signal")!
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "session": grant.session.uuidString.lowercased(), "part": number, "final": final
        ] as [String: Any])
        let (body, response) = try await transport(request)
        if response.statusCode >= 500 { throw DriveFailure.unavailable }
        guard response.statusCode == 202 else { return false }
        return (try JSONSerialization.jsonObject(with: body) as? [String: Bool])?["ok"] == true
    }
}
#endif
