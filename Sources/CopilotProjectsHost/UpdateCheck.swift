import Foundation
import CopilotProjectsCore
import CopilotProjectsPullRequests
import CopilotProjectsUI

/// A release newer than the running build, from the repository that published it.
struct AvailableUpdate: Equatable {
    let version: String
    /// The release's page on github.com.
    let page: URL
}

enum UpdateCheckResult: Equatable {
    case upToDate
    case available(AvailableUpdate)
    case failed(String)
}

/// Asks the publisher of the running build for its latest release.
struct UpdateCheck {
    /// `owner/name` of the repository that published this build.
    let repository: String
    /// The running build's version.
    let version: String
    var fetch: (URLRequest) async throws -> (Data, URLResponse) = { try await UpdateCheck.session.data(for: $0) }
    /// The accounts gh is signed in to, and the token of one. gh is asked only once
    /// GitHub has refused the request that carries no token.
    var logins: () async throws -> [String] = {
        guard let gh = GitHubCLI.executable() else { return [] }
        return try await GitHubCLI.logins(executable: gh)
    }
    var token: (String) async throws -> String? = { login in
        guard let gh = GitHubCLI.executable() else { return nil }
        return try await GitHubCLI.token(login: login, executable: gh)
    }

    /// Keeps nothing on disk, and gives a request half a minute.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 30
        return URLSession(configuration: configuration)
    }()

    /// The check a published build makes. A build with no release notes names no
    /// publisher, and an instance run with its own state does not check either.
    static func installed(
        bundle: Bundle = RunningExecutable.applicationBundle ?? .main,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UpdateCheck? {
        guard Env.shouldInstallGlobalIntegration(environment),
              let notes = try? ReleaseNotesSnapshot.load(bundle: bundle) else { return nil }
        return UpdateCheck(repository: notes.repository, version: notes.version)
    }

    /// The statuses with which GitHub refuses a request as it was asked: an account may be served.
    private static let refusals = [401, 403, 404, 429]

    func run() async -> UpdateCheckResult {
        var request = URLRequest(
            url: URL(string: "https://api.github.com/repos")!.appending(path: "\(repository)/releases/latest"))
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("copilot-projects", forHTTPHeaderField: "User-Agent")
        do {
            var (data, status) = try await send(request)
            if Self.refusals.contains(status) {
                // The publisher's releases may need an account. Each is read from gh only
                // when the one before it was refused, so a slow gh loses that account alone.
                for login in try await logins() {
                    guard let token = try? await token(login) else { continue }
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    (data, status) = try await send(request)
                    if !Self.refusals.contains(status) { break }
                }
            }
            guard status == 200 else {
                let answer = "GitHub answered HTTP \(status) for the latest release of \(repository)."
                return .failed(Self.refusals.contains(status)
                    ? answer + " Its releases may need an account. Run gh auth login as one that can read them."
                    : answer)
            }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            return update(from: try decoder.decode(Release.self, from: data)).map { .available($0) } ?? .upToDate
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await fetch(request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private struct Release: Decodable {
        struct Asset: Decodable { let name: String }
        let tagName: String
        let assets: [Asset]
    }

    /// The release as an update: its tag is `v` and a version after the running one, and
    /// it holds that version's disk image. Its page is the publisher's page of that tag,
    /// built here: no address is taken from the answer.
    private func update(from release: Release) -> AvailableUpdate? {
        let latest = String(release.tagName.dropFirst())
        guard release.tagName.range(of: "^v[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil,
              latest.compare(version, options: .numeric) == .orderedDescending,
              release.assets.contains(where: { $0.name == "Copilot-Projects-\(latest).dmg" }) else { return nil }
        return AvailableUpdate(
            version: latest,
            page: URL(string: "https://github.com")!.appending(path: "\(repository)/releases/tag/\(release.tagName)"))
    }
}
