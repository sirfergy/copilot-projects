import CopilotProjectsCore
import CopilotProjectsUI
import Foundation
import Security

/// Why an update was not installed, in words for the user.
struct UpdateFailure: LocalizedError {
    let reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    var errorDescription: String? { reason }
}

/// Stages a verified copy of a release, and starts the installer that puts it in the
/// installed app's place once the app has quit.
struct UpdateInstall {
    /// A verified copy with its installer, and what the installer is told.
    struct Staged {
        let script: URL
        let values: [String: String]
    }

    /// The installed app: the bundle this process runs from.
    var app = (RunningExecutable.applicationBundle ?? .main).bundleURL
    /// This process, which the installer waits to see quit.
    var process = ProcessInfo.processInfo.processIdentifier
    /// Where the installer writes what happened.
    var result = Paths.stateDir.appendingPathComponent("update-result")
    /// The folder of the session servers' sockets: the installer counts the servers that name one.
    var sessions = Paths.sessionsDir
    /// Seconds the installer waits: for the app to quit (it first detaches from its
    /// sessions, one after another), for a helper app to stop, before it moves the bundle,
    /// and for the new version to start.
    var limits = (quit: 600, helper: 10, settle: 5, start: 30)
    /// What the installer checks the copy with, and opens the app with.
    var tools = (codesign: "/usr/bin/codesign", spctl: "/usr/sbin/spctl", open: "/usr/bin/open")
    /// Runs a tool to its end: its status, and what it wrote to either stream.
    var tool: (String, [String], [String: String]) async throws -> (status: Int32, output: String) = {
        try await UpdateInstall.runTool($0, $1, $2)
    }
    /// The requirement the running code was signed to satisfy, as text.
    var requirement: () throws -> String = UpdateInstall.ownRequirement
    /// A folder on the app's volume, made for replacing the app.
    var folder: (URL) throws -> URL = {
        try FileManager.default.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: $0, create: true)
    }
    /// Starts the installer with the helper apps' executables, and does not wait for it.
    var launch: (URL, [String], [String: String]) throws -> Void = { _ = try UpdateInstall.startDetached($0, $1, $2) }

    /// Why the app cannot be replaced where it is, if it cannot: the installer moves the
    /// bundle out of its folder, which takes that both can be written. Neither can where
    /// macOS runs the app from a read-only copy of it.
    var obstacle: String? {
        let folder = app.deletingLastPathComponent().path
        return [app.path, folder].allSatisfy(FileManager.default.isWritableFile(atPath:))
            ? nil
            : "Copilot Projects can’t replace itself here, because the app or its folder (\(folder)) can’t be changed."
    }

    /// Downloads the update, copies the app out of its disk image and checks the copy.
    /// Any failure removes the folder all of this happens in.
    func stage(
        _ update: AvailableUpdate, from check: UpdateCheck, verifying: @MainActor () -> Void
    ) async throws -> Staged {
        let folder = try self.folder(app)
        do {
            // The installer is written first: it holds the signature check, which is made
            // here and again on what it has installed.
            let script = folder.appendingPathComponent("install")
            try Self.script.write(to: script, atomically: true, encoding: .utf8)
            let image = folder.appendingPathComponent(update.image.name)
            try await check.downloadImage(of: update, to: image)
            await verifying()

            let mount = folder.appendingPathComponent("image")
            let copy = folder.appendingPathComponent("Update.app")
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
            try await expect("The disk image could not be opened", "/usr/bin/hdiutil",
                             ["attach", image.path, "-readonly", "-nobrowse", "-mountpoint", mount.path])
            // Whatever holds a file on the image, as a scanner of new volumes does, has the
            // eject refused. The image is read-only, so it is then ejected by force, as it is
            // when the eject does not come to an end.
            let eject = {
                if (try? await tool("/usr/sbin/diskutil", ["eject", mount.path], [:]).status) == 0 { return }
                try await expect("The disk image could not be ejected", "/usr/bin/hdiutil", ["detach", mount.path, "-force"])
            }
            do {
                try await expect("Copilot Projects could not be copied out of the disk image", "/usr/bin/ditto",
                                 [mount.appendingPathComponent("Copilot Projects.app").path, copy.path])
            } catch {
                try? await eject()
                throw error
            }
            try await eject()
            try FileManager.default.removeItem(at: image)
            try FileManager.default.removeItem(at: mount)

            guard let bundle = Bundle(url: copy), bundle.bundleIdentifier == Bundle(url: app)?.bundleIdentifier else {
                throw UpdateFailure("The new copy is not this app: its bundle identifier differs.")
            }
            // Release notes this version cannot read are the copy's, not this app's, to answer for.
            guard let notes = try? ReleaseNotesSnapshot.load(bundle: bundle) else {
                throw UpdateFailure("The new copy names no publisher that this version can read.")
            }
            guard notes.repository.caseInsensitiveCompare(check.repository) == .orderedSame else {
                throw UpdateFailure("The new copy was published by \(notes.repository), not by \(check.repository).")
            }
            guard notes.version == update.version else {
                throw UpdateFailure("The new copy is version \(notes.version), not \(update.version).")
            }
            let system = ProcessInfo.processInfo.operatingSystemVersion
            if let minimum = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String,
               minimum.compare("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)", options: .numeric)
                == .orderedDescending {
                throw UpdateFailure("Copilot Projects \(update.version) needs macOS \(minimum) or later.")
            }

            guard let main = Self.executable(of: app) else {
                throw UpdateFailure("This copy of Copilot Projects does not name its executable.")
            }
            // The installer knows that the new version runs by the path this one runs as.
            let name = URL(fileURLWithPath: main).lastPathComponent
            guard bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String == name else {
                throw UpdateFailure("The new copy does not run as \(name), so this version of Copilot Projects can’t install it.")
            }
            let values = [
                "APP": app.path, "MAIN": main, "APP_PID": String(process),
                "STAGED": copy.path, "BACKUP": folder.appendingPathComponent("Previous.app").path, "RESULT": result.path,
                "SESSIONS": sessions.path,
                "VERSION": update.version, "REQUIREMENT": try requirement(),
                "QUIT_LIMIT": String(limits.quit), "HELPER_LIMIT": String(limits.helper),
                "SETTLE": String(limits.settle), "START_LIMIT": String(limits.start),
                "CODESIGN": tools.codesign, "SPCTL": tools.spctl, "OPEN": tools.open,
            ]
            try await expect(
                "The new copy did not pass its checks", "/bin/sh", [script.path, "verify", copy.path], values)
            // The installer tells what runs from the bundle by the path it was started as, so this
            // app has to be listed under its own, and alone: an instance with its own state has no
            // updater, but it runs from this bundle.
            let alone = try await tool("/bin/sh", [script.path, "alone"], values).status
            guard alone == 0 else {
                throw UpdateFailure(alone == 1
                    ? "Another copy of Copilot Projects is running from this app. Quit it, then install the update."
                    : "Copilot Projects can’t find itself running as \(main), so it can’t replace itself. "
                        + "Open it from the Finder, then install the update.")
            }
            return Staged(script: script, values: values)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Starts the installer, which waits for this app to quit. It is told every helper app
    /// in the bundle, to send each TERM: by the path the app starts it as, which is under
    /// the app's own path as it is spelled here. An installer that does not start leaves nothing.
    func start(_ staged: Staged) throws {
        let folder = app.appendingPathComponent("Contents/Helpers")
        let helpers = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".app") }.sorted()
            .compactMap { Self.executable(of: folder.appendingPathComponent($0)) }
        do {
            try launch(staged.script, helpers, staged.values)
        } catch {
            try? FileManager.default.removeItem(at: staged.script.deletingLastPathComponent())
            throw error
        }
    }

    /// The path a bundle's executable is started as.
    private static func executable(of bundle: URL) -> String? {
        (Bundle(url: bundle)?.object(forInfoDictionaryKey: "CFBundleExecutable") as? String)
            .map { bundle.appendingPathComponent("Contents/MacOS/\($0)").path }
    }

    /// Runs a tool that has to succeed. Where it does not, its own words say why.
    private func expect(
        _ failure: String, _ path: String, _ arguments: [String], _ values: [String: String] = [:]
    ) async throws {
        let result = try await tool(path, arguments, values)
        guard result.status == 0 else {
            throw UpdateFailure("\(failure): \(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
    }

    static func runTool(
        _ path: String, _ arguments: [String], _ values: [String: String], timeout: TimeInterval = 120
    ) async throws -> (status: Int32, output: String) {
        do {
            let result = try await LunaProcess.run(
                executable: path, arguments: arguments,
                environment: ProcessInfo.processInfo.environment.merging(values) { $1 },
                directory: FileManager.default.temporaryDirectory, timeout: timeout)
            // These tools say why they failed on the error stream.
            return (result.status, result.output + result.errorOutput)
        } catch LunaSearchError.timedOut {
            throw UpdateFailure("\(URL(fileURLWithPath: path).lastPathComponent) took too long and was stopped.")
        }
    }

    static func ownRequirement() throws -> String {
        var code: SecCode?
        var fixed: SecStaticCode?
        var requirement: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &fixed) == errSecSuccess, let fixed,
              SecCodeCopyDesignatedRequirement(fixed, [], &requirement) == errSecSuccess, let requirement,
              SecRequirementCopyString(requirement, [], &text) == errSecSuccess, let text else {
            throw UpdateFailure("This copy of Copilot Projects has no signature to hold an update to.")
        }
        return text as String
    }

    /// The installer leads its own process group, ignores the signals a quitting app's
    /// children get, and holds none of the app's streams: it goes on after the app is gone.
    static func startDetached(_ script: URL, _ helpers: [String], _ values: [String: String]) throws -> Process {
        let installer = Process()
        installer.executableURL = URL(fileURLWithPath: "/bin/sh")
        installer.arguments = [script.path] + helpers
        installer.environment = ProcessInfo.processInfo.environment.merging(values) { $1 }
        installer.standardInput = FileHandle.nullDevice
        installer.standardOutput = FileHandle.nullDevice
        installer.standardError = FileHandle.nullDevice
        try installer.run()
        return installer
    }
}
