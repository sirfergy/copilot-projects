import Foundation

/// What GitHub says of a pull request, in the word `list-status --json` prints.
public enum LinkedPullRequestState: String, Sendable {
    case open, merged, closed
}

/// What GitHub says of the checks of a pull request's head while it counts no check run of it as queued or
/// running: the head, GitHub's one state for all its checks (`SUCCESS`, `PENDING`, `FAILURE`, `ERROR` or
/// `EXPECTED`), and a reading of both with how many check runs and how many commit statuses GitHub counts in
/// each state it counts any in. The reading is the same text whenever GitHub says the same.
public struct PullRequestChecks: Sendable {
    public let head: String, state: String, reading: String
}

/// Reads the states of pull requests by their `owner/repo#N` keys, as the accounts `gh` is signed in to see them.
public struct LinkedPullRequestStates: Sendable {
    var graphQL = GitHubGraphQL()
    var accounts: @Sendable () async throws -> [GitHubAccount] = { try await PullRequestsModel.signedInAccounts() }
    /// How many pull requests one request asks for.
    static let pageSize = 100

    public init() {}

    /// The state of each of `keys` that an account can read, by the key as given. The first account is asked for
    /// all of them, and each next one for those no account before it could read. A pull request that none can
    /// read, or whose request failed, is left out. It is `unreached` when no account gave its state and GitHub
    /// did not tell every account that it cannot read it, or no account is signed in: what GitHub would say of
    /// it is then not known.
    /// Each of `watched` is also asked for its head's checks, in the same request and with no check listed:
    /// `checks` holds those of which GitHub counts no check run as queued, in progress or pending. A commit
    /// status holds none back: one that is pending can wait for a person, and then does not end by itself.
    public func read(_ keys: [String], checksOf watched: Set<String> = []) async
        -> (states: [String: LinkedPullRequestState], unreached: Set<String>, checks: [String: PullRequestChecks]) {
        struct Repository: Decodable {
            struct PullRequest: Decodable {
                struct Count: Decodable { let state: String; let count: Int }
                struct Contexts: Decodable { let checkRunCountsByState: [Count]?; let statusContextCountsByState: [Count]? }
                struct Rollup: Decodable { let state: String; let contexts: Contexts }
                let state: String?
                let headRefOid: String?
                let statusCheckRollup: Rollup?
            }
            let pullRequest: PullRequest?
        }
        // GitHub gives a pull request the rollup of its head's checks as a field of its own.
        let checksOfHead = " headRefOid statusCheckRollup { state contexts { "
            + "checkRunCountsByState { state count } statusContextCountsByState { state count } } }"
        var states: [String: LinkedPullRequestState] = [:]
        var checks: [String: PullRequestChecks] = [:]
        var unread = keys.compactMap { text in PullRequestKey(text).map { (text: text, key: $0) } }
        let accounts = (try? await accounts()) ?? []
        var unreached = accounts.isEmpty ? Set(unread.map { $0.text }) : []
        for account in accounts {
            for start in stride(from: 0, to: unread.count, by: Self.pageSize) {
                let page = unread[start..<min(start + Self.pageSize, unread.count)]
                var variables: [String: Any] = [:]
                var declared: [String] = []
                var fields: [String] = []
                for (index, pullRequest) in page.enumerated() {
                    variables["o\(index)"] = pullRequest.key.owner
                    variables["r\(index)"] = pullRequest.key.repo
                    variables["n\(index)"] = pullRequest.key.number
                    declared.append("$o\(index): String!, $r\(index): String!, $n\(index): Int!")
                    fields.append(
                        "p\(index): repository(owner: $o\(index), name: $r\(index)) "
                            + "{ pullRequest(number: $n\(index)) { state\(watched.contains(pullRequest.text) ? checksOfHead : "") } }")
                }
                let query = "query(\(declared.joined(separator: ", "))) { \(fields.joined(separator: " ")) }"
                // GitHub answers null, beside an error of one of these types, for a repository or a pull request
                // the account cannot read. One with no state and no such error was not answered for.
                let answer = try? await graphQL.run(
                    query, variables: variables, token: account.token, as: [String: Repository?].self)
                let refused = (answer?.errors ?? []).filter { ["NOT_FOUND", "FORBIDDEN"].contains($0.type) }
                    .compactMap { $0.path?.first }
                for (index, pullRequest) in page.enumerated() {
                    states[pullRequest.text] = (answer?.data?["p\(index)"]??.pullRequest?.state)
                        .flatMap { LinkedPullRequestState(rawValue: $0.lowercased()) }
                    if states[pullRequest.text] == nil, !refused.contains(.field("p\(index)")) {
                        unreached.insert(pullRequest.text)
                    }
                    // A head with no check has no rollup. GitHub lists every state, most with a count of 0.
                    guard let read = answer?.data?["p\(index)"]??.pullRequest, let head = read.headRefOid,
                          let rollup = read.statusCheckRollup, let runs = rollup.contexts.checkRunCountsByState,
                          let statuses = rollup.contexts.statusContextCountsByState else { continue }
                    let counts = [runs, statuses].map { $0.filter { $0.count > 0 } }
                    guard !counts[0].contains(where: { ["QUEUED", "IN_PROGRESS", "PENDING"].contains($0.state) })
                    else { continue }
                    let text = counts.map { $0.map { "\($0.state)=\($0.count)" }.sorted().joined(separator: ",") }
                    checks[pullRequest.text] = PullRequestChecks(
                        head: head, state: rollup.state,
                        reading: "\(head) \(rollup.state) runs:\(text[0]) statuses:\(text[1])")
                }
            }
            unread.removeAll { states[$0.text] != nil }
        }
        return (states, unreached.subtracting(states.keys), checks)
    }
}
