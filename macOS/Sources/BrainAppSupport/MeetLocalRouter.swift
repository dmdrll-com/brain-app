import Foundation

/// All authenticated effects and their signed cached responses share one task
/// chain. Actor isolation alone would permit reentrancy while an effect awaits.
actor MeetAuthenticatedRouter {
    typealias Effect = @Sendable (MeetLocalIdentity, Data) async throws -> Data
    private let extensionID: String
    private let host: String
    private let credentials: any MeetCredentialStoring
    private let pairingRequested: @Sendable (MeetLocalIdentity, String) -> Void
    private let effect: Effect
    private let appNonce: Data
    private struct Approval {
        let request: MeetPairingApproval
        var expires: ContinuousClock.Instant
        var reply: MeetLocalResponse?
    }
    private var approval: Approval?
    private var approvedIdentity: MeetLocalIdentity?
    private var pairing: MeetPairingAttempt?
    private var pairingExpires = ContinuousClock.now
    private var revoking = false
    private var pairingReply: (challenge: MeetPairingChallenge, proof: Data, response: MeetLocalResponse)?
    private struct Session {
        var authentication: MeetAuthenticatedSession
        var cached: MeetLocalResponse?
        var expires: ContinuousClock.Instant
    }
    private var sessions: [String: Session] = [:]
    private var tail: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(extensionID: String, port: UInt16, credentials: any MeetCredentialStoring,
         pairingRequested: @escaping @Sendable (MeetLocalIdentity, String) -> Void = { _, _ in },
         effect: @escaping Effect) throws {
        _ = try MeetLocalIdentity(profile: UUID().uuidString, extensionID: extensionID)
        self.extensionID = extensionID
        host = "127.0.0.1:\(port)"
        self.credentials = credentials
        self.effect = effect
        self.pairingRequested = pairingRequested
        appNonce = try MeetPairingAttempt.makeOwnerCode()
    }

    /// Issued after a visible app approval. HTTP only releases an encrypted envelope.
    func beginPairing() throws -> String {
        guard !revoking else { throw MeetLocalAuthenticationError.reusedPairing }
        approvedIdentity = nil
        let code = try MeetPairingAttempt.makeOwnerCode()
        pairingExpires = .now.advanced(by: .seconds(120))
        pairing = try MeetPairingAttempt(extensionID: extensionID, ownerCode: code)
        pairingReply = nil
        return code.base64EncodedString()
    }

    func cancelPairing() {
        approval = nil
        approvedIdentity = nil
        pairing = nil
        pairingReply = nil
    }

    func revoke() async throws {
        generation &+= 1
        revoking = true
        approval = nil
        approvedIdentity = nil
        pairing = nil
        pairingReply = nil
        sessions.removeAll()
        let pending = tail
        var failure: Error?
        do { try credentials.removeAll() } catch { failure = error }
        await pending?.value
        revoking = false
        if let failure { throw failure }
    }

    func respond(to request: MeetLocalRequest) async -> MeetLocalResponse {
        let previous = tail
        let submittedGeneration = generation
        let task = Task {
            await previous?.value
            return await process(request, generation: submittedGeneration)
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private func process(_ request: MeetLocalRequest, generation submitted: UInt64) async -> MeetLocalResponse {
        guard submitted == generation, !revoking else { return response(401) }
        guard request.headers["host"] == host,
            request.headers["origin"] == "chrome-extension://" + extensionID
        else { return response(403) }
        if request.method == "OPTIONS" { return MeetLocalResponse(status: 204, body: Data()) }
        guard request.method == "POST", request.body.count <= 32_768 else { return response(400) }
        sessions = sessions.filter { $0.value.expires > .now }
        do {
            switch request.path {
            case "/pair/request": return try requestApproval(request.body)
            case "/pair/challenge": return try pairingChallenge(request.body)
            case "/pair/complete": return try completePairing(request.body)
            case "/session": return try startSession(request.body)
            case "/context": return await context(request, generation: submitted)
            default: return response(404)
            }
        } catch is MeetKeychainError { return response(503) } catch { return response(401) }
    }

    private struct ApprovalWire: Decodable {
        let version: Int
        let profile: String
        let clientNonce: String
        let publicKey: String
    }

    private func requestApproval(_ body: Data) throws -> MeetLocalResponse {
        let wire = try JSONDecoder().decode(ApprovalWire.self, from: body)
        guard wire.version == 1, wire.publicKey.count == 88,
              let publicKey = Data(base64Encoded: wire.publicKey),
              publicKey.base64EncodedString() == wire.publicKey else { return response(400) }
        let request = try MeetPairingApproval(identity: identity(wire.profile),
            clientNonce: nonce(wire.clientNonce), publicKey: publicKey)
        if let approval, approval.expires > .now {
            guard approval.request.identifier == request.identifier else { return response(409) }
            return approval.reply ?? json(["state": "pending"])
        }
        approval = Approval(request: request, expires: .now.advanced(by: .seconds(120)))
        pairingRequested(request.identity, request.identifier)
        return json(["state": "pending"])
    }

    func resolveApproval(_ identifier: String, allowed: Bool, denialState: String = "declined") throws {
        guard !revoking, var current = approval, current.expires > .now,
              current.request.identifier == identifier, current.reply == nil else { return }
        if allowed {
            let code = try beginPairing()
            let encrypted = try current.request.seal(nonce(code))
            approvedIdentity = current.request.identity
            current.reply = json([
                "state": "approved", "version": 1,
                "profile": current.request.identity.profile, "extensionID": extensionID,
                "clientNonce": current.request.clientNonce.base64EncodedString(),
                "publicKey": encrypted.publicKey.base64EncodedString(),
                "sealed": encrypted.sealed.base64EncodedString(),
            ])
        } else {
            current.reply = json(["state": ["setup-needed", "busy"].contains(denialState) ? denialState : "declined"])
            current.expires = .now.advanced(by: .seconds(denialState == "declined" ? 10 : 2))
        }
        approval = current
    }

    private struct PairWire: Codable {
        let version: Int
        let profile: String
        let clientNonce: String
        var serverNonce: String?
        var proof: String?
    }

    private func identity(_ profile: String) throws -> MeetLocalIdentity {
        try MeetLocalIdentity(profile: profile, extensionID: extensionID)
    }

    private func nonce(_ value: String) throws -> Data {
        guard value.count == 44, let data = Data(base64Encoded: value), data.count == 32,
            data.base64EncodedString() == value
        else { throw MeetLocalAuthenticationError.invalidNonce }
        return data
    }

    private func pairingChallenge(_ body: Data) throws -> MeetLocalResponse {
        let wire = try JSONDecoder().decode(PairWire.self, from: body)
        guard wire.version == 1, var attempt = pairing else { return response(401) }
        let peer = try identity(wire.profile)
        guard approvedIdentity == nil || approvedIdentity == peer else { return response(401) }
        let challenge = try attempt.challenge(identity: peer, clientNonce: nonce(wire.clientNonce))
        pairing = attempt
        return json([
            "version": 1, "profile": challenge.identity.profile, "extensionID": extensionID,
            "clientNonce": challenge.clientNonce.base64EncodedString(),
            "serverNonce": challenge.serverNonce.base64EncodedString(),
        ])
    }

    private func completePairing(_ body: Data) throws -> MeetLocalResponse {
        let wire = try JSONDecoder().decode(PairWire.self, from: body)
        guard .now < pairingExpires, wire.version == 1, let serverNonce = wire.serverNonce, let signature = wire.proof,
            var attempt = pairing
        else { return response(401) }
        let challenge = try MeetPairingChallenge(
            identity: identity(wire.profile), clientNonce: nonce(wire.clientNonce), serverNonce: nonce(serverNonce))
        let authentication = try nonce(signature)
        if let reply = pairingReply, reply.challenge == challenge, reply.proof == authentication {
            return reply.response
        }
        let credential: MeetPairedCredential
        do { credential = try attempt.complete(challenge: challenge, clientProof: authentication) } catch {
            pairing = attempt
            throw error
        }
        pairing = attempt
        do { try credentials.save(credential) } catch { return response(503) }
        sessions = sessions.filter { $0.value.authentication.identity != credential.identity }
        let reply = json([
            "version": 1, "profile": credential.identity.profile, "extensionID": extensionID,
            "serverProof": credential.serverProof.base64EncodedString(),
        ])
        pairingReply = (challenge, authentication, reply)
        return reply
    }

    private struct SessionWire: Decodable {
        let version: Int
        let profile: String
        let clientNonce: String
    }

    private func startSession(_ body: Data) throws -> MeetLocalResponse {
        let wire = try JSONDecoder().decode(SessionWire.self, from: body)
        guard wire.version == 1, sessions.count < 16 else { return response(429) }
        let identity = try identity(wire.profile)
        guard let credential = try credentials.credential(for: identity) else { return response(401) }
        let session = try MeetAuthenticatedSession(
            credential: credential, appNonce: appNonce,
            clientNonce: nonce(wire.clientNonce), sessionNonce: MeetPairingAttempt.makeOwnerCode())
        sessions[session.sessionNonce.base64EncodedString()] = Session(
            authentication: session, expires: .now.advanced(by: .seconds(30)))
        return json([
            "version": 1, "profile": identity.profile, "extensionID": extensionID,
            "appNonce": appNonce.base64EncodedString(), "clientNonce": session.clientNonce.base64EncodedString(),
            "sessionNonce": session.sessionNonce.base64EncodedString(),
            "serverProof": session.serverProof.base64EncodedString(),
        ])
    }

    private func context(_ request: MeetLocalRequest, generation submitted: UInt64) async -> MeetLocalResponse {
        guard let profile = request.headers["x-brain-profile"], let sessionID = request.headers["x-brain-session"],
            let sequenceText = request.headers["x-brain-sequence"], let sequence = UInt64(sequenceText),
            String(sequence) == sequenceText,
            let signature = request.headers["x-brain-proof"], var session = sessions[sessionID],
            session.authentication.identity.profile == profile
        else { return response(401) }
        do {
            let accepted = try session.authentication.accept(
                sequence: sequence, method: request.method, path: request.path,
                body: request.body, authentication: nonce(signature))
            if accepted == .repeatedRequest { return session.cached ?? response(409) }
            let body: Data
            let status: Int
            do {
                body = try await effect(session.authentication.identity, request.body)
                status = 200
            } catch {
                body = Data("{\"ok\":false}".utf8)
                status = 422
            }
            guard submitted == generation, !revoking else { return response(401) }
            let authentication = session.authentication.responseProof(
                sequence: sequence, method: request.method, path: request.path,
                requestBody: request.body, status: status, responseBody: body)
            let reply = MeetLocalResponse(
                status: status, body: body, headers: ["X-Brain-Proof": authentication.base64EncodedString()])
            if session.cached == nil {
                sessions = sessions.filter { $0.value.authentication.identity != session.authentication.identity }
            }
            session.cached = reply
            session.expires = .now.advanced(by: .seconds(300))
            sessions[sessionID] = session
            return reply
        } catch { return response(401) }
    }

    private func json(_ object: [String: Any]) -> MeetLocalResponse {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return response(500)
        }
        return MeetLocalResponse(status: 200, body: data)
    }

    private func response(_ status: Int) -> MeetLocalResponse {
        MeetLocalResponse(status: status, body: Data("{}".utf8))
    }
}
