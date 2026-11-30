import Foundation

/// A vetted web destination that the native shell may open.
///
/// Universal links are intentionally narrower than the Rails router. Links
/// outside this list stay in Safari, and unrecognised query parameters are
/// discarded before a URL reaches the web view.
struct DeepLinkRoute: Equatable {
    let server: ServerURL
    let path: String

    private struct Rule {
        let expression: NSRegularExpression
        let queryNames: Set<String>

        init(_ pattern: String, queryNames: Set<String> = []) {
            expression = try! NSRegularExpression(pattern: pattern)
            self.queryNames = queryNames
        }

        func matches(_ path: String) -> Bool {
            expression.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
        }
    }

    private static let rules = [
        Rule(#"^/jobs/[A-Za-z0-9_-]+$"#, queryNames: ["tab", "workflows_page"]),
        Rule(#"^/chats/[0-9]+$"#, queryNames: ["message_id"]),
        Rule(#"^/epics/[A-Za-z0-9_-]+$"#, queryNames: ["tab"]),
        Rule(#"^/workflows/[0-9]+$"#),
        Rule(#"^/repositories/[0-9]+$"#, queryNames: ["tab"]),
        Rule(#"^/repositories$"#),
        Rule(#"^/dashboard/jobs$"#, queryNames: ["state"]),
        Rule(#"^/chats/new$"#),
        Rule(#"^/permissions/inbox$"#, queryNames: ["page"]),
        Rule(#"^/notifications$"#, queryNames: ["page"]),
        Rule(#"^/search$"#, queryNames: ["query"]),
    ]

    static func parse(_ url: URL) -> DeepLinkRoute? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              url.fragment == nil, let server = try? ServerURL.parse(url.absoluteString),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let rule = rules.first(where: { $0.matches(components.path) }) else { return nil }

        var safe = URLComponents()
        safe.path = components.path
        let allowedItems = (components.queryItems ?? []).filter {
            rule.queryNames.contains($0.name) && $0.value != nil && !$0.value!.isEmpty
        }
        safe.queryItems = allowedItems.isEmpty ? nil : allowedItems
        guard let path = safe.string, server.resolving(path: path) != nil else { return nil }
        return DeepLinkRoute(server: server, path: path)
    }
}
