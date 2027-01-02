import Foundation
import Testing
@testable import BrainCore

private actor FakeDrive {
    var files = [String: Data]()
    var sessions = [String: String]()
    var next = 0
    var writes = 0
    var alerts = [String]()
    var stale = false
    var fail = false
    var shared = false
    var unexpected = false

    func publish(_ item: DriveWatchUpdate) {
        if stale || fail || shared { unexpected = true }
        alerts.append("\(item.number)-\(item.final)")
    }
    func set(stale:Bool = false,fail:Bool = false,shared:Bool = false) {
        self.stale = stale
        self.fail = fail
        self.shared = shared
    }
    func call(_ r:URLRequest) throws -> (Data,HTTPURLResponse) {
        let url = try #require(r.url)
        let id = url.lastPathComponent
        #expect(url.host == "www.googleapis.com")
        #expect(r.value(forHTTPHeaderField:"Authorization") == "Bearer fixture")
        func result(_ data:[String:Any], _ code:Int = 200) throws -> (Data,HTTPURLResponse) {
            (try JSONSerialization.data(withJSONObject:data),HTTPURLResponse(url:url,statusCode:code,httpVersion:nil,headerFields:nil)!)
        }
        if id == "folder" {
            return try result(["id":id,"appProperties":["brainDrive":"v1"],"ownedByMe":true,
                               "shared":shared,"trashed":false,"mimeType":"application/vnd.google-apps.folder"])
        }
        if id == "generateIds" { next += 1; return try result(["ids":["file\(next)"]]) }
        if r.httpMethod == "GET" {
            guard let data=files[id] else { return try result([:],404) }
            if fail { return try result([:],503) }
            return try result(["id":id,"size":String(data.count),"sha256Checksum":stale ? "wrong" : DriveRemote.checksum(data),
                               "parents":["folder"],"ownedByMe":true,"trashed":false,"shared":false,
                               "appProperties":["brainSession":sessions[id]!],"mimeType":"text/plain"])
        }
        let data = try #require(r.httpBody)
        if r.httpMethod == "POST" {
            let text = String(decoding:data,as:UTF8.self)
            let parts = text.components(separatedBy:"\r\n\r\n")
            let meta = try #require(try JSONSerialization.jsonObject(with:Data(parts[1].components(separatedBy:"\r\n")[0].utf8)) as? [String:Any])
            let file = try #require(meta["id"] as? String)
            #expect(files[file] == nil)
            sessions[file] = (meta["appProperties"] as? [String:String])?["brainSession"]
            files[file] = Data(parts[2].components(separatedBy:"\r\n--")[0].utf8)
        } else {
            #expect(r.httpMethod == "PATCH")
            #expect(files[id] != nil)
            files[id] = data
        }
        writes += 1
        return try result([:])
    }
}

