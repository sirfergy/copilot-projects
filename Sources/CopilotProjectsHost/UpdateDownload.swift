import CryptoKit
import Foundation

extension UpdateCheck {
    /// Downloads the update's disk image to `file` and holds it to the size and the digest
    /// the release states for it.
    func downloadImage(of update: AvailableUpdate, to file: URL) async throws {
        let image = update.image
        guard let digest = image.digest,
              digest.range(of: "^sha256:[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw UpdateFailure("The release does not state a SHA-256 digest for \(image.name).")
        }
        // The address is built from the publisher and the asset's id: none is taken from the answer.
        let asked = request("releases/assets/\(image.id)", accepting: "application/octet-stream")
        var (_, response) = try await ask(asked) { ((), try await download($0, file)) }
        // A repository that was renamed or moved is answered with its new address at the host
        // that was asked, and that address is asked as the first one was.
        if let moved = Self.redirect(response), moved.host == asked.url?.host {
            var again = asked
            again.url = moved
            (_, response) = try await ask(again) { ((), try await download($0, file)) }
        }
        // GitHub sends the download on to another host. That request is made here, with no
        // header of ours, so that no token goes there whatever a session would send by itself.
        if let location = Self.redirect(response), location.host != asked.url?.host {
            response = try await download(URLRequest(url: location), file)
        }
        guard Self.status(response) == 200 else {
            throw UpdateFailure(refusal(Self.status(response), of: "the download of \(image.name)"))
        }

        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        var size = 0
        while let piece = try handle.read(upToCount: 1 << 20), !piece.isEmpty {
            hash.update(data: piece)
            size += piece.count
        }
        guard size == image.size,
              "sha256:" + hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw UpdateFailure(
                "The downloaded \(image.name) is not the file the release names: its size or its SHA-256 differs.")
        }
    }

    /// The https address a redirect sends the request on to.
    private static func redirect(_ response: URLResponse) -> URL? {
        guard (300..<400).contains(status(response)),
              let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location")
                .flatMap(URL.init(string:)),
              location.scheme == "https" else { return nil }
        return location
    }

    /// Keeps nothing on disk but the download, and gives each request ten minutes.
    static let downloads: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 600
        return URLSession(configuration: configuration)
    }()

    /// A download to a file in `session` that does not follow a redirect.
    static func downloader(in session: URLSession) -> (URLRequest, URL) async throws -> URLResponse {
        { request, file in
            let (temporary, response) = try await session.download(for: request, delegate: Unfollowed())
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: temporary, to: file)
            return response
        }
    }
}

/// Answers a redirect with no request to follow, so the redirect itself is the task's answer.
private final class Unfollowed: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
