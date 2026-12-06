import Foundation
import CopilotProjectsPullRequests

extension Session {
    /// Those of `states` that are of this session's pull requests, by the key as the session holds it.
    func pullRequestStates(in states: [String: LinkedPullRequestState]) -> [String: LinkedPullRequestState] {
        effectivePullRequestKeys.reduce(into: [:]) { $0[$1] = states[$1] }
    }
}

extension AppModel {
    /// The least time from the start of one read of the sessions' pull requests to the start of the next.
    static let pullRequestStateReadInterval: TimeInterval = 900

    /// Asks GitHub for the state of every pull request a session holds, but for those known to be merged, which
    /// stay so. Runs with every tracker scan: it looks once in `pullRequestStateReadInterval`, reads only when
    /// there is one to ask for, and starts no read while another runs. A failed read leaves what was known.
    /// At each look it forgets the state of a pull request that no session holds, which is not read while none
    /// does: a session that took it up later would show that state as if it had just been read.
    /// Each request of a read ends when its connection is silent for `GitHubGraphQL`'s timeout, and each `gh`
    /// call at its deadline. A request that keeps receiving is never ended, and no later read starts until the
    /// app is started again.
    func readPullRequestStates(now: Date) {
        guard let reader = pullRequestStateReader, now >= nextPullRequestStateRead else { return }
        let next = now.addingTimeInterval(Self.pullRequestStateReadInterval)
        let held = Set(projects.flatMap(\.sessions).flatMap(\.effectivePullRequestKeys))
        pullRequestStates = pullRequestStates.filter { held.contains($0.key) }
        let keys = held.filter { pullRequestStates[$0] != .merged }
        nextPullRequestStateRead = keys.isEmpty ? next : .distantFuture
        guard !keys.isEmpty else { return }
        Task { @MainActor [weak self] in
            let read = await reader.read(keys.sorted())
            self?.pullRequestStates.merge(read) { _, new in new }
            self?.nextPullRequestStateRead = next
        }
    }
}
