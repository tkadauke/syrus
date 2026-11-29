import Foundation

enum DeepLinkDecision: Equatable {
    case open(DeepLinkRoute)
    case confirmServerSwitch(DeepLinkRoute)
    case offerServerAddition(DeepLinkRoute)
    case openInSafari
}

enum DeepLinkRouter {
    static func decide(url: URL, selected: ServerURL?, knownServers: [ServerURL]) -> DeepLinkDecision {
        guard let route = DeepLinkRoute.parse(url) else { return .openInSafari }
        if route.server == selected { return .open(route) }
        if knownServers.contains(route.server) { return .confirmServerSwitch(route) }
        return .offerServerAddition(route)
    }
}

