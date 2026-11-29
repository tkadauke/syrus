import Foundation

/// The on-disk contract shared by the main app and intake extensions.
struct IntakeItem: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        case text
        case url
        case file
        case walkthrough
    }

    let id: UUID
    let kind: Kind
    let createdAt: Date
    let expiresAt: Date
    let serverOrigin: String
    let chatPath: String?
    let name: String?
    let mimeType: String?
    let byteSize: Int
    let value: String?
    let relativeFilePath: String?
}
