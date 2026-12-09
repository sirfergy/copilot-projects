import AppKit
import SwiftUI
import XCTest
import CopilotProjectsCore
import CopilotProjectsProtocol
@testable import CopilotProjectsHost
@testable import CopilotProjectsPullRequests

/// The state of each pull request a session holds or watches: read from GitHub with the tracker scan, printed by
/// `list-status --json`, shown on the session's row, and told to a session that watches it when it changes.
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
    /// `states` does not hold, as for a repository the account cannot read. The last two come beside a
    /// `NOT_FOUND` error. A state that begins with `!` is null beside an error of the type after it.
    /// A pull request that is asked for the checks of its head has what `heads` holds for its key beside its
    /// state, or a head with no check, and one that is not asked for them has its state alone.
    private nonisolated static func answer(
        to body: [String: Any], _ states: [String: String], heads: [String: String] = [:]
    ) -> String {
        let keys = keys(in: body)
        let query = body["query"] as? String ?? ""
        func asksForChecks(_ index: Int) -> Bool {
            guard let alias = query.range(of: " p\(index): ") else { return false }
            let rest = query[alias.upperBound...]
            return (rest.range(of: " p\(index + 1): ").map { rest[..<$0.lowerBound] } ?? rest)
                .contains("statusCheckRollup")
        }
        let data = keys.enumerated().map { index, key in
            #""p\#(index)":"# + (states[key].map {
                $0.isEmpty ? #"{"pullRequest":null}"# : $0.hasPrefix("!") ? "null"
                    : #"{"pullRequest":{"state":"\#($0)"\#(asksForChecks(index) ? "," + (heads[key] ?? head()) : "")}}"#
            } ?? "null")
        }
        let errors = keys.enumerated().compactMap { index, key -> String? in
            let state = states[key] ?? "!NOT_FOUND"
            guard state.isEmpty || state.hasPrefix("!") else { return nil }
            return state.isEmpty
                ? #"{"type":"NOT_FOUND","path":["p\#(index)","pullRequest"],"message":"Could not resolve"}"#
                : #"{"type":"\#(state.dropFirst())","path":["p\#(index)"],"message":"Could not resolve"}"#
        }
        return #"{"data":{\#(data.joined(separator: ","))}"#
            + (errors.isEmpty ? "}" : #","errors":[\#(errors.joined(separator: ","))]}"#)
    }

    /// What GitHub answers of a head beside the pull request's state: its oid and the rollup of its checks,
    /// which is null for a head with no check.
    private nonisolated static func head(
        _ oid: String = String(repeating: "0", count: 40), _ rollup: String = "null"
    ) -> String {
        #""headRefOid":"\#(oid)","statusCheckRollup":\#(rollup)"#
    }

    /// The rollup of a head's checks as GitHub answers it: its one state for all of them, and a count for
    /// every state a check run and a commit status can have, 0 for one that `runs` or `statuses` does not
    /// name. `reversed` lists the states in the other order.
    private nonisolated static func rollup(
        _ state: String, runs: [String: Int] = [:], statuses: [String: Int] = [:], reversed: Bool = false
    ) -> String {
        func counts(_ states: [String], _ held: [String: Int]) -> String {
            "[" + (reversed ? states.reversed() : states)
                .map { #"{"state":"\#($0)","count":\#(held[$0] ?? 0)}"# }.joined(separator: ",") + "]"
        }
        let ofRuns = [
            "ACTION_REQUIRED", "CANCELLED", "COMPLETED", "FAILURE", "IN_PROGRESS", "NEUTRAL", "PENDING", "QUEUED",
            "SKIPPED", "STALE", "STARTUP_FAILURE", "SUCCESS", "TIMED_OUT", "WAITING",
        ]
        return #"{"state":"\#(state)","contexts":{"checkRunCountsByState":\#(counts(ofRuns, runs)),"#
            + #""statusContextCountsByState":\#(counts(["EXPECTED", "ERROR", "FAILURE", "PENDING", "SUCCESS"], statuses))}}"#
    }

    /// Records a request in `asked`, then answers it from what `held` gives its account's token, once `gate`
    /// lets it. A token `held` has nothing for is answered with a server error.
    private nonisolated static func responder(
        _ asked: Asked, _ held: [String: [String: String]], gate: DispatchSemaphore? = nil,
        heads: [String: String] = [:]
    ) -> (String, [String: Any]) -> (Int, String) {
        { token, body in
            asked.add(token, keys(in: body), body["query"] as? String ?? "")
            gate?.wait()
            return held[token].map { (200, answer(to: body, $0, heads: heads)) } ?? (500, "")
        }
    }

    /// Has the stub answer each account's requests from what `held` gives its token, and of the head of each
    /// pull request what `heads` holds for it.
    private func answer(_ held: [String: [String: String]], heads: [String: String] = [:]) {
        GraphQLStub.respond = Self.responder(asked, held, heads: heads)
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
        try StateRepository(path: root.appendingPathComponent("state.json")).save(PersistedState(
            projects: [Project(id: "p", name: "Project", cwd: root.path, sessions: sessions, selectedSessionId: "s0")],
            selectedProjectId: "p"))
        startAgain(accounts: accounts)
    }

    /// An app instance over the saved workspace, as after a restart: it holds no state of any pull request.
    private func startAgain(accounts: [String] = ["first"]) {
        model = AppModel(
            stateRepository: StateRepository(path: root.appendingPathComponent("state.json")), isAppActive: { false },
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
        let states = await reader().read(["octo/app#1", "octo/app#2", "other/tool#30"]).states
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
        let states = await reader().read(keys).states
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
        let states = await reader(["first", "second"]).read(["octo/app#1", "private/app#2", "gone/app#3"]).states
        XCTAssertEqual(states, ["octo/app#1": .open, "private/app#2": .merged], "one that none can read is left out")
        XCTAssertEqual(asked.all.map(\.token), ["first", "second"])
        XCTAssertEqual(asked.all.map(\.keys), [
            ["octo/app#1", "private/app#2", "gone/app#3"], ["private/app#2", "gone/app#3"],
        ])

        // An account is not asked once every pull request is read.
        let read = await reader(["second", "third"]).read(["private/app#2"]).states
        XCTAssertEqual(read, ["private/app#2": .merged])
        XCTAssertEqual(asked.all.count, 3)
    }

    func testAFailedRequestAnUnknownWordAndAMalformedKeyGiveNoState() async {
        // The first account's request fails, so the second is asked for all of them.
        answer(["second": ["octo/app#1": "OPEN", "octo/app#2": "LOCKED"]])
        let states = await reader(["first", "second"]).read(["octo/app#1", "octo/app#2", "not a key", "octo/app#0"]).states
        XCTAssertEqual(states, ["octo/app#1": .open])
        XCTAssertEqual(asked.all.map(\.token), ["first", "second"])
        XCTAssertEqual(asked.all.map(\.keys), [["octo/app#1", "octo/app#2"], ["octo/app#1", "octo/app#2"]])

        // No account: nothing is asked.
        var signedOut = reader()
        signedOut.accounts = { throw PullRequestFetchError.notSignedIn }
        let none = await signedOut.read(["octo/app#1"]).states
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
        let states = await reader.read(["octo/app#1", "private/app#2"]).states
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

    // MARK: - what a read could not ask

    func testAReadTellsWhichPullRequestsGitHubCouldNotBeAskedAbout() async {
        // The only account's request fails: neither was reached.
        answer([:])
        var read = await reader().read(["octo/app#1", "octo/app#2"])
        XCTAssertEqual(read.states, [:])
        XCTAssertEqual(read.unreached, ["octo/app#1", "octo/app#2"])

        // The second account reads one. It cannot read the other, which the first might have.
        answer(["second": ["octo/app#1": "OPEN"]])
        read = await reader(["first", "second"]).read(["octo/app#1", "octo/app#2"])
        XCTAssertEqual(read.states, ["octo/app#1": .open])
        XCTAssertEqual(read.unreached, ["octo/app#2"])

        // Every account answered, and none can read the other: it was reached.
        answer(["first": [:], "second": ["octo/app#1": "OPEN"]])
        read = await reader(["first", "second"]).read(["octo/app#1", "octo/app#2"])
        XCTAssertEqual(read.states, ["octo/app#1": .open])
        XCTAssertEqual(read.unreached, [])

        // GitHub answers for some and not for others, each with an error of its own. Only one that the
        // account is told it cannot read was answered for; a word the app does not know is no answer either.
        answer(["first": [
            "octo/app#1": "OPEN", "octo/app#2": "!SERVICE_UNAVAILABLE", "sso/app#3": "!FORBIDDEN", "octo/app#4": "",
            "octo/app#5": "LOCKED",
        ]])
        read = await reader().read(["octo/app#1", "octo/app#2", "sso/app#3", "octo/app#4", "octo/app#5", "gone/app#6"])
        XCTAssertEqual(read.states, ["octo/app#1": .open])
        XCTAssertEqual(read.unreached, ["octo/app#2", "octo/app#5"])

        // One account is told it cannot read it and the other is not answered: the other might have read it.
        answer(["first": [:], "second": ["octo/app#1": "!SERVICE_UNAVAILABLE"]])
        read = await reader(["first", "second"]).read(["octo/app#1"])
        XCTAssertEqual(read.unreached, ["octo/app#1"])

        // An answer that holds no data, as one that reports a rate limit does, is a failed request.
        GraphQLStub.respond = { _, _ in (200, #"{"errors":[{"message":"rate limited"}]}"#) }
        read = await reader().read(["octo/app#1"])
        XCTAssertEqual(read.unreached, ["octo/app#1"])

        // With no account signed in there is nobody to ask.
        var signedOut = reader()
        signedOut.accounts = { [] }
        read = await signedOut.read(["octo/app#1", "not a key"])
        XCTAssertEqual(read.unreached, ["octo/app#1"])
    }

    func testTheDocumentPrintsWhenTheStatesWereLastReadWithNoRequestFailing() async throws {
        func readAt() throws -> String? {
            var request = ControlRequest(command: "list-status")
            request.action = "json"
            let text = try XCTUnwrap(model.handle(request).text)
            return (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["pullRequestStatesReadAt"]
                as? String
        }
        answer(["first": ["octo/app#1": "OPEN"]])
        try startModel([["octo/app#1", "octo/app#2"]], accounts: ["first", "second"])
        XCTAssertNil(try readAt(), "nothing was read yet")

        // The second account's request fails, and the first cannot read one of them: not a read to go by.
        try await scan(after: 0)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open])
        XCTAssertNil(try readAt())

        answer(["first": ["octo/app#1": "OPEN"], "second": ["octo/app#2": "CLOSED"]])
        try await scan(after: 16 * minutes)
        // The read began at the scan's time and what the scan took before it, which a slow machine makes longer.
        let printed = try XCTUnwrap(readAt())
        let began = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(printed)
        XCTAssertTrue((0..<5).contains(began.timeIntervalSince(start.addingTimeInterval(16 * minutes))), printed)

        // A read that fails leaves the time of the last that did not.
        answer([:])
        try await scan(after: 32 * minutes)
        XCTAssertEqual(asked.all.count, 6)
        XCTAssertEqual(try readAt(), printed)
    }

    // MARK: - watch-pull-requests

    /// Runs `watch-pull-requests` for a session, naming `names`, or with `--off`.
    private func watch(_ session: String = "s0", _ names: String? = nil, off: Bool = false) async -> ControlResponse {
        var request = ControlRequest(command: "watch-pull-requests")
        request.sessionId = session
        request.text = names
        request.action = off ? "off" : nil
        return await model.watchPullRequestsCommand(request)
    }

    /// What each session watches, as the app holds it and as the saved workspace does.
    private var watched: [[String: String]?] { model.projects[0].sessions.map(\.pullRequestWatch) }
    private func saved() throws -> [[String: String]?] {
        try JSONDecoder().decode(PersistedState.self, from: Data(contentsOf: root.appendingPathComponent("state.json")))
            .projects[0].sessions.map(\.pullRequestWatch)
    }

    func testTheCommandAsksGitHubOnceAndSavesEachPullRequestWithTheStateItRead() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/dep#7": "CLOSED", "octo/lib#3": "OPEN"]])
        try startModel([["octo/app#1"], []])
        // A URL or a key names one, in any case, and one named twice is asked for once.
        let response = await watch("s0", "https://github.com/Octo/Dep/pull/7 octo/app#1 OCTO/dep#7")
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.text, "octo/app#1 open\nocto/dep#7 closed", "the state each is watched from")
        XCTAssertEqual(asked.all.map(\.keys), [["octo/dep#7", "octo/app#1"]], "one request, for the ones named")
        XCTAssertEqual(watched, [["octo/app#1": "open", "octo/dep#7": "closed"], nil])
        XCTAssertEqual(try saved(), watched)

        var request = ControlRequest(command: "list-status")
        request.action = "json"
        let text = try XCTUnwrap(model.handle(request).text)
        XCTAssertTrue(text.contains(#""pullRequestWatch":{"octo/app#1":"open","octo/dep#7":"closed"}"#), text)
        XCTAssertEqual(text.components(separatedBy: "pullRequestWatch").count, 2, "a session that watches none has no key")

        // Another joins those it watches, and one named again is watched from the state read now.
        answer(["first": ["octo/dep#7": "OPEN", "octo/lib#3": "OPEN"]])
        let more = await watch("s0", "octo/lib#3 octo/dep#7")
        XCTAssertEqual(more.text, "octo/dep#7 open\nocto/lib#3 open")
        XCTAssertEqual(watched[0], ["octo/app#1": "open", "octo/dep#7": "open", "octo/lib#3": "open"])

        // An app that starts again has the watch.
        startAgain()
        XCTAssertEqual(watched, [["octo/app#1": "open", "octo/dep#7": "open", "octo/lib#3": "open"], nil])

        // `--off` ends it, and asks GitHub nothing.
        let off = await watch("s0", off: true)
        XCTAssertTrue(off.ok)
        XCTAssertEqual(off.text, "")
        XCTAssertEqual(asked.all.count, 2)
        XCTAssertEqual(watched, [nil, nil])
        XCTAssertEqual(try saved(), [nil, nil])
    }

    func testWithNoNameTheCommandWatchesTheSessionsOwnPullRequests() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "CLOSED"]])
        try startModel([["octo/app#1", "octo/app#2"], []])
        let response = await watch("s0")
        XCTAssertEqual(response.text, "octo/app#1 open\nocto/app#2 closed")
        XCTAssertEqual(watched, [["octo/app#1": "open", "octo/app#2": "closed"], nil])

        // A session with none, a name that is no pull request, and a session the app does not have: GitHub is
        // asked nothing.
        let none = await watch("s1")
        XCTAssertEqual(none.code, "bad-request")
        XCTAssertEqual(none.error, "The session has no pull request: name the ones to watch.")
        for names in ["octo/app", "octo/app#1,octo/app#2", "https://example.com/octo/app/pull/1"] {
            let malformed = await watch("s1", names)
            XCTAssertEqual(malformed.code, "bad-request", names)
            XCTAssertEqual(malformed.error, "watch-pull-requests takes pull request URLs or owner/repo#N")
        }
        let unknown = await watch("gone", "octo/app#1")
        XCTAssertEqual(unknown.error, "no target session")
        XCTAssertEqual(asked.all.count, 1)
        XCTAssertEqual(watched[1], nil)
    }

    func testAMergedPullRequestAndOneNoAccountCanReadAreRefusedWithTheirReasons() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "MERGED"]])
        try startModel([[]])
        let response = await watch("s0", "octo/app#1 octo/app#2 private/app#3")
        XCTAssertEqual(response.code, "invalid")
        XCTAssertEqual(response.error, """
            octo/app#2 is already merged, so it is not watched
            no account that gh is signed in to can read private/app#3, or it is not a pull request, so it is not watched
            Watched:
            octo/app#1 open
            """)
        XCTAssertEqual(watched, [["octo/app#1": "open"]])
        XCTAssertEqual(try saved(), watched)

        // With none to watch, what the session watches stays.
        let merged = await watch("s0", "octo/app#2")
        XCTAssertEqual(merged.code, "invalid")
        XCTAssertEqual(merged.error, "octo/app#2 is already merged, so it is not watched")
        XCTAssertEqual(watched, [["octo/app#1": "open"]])

        // One that it watches and names again, merged since or out of every account's reach, leaves the watch,
        // as the answer says. Another it watches stays.
        answer(["first": ["octo/app#4": "OPEN", "octo/app#5": "CLOSED"]])
        _ = await watch("s0", "octo/app#4 octo/app#5")
        XCTAssertEqual(watched, [["octo/app#1": "open", "octo/app#4": "open", "octo/app#5": "closed"]])
        answer(["first": ["octo/app#1": "MERGED"]])
        let again = await watch("s0", "octo/app#1 octo/app#4")
        XCTAssertEqual(again.code, "invalid")
        XCTAssertEqual(again.error, """
            octo/app#1 is already merged, so it is not watched
            no account that gh is signed in to can read octo/app#4, or it is not a pull request, so it is not watched
            """)
        XCTAssertEqual(watched, [["octo/app#5": "closed"]])
        XCTAssertEqual(try saved(), watched)
    }

    func testWhenGitHubCannotBeAskedTheCommandIsRefusedAndNothingChanges() async throws {
        answer(["first": ["octo/app#1": "CLOSED"]])
        try startModel([[]], accounts: ["first", "second"])
        _ = await watch("s0", "octo/app#1")
        XCTAssertEqual(watched, [["octo/app#1": "closed"]])

        // The second account's request fails, and the first cannot read one of the two.
        answer(["first": ["octo/app#1": "OPEN"]])
        let response = await watch("s0", "octo/app#1 octo/app#2")
        XCTAssertEqual(response.code, "unavailable")
        XCTAssertEqual(
            response.error,
            "GitHub could not be asked about octo/app#2: it did not answer, or gh is signed in to no account. "
                + "Nothing is changed.")
        XCTAssertEqual(watched, [["octo/app#1": "closed"]], "also the one that was read is as it was")
        XCTAssertEqual(try saved(), watched)

        // Both accounts are answered, the first with an error of GitHub's own on the one it watches. That
        // is not an account that cannot read it, so it stays watched.
        answer(["first": ["octo/app#1": "!SERVICE_UNAVAILABLE"], "second": [:]])
        let failed = await watch("s0", "octo/app#1")
        XCTAssertEqual(failed.code, "unavailable")
        XCTAssertEqual(watched, [["octo/app#1": "closed"]])
        XCTAssertEqual(try saved(), watched)
    }

    func testAWatchThatCouldNotBeSavedIsRefusedAndStaysAsItWas() async throws {
        answer(["first": ["octo/app#1": "OPEN"]])
        try startModel([[]])
        // A folder in the place of the state file, so the workspace cannot be saved.
        let state = root.appendingPathComponent("state.json")
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        let response = await watch("s0", "octo/app#1")
        XCTAssertEqual(response.code, "persistence-unavailable")
        XCTAssertEqual(response.error, "The workspace could not be saved, so the watch is as it was.")
        XCTAssertEqual(watched, [nil])

        // An `--off` that cannot be saved leaves the watch, and what the session was told of its checks.
        model.projects[0].sessions[0].pullRequestWatch = ["octo/app#1": "open"]
        model.projects[0].sessions[0].pullRequestChecksTold = ["octo/app#1": "read"]
        let off = await watch("s0", off: true)
        XCTAssertEqual(off.code, "persistence-unavailable")
        XCTAssertEqual(watched, [["octo/app#1": "open"]])
        XCTAssertEqual(toldOfChecks, [["octo/app#1": "read"]])
    }

    func testASessionThatEndsWhileGitHubIsAskedIsNotWatchedForAndNoOtherIs() async throws {
        let held = DispatchSemaphore(value: 0)
        GraphQLStub.respond = Self.responder(asked, ["first": ["octo/app#1": "OPEN"]], gate: held)
        try startModel([[], []])
        async let response = watch("s0", "octo/app#1")
        let deadline = Date().addingTimeInterval(5)
        while asked.all.isEmpty {
            guard Date() < deadline else { return XCTFail("GitHub was not asked") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        // The session ends, and the one after it moves to its place.
        model.projects[0].sessions.remove(at: 0)
        held.signal()
        let ended = await response
        XCTAssertEqual(ended.code, "gone")
        XCTAssertEqual(ended.error, "The session has ended.")
        XCTAssertEqual(model.projects[0].sessions.map(\.id), ["s1"])
        XCTAssertEqual(watched, [nil])
    }

    func testAnOffWhileACommandStillAsksGitHubWins() async throws {
        try startModel([[]])
        model.projects[0].sessions[0].pullRequestWatch = ["octo/app#2": "open"]
        // A command still asks GitHub, whether or not its client still waits, when the session ends its watch.
        let release = holdTheFirstRead(answers: ["OPEN"])
        async let overtaken = watch("s0", "octo/app#1")
        try await heldReadStarts()
        let off = await watch("s0", off: true)
        XCTAssertTrue(off.ok)
        release.yield()
        let response = await overtaken
        XCTAssertEqual(response.code, "conflict")
        XCTAssertEqual(response.error, "The watch was ended with --off while GitHub was asked, so nothing is changed.")
        XCTAssertEqual(asked.all.map(\.keys), [["octo/app#1"]], "GitHub answered")
        XCTAssertEqual(watched, [nil], "the watch the session ended is not back")
        XCTAssertEqual(try saved(), watched)
    }

    func testOnlyAnOffOfItsOwnSessionSinceItBeganHoldsACommandBack() async throws {
        try startModel([[], []])
        // One session's command still asks GitHub when another session ends its watch and then watches again.
        let release = holdTheFirstRead(answers: ["OPEN"])
        async let asking = watch("s1", "octo/app#1")
        try await heldReadStarts()
        _ = await watch("s0", off: true)
        let again = await watch("s0", "octo/app#1")
        XCTAssertEqual(again.text, "octo/app#1 open", "a command that begins after the `--off`")
        release.yield()
        let response = await asking
        XCTAssertEqual(response.text, "octo/app#1 open", "the `--off` was another session's")
        XCTAssertEqual(watched, [["octo/app#1": "open"], ["octo/app#1": "open"]])
    }

    func testTheCommandLineSendsTheWatchToTheAppAndWaitsForItsAnswer() async throws {
        XCTAssertTrue(CLIMain.isCommand("watch-pull-requests"))
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "MERGED"]])
        try startModel([["octo/app#1"], []])
        let socketPath = "/tmp/cp-\(UUID().uuidString.prefix(8)).sock"
        XCTAssertTrue(model.startServer(socketPath: socketPath))
        defer { model.stopServer() }
        var environment = ProcessInfo.processInfo.environment
        environment["COPILOT_PROJECTS_SOCKET"] = socketPath
        environment["COPILOT_PROJECTS_SESSION"] = "s0"
        // The client blocks on the socket while the model answers on the main actor.
        let run: ([String]) async -> Int32 = { [environment] arguments in
            await Task.detached { CLIMain.run(["watch-pull-requests"] + arguments, environment: environment) }.value
        }

        // With no name it is the calling session's own pull requests, and `--session` names another session.
        var status = await run([])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(watched, [["octo/app#1": "open"], nil])
        // GitHub takes longer to answer than a command that does not wait allows.
        let held = DispatchSemaphore(value: 0)
        GraphQLStub.respond = Self.responder(asked, ["first": ["octo/app#1": "OPEN"]], gate: held)
        async let slow = run(["https://github.com/octo/app/pull/1", "--session", "s1"])
        try await Task.sleep(for: .seconds(ControlClient().timeout + 0.5))
        held.signal()
        status = await slow
        XCTAssertEqual(status, 0)
        XCTAssertEqual(watched, [["octo/app#1": "open"], ["octo/app#1": "open"]])
        answer(["first": ["octo/app#1": "OPEN", "octo/app#2": "MERGED"]])

        // A refused pull request, GitHub out of reach and a session the app does not have each have an exit status.
        status = await run(["octo/app#2"])
        XCTAssertEqual(status, 7)
        answer([:])
        status = await run(["octo/app#1"])
        XCTAssertEqual(status, 5)
        status = await run(["octo/app#1", "--session", "gone"])
        XCTAssertEqual(status, 1)

        // `--off` takes no name, a flag the command does not take would take a name as its value, and a blank
        // name is none: each is refused before it reaches the app.
        let before = asked.all.count
        for arguments in [["--off", "octo/app#1"], ["--add", "octo/app#1"], ["octo/app#1", "--project", "p"], [""]] {
            status = await run(arguments)
            XCTAssertEqual(status, 2, arguments.joined(separator: " "))
        }
        XCTAssertEqual(asked.all.count, before)
        XCTAssertEqual(watched, [["octo/app#1": "open"], ["octo/app#1": "open"]])

        status = await run(["--off", "--session", "s1"])
        XCTAssertEqual(status, 0)
        XCTAssertEqual(watched, [["octo/app#1": "open"], nil])
    }

    // MARK: - what a watching session is told

    private static let told = "[Copilot Projects, pull request watch] What GitHub last told the app:\n"
    private static let asksToRead = "This session was to be told. It is all the app knows: read the pull request "
        + "before you act. These are no longer watched. If a schedule in this session still polls them, stop it."

    /// What a session's tracker reads at `now`: a session between turns whose tracker takes a prompt, unless
    /// `turn` or `scheduled` puts it in a turn, its tracker offers no send, it is not `ready` for one, or it
    /// asks `question`.
    private nonisolated static func reading(
        turn: Bool = false, scheduled: Bool = false, sends: Bool = true, ready: Bool = true, question: String? = nil,
        at now: Date
    ) -> AgentActivitySnapshot {
        var snapshot = AgentActivitySnapshot.tracker(
            processing: turn || scheduled, scheduled: scheduled, question: question, at: now)
        snapshot.operationReceiptVersion = 1
        snapshot.operationReceipts = []
        snapshot.workflow = RemoteSessionWorkflow(
            observedAtMilliseconds: Int64((now.timeIntervalSince1970 - 1) * 1_000),
            capabilities: sends ? [RemoteSessionActionKind.send.rawValue] : [], sendReady: ready, limitsKnown: true)
        return snapshot
    }

    /// Publishes that reading for a session `seconds` from the start, has the app scan it then, and waits for
    /// the read that scan began, if it began one.
    private func track(
        _ session: String = "s0", after seconds: TimeInterval, turn: Bool = false, scheduled: Bool = false,
        question: Bool = false
    ) async throws {
        let now = start.addingTimeInterval(seconds)
        let snapshot = Self.reading(
            turn: turn, scheduled: scheduled, ready: !question, question: question ? "Which one?" : nil, at: now)
        try model.publishTracker(snapshot, sessionId: session, now: now)
        try await readEnds()
    }

    private func slot(_ session: String) -> URL { root.appendingPathComponent("\(session).session-send.json") }

    /// The prompt the app handed a session's tracker, which the tracker has not taken yet.
    private func handed(_ session: String = "s0") throws -> RemoteSessionAction? {
        struct Handoff: Decodable { let action: RemoteSessionAction }
        guard FileManager.default.fileExists(atPath: slot(session).path) else { return nil }
        return try JSONDecoder().decode(Handoff.self, from: Data(contentsOf: slot(session))).action
    }

    /// A model whose first session watches `watch` and that holds `states`, which no read changes.
    private func startWatching(_ watch: [String: String], states: [String: LinkedPullRequestState]) throws {
        try startModel([[], []])
        model.pullRequestStateReader = nil
        model.projects[0].sessions[0].pullRequestWatch = watch
        model.pullRequestStates = states
    }

    func testAMergedPullRequestIsToldOnceInFixedWordsToTheSessionThatWatchesIt() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/dep#7": "OPEN"]])
        try startModel([["octo/app#1"], []])
        _ = await watch("s0", "octo/app#1 octo/dep#7")
        try await track(after: 0)
        try await track("s1", after: 0)
        XCTAssertNil(try handed(), "nothing changed")
        XCTAssertEqual(asked.all.map(\.keys).last, ["octo/app#1", "octo/dep#7"], "the scan asks for the watched one too")

        // It is merged. The app's next look reads that, and the scan after it tells the session.
        answer(["first": ["octo/app#1": "OPEN", "octo/dep#7": "MERGED"]])
        try await track(after: 16 * minutes)
        try await track(after: 16 * minutes + 5)
        let action = try XCTUnwrap(handed())
        XCTAssertEqual(action.kind, .send)
        XCTAssertEqual(action.mode, .immediate, "a steer")
        XCTAssertEqual(action.prompt, Self.told + "- octo/dep#7 merged\n" + Self.asksToRead)
        XCTAssertNil(try handed("s1"), "a session that does not watch it is told nothing")
        XCTAssertEqual(watched, [["octo/app#1": "open"], nil], "the one it was told of is watched no longer")
        XCTAssertEqual(try saved(), watched)

        // The tracker takes the prompt. No later scan tells it again.
        try FileManager.default.removeItem(at: slot("s0"))
        try await track(after: 16 * minutes + 10)
        try await track(after: 32 * minutes)
        try await track(after: 32 * minutes + 5)
        XCTAssertNil(try handed())
    }

    func testOnePromptNamesEveryPullRequestWhoseStateIsNoLongerTheOneTheSessionWasTold() async throws {
        try startWatching(
            ["octo/a#1": "open", "octo/b#2": "open", "octo/c#3": "closed", "octo/d#4": "open", "octo/e#5": "closed",
             "octo/f#6": "open"],
            states: ["octo/a#1": .merged, "octo/b#2": .closed, "octo/c#3": .open, "octo/d#4": .open, "octo/e#5": .closed])
        try await track(after: 0)
        XCTAssertEqual(
            try handed()?.prompt,
            Self.told + "- octo/a#1 merged\n- octo/b#2 closed without merging\n- octo/c#3 open again\n" + Self.asksToRead)
        // One that is as the session was told, and one the app has not read, stay watched.
        XCTAssertEqual(watched[0], ["octo/d#4": "open", "octo/e#5": "closed", "octo/f#6": "open"])
        XCTAssertFalse(try XCTUnwrap(handed()?.prompt).contains("https://"), "a URL would make it the session's own")
    }

    func testASessionInATurnIsToldWhenTheTurnEnds() async throws {
        try startWatching(["octo/a#1": "open"], states: ["octo/a#1": .merged])
        try await track(after: 0, turn: true)
        XCTAssertNil(try handed(), "its own turn")
        try await track(after: 5, scheduled: true)
        XCTAssertNil(try handed(), "the turn of a scheduled prompt")
        XCTAssertEqual(watched[0], ["octo/a#1": "open"])
        try await track(after: 10)
        XCTAssertEqual(try handed()?.prompt, Self.told + "- octo/a#1 merged\n" + Self.asksToRead)
        XCTAssertNil(watched[0])
    }

    func testASessionThatAsksOrIsParkedIsToldOnceItIsFree() async throws {
        try startWatching(["octo/a#1": "open"], states: ["octo/a#1": .closed])
        // It asks a question between turns.
        try await track(after: 0, question: true)
        XCTAssertNil(try handed())

        // It is parked while its tracker still reports, and then its Copilot is gone. Nothing unparks it.
        let parked = ParkedSession(state: .parked, sinceMilliseconds: 1)
        model.projects[0].sessions[0].parked = parked
        try await track(after: 5)
        XCTAssertNil(try handed())
        try model.removeTracker(sessionId: "s0", now: start.addingTimeInterval(10))
        XCTAssertNil(try handed())
        XCTAssertEqual(model.projects[0].sessions[0].parked, parked)
        XCTAssertEqual(watched[0], ["octo/a#1": "open"])

        // It runs again.
        model.projects[0].sessions[0].parked = nil
        try await track(after: 15)
        XCTAssertEqual(try handed()?.prompt, Self.told + "- octo/a#1 closed without merging\n" + Self.asksToRead)
    }

    func testASessionTakesTheNewsOnlyBetweenTurnsAndWhileItsTrackerTakesAPrompt() {
        func takes(_ reading: AgentActivitySnapshot, after seconds: TimeInterval = 0) -> Bool {
            reading.takesPullRequestNews(at: start.addingTimeInterval(seconds))
        }
        XCTAssertTrue(takes(Self.reading(at: start)))
        XCTAssertFalse(takes(Self.reading(turn: true, at: start)))
        XCTAssertFalse(takes(Self.reading(scheduled: true, at: start)))
        var begun = Self.reading(turn: true, at: start)
        begun.foregroundTurnActive = false
        XCTAssertFalse(takes(begun), "a turn Copilot is in before its tracker has heard of it")
        XCTAssertFalse(takes(Self.reading(sends: false, at: start)), "a tracker that offers no send")
        XCTAssertFalse(takes(Self.reading(ready: false, at: start)), "a session that asks something")
        XCTAssertFalse(takes(Self.reading(at: start), after: 60), "a reading too old to go by")
        var bare = Self.reading(at: start)
        bare.workflow = nil
        XCTAssertFalse(takes(bare), "a tracker that says nothing of what it takes")
    }

    func testASessionWhoseTrackerDoesNotTakeThePromptIsToldAtALaterScan() async throws {
        try startWatching(["octo/a#1": "open"], states: ["octo/a#1": .merged])
        // Another prompt lies in the tracker's slot, so the send is refused.
        let another = Data(#"{"operationId":"another"}"#.utf8)
        try another.write(to: slot("s0"))
        try await track(after: 0)
        XCTAssertEqual(try Data(contentsOf: slot("s0")), another)
        XCTAssertEqual(watched[0], ["octo/a#1": "open"], "it was not told, so it still watches")

        try FileManager.default.removeItem(at: slot("s0"))
        try await track(after: 5)
        XCTAssertEqual(try handed()?.prompt, Self.told + "- octo/a#1 merged\n" + Self.asksToRead)
        XCTAssertNil(watched[0])
    }

    func testAChangeWhileTheAppWasNotRunningIsToldAfterItsFirstRead() async throws {
        answer(["first": ["octo/app#1": "OPEN"]])
        try startModel([[]])
        _ = await watch("s0", "octo/app#1")

        // It is closed while the app is not running. The app that starts holds no state until it has read one.
        answer(["first": ["octo/app#1": "CLOSED"]])
        startAgain()
        XCTAssertEqual(model.pullRequestStates, [:])
        try await track(after: 0)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .closed])
        try await track(after: 5)
        XCTAssertEqual(try handed()?.prompt, Self.told + "- octo/app#1 closed without merging\n" + Self.asksToRead)
    }

    func testTheCommandDropsTheStateTheAppHeldSoThatAnOlderOneIsNotToldAsAChange() async throws {
        answer(["first": ["octo/app#1": "CLOSED"]])
        try startModel([["octo/app#1"]])
        try await track(after: 0)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .closed])

        // It is opened again, and the session asks to be told before the app next looks.
        answer(["first": ["octo/app#1": "OPEN"]])
        let response = await watch("s0")
        XCTAssertEqual(response.text, "octo/app#1 open")
        XCTAssertEqual(model.pullRequestStates, [:], "the app holds no state of it until it reads again")
        try await track(after: 60)
        XCTAssertNil(try handed(), "what the app held before would read as closed since")
        XCTAssertEqual(watched, [["octo/app#1": "open"]])

        // The next read says what it is, and a change after that is told.
        try await track(after: 16 * minutes)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open])
        answer(["first": ["octo/app#1": "CLOSED"]])
        try await track(after: 32 * minutes)
        try await track(after: 32 * minutes + 5)
        XCTAssertEqual(try handed()?.prompt, Self.told + "- octo/app#1 closed without merging\n" + Self.asksToRead)
    }

    /// Has the first read that starts wait, before it asks GitHub anything, until the returned continuation
    /// yields: a read that began first and ends last. GitHub gives the one pull request the states of `answers`
    /// in the order it is asked, and the last of them ever after.
    private func holdTheFirstRead(answers: [String]) -> AsyncStream<Void>.Continuation {
        let (stream, release) = AsyncStream<Void>.makeStream()
        GraphQLStub.respond = { [asked] token, body in
            let state = answers[min(asked.all.count, answers.count - 1)]
            asked.add(token, Self.keys(in: body), body["query"] as? String ?? "")
            return (200, Self.answer(to: body, ["octo/app#1": state]))
        }
        var held = reader()
        held.accounts = { [asked] in
            let first = asked.accountsRead == 0
            asked.readAccounts()
            if first { for await _ in stream { break } }
            return [GitHubAccount(login: "first", token: "first")]
        }
        model.pullRequestStateReader = held
        return release
    }

    /// Waits until the read that is held has started.
    private func heldReadStarts() async throws {
        let deadline = Date().addingTimeInterval(5)
        while asked.accountsRead == 0 {
            guard Date() < deadline else { return XCTFail("no read started") }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    func testAReadThatRunsDoesNotStoreItsAnswerForAPullRequestASessionBeganToWatchMeanwhile() async throws {
        // A read begins and ends late, with the state from before: closed. The command reads open meanwhile.
        try startModel([["octo/app#1"]])
        let release = holdTheFirstRead(answers: ["OPEN", "CLOSED", "OPEN"])
        model.refreshAgentActivitySnapshots(now: start)
        try await heldReadStarts()
        let response = await watch("s0")
        XCTAssertEqual(response.text, "octo/app#1 open")
        release.yield()
        try await readEnds()
        XCTAssertEqual(asked.all.count, 2, "the read asked GitHub")
        XCTAssertEqual(model.pullRequestStates, [:], "its older answer is not stored")
        try await track(after: 5)
        XCTAssertNil(try handed())
        XCTAssertEqual(watched, [["octo/app#1": "open"]])

        // The next read began after the session was told, so its answer is stored.
        try await track(after: 16 * minutes)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open])
        XCTAssertNil(try handed())
    }

    func testTwoCommandsThatFinishOutOfOrderLeaveNoStateToTellEitherSessionWrongly() async throws {
        // The first command is told open and finishes last; the second is told closed, which it is, and
        // finishes first.
        try startModel([[], []])
        let release = holdTheFirstRead(answers: ["CLOSED", "OPEN", "CLOSED"])
        async let early = watch("s0", "octo/app#1")
        try await heldReadStarts()
        let late = await watch("s1", "octo/app#1")
        XCTAssertEqual(late.text, "octo/app#1 closed")
        release.yield()
        let first = await early
        XCTAssertEqual(first.text, "octo/app#1 open")
        XCTAssertEqual(model.pullRequestStates, [:], "neither command stored what it read")

        // The read that follows says it is closed: news to the session that was told open, and to it alone.
        try await track("s0", after: 0)
        XCTAssertNil(try handed("s0"), "the scan that began the read knew no state yet")
        try await track("s1", after: 0)
        XCTAssertEqual(try handed("s0")?.prompt, Self.told + "- octo/app#1 closed without merging\n" + Self.asksToRead)
        XCTAssertNil(try handed("s1"))
        XCTAssertEqual(watched, [nil, ["octo/app#1": "closed"]])
    }

    func testTwoOverlappingCommandsOfOneSessionAreStoredInTheOrderGitHubAnswersThem() async throws {
        try startModel([[]])
        model.projects[0].sessions[0].pullRequestWatch = ["octo/app#2": "open"]
        // The first command names one pull request and is answered last. The second names that one and the one
        // the session watches, which no account can read now, and is answered first.
        let release = holdTheFirstRead(answers: ["CLOSED", "OPEN"])
        async let first = watch("s0", "octo/app#1")
        try await heldReadStarts()
        let second = await watch("s0", "octo/app#1 octo/app#2")
        XCTAssertEqual(second.code, "invalid")
        XCTAssertEqual(watched, [["octo/app#1": "closed"]], "the one no account can read is watched no longer")
        release.yield()
        let last = await first
        XCTAssertEqual(last.text, "octo/app#1 open")
        XCTAssertEqual(watched, [["octo/app#1": "open"]], "the last answer decides, and what the other took out is not back")
        XCTAssertEqual(try saved(), watched)
    }

    func testAPromptNamesAtMostFortyPullRequestsAndTheRestFollow() async throws {
        // Forty-one of the longest names GitHub allows, each closed: the longest line a prompt can hold.
        let keys = (2_147_483_601...2_147_483_641).map {
            String(repeating: "o", count: 39) + "/" + String(repeating: "r", count: 100) + "#\($0)"
        }
        try startWatching(
            Dictionary(uniqueKeysWithValues: keys.map { ($0, "open") }),
            states: Dictionary(uniqueKeysWithValues: keys.map { ($0, .closed) }))
        try await track(after: 0)
        XCTAssertEqual(
            try handed()?.prompt,
            Self.told + keys.prefix(40).map { "- \($0) closed without merging\n" }.joined() + Self.asksToRead)
        XCTAssertEqual(watched[0], [keys[40]: "open"], "the one left is still watched")

        // The tracker takes the prompt, and the one left follows at the next scan that finds the session free.
        try FileManager.default.removeItem(at: slot("s0"))
        try await track(after: 5)
        XCTAssertEqual(try handed()?.prompt, Self.told + "- \(keys[40]) closed without merging\n" + Self.asksToRead)
        XCTAssertNil(watched[0])
    }

    // MARK: - the checks of a watched head

    private static let noneRuns = "[Copilot Projects, pull request watch] GitHub last told the app that no check "
        + "run of these heads is queued or running:\n"
    private static let staysWatched = "This session was to be told. It is all the app knows: read the pull request "
        + "before you act. These stay watched: this session is told again when the checks of a head come to rest "
        + "in another way, and of a new head."
    private static let stillWaits = "none failed, and at least one check still waits, for a person or for a service "
        + "that still runs"
    private static let countsAFailure = "GitHub counts at least one check as failed or cancelled, which can be an "
        + "older run of a check that has passed since, and another can still wait"
    private static let oneHead = "a1b2c3d" + String(repeating: "0", count: 33)
    private static let nextHead = "e5f6a7b" + String(repeating: "0", count: 33)

    /// What each session was last told of the checks of its watched heads.
    private var toldOfChecks: [[String: String]?] { model.projects[0].sessions.map(\.pullRequestChecksTold) }

    /// Has GitHub say that one pull request is open, with this head and this rollup of its checks.
    private func github(_ rollup: String, head: String = oneHead, of key: String = "octo/app#1") {
        answer(["first": [key: "OPEN"]], heads: [key: Self.head(head, rollup)])
    }

    /// The app's look at GitHub `quarters` quarter hours and as many minutes from the start, and the scan five
    /// seconds later, which tells the first session what that look read.
    private func readAndScan(_ quarters: Double) async throws {
        try await track(after: quarters * 16 * minutes)
        try await track(after: quarters * 16 * minutes + 5)
    }

    /// The prompt in a session's slot, which its tracker takes.
    private func taken(_ session: String = "s0") throws -> String? {
        let prompt = try handed(session)?.prompt
        try? FileManager.default.removeItem(at: slot(session))
        return prompt
    }

    func testASessionIsToldOnceWhenNoCheckRunOfAWatchedHeadIsQueuedOrRunning() async throws {
        github(Self.rollup("SUCCESS", runs: ["SUCCESS": 3, "SKIPPED": 1]))
        try startModel([[], []])
        _ = await watch("s0", "octo/app#1")
        try await track(after: 0)
        try await track("s1", after: 0)
        let action = try XCTUnwrap(handed())
        XCTAssertEqual(action.kind, .send)
        XCTAssertEqual(action.mode, .immediate, "a steer")
        XCTAssertEqual(action.prompt, Self.noneRuns + "- octo/app#1 at a1b2c3d: none failed\n" + Self.staysWatched)
        XCTAssertNil(try handed("s1"), "a session that does not watch it is told nothing")
        XCTAssertEqual(watched, [["octo/app#1": "open"], nil], "it stays watched")
        let told = [["octo/app#1": "\(Self.oneHead) SUCCESS runs:SKIPPED=1,SUCCESS=3 statuses:"], nil]
        XCTAssertEqual(toldOfChecks, told)

        // The tracker takes the prompt. No later scan tells it again, and no later read that says the same.
        XCTAssertNotNil(try taken())
        try await track(after: 10)
        try await readAndScan(1)
        XCTAssertNil(try handed())

        // What it was told is saved with the session: an app that starts again does not tell it again.
        startAgain()
        try await readAndScan(2)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open])
        XCTAssertNil(try handed())

        // The session names it again while it watches it, which leaves what it was told: it is not told again.
        _ = await watch("s0", "octo/app#1")
        XCTAssertEqual(toldOfChecks, told)
        try await readAndScan(3)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open])
        XCTAssertNil(try handed())
    }

    func testWhatASessionWasToldOfTheChecksGoesWhenThePullRequestLeavesItsWatch() async throws {
        let keys = ["octo/a#1", "octo/b#2", "octo/c#3", "octo/d#4"]
        let atRest = Self.head(Self.oneHead, Self.rollup("SUCCESS", runs: ["SUCCESS": 1]))
        func github(_ states: [String]) {
            answer(
                ["first": Dictionary(uniqueKeysWithValues: zip(keys, states))],
                heads: Dictionary(uniqueKeysWithValues: keys.map { ($0, atRest) }))
        }
        github(["OPEN", "OPEN", "OPEN", "OPEN"])
        try startModel([[]])
        _ = await watch("s0", keys.joined(separator: " "))
        try await readAndScan(0)
        XCTAssertNotNil(try taken())
        XCTAssertEqual(toldOfChecks[0]?.keys.sorted(), keys)

        // One is merged and one is closed. The prompt that says so ends the watch of both.
        github(["MERGED", "CLOSED", "OPEN", "OPEN"])
        try await readAndScan(1)
        XCTAssertEqual(
            try taken(), Self.told + "- octo/a#1 merged\n- octo/b#2 closed without merging\n" + Self.asksToRead)
        XCTAssertEqual(toldOfChecks[0]?.keys.sorted(), ["octo/c#3", "octo/d#4"])

        // Another is merged before the session names it again: the command refuses it, and it is watched no longer.
        github(["MERGED", "CLOSED", "MERGED", "OPEN"])
        let refused = await watch("s0", "octo/c#3")
        XCTAssertEqual(refused.code, "invalid")
        XCTAssertEqual(toldOfChecks[0]?.keys.sorted(), ["octo/d#4"])

        // `--off` ends the watch of the last one.
        _ = await watch("s0", off: true)
        XCTAssertEqual(toldOfChecks, [nil])

        // Watched again, it is told its head's reading once more, as one that is watched for the first time is.
        _ = await watch("s0", "octo/d#4")
        try await readAndScan(2)
        XCTAssertEqual(try taken(), Self.noneRuns + "- octo/d#4 at a1b2c3d: none failed\n" + Self.staysWatched)
    }

    func testACheckRunThatIsQueuedInProgressOrPendingHoldsTheTellingBack() async throws {
        // No check run of the head is running while the session is in a turn, so it is not told then.
        github(Self.rollup("FAILURE", runs: ["FAILURE": 1, "SUCCESS": 2]))
        try startModel([[]])
        _ = await watch("s0", "octo/app#1")
        try await track(after: 0, turn: true)
        XCTAssertEqual(model.pullRequestChecks["octo/app#1"]?.state, "FAILURE")

        // The one that failed is run again before the turn ends. What the app read before goes with its next
        // read, so the session is not told what is no longer so.
        for (read, state) in ["QUEUED", "IN_PROGRESS", "PENDING"].enumerated() {
            github(Self.rollup("PENDING", runs: ["SUCCESS": 2, state: 1]))
            try await track(after: Double(read + 1) * 16 * minutes, turn: true)
            try await track(after: Double(read + 1) * 16 * minutes + 5)
            XCTAssertNil(try handed(), "a check run is \(state)")
        }
        github(Self.rollup("SUCCESS", runs: ["SUCCESS": 3]))
        try await readAndScan(4)
        XCTAssertEqual(try handed()?.prompt, Self.noneRuns + "- octo/app#1 at a1b2c3d: none failed\n" + Self.staysWatched)
    }

    func testAFailedReadDropsWhatTheAppReadOfTheChecksAndKeepsTheStateItKnew() async throws {
        github(Self.rollup("SUCCESS", runs: ["SUCCESS": 1]))
        try startModel([[]])
        _ = await watch("s0", "octo/app#1")
        try await track(after: 0, turn: true)
        XCTAssertEqual(model.pullRequestChecks["octo/app#1"]?.state, "SUCCESS")

        // GitHub does not answer the next read, so what it said of the checks before may be so no longer.
        answer([:])
        try await track(after: 16 * minutes, turn: true)
        try await track(after: 16 * minutes + 5)
        XCTAssertEqual(model.pullRequestStates, ["octo/app#1": .open])
        XCTAssertNil(try handed())

        // The read after that is answered, and the session is told what it says.
        github(Self.rollup("SUCCESS", runs: ["SUCCESS": 1]))
        try await readAndScan(2)
        XCTAssertEqual(try handed()?.prompt, Self.noneRuns + "- octo/app#1 at a1b2c3d: none failed\n" + Self.staysWatched)
    }

    func testACommitStatusThatIsPendingAndACheckRunThatWaitsDoNotHoldTheTellingBack() async throws {
        github(Self.rollup("PENDING", runs: ["SUCCESS": 2, "WAITING": 1], statuses: ["PENDING": 1]))
        try startModel([[]])
        _ = await watch("s0", "octo/app#1")
        try await readAndScan(0)
        XCTAssertEqual(
            try taken(), Self.noneRuns + "- octo/app#1 at a1b2c3d: \(Self.stillWaits)\n" + Self.staysWatched)

        // A person approves both: the session is told of the same head again.
        github(Self.rollup("SUCCESS", runs: ["SUCCESS": 3], statuses: ["SUCCESS": 1]))
        try await readAndScan(1)
        XCTAssertEqual(try taken(), Self.noneRuns + "- octo/app#1 at a1b2c3d: none failed\n" + Self.staysWatched)
    }

    func testOnePromptNamesEveryHeadInTheWordsOfGitHubsStateForItsChecks() async throws {
        let states = [
            "octo/a#1": "SUCCESS", "octo/b#2": "PENDING", "octo/c#3": "EXPECTED", "octo/d#4": "FAILURE",
            "octo/e#5": "ERROR",
        ]
        answer(
            ["first": states.mapValues { _ in "OPEN" }],
            heads: states.mapValues { Self.head(Self.oneHead, Self.rollup($0, statuses: [$0: 1])) })
        try startModel([[]])
        _ = await watch("s0", states.keys.sorted().joined(separator: " "))
        try await readAndScan(0)
        let prompt = try XCTUnwrap(handed()?.prompt)
        XCTAssertEqual(
            prompt,
            Self.noneRuns + "- octo/a#1 at a1b2c3d: none failed\n"
                + "- octo/b#2 at a1b2c3d: \(Self.stillWaits)\n- octo/c#3 at a1b2c3d: \(Self.stillWaits)\n"
                + "- octo/d#4 at a1b2c3d: \(Self.countsAFailure)\n- octo/e#5 at a1b2c3d: \(Self.countsAFailure)\n"
                + Self.staysWatched)
        XCTAssertFalse(prompt.contains("https://"), "a URL would make it the session's own")
    }

    func testASessionIsToldAgainOfANewHeadAndOfOtherCountsAndNotOfTheSameReading() async throws {
        let failed = Self.noneRuns + "- octo/app#1 at a1b2c3d: \(Self.countsAFailure)\n" + Self.staysWatched
        github(Self.rollup("FAILURE", runs: ["FAILURE": 1, "SUCCESS": 1], statuses: ["SUCCESS": 1]))
        try startModel([[]])
        _ = await watch("s0", "octo/app#1")
        try await readAndScan(0)
        XCTAssertEqual(try taken(), failed)

        // GitHub says the same, with its counts in another order.
        github(Self.rollup("FAILURE", runs: ["FAILURE": 1, "SUCCESS": 1], statuses: ["SUCCESS": 1], reversed: true))
        try await readAndScan(1)
        XCTAssertNil(try taken())

        // As many fail and pass, but the failure is a commit status's now: another reading in the same state.
        github(Self.rollup("FAILURE", runs: ["SUCCESS": 2], statuses: ["FAILURE": 1]))
        try await readAndScan(2)
        XCTAssertEqual(try taken(), failed)

        // A workflow runs again and passes, beside its older run: one more success in the same state.
        github(Self.rollup("FAILURE", runs: ["SUCCESS": 3], statuses: ["FAILURE": 1]))
        try await readAndScan(3)
        XCTAssertEqual(try taken(), failed)

        // A new head whose checks say what the last head's said.
        github(Self.rollup("FAILURE", runs: ["SUCCESS": 3], statuses: ["FAILURE": 1]), head: Self.nextHead)
        try await readAndScan(4)
        XCTAssertEqual(
            try taken(), Self.noneRuns + "- octo/app#1 at e5f6a7b: \(Self.countsAFailure)\n" + Self.staysWatched)
        XCTAssertEqual(
            toldOfChecks, [["octo/app#1": "\(Self.nextHead) FAILURE runs:SUCCESS=3 statuses:FAILURE=1"]])
    }

    func testNewsOfAStateGoesFirstAndAloneAndTheChecksFollow() async throws {
        answer(["first": ["octo/app#1": "OPEN", "octo/dep#7": "OPEN"]])
        try startModel([[]])
        _ = await watch("s0", "octo/app#1 octo/dep#7")
        answer(
            ["first": ["octo/app#1": "OPEN", "octo/dep#7": "MERGED"]],
            heads: ["octo/app#1": Self.head(Self.oneHead, Self.rollup("SUCCESS", runs: ["SUCCESS": 1]))])
        try await readAndScan(0)
        XCTAssertEqual(try taken(), Self.told + "- octo/dep#7 merged\n" + Self.asksToRead)
        XCTAssertEqual(toldOfChecks, [nil], "it is not told of the checks in that prompt")

        try await track(after: 10)
        XCTAssertEqual(try taken(), Self.noneRuns + "- octo/app#1 at a1b2c3d: none failed\n" + Self.staysWatched)
        XCTAssertEqual(watched, [["octo/app#1": "open"]])
    }

    func testOnlyAWatchedPullRequestIsAskedForItsChecksAndAHeadWithNoneIsReadAndNotTold() async throws {
        // One head has no check, and GitHub leaves the counts of another out.
        let noCounts = #"{"state":"SUCCESS","contexts":{"checkRunCountsByState":null,"statusContextCountsByState":null}}"#
        answer(
            ["first": ["octo/app#1": "OPEN", "octo/dep#7": "OPEN", "octo/lib#8": "OPEN", "octo/web#9": "OPEN"]],
            heads: [
                "octo/lib#8": Self.head(Self.oneHead, noCounts),
                "octo/web#9": Self.head(Self.nextHead, Self.rollup("SUCCESS", runs: ["SUCCESS": 1])),
            ])
        try startModel([["octo/app#1"]])
        _ = await watch("s0", "octo/dep#7 octo/lib#8 octo/web#9")
        XCTAssertEqual(asked.all.first?.query.contains("statusCheckRollup"), false, "the command asks for the states")
        try await readAndScan(0)

        let query = try XCTUnwrap(asked.all.last?.query)
        XCTAssertEqual(asked.all.last?.keys, ["octo/app#1", "octo/dep#7", "octo/lib#8", "octo/web#9"], "one request")
        XCTAssertTrue(
            query.contains("p0: repository(owner: $o0, name: $r0) { pullRequest(number: $n0) { state } } p1:"),
            "the one the session holds and does not watch is asked for its state alone")
        XCTAssertEqual(query.components(separatedBy: "statusCheckRollup").count, 4, "each watched one for its checks")
        XCTAssertEqual(
            model.pullRequestStates,
            ["octo/app#1": .open, "octo/dep#7": .open, "octo/lib#8": .open, "octo/web#9": .open],
            "a head with no check costs no pull request of the request its state")
        XCTAssertEqual(try handed()?.prompt, Self.noneRuns + "- octo/web#9 at e5f6a7b: none failed\n" + Self.staysWatched)
    }

    func testAClosedPullRequestAndOneASessionHasJustNamedAreNotToldOfTheirChecks() async throws {
        let atRest = Self.head(Self.oneHead, Self.rollup("SUCCESS", runs: ["SUCCESS": 1]))
        answer(
            ["first": ["octo/app#1": "OPEN", "octo/dep#7": "CLOSED"]],
            heads: ["octo/app#1": atRest, "octo/dep#7": atRest])
        try startModel([[], []])
        _ = await watch("s0", "octo/app#1 octo/dep#7")
        // The app reads both while the first session is in a turn.
        try await track(after: 0, turn: true)
        XCTAssertEqual(model.pullRequestChecks.keys.sorted(), ["octo/app#1", "octo/dep#7"])

        // The other session names the open one, so the app holds no state of it: what it read of the checks
        // before can be of a head that session has replaced since.
        _ = await watch("s1", "octo/app#1")
        try await track(after: 5)
        try await track("s1", after: 5)
        XCTAssertNil(try handed())
        XCTAssertNil(try handed("s1"))

        // The next read began after. Both are told of the open one, and none of the closed one.
        try await track(after: 16 * minutes)
        try await track("s1", after: 16 * minutes)
        let open = Self.noneRuns + "- octo/app#1 at a1b2c3d: none failed\n" + Self.staysWatched
        XCTAssertEqual(try handed()?.prompt, open)
        XCTAssertEqual(try handed("s1")?.prompt, open)
    }

    func testASessionWhoseTrackerDoesNotTakeTheChecksIsToldThemAtALaterScan() async throws {
        try startWatching(["octo/a#1": "open"], states: ["octo/a#1": .open])
        model.pullRequestChecks = ["octo/a#1": PullRequestChecks(head: Self.oneHead, state: "SUCCESS", reading: "read")]
        // Another prompt lies in the tracker's slot, so the send is refused.
        let another = Data(#"{"operationId":"another"}"#.utf8)
        try another.write(to: slot("s0"))
        try await track(after: 0)
        XCTAssertEqual(try Data(contentsOf: slot("s0")), another)
        XCTAssertEqual(toldOfChecks[0], nil, "it was not told")

        try FileManager.default.removeItem(at: slot("s0"))
        try await track(after: 5)
        XCTAssertEqual(try handed()?.prompt, Self.noneRuns + "- octo/a#1 at a1b2c3d: none failed\n" + Self.staysWatched)
        XCTAssertEqual(toldOfChecks[0], ["octo/a#1": "read"])
    }

    func testAPromptNamesTheChecksOfAtMostTwentyFiveHeadsAndTheRestFollow() async throws {
        // Twenty-six of the longest names GitHub allows, each in the longest words.
        let keys = (2_147_483_601...2_147_483_626).map {
            String(repeating: "o", count: 39) + "/" + String(repeating: "r", count: 100) + "#\($0)"
        }
        try startWatching(
            Dictionary(uniqueKeysWithValues: keys.map { ($0, "open") }),
            states: Dictionary(uniqueKeysWithValues: keys.map { ($0, .open) }))
        model.pullRequestChecks = Dictionary(uniqueKeysWithValues: keys.map {
            ($0, PullRequestChecks(head: Self.oneHead, state: "FAILURE", reading: "read"))
        })
        try await track(after: 0)
        let lines = keys.map { "- \($0) at a1b2c3d: \(Self.countsAFailure)\n" }
        XCTAssertEqual(try handed()?.prompt, Self.noneRuns + lines.prefix(25).joined() + Self.staysWatched)
        XCTAssertGreaterThan(
            (Self.noneRuns + lines.joined() + Self.staysWatched).utf8.count, SessionInputValidation.maximumPromptBytes,
            "a session takes no prompt as long as one that named them all")
        XCTAssertEqual(toldOfChecks[0]?.count, 25)

        // The tracker takes the prompt, and the one left follows at the next scan that finds the session free.
        try FileManager.default.removeItem(at: slot("s0"))
        try await track(after: 5)
        XCTAssertEqual(try handed()?.prompt, Self.noneRuns + lines[25] + Self.staysWatched)
        XCTAssertEqual(toldOfChecks[0]?.count, 26, "what it was told before stays")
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
