#if os(macOS) || os(iOS)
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
    private func access() async throws -> String {
        if let tokens, expires > Date() { return tokens.access_token }
        let new = try await DriveOAuth.exchange(["grant_type":"refresh_token","refresh_token":DriveOAuth.refreshToken(id)])
        guard !stopped else { throw DriveFailure.cancelled }
        if let next = new.refresh_token { try DriveOAuth.save(next,id:id) }
        tokens = new
        expires = Date().addingTimeInterval(TimeInterval(new.expires_in) - 60)
        return new.access_token
    }
    private func call(_ path: String, query: [String:String], method: String = "GET",
                      body: Data? = nil, type: String = "application/json", match: String? = nil,
                      allow: Set<Int> = [200]) async throws -> (Data,HTTPURLResponse) {
        guard !stopped else { throw DriveFailure.cancelled }
        var url = URLComponents(string:"https://www.googleapis.com/" + path)!
        url.queryItems = query.map { URLQueryItem(name:$0.key,value:$0.value) }
        var request = URLRequest(url:url.url!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:25)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue(type,forHTTPHeaderField:"Content-Type") }
        if let match { request.setValue(match,forHTTPHeaderField:"If-Match") }
        let bearer = try await access()
        guard !stopped else { throw DriveFailure.cancelled }
        request.setValue("Bearer " + bearer,forHTTPHeaderField:"Authorization")
        let result = try await transport(request)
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
#endif
