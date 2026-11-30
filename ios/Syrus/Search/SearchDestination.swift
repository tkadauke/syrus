import Foundation

struct SearchDestination: Identifiable, Equatable {
    enum Kind: String, Codable { case job, epic, workflow, chat, repository, query }

    let kind: Kind
    let title: String
    let subtitle: String
    let url: URL

    var id: String { url.absoluteString }
}

enum SearchParser {
    private static let canonical = try! NSRegularExpression(
        pattern: #"^(JOB|EPIC|WORKFLOW|WF|CHAT)[-_ ]?(\d+)$"#,
        options: .caseInsensitive
    )
    private static let pullRequest = try! NSRegularExpression(
        pattern: #"^(?:PR\s*)?#(\d+)$"#,
        options: .caseInsensitive
    )

    static func destination(for input: String, server: ServerURL, bundle: Bundle = .main) -> SearchDestination? {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }

        let range = NSRange(query.startIndex..., in: query)
        if let match = canonical.firstMatch(in: query, range: range),
           let typeRange = Range(match.range(at: 1), in: query),
           let numberRange = Range(match.range(at: 2), in: query)
        {
            let type = query[typeRange].uppercased()
            let number = String(query[numberRange])
            let value: (SearchDestination.Kind, String, String)
            switch type {
            case "JOB": value = (.job, "Job \(number)", "/jobs/JOB-\(number)")
            case "EPIC": value = (.epic, "Epic \(number)", "/epics/EPIC-\(number)")
            case "WORKFLOW", "WF": value = (.workflow, "Workflow \(number)", "/workflows/\(number)")
            default: value = (.chat, "Chat \(number)", "/chats/\(number)")
            }
            guard let url = server.resolving(path: value.2), DeepLinkRoute.parse(url) != nil else { return nil }
            return SearchDestination(kind: value.0, title: value.1, subtitle: server.host, url: url)
        }

        let format = pullRequest.firstMatch(in: query, range: range) == nil
            ? NSLocalizedString("Search for “%@”", bundle: bundle, comment: "Native search result for a free-text query")
            : NSLocalizedString("Search for pull request %@", bundle: bundle, comment: "Native search result for a pull request number")
        let title = String(format: format, locale: .current, query)
        var components = URLComponents(url: server.url, resolvingAgainstBaseURL: false)
        components?.path = "/search"
        components?.queryItems = [URLQueryItem(name: "query", value: query)]
        guard let url = components?.url, DeepLinkRoute.parse(url) != nil else { return nil }
        return SearchDestination(kind: .query, title: title, subtitle: server.host, url: url)
    }
}