@Test func verifiedDriveWaitsForReadbackAndSurvivesRestart() async throws {
    let fm = FileManager.default, grant = UUID(), id = UUID()
    let root = fm.temporaryDirectory.appending(path:grant.uuidString)
    let backend = FakeDrive()
    let api = DriveRemote(id:grant,tokens:.init(access_token:"fixture",refresh_token:nil,expires_in:3600),
                          transport:{ try await backend.call($0) })
    func newWriter() -> DriveTranscriptCopies {
        DriveTranscriptCopies(root:root,suite:grant.uuidString,alert:{ await backend.publish($0) })
    }
    defer { try? fm.removeItem(at:root); UserDefaults.standard.removePersistentDomain(forName:grant.uuidString) }
    let start = Date()
    let first = newWriter()
    try await first.activate(id:grant,cloud:"folder",api:api,since:.distantPast)
    await backend.set(stale:true)
    #expect(try first.stageWatch(id:id,started:start,index:0,text:"Start",final:false,from:nil,to:nil))
    await first.retry()
    #expect(await backend.alerts.isEmpty)
    let restarted = newWriter()
    try await restarted.activate(id:grant,cloud:"folder",api:api,since:.distantPast)
    await backend.set()
    await restarted.retry()
    #expect(await backend.alerts == ["1-false"])
    #expect(await backend.writes == 1)
    await backend.set(shared:true)
    #expect(try restarted.stageWatch(id:id,started:start,index:1,text:"Finish",final:true,from:nil,to:nil))
    await restarted.retry()
    #expect(await backend.writes == 1)
    await backend.set()
    await restarted.retry()
    #expect(try restarted.stageWatch(id:id,started:start,index:1,text:"Finish",final:true,from:nil,to:nil))
    await restarted.retry()
    #expect(await backend.alerts == ["1-false","2-true"])
    #expect(await backend.writes == 2)
    let file = try #require(await backend.files["file1"])
    let body = String(decoding:file,as:UTF8.self)
    #expect(body.contains("#1]") && body.contains("#2 END]") && body.split(separator:"\n").count == 2)
    for source in ["Mac","iPhone"] {
        let session = UUID()
        await backend.set(fail:true)
        await restarted.enqueue(id:session,started:start,source:source,text:"One synthetic note.")
        await backend.set()
        await restarted.retry()
        await restarted.enqueue(id:session,started:start,source:source,text:"One synthetic note.")
    }
    #expect(await backend.writes == 4)
    #expect(await backend.alerts == ["1-false","2-true","1-true","1-true"])
    #expect(await !backend.unexpected)
}

@Test func verifiedDriveProviderSaveNeverAlerts() async throws {
    let fm = FileManager.default, suite = UUID().uuidString
    let root = fm.temporaryDirectory.appending(path:suite)
    defer { try? fm.removeItem(at:root); UserDefaults.standard.removePersistentDomain(forName:suite) }
    let folder = root.appending(path:"Provider")
    try fm.createDirectory(at:folder,withIntermediateDirectories:true)
    let observer = FakeDrive()
    let writer = DriveTranscriptCopies(root:root.appending(path:"Queue"),suite:suite,
                                      alert:{ await observer.publish($0) })
    try await writer.select(folder,watchMode:.sessions)
    for source in ["iPhone","Mac"] {
        await writer.enqueue(id:UUID(),started:.now,source:source,text:"Local save")
    }
    #expect(try writer.stageWatch(id:UUID(),started:.now,index:0,text:"Local save",
                                  final:true,from:nil,to:nil))
    await writer.retry()
    #expect(try fm.contentsOfDirectory(atPath:folder.path).filter { $0.hasSuffix(".txt") }.count == 3)
    #expect(await observer.alerts.isEmpty)
}

@Test func verifiedDriveSubscriptionIsIndependentOfStorePrices() {
    #expect(!BrainPlan.canQuote(store: "USA", currency: "RUB"))
    #expect(BrainPlan.canQuote(store: "USA", currency: "USD"))
    #expect(BrainPlan.canQuote(store: "RUS", currency: "RUB"))
    #expect(!BrainPlan.canQuote(store: nil, currency: "USD"))
    #expect(BrainPlan.label(active: true, checked: true, checking: false, sandbox: true) == "Active · TestFlight")
    #expect(BrainPlan.label(active: false, checked: false, checking: false, sandbox: false) == "Could not verify")
    #expect(BrainPlan.label(active: false, checked: true, checking: false, sandbox: false) == "Not active")
}

@Test @MainActor func verifiedDriveSignalBatchPreservesPartsAndExcludesText() throws {
    typealias Signal = BrainTrigger.Signal
    let id = UUID().uuidString.lowercased()
    let items = (1...8).map { Signal(session: id, part: $0, final: $0 == 8) }
    let data = try Signal.encodeBatch(items)
    #expect(try JSONDecoder().decode([Signal].self, from: data) == items)
    let wire = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
    #expect(wire.allSatisfy { Set($0.keys) == ["session", "part", "final"] })
    #expect(try JSONDecoder().decode(Signal.self, from: Signal.encodeBatch([items[0]])) == items[0])
    #expect(throws: (any Error).self) { try Signal.encodeBatch([]) }
    #expect(throws: (any Error).self) { try Signal.encodeBatch(items + [items[0]]) }
}
