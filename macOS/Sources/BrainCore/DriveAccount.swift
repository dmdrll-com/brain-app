#if os(macOS) || os(iOS) || os(watchOS)
#if !os(watchOS)
import AuthenticationServices
#endif
import Foundation
import CryptoKit
import Security
import SwiftUI
import os

enum DriveFailure: Error { case signIn, unavailable, remoteChanged, unconfirmed, cancelled }

final class DriveRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum DriveOAuth {
    static let client = "779535897206-fvklorbup8lskj8t73mqevavtki59hpl.apps.googleusercontent.com"
    static let scheme = client.split(separator: ".").reversed().joined(separator: ".")
    static let redirect = scheme + ":/oauthredirect"
    static let scope = "https://www.googleapis.com/auth/drive.file"
    static let http: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        #if os(watchOS)
        configuration.networkServiceType = .responsiveData
        configuration.timeoutIntervalForResource = 8
        configuration.waitsForConnectivity = false
        #endif
        return URLSession(configuration: configuration, delegate: DriveRedirectGuard(), delegateQueue: nil)
    }()
    static func base64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw DriveFailure.signIn }
        return base64(Data(bytes))
    }
    struct Tokens: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Int
    }
    #if !os(watchOS)
    static func exchange(_ fields: [String: String]) async throws -> Tokens {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) } +
            [URLQueryItem(name: "client_id", value: client)]
        request.httpBody = body.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data,response) = try await http.data(for: request)
        guard let code = (response as? HTTPURLResponse)?.statusCode, code == 200 else {
            if (response as? HTTPURLResponse)?.statusCode == 400 { throw DriveFailure.signIn }
            throw DriveFailure.unavailable
        }
        return try JSONDecoder().decode(Tokens.self, from: data)
    }
    static func key(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "Brain.GoogleDrive.v1",
         kSecAttrAccount as String: id.uuidString, kSecUseDataProtectionKeychain as String: true]
    }
    static func save(_ token: String, id: UUID) throws {
        var item = key(id)
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary,nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(key(id) as CFDictionary,[kSecValueData as String:Data(token.utf8)] as CFDictionary) == errSecSuccess
            else { throw DriveFailure.signIn }
        } else if status != errSecSuccess { throw DriveFailure.signIn }
    }
    static func refreshToken(_ id: UUID) throws -> String {
        var item = key(id)
        item[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let token = String(data: data,encoding: .utf8) else { throw DriveFailure.signIn }
        return token
    }
    static func forget(_ id: UUID) { SecItemDelete(key(id) as CFDictionary) }
    #endif
}

#if !os(watchOS)
@MainActor final class DriveLogin: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var web: ASWebAuthenticationSession?
    #if os(macOS)
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? ASPresentationAnchor()
    }
    #else
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }
    #endif

    func login() async throws -> DriveOAuth.Tokens {
        guard Bundle.main.bundleIdentifier == "com.deemidroll.brain.ios" else { throw DriveFailure.signIn }
        let state = try DriveOAuth.random(), verifier = try DriveOAuth.random()
        var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        url.queryItems = ["client_id": DriveOAuth.client, "redirect_uri": DriveOAuth.redirect, "response_type":"code",
                          "scope":DriveOAuth.scope, "state":state, "prompt":"select_account consent",
                          "code_challenge_method":"S256",
                          "code_challenge": DriveOAuth.base64(Data(SHA256.hash(data: Data(verifier.utf8))))]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        defer { web = nil }
        guard let requestURL = url.url else { throw DriveFailure.signIn }
        let code = try await Self.authorizationCode(state:state) { completion in
            let session = ASWebAuthenticationSession(url:requestURL, callbackURLScheme:DriveOAuth.scheme,
                                                     completionHandler:completion)
            session.presentationContextProvider = self
            web = session
            return session.start()
        }
        return try await DriveOAuth.exchange(["code":code, "code_verifier":verifier,
                                               "grant_type":"authorization_code", "redirect_uri":DriveOAuth.redirect])
    }

    func signInToBrain(ticket: String, state: String) async throws -> String {
        guard ticket.range(of: #"^(tf\.)?[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil,
              let url = URL(string: "https://brain.dmdrll.com/api/trigger/login/start?ticket=" + ticket) else {
            throw DriveFailure.signIn
        }
        let scheme = "com.deemidroll.brain.login"
        defer { web = nil }
        return try await Self.authorizationCode(state: state, scheme: scheme) { completion in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme, completionHandler: completion)
            session.presentationContextProvider = self
            web = session
            return session.start()
        }
    }

    // Safari may return on an XPC queue. The completion must be Sendable,
    // even if creating the authentication session requires the main actor.
    static func authorizationCode(
        state: String, scheme: String = DriveOAuth.scheme, start: (@escaping @Sendable (URL?, Error?) -> Void) -> Bool
    ) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let pending = OSAllocatedUnfairLock(initialState: Optional(continuation))
            let complete: @Sendable (URL?, Error?) -> Void = { callback, error in
                // A failure to start and a late callback may race.
                guard let reply = pending.withLock({ value in
                    defer { value = nil }
                    return value
                }) else { return }
                // Web authentication may return an empty fragment or empty host.
                // Retain the exact scheme, path, state and single-use code checks.
                guard error == nil, let callback, callback.scheme == scheme, (callback.fragment ?? "").isEmpty,
                      (callback.host ?? "").isEmpty, callback.user == nil, callback.password == nil,
                      callback.port == nil, callback.path == "/oauthredirect",
                      let items = URLComponents(url:callback,resolvingAgainstBaseURL:false)?.queryItems,
                      items.filter({ $0.name == "state" }).map(\.value) == [state],
                      !items.contains(where: { $0.name == "error" }),
                      items.filter({ $0.name == "code" }).count == 1,
                      let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
                    reply.resume(throwing:error ?? DriveFailure.signIn)
                    return
                }
                reply.resume(returning:code)
            }
            if !start(complete) { complete(nil,DriveFailure.signIn) }
        }
    }
}

struct DriveLoginButton: View {
    let reconnecting: Bool
    @State private var signingIn = false
    @State private var signInFailed = false

    var body: some View {
        Button(reconnecting ? "Reconnect" : "Connect") {
            signingIn = true
            Task { @MainActor in
                defer { signingIn = false }
                do {
                    let tokens = try await DriveLogin().login()
                    try await DriveTranscriptCopies.shared.connect(tokens:tokens)
                } catch { signInFailed = true }
            }
        }
        .accessibilityIdentifier("brain.drive.connect")
        .disabled(signingIn)
        .alert("Google Drive is not connected",isPresented:$signInFailed) {
            Button("OK") {}
        } message: {
            Text("Use a Google account allowed for Brain testing. When reconnecting, choose the original account and keep the Brain folder private.")
        }
    }
}
#endif
#endif
