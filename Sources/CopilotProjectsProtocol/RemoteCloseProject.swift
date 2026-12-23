import Foundation

/// Remote "End Project". A gateway advertises `capability` only when it routes
/// `controlType` to a host that implements it, so a client facing an older Mac
/// hides the action rather than sending a command it rejects.
public enum RemoteCloseProjectContract {
    public static let capability = "close-project-v1"
    /// `RemoteClientMessage.type` for the control POST. `projectId` and `sessionIds`,
    /// the project's sessions as the client showed them, are read.
    public static let controlType = "close-project"
}
