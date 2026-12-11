import AppKit
import CryptoKit
import SwiftUI
import XCTest
import CopilotProjectsCore
@testable import CopilotProjectsHost

/// A disk image's bytes, and the digest GitHub states for them.
let sampleImage = Data("a disk image".utf8)
let sampleDigest = "sha256:" + SHA256.hash(data: sampleImage).map { String(format: "%02x", $0) }.joined()

/// The id GitHub gives an asset in these tests: one per name.
func assetID(_ name: String) -> Int {
    name.utf8.reduce(0) { $0 + Int($1) }
}

/// GitHub and gh as an update check meets them: what each request is answered, by the
/// token it carries, and what was asked of both. No test reaches the network or runs gh.
final class GitHubStandIn: @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [URLRequest] = []
    private var fetched: [URLRequest] = []
    private var read: [String] = []
    private var listed = 0

    /// The status and body a request is answered, by its Authorization header.
    var answer: (String?) throws -> (Int, Data) = { _ in (200, Data()) }
    /// The status, headers and body a download is answered.
    var image: (URLRequest) throws -> (Int, [String: String], Data) = { _ in (200, [:], sampleImage) }
    /// The accounts gh lists, or the error of a gh that cannot.
    var logins: Result<[String], Error> = .success([])
    /// What gh gives for an account: its token, none, or an error.
    var tokens: [String: Result<String?, Error>] = [:]
    /// Awaited before a request is answered, to keep a check running.
    var hold: () async -> Void = {}
    var onRequest: () -> Void = {}

    var requests: [URLRequest] { lock.withLock { sent } }
    /// The downloads asked for, in order.
    var downloads: [URLRequest] { lock.withLock { fetched } }
    /// The Authorization header of each request, in order: nil where it carried no token.
    var authorizations: [String?] { requests.map { $0.value(forHTTPHeaderField: "Authorization") } }
    /// The accounts whose token gh was asked for, in order.
    var tokensRead: [String] { lock.withLock { read } }
    /// How often gh was asked which accounts are signed in.
    var timesListed: Int { lock.withLock { listed } }

    func check(running version: String = "2026.12.10.1", repository: String = "sample/workspace") -> UpdateCheck {
        UpdateCheck(
            repository: repository, version: version,
            fetch: { [self] request in
                lock.withLock { sent.append(request) }
                onRequest()
                await hold()
                let (status, body) = try answer(request.value(forHTTPHeaderField: "Authorization"))
                let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (body, response)
            },
            download: { [self] request, file in
                lock.withLock { fetched.append(request) }
                let (status, headers, body) = try image(request)
                try body.write(to: file)
                return HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            },
            logins: { [self] in
                lock.withLock { listed += 1 }
                return try logins.get()
            },
            token: { [self] login in
                lock.withLock { read.append(login) }
                guard let token = tokens[login] else { return nil }
                return try token.get()
            }
        )
    }
}

/// The latest release as GitHub's API gives it, with the fields a check reads and, for
/// each asset, an address it does not read.
func latestRelease(
    tag: String = "v2026.12.11.2",
    page: String = "https://github.com/sample/workspace/releases/tag/v2026.12.11.2",
    assets: [String] = ["Copilot-Projects-2026.12.11.2.dmg"],
    size: Int = sampleImage.count,
    digest: String? = sampleDigest
) -> Data {
    let fields: [String: Any] = [
        "tag_name": tag, "html_url": page, "draft": false, "prerelease": false,
        "assets": assets.map { name -> [String: Any] in
            [
                "id": assetID(name), "name": name, "size": size, "digest": digest ?? NSNull(),
                "url": "https://example.com/elsewhere/assets/1",
            ]
        },
    ]
    return try! JSONSerialization.data(withJSONObject: fields)
}

struct GhFailure: LocalizedError {
    var errorDescription: String? { "gh did not answer." }
}

/// The release `latestRelease()` describes, as an update.
let sampleUpdate = AvailableUpdate(
    version: "2026.12.11.2",
    page: URL(string: "https://github.com/sample/workspace/releases/tag/v2026.12.11.2")!,
    image: .init(
        id: assetID("Copilot-Projects-2026.12.11.2.dmg"), name: "Copilot-Projects-2026.12.11.2.dmg",
        size: sampleImage.count, digest: sampleDigest))

