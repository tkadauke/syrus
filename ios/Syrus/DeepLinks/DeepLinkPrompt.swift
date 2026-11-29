import Foundation

struct DeepLinkPrompt: Identifiable, Equatable {
    enum Kind: Equatable { case switchServer, addServer }

    let id = UUID()
    let kind: Kind
    let route: DeepLinkRoute

    static func == (lhs: DeepLinkPrompt, rhs: DeepLinkPrompt) -> Bool {
        lhs.kind == rhs.kind && lhs.route == rhs.route
    }
}

