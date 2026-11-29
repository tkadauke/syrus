import AppIntents
import Foundation

enum SyrusIntentError: Error, LocalizedError {
    case serverNotConfigured
    case serverMustUseHTTPS
    case invalidJobIdentifier
    case invalidDestination

    init(_ error: IntentLinkResolver.ResolutionError) {
        switch error {
        case .serverNotConfigured: self = .serverNotConfigured
        case .serverMustUseHTTPS: self = .serverMustUseHTTPS
        case .invalidJobIdentifier: self = .invalidJobIdentifier
        case .invalidDestination: self = .invalidDestination
        }
    }

    var errorDescription: String? {
        switch self {
        case .serverNotConfigured:
            return String(localized: "Open Syrus and configure a server first.")
        case .serverMustUseHTTPS:
            return String(localized: "Shortcuts require a Syrus server that uses HTTPS.")
        case .invalidJobIdentifier:
            return String(localized: "Enter a canonical Job ID such as JOB-42.")
        case .invalidDestination:
            return String(localized: "Syrus couldn’t create a safe link for that destination.")
        }
    }
}

protocol SyrusOpeningIntent: AppIntent {
    var server: SyrusServerEntity? { get }
    var destination: IntentLinkResolver.Destination { get }
}

extension SyrusOpeningIntent {
    func resolvedURL() throws -> URL {
        let defaults = UserDefaults.standard
        let selected = defaults.data(forKey: ServerStore.selectedKey).flatMap { try? JSONDecoder().decode(ServerURL.self, from: $0) }
        do {
            return try IntentLinkResolver.resolve(destination: destination, requestedServer: server?.server, selectedServer: selected)
        } catch let error as IntentLinkResolver.ResolutionError {
            throw SyrusIntentError(error)
        }
    }

    func openResult() async throws -> some IntentResult & ProvidesDialog {
        let url = try resolvedURL()
        let accepted = await MainActor.run { AppModel.shared.open(url: url) }
        guard accepted else { throw SyrusIntentError.invalidDestination }
        return .result(dialog: IntentDialog(stringLiteral: String(localized: "Opening Syrus. Sign in if asked.")))
    }
}

struct OpenApprovalsIntent: SyrusOpeningIntent {
    static var title: LocalizedStringResource = "Open Approvals"
    static var description = IntentDescription("Open your Syrus approval inbox without approving anything.")
    static var openAppWhenRun = true

    @Parameter(title: "Server") var server: SyrusServerEntity?
    var destination: IntentLinkResolver.Destination { .approvals }

    func perform() async throws -> some IntentResult & ProvidesDialog { try await openResult() }
}

struct OpenRunningJobsIntent: SyrusOpeningIntent {
    static var title: LocalizedStringResource = "Open Running Jobs"
    static var description = IntentDescription("Open the running Jobs view in Syrus.")
    static var openAppWhenRun = true

    @Parameter(title: "Server") var server: SyrusServerEntity?
    var destination: IntentLinkResolver.Destination { .runningJobs }

    func perform() async throws -> some IntentResult & ProvidesDialog { try await openResult() }
}

struct OpenRepositoryHealthIntent: SyrusOpeningIntent {
    static var title: LocalizedStringResource = "Open Repository Health"
    static var description = IntentDescription("Open Syrus repository health.")
    static var openAppWhenRun = true

    @Parameter(title: "Server") var server: SyrusServerEntity?
    var destination: IntentLinkResolver.Destination { .repositoryHealth }

    func perform() async throws -> some IntentResult & ProvidesDialog { try await openResult() }
}

struct OpenJobIntent: SyrusOpeningIntent {
    static var title: LocalizedStringResource = "Open Job"
    static var description = IntentDescription("Open a Syrus Job by its canonical ID.")
    static var openAppWhenRun = true

    @Parameter(title: "Job ID", requestValueDialog: "What is the canonical Job ID?")
    var jobID: String

    @Parameter(title: "Server", requestValueDialog: "Which Syrus server contains this Job?")
    var server: SyrusServerEntity?

    var destination: IntentLinkResolver.Destination { .job(jobID) }

    func perform() async throws -> some IntentResult & ProvidesDialog { try await openResult() }
}

struct OpenNewChatIntent: SyrusOpeningIntent {
    static var title: LocalizedStringResource = "Open New Chat"
    static var description = IntentDescription("Open a new Syrus chat.")
    static var openAppWhenRun = true

    @Parameter(title: "Server") var server: SyrusServerEntity?
    var destination: IntentLinkResolver.Destination { .newChat }

    func perform() async throws -> some IntentResult & ProvidesDialog { try await openResult() }
}
