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
        DriveTranscriptCopies(root:root,suite:grant.uuidString,streamThrough: { .distantFuture }, alert:{ await backend.publish($0) })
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
                                      streamThrough: { .distantFuture }, alert:{ await observer.publish($0) })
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

@Test func verifiedDrivePurchaseUsesTheSameAccountInBothDirections() {
    let phone = UUID(), mac = UUID()
    for (first, second) in [(phone, mac), (mac, phone)] {
        #expect(BrainPlan.purchaseAccount(local: first, linked: false, server: nil) == first)
        #expect(BrainPlan.purchaseAccount(local: second, linked: true, server: first.uuidString) == first)
        #expect(BrainPlan.purchaseAccount(local: second, linked: true, server: nil) == nil)
        #expect(BrainPlan.purchaseAccount(local: second, linked: true, server: "invalid") == nil)
        #expect(BrainPlan.purchaseAccount(local: second, linked: false, server: first.uuidString) == second)
    }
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

private actor ReadbackGate {
    private var released = false
    private(set) var entered = false
    func hold() async {
        entered = true
        while !released { try? await Task.sleep(for: .milliseconds(5)) }
    }
    func release() { released = true }
}

@Test func verifiedDriveRescansDuringAnUploadDespiteAnotherSessionsGap() async throws {
    let grant = UUID(), id = UUID(), start = Date()
    let root = FileManager.default.temporaryDirectory.appending(path: grant.uuidString)
    let backend = FakeDrive(), gate = ReadbackGate()
    let api = DriveRemote(id: grant, tokens: .init(access_token: "fixture", refresh_token: nil, expires_in: 3600)) {
        let response = try await backend.call($0)
        if $0.httpMethod == "GET", $0.url?.lastPathComponent == "file1", response.1.statusCode == 200 {
            await gate.hold()
        }
        return response
    }
    let copies = DriveTranscriptCopies(root: root, suite: grant.uuidString, streamThrough: { .distantFuture }, alert: { await backend.publish($0) })
    defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.removePersistentDomain(forName: grant.uuidString) }
    try await copies.activate(id: grant, cloud: "folder", api: api, since: .distantPast)
    let other = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
    try #require(try copies.stageWatch(id: other, started: start, index: 8, text: "older gap", final: false, from: nil, to: nil))
    func stage(_ index: Int, final: Bool = false) throws {
        try #require(try copies.stageWatch(id: id, started: start, index: index, text: final ? "" : "phrase \(index)",
                                       final: final, from: nil, to: nil))
    }
    try stage(0)
    let upload = Task { await copies.retry() }
    for _ in 0..<300 {
        if await gate.entered { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(await gate.entered)
    #expect(await backend.alerts.isEmpty)
    #expect(await copies.awaitingWatchConfirmation(id: id, started: start, index: 0))
    // The second phrase comes in while the first confirmation is still pending.
    try stage(1)
    let second = Task { await copies.retry(prioritizing: id) }
    try await Task.sleep(for: .milliseconds(30))
    await gate.release()
    await upload.value
    await second.value
    #expect(await backend.alerts == ["1-false", "2-false"])
    #expect(await !copies.awaitingWatchConfirmation(id: id, started: start, index: 1))
    #expect(await copies.awaitingWatchConfirmation(id: id, started: start, index: 2))
    let prefix = try #require(await backend.files["file1"])
    try stage(1)
    try stage(2)
    await copies.retry(prioritizing: id)
    #expect(await backend.alerts == ["1-false", "2-false", "3-false"])
    #expect(await backend.files.count == 1)
    let live = try #require(await backend.files["file1"])
    #expect(live.starts(with: prefix))
    #expect(!String(decoding: live, as: UTF8.self).contains("END"))
    try stage(3, final: true)
    await copies.retry(prioritizing: id)
    #expect(await backend.alerts == ["1-false", "2-false", "3-false", "4-true"])
    #expect(await backend.writes == 4)
    #expect(await backend.next == 1)
    await copies.disable()
}

private actor SignalFixture {
    var parts = [Int]()
    var fail = false

    func offline() { fail = true }

    func receive(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        #expect(url.absoluteString == "https://brain.dmdrll.com/api/trigger/testflight/watch-signal")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer w.test")
        let body = try #require(request.httpBody)
        let obj = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(obj.keys) == ["session", "part", "final"])
        if fail { throw URLError(.notConnectedToInternet) }
        parts.append(try #require(obj["part"] as? Int))
        return (Data(#"{"ok":true}"#.utf8), HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)!)
    }
}

@Test func watchLiveDeliveryWhilePhoneSuspendedThenResumesWithoutRewriting() async throws {
    let drive = FakeDrive(), signals = SignalFixture(), grantID = UUID(), session = UUID()
    let root = FileManager.default.temporaryDirectory.appending(path: grantID.uuidString)
    defer { try? FileManager.default.removeItem(at: root); UserDefaults.standard.removePersistentDomain(forName: grantID.uuidString) }
    let start = Date()
    let api = DriveRemote(id: grantID, tokens: .init(access_token: "fixture", refresh_token: "never-transfer", expires_in: 3600),
                          transport: { try await drive.call($0) })
    let phone = DriveTranscriptCopies(root: root, suite: grantID.uuidString, streamThrough: { .distantFuture }, alert: { await drive.publish($0) })
    try await phone.activate(id: grantID, cloud: "folder", api: api, since: start)
    let request = WatchDriveRequest(session: session, started: start)
    var grant = try await phone.liveGrant(for: request)
    grant.sandbox = true
    grant.signalKey = "w.test"
    let encoded = try JSONEncoder().encode(grant)
    #expect(!String(decoding: encoded, as: UTF8.self).contains("never-transfer"))
    let copy = try JSONDecoder().decode(WatchDriveGrant.self, from: encoded)
    #expect(copy.matches(request))
    #expect(!copy.matches(WatchDriveRequest(session: UUID(), started: start)))
    let watch = WatchDriveStream(copy, transport: { request in
        if request.url?.host == "brain.dmdrll.com" { return try await signals.receive(request) }
        return try await drive.call(request)
    })
    var receipts = [WatchDriveProof]()
    // No phone calls, local writes on iPhone or application wakeups during dictation.
    for i in 0..<34 {
        if i == 33 { await signals.offline() }
        let proof = try await watch.append(index: i, text: "Fixture \(i)", final: false, from: start, to: start)
        let persisted = String(decoding: try JSONEncoder().encode(proof), as: UTF8.self)
        #expect(!persisted.contains("fixture") && !persisted.contains("w.test"))
        receipts.append(proof)
        #expect(await drive.files.count == 1)
        #expect(await signals.parts == Array(1...min(i+1,33)))
        #expect(await drive.writes == i+1)
    }
    await drive.set(stale: true)
    await #expect(throws: DriveFailure.self) {
        _ = try await watch.append(index: 34, text: "Fallback", final: true, from: nil, to: nil)
    }
    await drive.set()
    for i in (0..<34).reversed() {
        #expect(try phone.stageWatch(id: session, started: start, index: i, text: "Fixture \(i)", final: false,
                                     from: start, to: start, verified: receipts[i]))
    }
    await phone.retry()
    #expect(await drive.writes == 34)
    #expect(await drive.alerts == ["34-false"])
    #expect(try phone.stageWatch(id: session, started: start, index: 34, text: "Fallback", final: true, from: nil, to: nil))
    await phone.retry()
    #expect(await drive.writes == 35)
    #expect(await drive.alerts == ["34-false", "35-true"])
    #expect(await drive.files.count == 1)
    #expect(await drive.next == 1)
    let data = try #require(await drive.files[grant.file])
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    #expect(lines.count == 35 && lines.last?.contains("#35 END]") == true)
    await phone.disable()
    #expect(!phone.valid(grant))
    await #expect(throws: DriveFailure.self) { _ = try await phone.liveGrant(for: request) }
}

