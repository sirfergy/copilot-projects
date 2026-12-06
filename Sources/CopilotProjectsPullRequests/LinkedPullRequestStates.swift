import Foundation

/// What GitHub says of a pull request, in the word `list-status --json` prints.
public enum LinkedPullRequestState: String, Sendable {
    case open, merged, closed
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
    public func read(_ keys: [String]) async -> (states: [String: LinkedPullRequestState], unreached: Set<String>) {
        struct Repository: Decodable {
            struct PullRequest: Decodable { let state: String? }
            let pullRequest: PullRequest?
        }
        var states: [String: LinkedPullRequestState] = [:]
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
                            + "{ pullRequest(number: $n\(index)) { state } }")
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
                }
            }
            unread.removeAll { states[$0.text] != nil }
        }
        return (states, unreached.subtracting(states.keys))
    }
}
