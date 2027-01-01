import Foundation
import Testing
@testable import BrainCore

@MainActor
struct DriveLoginTests {
    private static let redirect = DriveOAuth.redirect + "?state=fixture&code=success"

    @Test func browserReturnsOnBackgroundQueue() async throws {
        let url = try #require(URL(string: Self.redirect))
        let code = try await DriveLogin.authorizationCode(state:"fixture") { complete in
            DispatchQueue.global(qos:.userInitiated).async {
                #expect(!Thread.isMainThread)
                complete(url, nil)
                complete(nil, DriveFailure.cancelled)
            }
            return true
        }
        #expect(code == "success")
    }

    @Test func brainAndDriveCallbacksAreSeparate() async throws {
        let scheme = "com.deemidroll.brain.login"
        let url = try #require(URL(string: scheme + ":/oauthredirect?state=fixture&code=ok"))
        let code = try await DriveLogin.authorizationCode(state:"fixture", scheme:scheme) { complete in
            DispatchQueue.global().async { complete(url, nil) }
            return true
        }
        #expect(code == "ok")
        let ticket = "tf." + String(repeating: "A", count: 43)
        let webReturn = try #require(URL(string: scheme + ":/oauthredirect?state=fixture&code=" + ticket + "#"))
        let result = try await DriveLogin.authorizationCode(state:"fixture", scheme:scheme) { complete in
            complete(webReturn, nil)
            return true
        }
        #expect(result == ticket)
        for (expected, wrong) in [(scheme, Self.redirect), (DriveOAuth.scheme, url.absoluteString),
                                  (scheme, scheme + "://other.example/oauthredirect?state=fixture&code=ok"),
                                  (scheme, url.absoluteString + "#error")] {
            await #expect(throws: DriveFailure.self) {
                try await DriveLogin.authorizationCode(state:"fixture", scheme:expected) { complete in
                    complete(URL(string:wrong), nil)
                    return true
                }
            }
        }
    }

    @Test func rejectedStartIgnoresLateCallback() async {
        await #expect(throws: DriveFailure.self) {
            try await DriveLogin.authorizationCode(state:"fixture") { complete in
                DispatchQueue.main.async { complete(URL(string:Self.redirect), nil) }
                return false
            }
        }
    }

    @Test(arguments: ["state=wrong&code=x", "state=fixture&code=", "state=fixture&code=a&code=b",
                      "state=fixture&code=a&error=denied", "state=fixture&state=fixture&code=x"])
    func rejectsInvalidReply(query: String) async {
        await #expect(throws: DriveFailure.self) {
            try await DriveLogin.authorizationCode(state:"fixture") { complete in
                complete(URL(string:DriveOAuth.redirect + "?" + query), nil)
                return true
            }
        }
    }
}