@Test func watchLiveRegainsTheSameFileOnlyAfterPhoneConfirmsThePrefix() async throws {
    let drive = FakeDrive(), signals = SignalFixture(), account = UUID(), id = UUID()
    let folder = FileManager.default.temporaryDirectory.appending(path: account.uuidString)
    defer {
        try? FileManager.default.removeItem(at: folder)
        UserDefaults.standard.removePersistentDomain(forName: account.uuidString)
    }
    let start = Date()
    let api = DriveRemote(id: account, tokens: .init(access_token: "fixture", refresh_token: nil, expires_in: 3600),
                          transport: { try await drive.call($0) })
    let phone = DriveTranscriptCopies(root: folder, suite: account.uuidString, streamThrough: { .distantFuture }, alert: { await drive.publish($0) })
    try await phone.activate(id: account, cloud: "folder", api: api, since: start)
    var prefix = WatchDrivePrefix(session: id, started: start)
    let initial = try await phone.liveGrant(for: prefix.request(file: nil))
    let hanging = WatchDriveStream(initial, transport: { request in
        try await Task.sleep(for: .seconds(10))
        return try await drive.call(request)
    })
    let startWait = ContinuousClock.now
    await #expect(throws: URLError.self) {
        _ = try await WatchDeliveryBudget.run(until: .now + .milliseconds(50)) {
            try await hanging.write(index: 0, text: "first", final: false, from: start, to: start)
        }
    }
    #expect(startWait.duration(to: .now) < .seconds(2))
    #expect(await drive.writes == 0)
    prefix.record(index: 0, text: "first", final: false, from: start, to: start)
    let request = prefix.request(file: initial.file)
    await #expect(throws: DriveFailure.self) { _ = try await phone.liveGrant(for: request) }
    #expect(try phone.stageWatch(id: id, started: start, index: 0, text: "first", final: false, from: start, to: start))
    await phone.retry()
    #expect(await drive.alerts == ["1-false"])
    var wrong = WatchDrivePrefix(session: id, started: start)
    wrong.record(index: 0, text: "other", final: false, from: start, to: start)
    let mismatch = wrong.request(file: initial.file)
    await #expect(throws: DriveFailure.self) { _ = try await phone.liveGrant(for: mismatch) }
    var grant = try await phone.liveGrant(for: request)
    #expect(grant.matches(request))
    #expect(!grant.matches(mismatch))
    #expect(!initial.matches(request))
    grant.sandbox = true
    grant.signalKey = "w.test"
    let watch = WatchDriveStream(grant, transport: { request in
        if request.url?.host == "brain.dmdrll.com" {
            if let body = request.httpBody, (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["part"] as? Int == 2 {
                try await Task.sleep(for: .seconds(10))
            }
            return try await signals.receive(request)
        }
        return try await drive.call(request)
    })
    try await watch.resume(prefix)
    let second = try await watch.write(index: 1, text: "second", final: false, from: start, to: start)
    async let late = second.notifying(until: .now + .milliseconds(200))
    let third = try await watch.append(index: 2, text: "third", final: false, from: start, to: start)
    #expect(third.alerted)
    let pending = await late
    #expect(!pending.alerted)
    #expect(!third.confirmsAlert(for: pending))
    #expect(await signals.parts == [3])
    #expect(try phone.stageWatch(id: id, started: start, index: 1, text: "second", final: false, from: start, to: start, verified: pending))
    #expect(try phone.stageWatch(id: id, started: start, index: 2, text: "third", final: false, from: start, to: start, verified: third))
    await phone.retry()
    #expect(await drive.writes == 3)
    #expect(await drive.next == 1)
    #expect(await drive.alerts == ["1-false", "2-false"])
    let file = try #require(await drive.files[initial.file])
    let lines = String(decoding: file, as: UTF8.self).split(separator: "\n")
    #expect(lines.map { $0.split(separator: " ").last } == ["first", "second", "third"])
    await phone.disable()
    await #expect(throws: DriveFailure.self) { _ = try await phone.liveGrant(for: request) }
}

