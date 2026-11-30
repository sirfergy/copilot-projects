import Foundation

/// A saved text a new Copilot session's prompt can start with. The prompt the
/// session is given at launch, its goal, follows the text.
struct PromptTemplate: Codable, Equatable, Sendable {
    let name: String
    let text: String
}

enum PromptTemplates {
    /// One JSON list in the app's preferences. The name has no dots, so the App
    /// scene can read it with `@AppStorage`.
    static let defaultsKey = "promptTemplates"
    /// The list is saved and read whole, and twelve texts of a prompt's size is
    /// what the quick replies' list may already hold.
    static let maximumCount = 12
    /// What a pop-up button of the prompt form's width shows.
    static let maximumNameLength = 24

    /// The saved templates, in the order they were added. A value that cannot be
    /// read is no templates; each launch checks the text it uses.
    static func decoded(_ json: String?) -> [PromptTemplate] {
        guard let data = json?.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([PromptTemplate].self, from: data)) ?? []
    }

    static func load(from defaults: UserDefaults) -> [PromptTemplate] {
        decoded(defaults.string(forKey: defaultsKey))
    }

    static func save(_ templates: [PromptTemplate], to defaults: UserDefaults) {
        guard !templates.isEmpty, let data = try? JSONEncoder().encode(templates) else {
            defaults.removeObject(forKey: defaultsKey)
            return
        }
        defaults.set(String(decoding: data, as: UTF8.self), forKey: defaultsKey)
    }

    /// What a session is launched with: the template, a blank line and the goal.
    static func prompt(_ template: PromptTemplate, goal: String) -> String {
        template.text + "\n\n" + goal
    }

    /// The UTF-8 bytes a goal may use with `template`: a template and its goal
    /// share one prompt's size.
    static func goalBytes(with template: PromptTemplate) -> Int {
        SessionInputValidation.maximumPromptBytes - prompt(template, goal: "").utf8.count
    }

    /// Why a session cannot start with the template its request names.
    struct Refusal: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// The prompt a session is launched with when its request names the template
    /// `name` for `goal`, or why it cannot be: no saved template has that name, or
    /// the two do not fit one prompt.
    static func prompt(
        named name: String, goal: String, in templates: [PromptTemplate]
    ) -> Result<String, Refusal> {
        guard let template = templates.first(where: { $0.name == name }) else {
            let saved = templates.isEmpty
                ? "None is saved." : "Saved: " + templates.map(\.name).joined(separator: ", ") + "."
            return .failure(Refusal(message: "No prompt template named \"\(name)\" is saved. \(saved)"))
        }
        let goal = goal.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let joined = prompt(template, goal: goal)
        guard SessionInputValidation.isValidPrompt(joined) else {
            return .failure(Refusal(
                message: "The prompt is \(goal.utf8.count) UTF-8 bytes. With the prompt template "
                    + "\"\(name)\" it may be at most \(goalBytes(with: template))."))
        }
        return .success(joined)
    }

    /// Why the editor cannot save `candidate`, in place of the template named
    /// `replacing` when it edits one, or nil when it can.
    static func problem(
        saving candidate: PromptTemplate, replacing: String?, in templates: [PromptTemplate]
    ) -> String? {
        guard !candidate.name.isEmpty else { return "Enter a name." }
        guard candidate.name.count <= maximumNameLength, AppModel.isValidSessionTitle(candidate.name) else {
            return "Keep the name to \(maximumNameLength) characters on one line."
        }
        guard candidate.name == replacing || !templates.contains(where: { $0.name == candidate.name }) else {
            return "A prompt template named “\(candidate.name)” already exists."
        }
        guard replacing != nil || templates.count < maximumCount else {
            return "At most \(maximumCount) prompt templates can be saved. Delete one to add another."
        }
        // The longest text leaves the blank line and a one-byte goal their room.
        guard !candidate.text.isEmpty, SessionInputValidation.isValidPrompt(prompt(candidate, goal: "x")) else {
            let limit = (SessionInputValidation.maximumPromptBytes - 3).formatted()
            return "Enter the template's text: at most \(limit) UTF-8 bytes, without terminal control characters."
        }
        return nil
    }
}
