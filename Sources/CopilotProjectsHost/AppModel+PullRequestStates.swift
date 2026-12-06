import Foundation
import CopilotProjectsCore
import CopilotProjectsProtocol
import CopilotProjectsPullRequests

extension Session {
    /// Those of `states` that are of this session's pull requests, by the key as the session holds it.
    func pullRequestStates(in states: [String: LinkedPullRequestState]) -> [String: LinkedPullRequestState] {
        effectivePullRequestKeys.reduce(into: [:]) { $0[$1] = states[$1] }
    }
}

extension AgentActivitySnapshot {
    /// Whether the session can be told of a pull request at `now`: its tracker's reading finds it in no turn
    /// with nothing pending, as `remotePromptable` asks, and its tracker takes a prompt, which it does not
    /// while the session asks something. A send refuses a session that asks something too, once it has read
    /// the prompt ledger and the session's files; this asks them nothing.
    func takesPullRequestNews(at now: Date) -> Bool {
        AppModel.trackerOnly(self, held: .idle, gone: false, now: now).sendReady
            && workflow.map { $0.supports(.send, at: now) && $0.sendReady } == true
    }
}

private extension LinkedPullRequestState {
    /// What a session is told of a watched pull request that is in this state and was not when it was last told.
    var news: String {
        switch self {
        case .merged: "merged"
        case .closed: "closed without merging"
        case .open: "open again"
        }
    }
}

extension AppModel {
    /// The least time from the start of one read of the sessions' pull requests to the start of the next.
    static let pullRequestStateReadInterval: TimeInterval = 900

    /// Asks GitHub for the state of every pull request a session holds or watches, but for those known to be
    /// merged, which stay so. Runs with every tracker scan: it looks once in `pullRequestStateReadInterval`, reads
    /// only when there is one to ask for, and starts no read while another runs. A failed read leaves what was
    /// known, and one that left a pull request unreached leaves `pullRequestStatesReadAt` as it was. Only a
    /// read stores a state, and it does not store its answer for a pull request that a session began to watch
    /// while it ran: `watch-pull-requests` drops what the app held of that one.
    /// At each look it forgets the state of a pull request that no session holds, which is not read while none
    /// does: a session that took it up later would show that state as if it had just been read.
    /// Each request of a read ends when its connection is silent for `GitHubGraphQL`'s timeout, and each `gh`
    /// call at its deadline. A request that keeps receiving is never ended, and no later read starts until the
    /// app is started again.
    func readPullRequestStates(now: Date) {
        guard let reader = pullRequestStateReader, now >= nextPullRequestStateRead else { return }
        let next = now.addingTimeInterval(Self.pullRequestStateReadInterval)
        let sessions = projects.flatMap(\.sessions)
        let held = Set(sessions.flatMap(\.effectivePullRequestKeys) + sessions.flatMap { ($0.pullRequestWatch ?? [:]).keys })
        pullRequestStates = pullRequestStates.filter { held.contains($0.key) }
        let keys = held.filter { pullRequestStates[$0] != .merged }
        nextPullRequestStateRead = keys.isEmpty ? next : .distantFuture
        guard !keys.isEmpty else { return }
        pullRequestKeysWatchedSinceRead = []
        Task { @MainActor [weak self] in
            let read = await reader.read(keys.sorted())
            let watched = self?.pullRequestKeysWatchedSinceRead ?? []
            self?.pullRequestStates.merge(read.states.filter { !watched.contains($0.key) }) { _, new in new }
            if read.unreached.isEmpty { self?.pullRequestStatesReadAt = now }
            self?.nextPullRequestStateRead = next
        }
    }

    /// Tells each session of its watched pull requests whose state is no longer the one it was last told: one
    /// prompt with no more of them than always fit one, in fixed words that hold nothing a third party wrote, as
    /// a steer to a session that `takesPullRequestNews` and is not parked. Any other session keeps its watch
    /// and is tried again at each later scan, and one whose send is refused too. A pull request the session is
    /// told of is watched no longer. Runs with every tracker scan.
    func tellPullRequestWatches(now: Date) {
        for session in projects.flatMap(\.sessions) {
            guard let watch = session.pullRequestWatch else { continue }
            // Few enough to fit a prompt when each has the longest name GitHub allows. The rest stay watched and follow.
            let news = watch.keys.sorted().compactMap { key in
                pullRequestStates[key].flatMap { $0.rawValue == watch[key] ? nil : (key: key, state: $0) }
            }.prefix(40)
            // A send to a parked session would start its Copilot again, so it is asked for none.
            guard !news.isEmpty, session.parked == nil,
                  ownedActivity(session)?.takesPullRequestNews(at: now) == true else { continue }
            // A pull request is named by its key: its URL in a prompt would make it one of the session's own.
            let prompt = "[Copilot Projects, pull request watch] What GitHub last told the app:\n"
                + news.map { "- \($0.key) \($0.state.news)\n" }.joined()
                + "This session was to be told. It is all the app knows: read the pull request before you act. "
                + "These are no longer watched. If a schedule in this session still polls them, stop it."
            // Each telling is a request of its own: one that repeated an earlier id would be taken for that one,
            // already delivered, when the same pull request is closed a second time.
            guard sendPullRequestsSessionPrompt(
                requestId: UUID(), projectId: nil, sessionId: session.id, prompt: prompt, mode: .immediate, now: now
            ).ok, let location = locateIndex(session.id) else { continue }
            let left = watch.filter { entry in !news.contains { $0.key == entry.key } }
            projects[location.p].sessions[location.s].pullRequestWatch = left.isEmpty ? nil : left
            save()
        }
    }

