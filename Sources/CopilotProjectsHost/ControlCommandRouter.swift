import Foundation
import CopilotProjectsCore

struct ControlCommandRouter {
    struct Actions {
        let listProjects: () -> String
        let listStatus: () -> String
        /// The Copilot CLI's sessionEnd hook: the session's Copilot is exiting.
        let sessionEnded: (ControlRequest) -> ControlResponse
        let notify: (String, String?, ControlRequest) -> ControlResponse
        let newProject: (ControlRequest) -> ControlResponse
        let newSession: (ControlRequest) -> ControlResponse
        let newCopilotSession: (ControlRequest) -> ControlResponse
        let closeSession: (ControlRequest) -> ControlResponse
        let renameProject: (String, ControlRequest) -> ControlResponse
        let focus: (ControlRequest) -> ControlResponse
        /// Copilot Pull Requests: the workspace as `WorkspaceSnapshot` JSON.
        let listSessions: () -> ControlResponse
        let revealSession: (ControlRequest) -> ControlResponse
        let startCopilotSession: (ControlRequest) -> ControlResponse
        let resumeCopilotSession: (ControlRequest) -> ControlResponse
        var reviewPullRequest: (ControlRequest) -> ControlResponse = { _ in
            .failure("review-pull-request is not configured", code: "unavailable")
        }
        var sendSessionPrompt: (ControlRequest) -> ControlResponse = { _ in
            .failure("send-session-prompt is not configured", code: "unavailable")
        }
        var setParentSession: (ControlRequest) -> ControlResponse = { _ in
            .failure("set-parent-session is not configured", code: "unavailable")
        }
        var restartSession: (ControlRequest) -> ControlResponse = { _ in
            .failure("restart-session is not configured", code: "unavailable")
        }
        var reloadSessionMCP: (ControlRequest) -> ControlResponse = { _ in
            .failure("reload-session-mcp is not configured", code: "unavailable")
        }
        var listHosts: () -> String = { "" }
        var listHostsJSON: () -> ControlResponse = {
            .failure("list-hosts --json is not configured", code: "unavailable")
        }
        var listStatusJSON: () -> ControlResponse = {
            .failure("list-status --json is not configured", code: "unavailable")
        }
        var setDefaultHost: (ControlRequest) -> ControlResponse = { _ in
            .failure("set-default-host is not configured", code: "unavailable")
        }
        var sessionHost: (ControlRequest) -> ControlResponse = { _ in
            .failure("session-host is not configured", code: "unavailable")
        }
        var setPullRequests: (ControlRequest) -> ControlResponse = { _ in
            .failure("set-pull-requests is not configured", code: "unavailable")
        }
        var askUser: (ControlRequest) -> ControlResponse = { _ in
            .failure("ask-user is not configured", code: "unavailable")
        }
        let screenshot: (String?) -> ControlResponse
        let diagnostics: () -> String
        let remote: (String) -> ControlResponse
    }

    let actions: Actions

    func handle(_ request: ControlRequest) -> ControlResponse {
        switch request.command {
        case "ping":
            return .success("pong")
        case "list-projects":
            return .success(actions.listProjects())
        case "list-hosts":
            return request.action == "json" ? actions.listHostsJSON() : .success(actions.listHosts())
        case "set-default-host":
            return actions.setDefaultHost(request)
        case "session-host":
            return actions.sessionHost(request)
        case "set-pull-requests":
            return actions.setPullRequests(request)
        case "ask-user":
            return actions.askUser(request)
        case "list-status":
            return request.action == "json" ? actions.listStatusJSON() : .success(actions.listStatus())
        case "session-ended":
            return actions.sessionEnded(request)
        case "notify":
            guard let title = request.title else { return .failure("notify requires a title") }
            return actions.notify(title, request.body, request)
        case "new-project":
            return actions.newProject(request)
        case "new-session":
            return actions.newSession(request)
        case "new-copilot-session":
            guard let projectId = request.projectId, !projectId.isEmpty,
                  let requestId = request.requestId, UUID(uuidString: requestId) != nil,
                  request.prompt != nil else {
                return .failure(
                    "new-copilot-session requires a project, a UUID request id, and a prompt",
                    code: "bad-request")
            }
            return actions.newCopilotSession(request)
        case "close-session", "restart-session", "reload-session-mcp":
            guard let sessionId = request.sessionId, !sessionId.isEmpty,
                  request.projectId.map({ !$0.isEmpty }) ?? true else {
                return .failure("\(request.command) requires a session id", code: "bad-request")
            }
            switch request.command {
            case "close-session": return actions.closeSession(request)
            case "restart-session": return actions.restartSession(request)
            default: return actions.reloadSessionMCP(request)
            }
        case "set-parent-session":
            guard let sessionId = request.sessionId, !sessionId.isEmpty,
                  request.projectId.map({ !$0.isEmpty }) ?? true else {
                return .failure("set-parent-session requires a session id", code: "bad-request")
            }
            return actions.setParentSession(request)
        case "rename-project":
            guard let name = request.name else {
                return .failure("rename-project requires a name")
            }
            return actions.renameProject(name, request)
        case "focus":
            return actions.focus(request)
        case "list-sessions":
            return actions.listSessions()
        case "reveal-session":
            guard let sessionId = request.sessionId, !sessionId.isEmpty,
                  request.projectId.map({ !$0.isEmpty }) ?? true else {
                return .failure("reveal-session requires a session id", code: "bad-request")
            }
            return actions.revealSession(request)
        case "start-copilot-session":
            guard let projectId = request.projectId, !projectId.isEmpty,
                  let requestId = request.requestId, UUID(uuidString: requestId) != nil,
                  request.prompt != nil else {
                return .failure(
                    "start-copilot-session requires a project, a UUID request id, and a prompt",
                    code: "bad-request")
            }
            return actions.startCopilotSession(request)
        case "resume-copilot-session":
            guard let projectId = request.projectId, !projectId.isEmpty,
                  let requestId = request.requestId, UUID(uuidString: requestId) != nil,
                  let copilotSessionId = request.copilotSessionId,
                  CopilotSessionStore.isValidSessionId(copilotSessionId) else {
                return .failure(
                    "resume-copilot-session requires a project, a UUID request id, and a Copilot session id",
                    code: "bad-request")
            }
            return actions.resumeCopilotSession(request)
        case "review-pull-request":
            guard let projectId = request.projectId, !projectId.isEmpty,
                  let requestId = request.requestId, UUID(uuidString: requestId) != nil,
                  let pullRequestURL = request.path ?? request.text, !pullRequestURL.isEmpty else {
                return .failure(
                    "review-pull-request requires a project, a UUID request id, and a pull request URL",
                    code: "bad-request")
            }
            return actions.reviewPullRequest(request)
        case "send-session-prompt":
            guard let sessionId = request.sessionId, !sessionId.isEmpty,
                  request.projectId.map({ !$0.isEmpty }) ?? true,
                  let requestId = request.requestId, UUID(uuidString: requestId) != nil,
                  request.prompt != nil else {
                return .failure(
                    "send-session-prompt requires a session id, a UUID request id, and a prompt",
                    code: "bad-request")
            }
            return actions.sendSessionPrompt(request)
        case "screenshot":
            return actions.screenshot(request.path)
        case "diagnostics":
            return .success(actions.diagnostics())
        case "remote":
            return actions.remote(request.action ?? "status")
        default:
            return .failure("unknown command: \(request.command)")
        }
    }
}