@Test func freeWatchDriveQueuesUntilEndAndUploadsOnceAcrossRestart() async throws {
    let fm = FileManager.default, account = UUID(), id = UUID(), start = Date()
    let root = fm.temporaryDirectory.appending(path: account.uuidString)
    defer { try? fm.removeItem(at: root); UserDefaults.standard.removePersistentDomain(forName: account.uuidString) }
    let backend = FakeDrive()
    let api = DriveRemote(id:account, tokens:.init(access_token:"fixture",refresh_token:nil,expires_in:3600),
                          transport:{ try await backend.call($0) })
    func writer() -> DriveTranscriptCopies {
        DriveTranscriptCopies(root: root, suite: account.uuidString, streamThrough: { nil },
                              alert: { await backend.publish($0) })
    }
    let first = writer()
    try await first.activate(id:account,cloud:"folder",api:api,since:.distantPast)
    let request = WatchDriveRequest(session:id,started:start)
    await #expect(throws: DriveFailure.self) { _ = try await first.liveGrant(for: request) }
    #expect(try first.stageWatch(id:id,started:start,index:0,text:"One",final:false,from:nil,to:nil))
    await first.retry()
    #expect(await !first.awaitingWatchConfirmation(id:id,started:start,index:0))
    #expect(await backend.writes == 0)
    #expect(await backend.next == 0)
    let next = writer()
    try await next.activate(id:account,cloud:"folder",api:api,since:.distantPast)
    #expect(try next.stageWatch(id:id,started:start,index:2,text:"",final:true,from:nil,to:nil))
    await next.retry()
    #expect(await backend.writes == 0)
    #expect(await next.awaitingWatchConfirmation(id:id,started:start,index:2))
    #expect(try next.stageWatch(id:id,started:start,index:1,text:"Two",final:false,from:nil,to:nil))
    await next.retry()
    #expect(try next.stageWatch(id:id,started:start,index:0,text:"One",final:false,from:nil,to:nil))
    #expect(try next.stageWatch(id:id,started:start,index:2,text:"",final:true,from:nil,to:nil))
    await next.retry()
    #expect(await backend.writes == 1)
    #expect(await backend.alerts.isEmpty)
    let file = try #require(await backend.files["file1"])
    let lines = String(decoding:file,as:UTF8.self).split(separator:"\n")
    #expect(lines.count == 3)
    #expect(lines.first?.hasSuffix("One") == true)
    #expect(lines.last?.contains("#3 END") == true)
    #expect(await !next.awaitingWatchConfirmation(id:id,started:start,index:2))
    for source in ["iPhone","Mac"] {
        await next.enqueue(id: UUID(), started:start,source:source,text:"Free export.")
    }
    #expect(await backend.writes == 3)
    #expect(await backend.alerts.isEmpty)
}

