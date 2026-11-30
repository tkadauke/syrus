import Foundation

/// Resolves read-only system entry points to the same universal links handled
/// by `DeepLinkRouter`. App Intents never call a Syrus API directly.
struct IntentLinkResolver {
    enum Destination: Equatable {
        case approvals
        case runningJobs
        case repositoryHealth
        case job(String)
        case newChat

        var path: String? {
            switch self {
            case .approvals: return "/permissions/inbox"
            case .runningJobs: return "/dashboard/jobs?state=running"
            case .repositoryHealth: return "/repositories"
            case .newChat: return "/chats/new"
            case .job(let identifier):
                let canonical = identifier.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard canonical.range(of: #"^JOB-[0-9]+$"#, options: .regularExpression) != nil else { return nil }
                return "/jobs/\(canonical)"
            }
        }
    }

    enum ResolutionError: Error, Equatable {
        case serverNotConfigured
        case serverMustUseHTTPS
        case invalidJobIdentifier
        case invalidDestination
    }

    static func resolve(destination: Destination, requestedServer: ServerURL?, selectedServer: ServerURL?) throws -> URL {
        guard let server = requestedServer ?? selectedServer else { throw ResolutionError.serverNotConfigured }
        guard server.url.scheme == "https" else { throw ResolutionError.serverMustUseHTTPS }
        guard let path = destination.path else { throw ResolutionError.invalidJobIdentifier }
        guard let url = server.resolving(path: path), DeepLinkRoute.parse(url) != nil else {
            throw ResolutionError.invalidDestination
        }
        return url
    }
}