final class UpdateCheckTests: XCTestCase {
    private let update = sampleUpdate
    /// Where a test's app and the installer's result would be: no test here installs.
    private let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("updates-\(UUID().uuidString)")
    private var idle: UpdateInstall {
        UpdateInstall(app: scratch.appendingPathComponent("Sample.app"), result: scratch.appendingPathComponent("update-result"))
    }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: idle.app, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: scratch)
    }

    private let refusal = "GitHub answered HTTP 404 for the latest release of sample/workspace. "
        + "Its releases may need an account. Run gh auth login as one that can read them."
    private var refused: UpdateCheckResult { .failed(refusal) }

    /// What a build at `running` makes of the latest release GitHub gives it.
    private func answer(to release: Data, running: String = "2026.12.10.1") async -> UpdateCheckResult {
        let github = GitHubStandIn()
        github.answer = { _ in (200, release) }
        return await github.check(running: running).run()
    }

    // MARK: - which release counts

    func testOnlyAReleaseAfterTheRunningOneIsAnUpdate() async {
        var result = await answer(to: latestRelease())
        XCTAssertEqual(result, .available(update))
        // The running release, and a build that is ahead of the latest.
        result = await answer(to: latestRelease(), running: "2026.12.11.2")
        XCTAssertEqual(result, .upToDate)
        result = await answer(to: latestRelease(), running: "2026.12.11.3")
        XCTAssertEqual(result, .upToDate)
        // Versions order by their numbers, not their characters: 12.11 is after 12.9.
        result = await answer(to: latestRelease(), running: "2026.12.9.3")
        XCTAssertEqual(result, .available(update))
        let earlier = latestRelease(tag: "v2026.12.9.3", assets: ["Copilot-Projects-2026.12.9.3.dmg"])
        result = await answer(to: earlier, running: "2026.12.11.2")
        XCTAssertEqual(result, .upToDate)
    }

    func testAReleaseCountsOnlyWithItsOwnDiskImage() async {
        let without = [[], ["Copilot-Projects-2026.12.11.1.dmg"], ["Copilot-Projects-2026.12.11.2.dmg.sha256", "notes.txt"]]
        for assets in without {
            let result = await answer(to: latestRelease(assets: assets))
            XCTAssertEqual(result, .upToDate, "\(assets)")
        }
        // Another disk image beside its own does not hide it.
        let both = ["Copilot-Projects-Tools-2026.12.11.2.dmg", "Copilot-Projects-2026.12.11.2.dmg"]
        let result = await answer(to: latestRelease(assets: both))
        XCTAssertEqual(result, .available(update))
    }

    func testATagThatIsNotAVersionIsNotAnUpdate() async {
        // Each orders after the running version, has a page of the publisher, and has a disk
        // image named for what follows its first character: only its form keeps it out.
        for tag in ["x2026.12.11.2", "vnext", "v2026.12.11.2-rc.1"] {
            let result = await answer(to: latestRelease(tag: tag, assets: ["Copilot-Projects-\(tag.dropFirst()).dmg"]))
            XCTAssertEqual(result, .upToDate, tag)
        }
    }

    func testThePageIsThePublishersPageOfTheTagWhateverTheAnswerSays() async {
        // The answer names a page too. It is not read, so no answer can say where the user is sent.
        let result = await answer(to: latestRelease(page: "https://example.com/sample/workspace/releases/tag/v2026.12.11.2"))
        XCTAssertEqual(result, .available(update))
    }

    // MARK: - who is asked

    func testTheFirstRequestCarriesNoTokenAndItsAnswerAsksGhNothing() async throws {
        let github = GitHubStandIn()
        github.logins = .success(["first"])
        github.tokens = ["first": .success("token-1")]
        github.answer = { _ in (200, latestRelease()) }
        let result = await github.check().run()
        XCTAssertEqual(result, .available(update))
        XCTAssertEqual(github.authorizations, [nil])
        XCTAssertEqual(github.timesListed, 0)
        let request = try XCTUnwrap(github.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/sample/workspace/releases/latest")
    }

    func testARefusedRequestIsMadeAgainAsAnAccountOfGh() async {
        for status in [401, 403, 404, 429] {
            let github = GitHubStandIn()
            github.logins = .success(["first"])
            github.tokens = ["first": .success("token-1")]
            github.answer = { $0 == "Bearer token-1" ? (200, latestRelease()) : (status, Data()) }
            let result = await github.check().run()
            XCTAssertEqual(result, .available(update), "HTTP \(status)")
            XCTAssertEqual(github.authorizations, [nil, "Bearer token-1"], "HTTP \(status)")
        }
    }

    func testAnAnswerThatIsNotARefusalFailsWithoutAskingGh() async {
        let github = GitHubStandIn()
        github.logins = .success(["first"])
        github.tokens = ["first": .success("token-1")]
        github.answer = { $0 == nil ? (500, Data()) : (200, latestRelease()) }
        let result = await github.check().run()
        XCTAssertEqual(result, .failed("GitHub answered HTTP 500 for the latest release of sample/workspace."))
        XCTAssertEqual(github.authorizations, [nil])
        XCTAssertEqual(github.timesListed, 0)
    }

    func testEachAccountIsTriedOnceInGhsOrderAndARefusalOfAllFails() async {
        let github = GitHubStandIn()
        github.logins = .success(["first", "second"])
        github.tokens = ["first": .success("token-1"), "second": .success("token-2")]
        github.answer = { _ in (404, Data()) }
        let result = await github.check().run()
        XCTAssertEqual(result, refused)
        XCTAssertEqual(github.authorizations, [nil, "Bearer token-1", "Bearer token-2"])
    }

    func testAnAccountGhFailsForIsPassedOverAndTheNextAnswers() async {
        let github = GitHubStandIn()
        github.logins = .success(["slow", "signed-out", "good"])
        github.tokens = ["slow": .failure(GhFailure()), "signed-out": .success(nil), "good": .success("token-good")]
        github.answer = { $0 == "Bearer token-good" ? (200, latestRelease()) : (404, Data()) }
        let result = await github.check().run()
        XCTAssertEqual(result, .available(update))
        XCTAssertEqual(github.tokensRead, ["slow", "signed-out", "good"])
        XCTAssertEqual(github.authorizations, [nil, "Bearer token-good"])
    }

    func testAnAccountsTokenIsReadOnlyWhenTheOneBeforeItWasRefused() async {
        let github = GitHubStandIn()
        github.logins = .success(["first", "second"])
        github.tokens = ["first": .success("token-1"), "second": .success("token-2")]
        github.answer = { $0 == nil ? (404, Data()) : (200, latestRelease()) }
        let result = await github.check().run()
        XCTAssertEqual(result, .available(update))
        XCTAssertEqual(github.tokensRead, ["first"])
        XCTAssertEqual(github.authorizations, [nil, "Bearer token-1"])
    }

    func testAnAccountAnsweredOtherwiseThanWithARefusalEndsTheCheck() async {
        let github = GitHubStandIn()
        github.logins = .success(["first", "second"])
        github.tokens = ["first": .success("token-1"), "second": .success("token-2")]
        github.answer = { $0 == nil ? (404, Data()) : $0 == "Bearer token-1" ? (500, Data()) : (200, latestRelease()) }
        let result = await github.check().run()
        XCTAssertEqual(result, .failed("GitHub answered HTTP 500 for the latest release of sample/workspace."))
        XCTAssertEqual(github.tokensRead, ["first"])
        XCTAssertEqual(github.authorizations, [nil, "Bearer token-1"])
    }

    func testTheAccountsAreReadFromGhOneAtATimeTheActiveOneFirst() async throws {
        // A stand-in for `gh`: two accounts signed in, the second of them active, and a token
        // for the other only. It writes down what it is asked.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gh = root.appendingPathComponent("gh")
        let asked = root.appendingPathComponent("asked")
        try """
        #!/bin/sh
        echo "$*" >> "\(asked.path)"
        case "$*" in
        "auth status --hostname github.com --json hosts")
          echo '{"hosts":{"github.com":[{"login":"other","state":"success","active":false},\
        {"login":"main","state":"success","active":true}]}}' ;;
        "auth token --hostname github.com --user other") echo token-of-other ;;
        *) exit 1 ;;
        esac
        """.write(to: gh, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        let previous = ProcessInfo.processInfo.environment["COPILOT_PROJECTS_GH"]
        setenv("COPILOT_PROJECTS_GH", gh.path, 1)
        defer {
            if let previous { setenv("COPILOT_PROJECTS_GH", previous, 1) } else { unsetenv("COPILOT_PROJECTS_GH") }
        }
        let github = GitHubStandIn()
        github.answer = { $0 == "Bearer token-of-other" ? (200, latestRelease()) : (404, Data()) }
        // The check as the app makes it, but for where its requests go.
        let check = UpdateCheck(repository: "sample/workspace", version: "2026.12.10.1", fetch: github.check().fetch)
        let result = await check.run()
        XCTAssertEqual(result, .available(update))
        XCTAssertEqual(github.authorizations, [nil, "Bearer token-of-other"])
        XCTAssertEqual(try String(contentsOf: asked, encoding: .utf8).split(separator: "\n").map(String.init), [
            "auth status --hostname github.com --json hosts",
            "auth token --hostname github.com --user main",
            "auth token --hostname github.com --user other",
        ])
    }

    func testWithNoAccountToAskTheRefusalIsTheAnswerAndAListingThatFailsIsItsOwn() async {
        // gh is missing or signed out: there is no account to ask.
        let github = GitHubStandIn()
        github.answer = { _ in (404, Data()) }
        var result = await github.check().run()
        XCTAssertEqual(result, refused)
        XCTAssertEqual(github.authorizations, [nil])
        // gh did not say who is signed in. The reason is gh's: the refusal would tell a user
        // who is signed in to sign in.
        github.logins = .failure(GhFailure())
        result = await github.check().run()
        XCTAssertEqual(result, .failed("gh did not answer."))
        XCTAssertEqual(github.authorizations, [nil, nil])
    }

    func testARequestThatFailsAndAnAnswerThatIsNoReleaseFailWithTheirReason() async {
        let offline = URLError(.notConnectedToInternet)
        let github = GitHubStandIn()
        github.answer = { _ in throw offline }
        var result = await github.check().run()
        XCTAssertEqual(result, .failed(offline.localizedDescription))
        result = await answer(to: Data("{}".utf8))
        guard case .failed = result else { return XCTFail("\(result)") }
    }

    // MARK: - the download

    private var file: URL { scratch.appendingPathComponent("image.dmg") }
    private let assetAddress = "https://api.github.com/repos/sample/workspace/releases/assets/\(sampleUpdate.image.id)"

    /// Why the download of `update` from `github` failed, or nil when it did not.
    private func failure(downloading update: AvailableUpdate, from github: GitHubStandIn) async -> String? {
        do {
            try await github.check().downloadImage(of: update, to: file)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// The sample update with another size or digest stated for its image.
    private func updateStating(size: Int = sampleImage.count, digest: String?) -> AvailableUpdate {
        AvailableUpdate(
            version: update.version, page: update.page,
            image: .init(id: update.image.id, name: update.image.name, size: size, digest: digest))
    }

    func testTheImageIsTheAssetWithTheNameAndItsAddressIsBuiltFromThePublisherAndItsId() async throws {
        let github = GitHubStandIn()
        // Another disk image comes first, and each asset's own address leads elsewhere.
        let both = ["Copilot-Projects-Tools-2026.12.11.2.dmg", "Copilot-Projects-2026.12.11.2.dmg"]
        github.answer = { _ in (200, latestRelease(assets: both)) }
        let result = await github.check().run()
        XCTAssertEqual(result, .available(update), "the image is the named asset's: its id, size and digest")
        try await github.check().downloadImage(of: update, to: file)
        XCTAssertEqual(github.downloads.map { $0.url?.absoluteString }, [assetAddress], "an answer of 200 is the image")
        XCTAssertEqual(github.downloads[0].value(forHTTPHeaderField: "Accept"), "application/octet-stream")
        XCTAssertNil(github.downloads[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(try Data(contentsOf: file), sampleImage)
    }

    func testARedirectIsAnsweredByARequestMadeHereWithNoHeaderOfThisApp() async throws {
        let github = GitHubStandIn()
        github.logins = .success(["first"])
        github.tokens = ["first": .success("token-1")]
        let elsewhere = "https://downloads.example.com/signed/image?key=1"
        // The publisher's releases need an account, and its API sends the download on to another host.
        github.image = { request in
            if request.url?.host == "downloads.example.com" { return (200, [:], sampleImage) }
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer token-1"
                ? (302, ["Location": elsewhere], Data()) : (404, [:], Data())
        }
        try await github.check().downloadImage(of: update, to: file)
        XCTAssertEqual(github.downloads.map { $0.url?.absoluteString }, [assetAddress, assetAddress, elsewhere])
        XCTAssertEqual(
            github.downloads.map { $0.value(forHTTPHeaderField: "Authorization") }, [nil, "Bearer token-1", nil])
        XCTAssertEqual(github.downloads[2].allHTTPHeaderFields ?? [:], [:], "nothing of this app's goes to the other host")
        XCTAssertEqual(try Data(contentsOf: file), sampleImage)
    }

    func testAnAssetThatMovedIsAskedAtItsNewAddressAsTheFirstRequestWas() async throws {
        // The publisher's repository was renamed: GitHub answers with the asset's new address
        // at its own host, where an account is needed and the download is sent on.
        let github = GitHubStandIn()
        github.logins = .success(["first"])
        github.tokens = ["first": .success("token-1")]
        let moved = "https://api.github.com/repositories/42/releases/assets/\(sampleUpdate.image.id)"
        let elsewhere = "https://downloads.example.com/signed/image?key=1"
        github.image = { request in
            switch request.url?.absoluteString {
            case self.assetAddress: return (301, ["Location": moved], Data())
            case elsewhere: return (200, [:], sampleImage)
            default:
                guard request.value(forHTTPHeaderField: "Accept") == "application/octet-stream" else {
                    return (200, [:], Data("{\"name\": \"the asset, described\"}".utf8))
                }
                return request.value(forHTTPHeaderField: "Authorization") == "Bearer token-1"
                    ? (302, ["Location": elsewhere], Data()) : (404, [:], Data())
            }
        }
        try await github.check().downloadImage(of: update, to: file)
        XCTAssertEqual(github.downloads.map { $0.url?.absoluteString }, [assetAddress, moved, moved, elsewhere])
        XCTAssertEqual(
            github.downloads.map { $0.value(forHTTPHeaderField: "Authorization") }, [nil, nil, "Bearer token-1", nil])
        XCTAssertEqual(github.downloads[3].allHTTPHeaderFields ?? [:], [:], "nothing of this app's goes to the other host")
        XCTAssertEqual(try Data(contentsOf: file), sampleImage)
        // An address that moves again is not followed further.
        github.image = { _ in (301, ["Location": moved], Data()) }
        let reason = await failure(downloading: update, from: github)
        XCTAssertEqual(reason, "GitHub answered HTTP 301 for the download of Copilot-Projects-2026.12.11.2.dmg.")
    }

    func testARedirectThatIsNotToAnHTTPSAddressIsNotFollowed() async {
        for location in ["http://downloads.example.com/image", "/releases/image", nil] {
            let github = GitHubStandIn()
            github.image = { _ in (302, location.map { ["Location": $0] } ?? [:], sampleImage) }
            let reason = await failure(downloading: update, from: github)
            XCTAssertEqual(
                reason, "GitHub answered HTTP 302 for the download of Copilot-Projects-2026.12.11.2.dmg.", "\(location ?? "none")")
            XCTAssertEqual(github.downloads.count, 1, "\(location ?? "none")")
        }
    }

    func testARefusedDownloadIsAskedAsEachAccountAndWhatTheOtherHostAnswersMustBeTheFile() async {
        let github = GitHubStandIn()
        github.logins = .success(["first", "second"])
        github.tokens = ["first": .success("token-1"), "second": .success("token-2")]
        github.image = { _ in (404, [:], Data()) }
        var reason = await failure(downloading: update, from: github)
        XCTAssertEqual(reason, "GitHub answered HTTP 404 for the download of Copilot-Projects-2026.12.11.2.dmg. "
            + "Its releases may need an account. Run gh auth login as one that can read them.")
        XCTAssertEqual(
            github.downloads.map { $0.value(forHTTPHeaderField: "Authorization") }, [nil, "Bearer token-1", "Bearer token-2"])
        // The other host is asked once, with no account, and its answer stands.
        let other = GitHubStandIn()
        other.logins = .success(["first"])
        other.tokens = ["first": .success("token-1")]
        other.image = { $0.url?.host == "api.github.com" ? (302, ["Location": "https://downloads.example.com/image"], Data()) : (500, [:], Data()) }
        reason = await failure(downloading: update, from: other)
        XCTAssertEqual(reason, "GitHub answered HTTP 500 for the download of Copilot-Projects-2026.12.11.2.dmg.")
        XCTAssertEqual(other.downloads.count, 2)
    }

    func testTheDownloadIsHeldToTheSizeAndTheDigestTheReleaseStates() async {
        let github = GitHubStandIn()
        let differs = "The downloaded Copilot-Projects-2026.12.11.2.dmg is not the file the release names: "
            + "its size or its SHA-256 differs."
        var reason = await failure(downloading: updateStating(size: sampleImage.count + 1, digest: sampleDigest), from: github)
        XCTAssertEqual(reason, differs)
        let ofOtherBytes = "sha256:" + SHA256.hash(data: Data("another image".utf8)).map { String(format: "%02x", $0) }.joined()
        reason = await failure(downloading: updateStating(digest: ofOtherBytes), from: github)
        XCTAssertEqual(reason, differs)
        // A release that states no digest, or one of another kind, is not downloaded at all.
        let asked = github.downloads.count
        for digest in [nil, "sha256:abc", "md5:" + String(repeating: "a", count: 64), sampleDigest.uppercased()] {
            reason = await failure(downloading: updateStating(digest: digest), from: github)
            XCTAssertEqual(reason, "The release does not state a SHA-256 digest for Copilot-Projects-2026.12.11.2.dmg.", digest ?? "none")
        }
        XCTAssertEqual(github.downloads.count, asked)
        // A release with no digest is still told of: only its installation needs one.
        github.answer = { _ in (200, latestRelease(digest: nil)) }
        let result = await github.check().run()
        XCTAssertEqual(result, .available(updateStating(digest: nil)))
    }

    func testTheSessionFollowsNoRedirectByItself() async throws {
        // The app's own download in a real session, with a stand-in for the network under it:
        // the API's address is answered with a redirect to another host.
        RedirectingNetwork.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectingNetwork.self]
        let check = UpdateCheck(
            repository: "sample/workspace", version: "2026.12.10.1",
            download: UpdateCheck.downloader(in: URLSession(configuration: configuration)),
            logins: { ["first"] }, token: { _ in "token-1" })
        try await check.downloadImage(of: update, to: file)
        let seen = RedirectingNetwork.requests
        XCTAssertEqual(seen.map { $0.url?.host }, ["api.github.com", "api.github.com", "downloads.example.com"])
        XCTAssertEqual(seen.map { $0.value(forHTTPHeaderField: "Authorization") }, [nil, "Bearer token-1", nil])
        // A request the session made by itself would carry what the first one carried.
        XCTAssertNil(seen[2].value(forHTTPHeaderField: "Accept"), "the other host is asked by the app, not by the session")
        XCTAssertEqual(try Data(contentsOf: file), sampleImage)
    }

    // MARK: - which build checks

    func testOnlyAPublishedBuildRunWithTheSharedStateChecks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        /// A bundle of version 2026.12.10.1, with release notes of `build` when it is given.
        func bundle(_ name: String, notesOfBuild build: String?) throws -> Bundle {
            let url = root.appendingPathComponent("\(name).bundle")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let info: [String: Any] = [
                "CFBundleIdentifier": "test.updates.\(UUID().uuidString)",
                "CFBundleShortVersionString": "2026.12.10.1", "CFBundleVersion": "2026.12.10.1",
            ]
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: url.appendingPathComponent("Info.plist"))
            if let build {
                let notes: [String: Any] = [
                    "schemaVersion": 1, "repository": "sample/workspace",
                    "version": "2026.12.10.1", "build": build,
                    "sourceRevision": String(repeating: "a", count: 40),
                    "markdown": "## Fixes\n\n- A fix", "plainText": "Fixes\n\n- A fix",
                ]
                try JSONSerialization.data(withJSONObject: notes)
                    .write(to: url.appendingPathComponent("release-notes.json"))
            }
            return try XCTUnwrap(Bundle(url: url))
        }

        let published = try bundle("Published", notesOfBuild: "2026.12.10.1")
        let check = try XCTUnwrap(UpdateCheck.installed(bundle: published, environment: [:]))
        XCTAssertEqual(check.repository, "sample/workspace")
        XCTAssertEqual(check.version, "2026.12.10.1")
        // An instance run with its own state.
        XCTAssertNil(UpdateCheck.installed(bundle: published, environment: ["COPILOT_PROJECTS_STATE_DIR": root.path]))
        // A developer's build has no release notes, and notes of another build name no publisher.
        XCTAssertNil(UpdateCheck.installed(bundle: try bundle("Development", notesOfBuild: nil), environment: [:]))
        XCTAssertNil(UpdateCheck.installed(bundle: try bundle("Mismatched", notesOfBuild: "2026.12.9.1"), environment: [:]))
    }

    // MARK: - when it checks

    /// A checker whose check GitHub leaves unanswered until `answer` is called, with the
    /// expectation that it has asked.
    @MainActor
    private func heldChecker() -> (UpdateChecker, GitHubStandIn, asked: XCTestExpectation, answer: () -> Void) {
        let github = GitHubStandIn()
        github.answer = { _ in (200, latestRelease()) }
        let (closed, gate) = AsyncStream<Void>.makeStream()
        let opened = Task { for await _ in closed {} }
        github.hold = { await opened.value }
        let asked = expectation(description: "the check asked GitHub")
        asked.assertForOverFulfill = false
        github.onRequest = { asked.fulfill() }
        return (UpdateChecker(check: github.check(), installer: idle), github, asked, { gate.finish() })
    }

    @MainActor
    func testACheckAskedForWhileOneRunsWaitsForItsAnswer() async {
        let (checker, github, asked, answer) = heldChecker()
        let first = Task { await checker.checkNow() }
        await fulfillment(of: [asked], timeout: 10)
        // The second is asked for on the main actor, and is waiting by the time this test goes on.
        let entered = expectation(description: "the second check is asked for")
        let second = Task {
            entered.fulfill()
            return await checker.checkNow()
        }
        await fulfillment(of: [entered], timeout: 10)
        answer()
        let answers = await [first.value, second.value]
        XCTAssertEqual(answers, [.available(update), .available(update)])
        XCTAssertEqual(github.requests.count, 1, "one check asked GitHub")
        XCTAssertEqual(checker.available, update)
    }

    @MainActor
    func testCheckForUpdatesChosenAgainBeforeItsAnswerAnswersOnce() async {
        _ = NSApplication.shared
        let (checker, _, asked, answer) = heldChecker()
        let alerts = NSCountedSet()
        let choose = {
            await checker.checkAndAnswer(
                present: { alerts.add($0.messageText); return .alertSecondButtonReturn }, open: { _ in })
        }
        let first = Task { await choose() }
        await fulfillment(of: [asked], timeout: 10)
        let entered = expectation(description: "it is chosen again")
        let second = Task {
            entered.fulfill()
            await choose()
        }
        await fulfillment(of: [entered], timeout: 10)
        answer()
        await first.value
        await second.value
        XCTAssertEqual(alerts.count(for: "Copilot Projects 2026.12.11.2 is available"), 1)
    }

    @MainActor
    func testWhatACheckFoundStaysUntilACheckAnswersOtherwise() async {
        let github = GitHubStandIn()
        let checker = UpdateChecker(check: github.check(), installer: idle)
        github.answer = { _ in (200, latestRelease()) }
        _ = await checker.checkNow()
        XCTAssertEqual(checker.available, update)
        // A check that fails says nothing of the release.
        github.answer = { _ in (404, Data()) }
        let failed = await checker.checkNow()
        XCTAssertEqual(failed, refused)
        XCTAssertEqual(checker.available, update)
        // The release was withdrawn, and the latest is the running one again.
        github.answer = { _ in (200, latestRelease(tag: "v2026.12.10.1", assets: ["Copilot-Projects-2026.12.10.1.dmg"])) }
        _ = await checker.checkNow()
        XCTAssertNil(checker.available)
    }

    @MainActor
    func testTheScheduleWaitsItsDelayAndThenChecksAtEachInterval() async throws {
        /// A checker and the stand-in it asks, which fulfils `asked` at each check.
        func checker(_ asked: XCTestExpectation? = nil) -> (UpdateChecker, GitHubStandIn) {
            let github = GitHubStandIn()
            github.answer = { _ in (200, latestRelease()) }
            github.onRequest = { asked?.fulfill() }
            return (UpdateChecker(check: github.check(), installer: idle), github)
        }
        // Nothing is asked before the delay, and after the first check nothing before the interval.
        let (late, unasked) = checker()
        late.start(after: .seconds(3600), every: .milliseconds(1))
        let first = expectation(description: "the check after the delay")
        first.assertForOverFulfill = false
        let (once, askedOnce) = checker(first)
        once.start(after: .milliseconds(1), every: .seconds(3600))
        await fulfillment(of: [first], timeout: 10)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(unasked.requests.count, 0, "no check before the delay has passed")
        XCTAssertEqual(askedOnce.requests.count, 1, "no second check before the interval has passed")

        let thrice = expectation(description: "a check after the delay and one after each of two intervals")
        thrice.expectedFulfillmentCount = 3
        thrice.assertForOverFulfill = false
        let (often, _) = checker(thrice)
        often.start(after: .milliseconds(1), every: .milliseconds(1))
        await fulfillment(of: [thrice], timeout: 10)
        XCTAssertEqual(often.available, update)
    }

    // MARK: - how it tells

    @MainActor
    func testCheckForUpdatesAnswersInAnAlert() async {
        _ = NSApplication.shared
        let github = GitHubStandIn()
        let checker = UpdateChecker(check: github.check(), installer: idle)
        var opened: [URL] = []
        /// What the alert says and offers, with the button Escape chooses marked, the user then choosing `choice`.
        func alert(choosing choice: NSApplication.ModalResponse = .alertFirstButtonReturn) async -> [String] {
            var shown: [String] = []
            await checker.checkAndAnswer(
                present: { alert in
                    shown = [alert.messageText, alert.informativeText]
                        + alert.buttons.map { $0.title + ($0.keyEquivalent == "\u{1b}" ? " (Escape)" : "") }
                    return choice
                },
                open: { opened.append($0) })
            return shown
        }

        github.answer = { _ in (200, latestRelease(tag: "v2026.12.10.1", assets: ["Copilot-Projects-2026.12.10.1.dmg"])) }
        var shown = await alert()
        XCTAssertEqual(shown, ["You’re up to date", "You have Copilot Projects 2026.12.10.1.", "OK"])
        github.answer = { _ in (404, Data()) }
        shown = await alert()
        XCTAssertEqual(shown, [
            "Couldn’t Check for Updates", refusal, "OK",
        ])
        XCTAssertEqual(opened, [], "an answer that names no release opens nothing")

        github.answer = { _ in (200, latestRelease()) }
        shown = await alert(choosing: .alertSecondButtonReturn)
        XCTAssertEqual(shown, [
            "Copilot Projects 2026.12.11.2 is available",
            "You have 2026.12.10.1. Installing it quits Copilot Projects, Copilot Pull Requests and Copilot "
                + "Notifications, and opens the new version. Sessions keep running meanwhile.",
            "Install and Relaunch", "Later (Escape)",
        ])
        XCTAssertEqual(opened, [], "Later opens nothing")
        XCTAssertEqual(github.downloads.count, 0, "and downloads nothing")

        // A check that fails once a release is known: the line still names that release, and
        // the alert still leads to its page.
        github.answer = { _ in (404, Data()) }
        shown = await alert()
        XCTAssertEqual(shown, ["Couldn’t Check for Updates", refusal, "OK", "Open Release Page"])
        XCTAssertEqual(opened, [], "OK opens nothing")
        shown = await alert(choosing: .alertSecondButtonReturn)
        XCTAssertEqual(opened, [update.page])
        XCTAssertEqual(checker.available, update)
    }

    @MainActor
    func testAFailedChecksAlertOpensThePageItWasBuiltWith() async {
        _ = NSApplication.shared
        let github = GitHubStandIn()
        let checker = UpdateChecker(check: github.check(), installer: idle)
        github.answer = { _ in (200, latestRelease()) }
        _ = await checker.checkNow()
        // The check at the click fails. While its alert is up a scheduled check ends, and
        // finds that the publisher's latest release is no newer one any more.
        github.answer = { _ in (404, Data()) }
        var opened: [URL] = []
        await checker.checkAndAnswer(
            present: { alert in
                XCTAssertEqual(alert.buttons.map(\.title), ["OK", "Open Release Page"])
                github.answer = { _ in (200, latestRelease(tag: "v2026.12.10.1", assets: ["Copilot-Projects-2026.12.10.1.dmg"])) }
                Task { await checker.checkNow() }
                let limit = Date().addingTimeInterval(5)
                while checker.available != nil, Date() < limit { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
                return .alertSecondButtonReturn
            },
            open: { opened.append($0) })
        XCTAssertNil(checker.available, "the check that ended meanwhile found none")
        XCTAssertEqual(opened, [update.page], "the button opens what the alert was built with")
    }

    @MainActor
    func testWhereTheAppCannotBeReplacedTheOfferOpensTheReleasesPage() async throws {
        _ = NSApplication.shared
        // The installer moves the bundle out of its folder, which takes that both can be
        // written. The folder cannot where macOS runs the app from a read-only copy; the
        // bundle cannot where another account put the app there.
        let folder = scratch.appendingPathComponent("Apps")
        let app = folder.appendingPathComponent("Sample.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer {
            for path in [folder.path, app.path] {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            }
        }
        let github = GitHubStandIn()
        github.answer = { _ in (200, latestRelease()) }
        let installer = UpdateInstall(app: app, result: scratch.appendingPathComponent("update-result"))
        XCTAssertNil(installer.obstacle, "both can be written")
        for (locked, open) in [(folder.path, app.path), (app.path, folder.path)] {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked)
            let checker = UpdateChecker(check: github.check(), installer: installer)
            var shown: [String] = []
            var opened: [URL] = []
            await checker.checkAndAnswer(
                present: { alert in
                    shown = [alert.messageText, alert.informativeText] + alert.buttons.map(\.title)
                    // The user changes it while the alert is up: the button still does what it says.
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked)
                    return .alertFirstButtonReturn
                },
                open: { opened.append($0) }, quit: { XCTFail("the app is not asked to quit") })
            XCTAssertNil(installer.obstacle, "it can be replaced by now")
            XCTAssertEqual(shown, [
                "Copilot Projects 2026.12.11.2 is available",
                "You have 2026.12.10.1. Copilot Projects can’t replace itself here, because the app or its folder "
                    + "(\(folder.path)) can’t be changed. The release page has the download.",
                "Open Release Page", "Later",
            ], locked)
            XCTAssertEqual(opened, [update.page], locked)
            XCTAssertEqual(github.downloads.count, 0, "nothing is downloaded")
            XCTAssertNil(checker.phase)
        }
    }

    @MainActor
    func testTheAlertIsRunWhereTheMainQueueIsStillServed() async {
        _ = NSApplication.shared
        let github = GitHubStandIn()
        github.answer = { _ in (200, latestRelease()) }
        let checker = UpdateChecker(check: github.check(), installer: idle)
        // Terminal output and control commands reach the app on its main queue. The stand-in
        // for the alert does what a modal alert does while it is up: it runs the run loop.
        let served = NSCountedSet()
        await checker.checkAndAnswer(
            present: { _ in
                DispatchQueue.main.async { served.add("a block of the main queue") }
                let limit = Date().addingTimeInterval(2)
                while served.count == 0, Date() < limit { CFRunLoopRunInMode(.defaultMode, 0.01, true) }
                return .alertSecondButtonReturn
            },
            open: { _ in })
        XCTAssertEqual(served.count, 1, "the main queue is served while the alert is up")
    }

    @available(*, deprecated, message: "sets an attribute of the app with AppKit's older accessibility calls")
    @MainActor
    func testTheIndicatorNamesTheNewerReleaseAndOffersIt() async throws {
        _ = NSApplication.shared
        let github = GitHubStandIn()
        github.answer = { _ in (200, latestRelease()) }
        let checker = UpdateChecker(check: github.check(), installer: idle)
        var chosen = 0
        let host = NSHostingView(rootView: UpdateIndicator(updates: checker) { chosen += 1 })
        host.frame = NSRect(x: 0, y: 0, width: 152, height: 40)
        let restore = assistiveClient()
        defer { restore() }
        /// What the indicator gives an assistive client, once the view has been drawn again.
        func drawn() -> [String] {
            for _ in 0..<8 {
                CFRunLoopRunInMode(.defaultMode, 0, false)
                host.layoutSubtreeIfNeeded()
            }
            return accessibilityTexts(under: host)
        }

        XCTAssertEqual(drawn(), [], "with no newer release there is no indicator")
        _ = await checker.checkNow()
        XCTAssertEqual(drawn(), ["v2026.12.11.2 available"])
        let button = try XCTUnwrap(accessibilityElement(under: host, labelled: "v2026.12.11.2 available"))
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        XCTAssertEqual(chosen, 1)
    }

    @available(*, deprecated, message: "sets an attribute of the app with AppKit's older accessibility calls")
    @MainActor
    func testTheProjectRailShowsTheIndicatorUnderItsVersion() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = Project(name: "Workspace", cwd: root.path, sessions: [Session(title: "Sample", cwd: root.path)])
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(projects: [project], selectedProjectId: project.id))
        let model = AppModel(stateRepository: repository, agentActivityDirectory: root)
        let github = GitHubStandIn()
        github.answer = { _ in (200, latestRelease()) }
        let checker = UpdateChecker(check: github.check(), installer: idle)
        let host = NSHostingView(rootView: SidebarView(model: model, updates: checker))
        host.frame = NSRect(x: 0, y: 0, width: 176, height: 320)
        let restore = assistiveClient()
        defer { restore() }
        /// The last two things the rail gives an assistive client: the end of its footer.
        func footer() -> [String] {
            for _ in 0..<8 {
                CFRunLoopRunInMode(.defaultMode, 0, false)
                host.layoutSubtreeIfNeeded()
            }
            return Array(accessibilityTexts(under: host).suffix(2))
        }

        XCTAssertEqual(footer(), ["New Project", "v\(CLIMain.versionNumber)"])
        _ = await checker.checkNow()
        XCTAssertEqual(footer(), ["v\(CLIMain.versionNumber)", "v2026.12.11.2 available"])
    }
}

/// The network under a real session: GitHub's API refuses a request with no token and
/// answers one that has a token with a redirect to another host, which answers with
/// the image. It writes down every request the session makes, and offers the session
/// the request it would make to follow, with all that the first one carried.
private final class RedirectingNetwork: URLProtocol {
    private static let lock = NSLock()
    private static var seen: [URLRequest] = []

    static var requests: [URLRequest] { lock.withLock { seen } }
    static func reset() { lock.withLock { seen = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.lock.withLock { Self.seen.append(request) }
        let url = request.url!
        func answer(_ status: Int, _ headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        if url.host != "api.github.com" {
            client?.urlProtocol(self, didReceive: answer(200), cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: sampleImage)
        } else if request.value(forHTTPHeaderField: "Authorization") == nil {
            client?.urlProtocol(self, didReceive: answer(404), cacheStoragePolicy: .notAllowed)
        } else {
            var onward = request
            onward.url = URL(string: "https://downloads.example.com/image")
            let redirect = answer(302, ["Location": onward.url!.absoluteString])
            client?.urlProtocol(self, wasRedirectedTo: onward, redirectResponse: redirect)
            // For a session that does not follow it, the redirect is the answer, with nothing in it.
            client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