    /// The pull requests `text` names, each a URL or `owner/repo#N`, as keys. Nil when a name is neither.
    static func pullRequestKeys(named text: String?) -> [String]? {
        let names = (text ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
        let keys = names.compactMap { name in
            // A comma joins two names: a URL is read up to its number, so the second would be dropped.
            name.contains(",") ? nil : RemotePullRequestsContract.canonicalKey(
                PullRequestReviewTarget.parse(name).map { "\($0.owner)/\($0.repository)#\($0.number)" } ?? name)
        }
        return keys.count == names.count ? keys : nil
    }

    /// `watch-pull-requests`: has a session told when a pull request it names is merged, is closed or is opened
    /// again, and with `--off` ends the session's watch. With no name it takes the session's own pull requests.
    /// It asks GitHub for each once. One that is open or closed is watched from then on, with that state as the
    /// one the session was told, which the answer prints; it joins those the session watches already, and the
    /// app holds no state of it until a read that begins after. One that is merged, or that no account can
    /// read, is refused with its reason and is watched no longer if it was. When GitHub could not be asked
    /// about one of them, the command is refused and nothing changes. Nothing changes either when the session
    /// ended its watch with `--off` while GitHub was asked: the later command wins.
    func watchPullRequestsCommand(_ request: ControlRequest) async -> ControlResponse {
        let sessionId = request.sessionId ?? ""
        guard let session = locateIndex(sessionId).map({ projects[$0.p].sessions[$0.s] }) else {
            return .failure("no target session")
        }
        var keys: [String] = []
        var watch: [String: String] = [:]
        var refused: [String] = []
        if request.action != "off" {
            guard let named = Self.pullRequestKeys(named: request.text) else {
                return .failure("watch-pull-requests takes pull request URLs or owner/repo#N", code: "bad-request")
            }
            keys = Session.canonicalPullRequestKeys(named.isEmpty ? session.effectivePullRequestKeys : named) ?? []
            guard !keys.isEmpty else {
                return .failure("The session has no pull request: name the ones to watch.", code: "bad-request")
            }
            let ended = pullRequestWatchesEnded[sessionId]
            let read = await (pullRequestStateReader ?? LinkedPullRequestStates()).read(keys)
            guard pullRequestWatchesEnded[sessionId] == ended else {
                return .failure("The watch was ended with --off while GitHub was asked, so nothing is changed.", code: "conflict")
            }
            guard read.unreached.isEmpty else {
                return .failure(
                    "GitHub could not be asked about \(read.unreached.sorted().joined(separator: ", ")): it did "
                        + "not answer, or gh is signed in to no account. Nothing is changed.", code: "unavailable")
            }
            for key in keys {
                switch read.states[key] {
                case .merged?: refused.append("\(key) is already merged, so it is not watched")
                case nil: refused.append(
                    "no account that gh is signed in to can read \(key), or it is not a pull request, so it is not watched")
                case let state?: watch[key] = state.rawValue
                }
            }
        }
        // The session can have ended while GitHub was asked, and another moved to its place.
        guard let location = locateIndex(sessionId) else { return .failure("The session has ended.", code: "gone") }
        let before = projects[location.p].sessions[location.s].pullRequestWatch
        // One that was watched and is refused now is watched no longer, as the answer says.
        let joined = (before ?? [:]).filter { !keys.contains($0.key) }.merging(watch) { _, new in new }
        projects[location.p].sessions[location.s].pullRequestWatch = request.action == "off" || joined.isEmpty ? nil : joined
        // A watch that is not saved is lost when the app starts again, so the command does not report it.
        do { try persistWorkspace() }
        catch {
            NSLog("copilot-projects: failed to save workspace state: \(error)")
            projects[location.p].sessions[location.s].pullRequestWatch = before
            return .failure("The workspace could not be saved, so the watch is as it was.", code: "persistence-unavailable")
        }
        if request.action == "off" { pullRequestWatchesEnded[sessionId, default: 0] += 1 }
        // What the app held of the ones it starts to watch, and what a read that runs answers for them, can be
        // older than what the session is told, and would read as a change. Only a read that begins from now on
        // says what they are.
        for key in watch.keys { pullRequestStates[key] = nil }
        pullRequestKeysWatchedSinceRead.formUnion(watch.keys)
        let watched = watch.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        return refused.isEmpty ? .success(watched.joined(separator: "\n"))
            : .failure((refused + (watched.isEmpty ? [] : ["Watched:"] + watched)).joined(separator: "\n"), code: "invalid")
    }
}
