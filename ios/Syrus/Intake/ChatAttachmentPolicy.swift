import Foundation

struct ChatAttachmentPolicy {
    private struct Configuration: Decodable {
        let binary_extensions: [String: [String]]
        let text_extensions: [String]
        let text_filenames: [String]
        let text_application_mime_types: [String]
        let fallback_mime_types: [String]
    }

    private let configuration: Configuration

    init(bundle: Bundle = .main) throws {
        guard let url = bundle.url(forResource: "chat_attachment_policy", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        configuration = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
    }

    func allows(filename: String, mimeType suppliedMimeType: String) -> Bool {
        let basename = URL(fileURLWithPath: filename).lastPathComponent
        let extensionName = URL(fileURLWithPath: basename).pathExtension
        let suffix = extensionName.isEmpty ? "" : ".\(extensionName.lowercased())"
        let mimeType = suppliedMimeType.lowercased().split(separator: ";", maxSplits: 1).first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        if let binaryTypes = configuration.binary_extensions[suffix] { return binaryTypes.contains(mimeType) }

        let recognizedText = configuration.text_extensions.contains(suffix) || (suffix.isEmpty && configuration.text_filenames.contains(basename))
        return recognizedText && (mimeType.hasPrefix("text/") || configuration.text_application_mime_types.contains(mimeType) || configuration.fallback_mime_types.contains(mimeType))
    }
}