@Test func watchDriveAtExpiryKeepsTheSameFileAndCompletesForFree() async throws {
    let fm = FileManager.default, account = UUID(), id = UUID(), start = Date()
    let root = fm.temporaryDirectory.appending(path:account.uuidString)
    defer { try? fm.removeItem(at:root); UserDefaults.standard.removePersistentDomain(forName:account.uuidString) }
    let backend = FakeDrive()
    let api = DriveRemote(id:account, tokens:.init(access_token:"fixture",refresh_token:nil,expires_in:3600),
                          transport:{ try await backend.call($0) })
    let expiry = start.addingTimeInterval(120)
    let paid = DriveTranscriptCopies(root:root,suite:account.uuidString,streamThrough:{ expiry },
                                     alert:{ await backend.publish($0) })
    try await paid.activate(id:account,cloud:"folder",api:api,since:.distantPast)
    let grant = try await paid.liveGrant(for: WatchDriveRequest(session:id,started:start))
    #expect(grant.expires == expiry)
    #expect(try paid.stageWatch(id:id,started:start,index:0,text:"Before",final:false,from:nil,to:nil))
    await paid.retry()
    #expect(await backend.writes == 1)
    let free = DriveTranscriptCopies(root:root,suite:account.uuidString,streamThrough:{ .distantPast },
                                     alert:{ await backend.publish($0) })
    try await free.activate(id:account,cloud:"folder",api:api,since:.distantPast)
    let renewal = WatchDriveRequest(session:id,started:start,renewing:grant.file)
    await #expect(throws: DriveFailure.self) { _ = try await free.liveGrant(for:renewal) }
    #expect(try free.stageWatch(id:id,started:start,index:1,text:"After",final:false,from:nil,to:nil))
    await free.retry()
    #expect(await backend.writes == 1)
    #expect(try free.stageWatch(id:id,started:start,index:2,text:"End",final:true,from:nil,to:nil))
    await free.retry()
    #expect(await backend.writes == 2)
    #expect(await backend.files.count == 1)
    #expect(await backend.alerts == ["1-false"])
    let bytes = try #require(await backend.files[grant.file])
    #expect(String(decoding:bytes,as:UTF8.self).split(separator:"\n").count == 3)
}
