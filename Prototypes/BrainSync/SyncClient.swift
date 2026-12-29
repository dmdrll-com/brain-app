#if BRAIN_SYNC_LAB
import Foundation
import Security
import CryptoKit

enum SyncFailure: Error { case invalid, disabled, conflict, busy, rejected(Int) }

struct PublishedMarkdown: Codable, Sendable {
    let id: String
    let created: Int64
    let source, collection, text: String
    let part: Int?
}

struct Replica: Codable, Sendable {
    let id: String
    let created: Int64
    let source, collection, text: String
    let part: Int?
    let version: Int
    let deleted: Bool
    let imported: Bool
}

private struct Write: Codable {
    let op, id: String
    let created: Int64
    let source, collection, text: String
    let part, keep: Int?
    let parent: String?
    let base: Int
    let deleted, imported: Bool
}
private struct Journal: Codable {
    var selected = Set<String>()
    var notes = [String:Replica]()
    var pending = [Write]()
    var conflicts = [String:Replica]()
    var cursor = 0
}
private struct Page: Decodable { let items:[Replica]; let cursor:Int; let more:Bool }
private struct Receipt: Decodable { let version:Int }
private struct Collision: Decodable { let current:Replica? }

// A separate local test identity. Never changes device-wide trust or follows redirects.
private final class LocalTLS: NSObject, URLSessionTaskDelegate {
    let anchor: Data
    init(_ anchor: Data) { self.anchor = anchor }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1", let trust = space.serverTrust,
              let certificate = SecCertificateCreateWithData(nil, anchor as CFData),
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge,nil)
            return
        }
        completionHandler(.useCredential,URLCredential(trust:trust))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor SyncClient {
    private let file, origin: URL
    private let key: SymmetricKey
    private let context: Data
    private let token: String
    private let session: URLSession
    private var state: Journal
    private var busy = false

    init(file: URL, account: UUID, epoch: Int, key: Data, origin: URL, token: String, certificate: Data) throws {
        guard ProcessInfo.processInfo.environment["BRAIN_SYNC_LAB"] == "synthetic",
              origin.scheme == "https", origin.host == "127.0.0.1", origin.port != nil,
              key.count == 32 else { throw SyncFailure.invalid }
        self.file = file
        self.origin = origin
        self.token = token
        self.key = SymmetricKey(data:key)
        context = Data("Brain/\(account)/\(epoch)".utf8)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.urlCache = nil
        session = URLSession(configuration:config, delegate:LocalTLS(certificate), delegateQueue:nil)
        if FileManager.default.fileExists(atPath:file.path) {
            let box = try AES.GCM.SealedBox(combined:Data(contentsOf:file))
            state = try JSONDecoder().decode(Journal.self, from:AES.GCM.open(box,using:self.key,authenticating:context))
        } else { state = Journal() }
    }
    deinit { session.invalidateAndCancel() }

    private func commit(_ next: Journal) throws {
        let box = try AES.GCM.seal(JSONEncoder().encode(next),using:key,authenticating:context)
        guard let bytes = box.combined else { throw SyncFailure.invalid }
        try bytes.write(to:file,options:.atomic)
        state = next
    }
    func select(_ collections: Set<String>) throws {
        guard !busy else { throw SyncFailure.busy }
        var next = state
        next.selected = collections
        next.cursor = 0
        next.pending.removeAll { !collections.contains($0.collection) }
        next.conflicts = next.conflicts.filter { collections.contains($0.value.collection) }
        try commit(next)
    }
    func note(_ id:String) -> Replica? { state.notes[id] }
    var queued: Int { state.pending.count }
    var deltaOnly: Bool { state.pending.last?.keep != nil }
    var conflicts: [String:Replica] { state.conflicts }

    @discardableResult
    func published(_ event:PublishedMarkdown, history:Bool = false, importHistory:Bool = false, delete:Bool = false) throws -> Bool {
        guard state.selected.contains(event.collection), !history || importHistory else { return false }
        let old = state.notes[event.id]
        if old?.deleted == true { return false }
        if !delete, let part = event.part, part <= (old?.part ?? -1) { return false }
        guard !delete || old != nil else { throw SyncFailure.invalid }
        var body = delete ? "" : event.text
        if !delete && body == old?.text { return false }
        var keep: Int?
        var parent: String?
        if !delete, let part = event.part {
            guard part == (old?.part ?? -1) + 1 else { throw SyncFailure.invalid }
            if let old {
                let marker = "<!-- Brain \(event.id.uppercased()) \(part-1) -->\n"
                guard old.text.hasSuffix(marker) else { throw SyncFailure.invalid }
                let prefix = old.text.dropLast(marker.count)
                guard body.utf8.starts(with:prefix.utf8) else { throw SyncFailure.conflict }
                keep = prefix.utf8.count
                parent = SHA256.hash(data:Data(old.text.utf8)).map { String(format:"%02x",$0) }.joined()
                body = String(decoding:body.utf8.dropFirst(prefix.utf8.count),as:UTF8.self)
            }
        }
        let write = Write(op:UUID().uuidString.lowercased(),id:event.id,created:event.created,
            source:event.source,collection:event.collection,text:body,part:event.part,keep:keep,parent:parent,
            base:old?.version ?? 0,deleted:delete,imported:old?.imported ?? history)
        var next = state
        next.pending.append(write)
        next.notes[event.id] = Replica(id:event.id,created:event.created,source:event.source,collection:event.collection,
            text:delete ? "" : event.text,part:event.part,version:write.base+1,deleted:delete,imported:write.imported)
        try commit(next)
        return true
    }

    enum Resolution { case local, remote }
    func resolve(_ id:String, using decision:Resolution) throws {
        guard !busy, let remote = state.conflicts[id], let local = state.notes[id] else { throw SyncFailure.invalid }
        var next = state
        next.pending.removeAll { $0.id == id }
        next.conflicts.removeValue(forKey:id)
        switch decision {
        case .remote:
            next.notes[id] = remote
        case .local:
            guard !remote.deleted, local.part == nil, remote.part == nil else { throw SyncFailure.conflict }
            next.pending.append(Write(op:UUID().uuidString.lowercased(),id:id,created:remote.created,
                source:remote.source,collection:remote.collection,text:local.text,part:nil,keep:nil,parent:nil,
                base:remote.version,deleted:local.deleted,imported:remote.imported))
            next.notes[id] = Replica(id:id,created:remote.created,source:remote.source,collection:remote.collection,
                text:local.text,part:nil,version:remote.version+1,deleted:local.deleted,imported:remote.imported)
        }
        try commit(next)
    }

    private func post<T:Encodable>(_ path:String, _ value:T) async throws -> (Data,Int) {
        var request = URLRequest(url:origin.appendingPathComponent("api").appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue("application/json",forHTTPHeaderField:"Content-Type")
        request.setValue("Bearer "+token,forHTTPHeaderField:"Authorization")
        request.httpBody = try JSONEncoder().encode(value)
        let (data,response) = try await session.data(for:request)
        return (data,(response as? HTTPURLResponse)?.statusCode ?? 0)
    }
    func sync(simulateLostAck:Bool = false) async throws {
        guard !busy else { throw SyncFailure.busy }
        guard !state.selected.isEmpty else { throw SyncFailure.disabled }
        busy = true
        defer { busy = false }
        let decoder = JSONDecoder()
        while let write = state.pending.first(where:{state.conflicts[$0.id] == nil}) {
            let (data,status) = try await post("put",write)
            var next = state
            if status == 409, let remote = try decoder.decode(Collision.self,from:data).current {
                next.conflicts[write.id] = remote
            } else {
                guard status == 200 else { throw SyncFailure.rejected(status) }
                guard try decoder.decode(Receipt.self,from:data).version == write.base+1 else { throw SyncFailure.conflict }
                if simulateLostAck { throw URLError(.networkConnectionLost) }
                next.pending.removeAll { $0.op == write.op }
            }
            try commit(next)
        }
        repeat {
            let (data,status) = try await post("changes",["after":state.cursor])
            guard status == 200 else { throw SyncFailure.rejected(status) }
            let page = try decoder.decode(Page.self,from:data)
            var next = state
            for row in page.items where next.selected.contains(row.collection) {
                if let write = next.pending.first(where:{$0.id == row.id}) {
                    if next.conflicts[row.id] != nil && row.version > write.base { next.conflicts[row.id] = row }
                } else { next.notes[row.id] = row }
            }
            next.cursor = page.cursor
            try commit(next)
            if !page.more { break }
        } while true
    }
}
#endif
