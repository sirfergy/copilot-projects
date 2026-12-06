import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost
@testable import CopilotProjectsPullRequests

/// The state of each pull request a session holds: read from GitHub with the tracker scan, printed by
/// `list-status --json`, and shown on the session's row.
@MainActor
final class PullRequestStatesTests: XCTestCase {
    /// What a stub of GitHub was asked, in order.
    private final class Asked: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [(token: String, keys: [String], query: String)] = []
        private var accounts = 0
        var all: [(token: String, keys: [String], query: String)] { lock.withLock { held } }
        /// How many times the accounts were read.
        var accountsRead: Int { lock.withLock { accounts } }
        func add(_ token: String, _ keys: [String], _ query: String) {
            lock.withLock { held.append((token, keys, query)) }
        }
        func readAccounts() { lock.withLock { accounts += 1 } }
    }

    private var root: URL!
    private var model: AppModel!
    private let asked = Asked()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let minutes = 60.0

    override func setUp() async throws {
        _ = NSApplication.shared
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        URLProtocol.registerClass(GraphQLStub.self)
    }

    override func tearDown() async throws {
        URLProtocol.unregisterClass(GraphQLStub.self)
        GraphQLStub.respond = { _, _ in (500, "") }
        try? FileManager.default.removeItem(at: root)
    }

    /// The keys a request asks for, in its order, as its variables name them.
    private nonisolated static func keys(in body: [String: Any]) -> [String] {
        let variables = body["variables"] as? [String: Any] ?? [:]
        return (0..<variables.count / 3).map {
            "\(variables["o\($0)"] ?? "?")/\(variables["r\($0)"] ?? "?")#\(variables["n\($0)"] ?? "?")"
        }
    }

    /// GitHub's answer to a request, in the shapes it gives: the state `states` holds for each key it asks
    /// for; a repository with no such pull request for one whose state there is empty; and null for one
    /// `states` does not hold, as for a repository the account cannot read. The last two come beside an error.
    private nonisolated static func answer(to body: [String: Any], _ states: [String: String]) -> String {
        let keys = keys(in: body)
        let data = keys.enumerated().map { index, key in
            #""p\#(index)":"# + (states[key].map {
                $0.isEmpty ? #"{"pullRequest":null}"# : #"{"pullRequest":{"state":"\#($0)"}}"#
            } ?? "null")
        }
        let errors = keys.enumerated().compactMap { index, key in
            states[key]?.isEmpty == false
                ? nil : #"{"type":"NOT_FOUND","path":["p\#(index)"],"message":"Could not resolve"}"#
        }
        return #"{"data":{\#(data.joined(separator: ","))}"#
            + (errors.isEmpty ? "}" : #","errors":[\#(errors.joined(separator: ","))]}"#)
    }

    /// Records a request in `asked`, then answers it from what `held` gives its account's token, once `gate`
    /// lets it. A token `held` has nothing for is answered with a server error.
    private nonisolated static func responder(
        _ asked: Asked, _ held: [String: [String: String]], gate: DispatchSemaphore? = nil
    ) -> (String, [String: Any]) -> (Int, String) {
        { token, body in
            asked.add(token, keys(in: body), body["query"] as? String ?? "")
            gate?.wait()
            return held[token].map { (200, answer(to: body, $0)) } ?? (500, "")
        }
    }

    /// Has the stub answer each account's requests from what `held` gives its token.
    private func answer(_ held: [String: [String: String]]) {
        GraphQLStub.respond = Self.responder(asked, held)
    }

    /// A reader that asks the stub, as the accounts `tokens` name.
    private func reader(_ tokens: [String] = ["first"]) -> LinkedPullRequestStates {
        var reader = LinkedPullRequestStates()
        reader.graphQL = GitHubGraphQL(endpoint: GraphQLStub.endpoint)
        reader.accounts = { [asked] in
            asked.readAccounts()
            return tokens.map { GitHubAccount(login: $0, token: $0) }
        }
        return reader
    }

    /// A model of one project whose sessions hold `pullRequests`, each list one session's, and that reads their
    /// states through the stub.
    private func startModel(_ pullRequests: [[String]], accounts: [String] = ["first"]) throws {
        let sessions = pullRequests.enumerated().map { index, keys in
            Session(id: "s\(index)", title: "Session \(index)", cwd: root.path, pullRequestKeys: keys)
        }
        let repository = StateRepository(path: root.appendingPathComponent("state.json"))
        try repository.save(PersistedState(
            projects: [Project(id: "p", name: "Project", cwd: root.path, sessions: sessions, selectedSessionId: "s0")],
            selectedProjectId: "p"))
        model = AppModel(
            stateRepository: repository, isAppActive: { false },
            agentActivityDirectory: root, resumeMarkerDirectory: root, availableHostsProvider: { [.local] },
            sessionCreationLedger: SessionCreationLedger(url: root.appendingPathComponent("ledger.json")),
            kittyImageDiskStore: RemoteKittyImageDiskStore(root: root.appendingPathComponent("images")))
        model.pullRequestStateReader = reader(accounts)
    }

    /// One tracker scan `after` seconds from the start, and the end of the read it began, if it began one.
    private func scan(after seconds: TimeInterval) async throws {
        model.refreshAgentActivitySnapshots(now: start.addingTimeInterval(seconds))
        try await readEnds()
    }

    /// Waits for a read that runs to end.
    private func readEnds() async throws {
        let deadline = Date().addingTimeInterval(5)
        while model.nextPullRequestStateRead == .distantFuture {
            guard Date() < deadline else { return XCTFail("the read did not end") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    // MARK: - the read

    func testOneRequestAsksForEveryPullRequestAndGivesEachItsState() async {
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "MERGED", "other/tool#30": "CLOSED"]])
        let states = await reader().read(["octo/app#1", "octo/app#2", "other/tool#30"])
        XCTAssertEqual(states, ["octo/app#1": .open, "octo/app#2": .merged, "other/tool#30": .closed])
        XCTAssertEqual(asked.all.map(\.keys), [["octo/app#1", "octo/app#2", "other/tool#30"]], "one request")
        XCTAssertEqual(
            asked.all.first?.query,
            "query($o0: String!, $r0: String!, $n0: Int!, $o1: String!, $r1: String!, $n1: Int!, "
                + "$o2: String!, $r2: String!, $n2: Int!) { "
                + "p0: repository(owner: $o0, name: $r0) { pullRequest(number: $n0) { state } } "
                + "p1: repository(owner: $o1, name: $r1) { pullRequest(number: $n1) { state } } "
                + "p2: repository(owner: $o2, name: $r2) { pullRequest(number: $n2) { state } } }")
    }

    func testOneRequestAsksForAHundredPullRequestsAndTheNextForTheRest() async {
        let keys = (1...101).map { "octo/app#\($0)" }
        answer(["first": Dictionary(uniqueKeysWithValues: keys.map { ($0, "OPEN") }).merging(["octo/app#101": "MERGED"]) { $1 }])
        let states = await reader().read(keys)
        XCTAssertEqual(states.count, 101)
        XCTAssertEqual(states["octo/app#100"], .open)
        XCTAssertEqual(states["octo/app#101"], .merged)
        XCTAssertEqual(asked.all.map(\.keys), [Array(keys.prefix(100)), ["octo/app#101"]])
    }

    func testTheSecondAccountIsAskedOnlyForWhatTheFirstCouldNotRead() async {
        answer([
            "first": ["octo/app#1": "OPEN", "gone/app#3": ""],
            "second": ["private/app#2": "MERGED"],
            "third": ["octo/app#1": "CLOSED", "private/app#2": "CLOSED", "gone/app#3": "CLOSED"],
        ])
        let states = await reader(["first", "second"]).read(["octo/app#1", "private/app#2", "gone/app#3"])
        XCTAssertEqual(states, ["octo/app#1": .open, "private/app#2": .merged], "one that none can read is left out")
        XCTAssertEqual(asked.all.map(\.token), ["first", "second"])
        XCTAssertEqual(asked.all.map(\.keys), [
            ["octo/app#1", "private/app#2", "gone/app#3"], ["private/app#2", "gone/app#3"],
        ])

        // An account is not asked once every pull request is read.
        let read = await reader(["second", "third"]).read(["private/app#2"])
        XCTAssertEqual(read, ["private/app#2": .merged])
        XCTAssertEqual(asked.all.count, 3)
    }

    func testAFailedRequestAnUnknownWordAndAMalformedKeyGiveNoState() async {
        // The first account's request fails, so the second is asked for all of them.
        answer(["second": ["octo/app#1": "OPEN", "octo/app#2": "LOCKED"]])
        let states = await reader(["first", "second"]).read(["octo/app#1", "octo/app#2", "not a key", "octo/app#0"])
        XCTAssertEqual(states, ["octo/app#1": .open])
        XCTAssertEqual(asked.all.map(\.token), ["first", "second"])
        XCTAssertEqual(asked.all.map(\.keys), [["octo/app#1", "octo/app#2"], ["octo/app#1", "octo/app#2"]])

        // No account: nothing is asked.
        var signedOut = reader()
        signedOut.accounts = { throw PullRequestFetchError.notSignedIn }
        let none = await signedOut.read(["octo/app#1"])
        XCTAssertEqual(none, [:])
        XCTAssertEqual(asked.all.count, 2)
    }

    func testTheReaderAsksAsTheAccountsGhIsSignedInToTheActiveOneFirst() async throws {
        // A stand-in for `gh`: two accounts signed in, the second of them active, and a token for each.
        let gh = root.appendingPathComponent("gh")
        try """
        #!/bin/sh
        case "$*" in
        "auth status --hostname github.com --json hosts")
          echo '{"hosts":{"github.com":[{"login":"other","state":"success","active":false},\
        {"login":"main","state":"success","active":true}]}}' ;;
        "auth token --hostname github.com --user main") echo token-of-main ;;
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
        answer(["token-of-main": ["octo/app#1": "OPEN"], "token-of-other": ["private/app#2": "CLOSED"]])
        var reader = LinkedPullRequestStates()
        reader.graphQL = GitHubGraphQL(endpoint: GraphQLStub.endpoint)
        let states = await reader.read(["octo/app#1", "private/app#2"])
        XCTAssertEqual(states, ["octo/app#1": .open, "private/app#2": .closed])
        XCTAssertEqual(asked.all.map(\.token), ["token-of-main", "token-of-other"])
    }

    // MARK: - when it reads

    func testAScanReadsTheStatesOfEverySessionsPullRequestsInOneRequest() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "MERGED", "octo/app#3": "CLOSED"]])
        try startModel([["octo/app#1", "octo/app#2"], ["octo/app#2", "octo/app#3"], []])
        XCTAssertEqual(model.pullRequestStates, [:], "none is known before the first read")

        try await scan(after: 0)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open, "octo/app#2": .merged, "octo/app#3": .closed])
        XCTAssertEqual(asked.all.map(\.keys), [["octo/app#1", "octo/app#2", "octo/app#3"]])
    }

    func testTheNextReadStartsFifteenMinutesAfterTheLastAndNeverAsksForAMergedPullRequest() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "MERGED", "octo/app#3": "CLOSED"]])
        try startModel([["octo/app#1", "octo/app#2", "octo/app#3"]])
        try await scan(after: 0)
        try await scan(after: 14.9 * minutes)
        XCTAssertEqual(asked.all.count, 1, "no read within fifteen minutes of the last")

        // The open one was merged and the closed one opened again; the merged one would read as open.
        answer(["first": ["octo/app#1": "MERGED", "octo/app#2": "OPEN", "octo/app#3": "OPEN"]])
        try await scan(after: 15.1 * minutes)
        XCTAssertEqual(asked.all.map(\.keys).last, ["octo/app#1", "octo/app#3"], "the merged one is not asked for")
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .merged, "octo/app#2": .merged, "octo/app#3": .open])
        XCTAssertEqual(asked.all.count, 2)
    }

    func testAFailedReadKeepsWhatWasKnownAndIsTriedAgainFifteenMinutesLater() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "CLOSED"]])
        try startModel([["octo/app#1", "octo/app#2"]])
        try await scan(after: 0)

        answer([:])
        try await scan(after: 16 * minutes)
        XCTAssertEqual(asked.all.count, 2)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open, "octo/app#2": .closed])

        answer(["first": ["octo/app#1": "CLOSED", "octo/app#2": "CLOSED"]])
        try await scan(after: 30 * minutes)
        XCTAssertEqual(asked.all.count, 2, "fifteen minutes from the failed read have not passed")
        try await scan(after: 32 * minutes)
        XCTAssertEqual(asked.all.count, 3)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .closed, "octo/app#2": .closed])
    }

    func testNothingIsAskedWhileThereIsNoPullRequestToAskFor() async throws {
        answer(["first": ["octo/app#1": "MERGED"]])
        try startModel([[], []])
        try await scan(after: 0)
        XCTAssertEqual(asked.all.count, 0, "no session has a pull request")
        XCTAssertEqual(asked.accountsRead, 0, "so the accounts are not read either")

        // The app looks again fifteen minutes after it last looked, not at every scan.
        model.projects[0].sessions[1].pullRequestKeys = ["octo/app#1"]
        try await scan(after: 14 * minutes)
        XCTAssertEqual(asked.all.count, 0)
        try await scan(after: 16 * minutes)
        XCTAssertEqual(asked.all.map(\.keys), [["octo/app#1"]])
        XCTAssertEqual(asked.accountsRead, 1)

        // Every pull request is merged: none is left to ask for.
        try await scan(after: 40 * minutes)
        XCTAssertEqual(asked.all.count, 1)
        XCTAssertEqual(asked.accountsRead, 1)
    }

    func testNoReadStartsWhileOneRuns() async throws {
        let held = DispatchSemaphore(value: 0)
        GraphQLStub.respond = Self.responder(asked, ["first": ["octo/app#1": "OPEN"]], gate: held)
        try startModel([["octo/app#1"]])
        model.refreshAgentActivitySnapshots(now: start)
        model.refreshAgentActivitySnapshots(now: start.addingTimeInterval(20 * minutes))
        model.refreshAgentActivitySnapshots(now: start.addingTimeInterval(60 * minutes))
        // The first request is held; a second read would have to wait for it, so let any that began reach the stub.
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(model.pullRequestStates, [:])
        held.signal()
        held.signal()
        held.signal()
        try await readEnds()
        XCTAssertEqual(asked.all.count, 1)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open])

        // The next is fifteen minutes after that one began.
        try await scan(after: 14 * minutes)
        XCTAssertEqual(asked.all.count, 1)
        try await scan(after: 16 * minutes)
        XCTAssertEqual(asked.all.count, 2)
    }

    func testAStateIsForgottenOnceNoSessionHoldsItsPullRequest() async throws {
        answer(["first": ["octo/app#1": "CLOSED", "octo/app#2": "OPEN"]])
        try startModel([["octo/app#1"], ["octo/app#2"]])
        try await scan(after: 0)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .closed, "octo/app#2": .open])

        // The session gives the pull request up. Its state stays until the app next looks, and is gone then.
        model.projects[0].sessions[0].pullRequestKeys = nil
        try await scan(after: 14 * minutes)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .closed, "octo/app#2": .open])
        try await scan(after: 16 * minutes)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#2": .open])
        XCTAssertEqual(asked.all.map(\.keys), [["octo/app#1", "octo/app#2"], ["octo/app#2"]])

        // A session takes it up again, and it was opened again since: no state until the next look reads it.
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "OPEN"]])
        model.projects[0].sessions[0].pullRequestKeys = ["octo/app#1"]
        try await scan(after: 30 * minutes)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#2": .open])
        try await scan(after: 32 * minutes)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open, "octo/app#2": .open])
    }

    func testAModelAsksGitHubNothingUntilItsTrackingStarts() throws {
        try startModel([["octo/app#1"]])
        let stub = try XCTUnwrap(model.pullRequestStateReader)
        model.pullRequestStateReader = nil
        model.refreshAgentActivitySnapshots(now: start)
        XCTAssertEqual(model.nextPullRequestStateRead, .distantPast, "no reader, so the scan did not look")

        // Tracking gives the model the reader that asks GitHub with the accounts of `gh`, and keeps one it has.
        model.projects[0].sessions[0].pullRequestKeys = nil
        model.startAgentActivityTracking()
        defer { model.beginTermination() }
        XCTAssertEqual(model.pullRequestStateReader?.graphQL.endpoint, GitHubGraphQL().endpoint)
        model.pullRequestStateReader = stub
        model.startAgentActivityTracking()
        XCTAssertEqual(model.pullRequestStateReader?.graphQL.endpoint, GraphQLStub.endpoint)
    }

    // MARK: - list-status --json

    func testTheDocumentPrintsTheStatesItKnowsAndLeavesOutTheOnesItDoesNot() throws {
        try startModel([["octo/app#1", "octo/app#2", "octo/app#3"], ["octo/app#4"], [], ["octo/app#5"]])
        model.pullRequestStates = [
            "octo/app#1": .open, "octo/app#2": .merged, "octo/app#5": .closed, "octo/elsewhere#9": .merged,
        ]
        var request = ControlRequest(command: "list-status")
        request.action = "json"
        let text = try XCTUnwrap(model.handle(request).text)
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let sessions = try XCTUnwrap(document["sessions"] as? [[String: Any]])
        XCTAssertEqual(sessions.map { $0["pullRequests"] as? [String] }, [
            ["octo/app#1", "octo/app#2", "octo/app#3"], ["octo/app#4"], [], ["octo/app#5"],
        ])
        // Each state it knows, by the key as `pullRequests` writes it; the one it does not know is left out.
        XCTAssertEqual(
            sessions[0]["pullRequestStates"] as? [String: String], ["octo/app#1": "open", "octo/app#2": "merged"])
        // It knows none of the session's, and the session has none: no object.
        XCTAssertNil(sessions[1]["pullRequestStates"])
        XCTAssertNil(sessions[2]["pullRequestStates"])
        XCTAssertEqual(sessions[3]["pullRequestStates"] as? [String: String], ["octo/app#5": "closed"])
        XCTAssertTrue(text.contains(#""pullRequestStates":{"octo/app#1":"open","octo/app#2":"merged"}"#), text)
    }

    // MARK: - the row

    /// What AppKit draws of a hosted view, once SwiftUI has taken in what changed.
    private func picture(of host: NSView) throws -> Data {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func testAMergedAndAClosedPullRequestEachHaveASymbolOfTheirOwnAndAnOpenOneKeepsItsOwn() {
        func badge(_ state: LinkedPullRequestState?) -> PullRequestBadge {
            PullRequestBadge(key: "octo/app#12", state: state)
        }
        XCTAssertEqual(PullRequestBadge(key: "octo/app#12").symbolName, "arrow.triangle.pull")
        XCTAssertEqual(badge(.open).symbolName, "arrow.triangle.pull")
        XCTAssertEqual(badge(.merged).symbolName, "checkmark.circle")
        XCTAssertEqual(badge(.closed).symbolName, "xmark.circle")
    }

    func testTheSessionListDrawsAPullRequestsStateWhenTheAppLearnsIt() throws {
        try startModel([["octo/app#1", "octo/app#2", "octo/app#3"]])
        // The window is never shown.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: true)
        let list = NSHostingView(
            rootView: SessionBrowser(model: model, menu: model.menuState, showsProjects: .constant(true)))
        window.contentView = list
        defer { window.contentView = nil }
        let unknown = try picture(of: list)
        XCTAssertEqual(try picture(of: list), unknown)

        // Nothing the row draws changes: another session's pull request, the third, which has no badge, and an
        // open one.
        model.pullRequestStates = ["octo/elsewhere#9": .merged, "octo/app#3": .merged, "octo/app#1": .open]
        XCTAssertEqual(try picture(of: list), unknown)

        model.pullRequestStates["octo/app#2"] = .merged
        let merged = try picture(of: list)
        XCTAssertNotEqual(merged, unknown)
        model.pullRequestStates["octo/app#2"] = .closed
        let closed = try picture(of: list)
        XCTAssertNotEqual(closed, unknown)
        XCTAssertNotEqual(closed, merged)
        model.pullRequestStates["octo/app#2"] = nil
        XCTAssertEqual(try picture(of: list), unknown)
    }

    func testTheRowTellsVoiceOverTheStateOfEachPullRequestItDraws() {
        let session = Session(
            title: "Fix", cwd: root.path, pullRequestKeys: ["octo/app#1", "octo/app#2", "octo/app#3"])
        func status(_ states: [String: LinkedPullRequestState]) -> String {
            SessionRow(session: session, isActive: false, pullRequestStates: states, onSelect: {}, onClose: {})
                .accessibilityStatus
        }
        XCTAssertEqual(status([:]), "Idle")
        XCTAssertEqual(
            status(["octo/app#1": .merged, "octo/app#2": .closed, "octo/app#3": .merged]),
            "Idle, Pull request octo/app#1 merged, Pull request octo/app#2 closed", "the third has no badge")
        XCTAssertEqual(status(["octo/app#2": .open]), "Idle, Pull request octo/app#2 open")
    }
}
