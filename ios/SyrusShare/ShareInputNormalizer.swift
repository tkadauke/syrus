import Foundation
import UniformTypeIdentifiers

struct NormalizedShareInput: Equatable {
    enum Value: Equatable {
        case text(String)
        case url(URL)
        case file(URL, name: String, mimeType: String)
    }

    let value: Value
}

enum ShareInputError: Error, Equatable {
    case noSupportedItems
    case tooManyItems(maximum: Int)
}

final class ShareInputNormalizer {
    static let maximumItems = 10

    func normalize(_ providers: [NSItemProvider]) async throws -> [NormalizedShareInput] {
        guard providers.count <= Self.maximumItems else { throw ShareInputError.tooManyItems(maximum: Self.maximumItems) }
        var values: [NormalizedShareInput] = []
        for provider in providers {
            if let value = try await normalize(provider) { values.append(value) }
        }
        guard !values.isEmpty else { throw ShareInputError.noSupportedItems }
        return values
    }

    private func normalize(_ provider: NSItemProvider) async throws -> NormalizedShareInput? {
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let value = try await provider.urlObject() {
            let url = value as URL
            if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                return NormalizedShareInput(value: .url(url))
            }
        }

        if provider.registeredTypeIdentifiers.contains(UTType.fileURL.identifier),
           let value = try await provider.item(for: UTType.fileURL), let url = (value as? NSURL) as URL? {
            return file(url, provider: provider)
        }

        for identifier in provider.registeredTypeIdentifiers {
            guard let type = UTType(identifier),
                  (type.conforms(to: .image) || type.conforms(to: .data)),
                  !type.conforms(to: .text), !type.conforms(to: .url) else { continue }
            if let url = try await provider.file(for: type) { return file(url, provider: provider, type: type) }
        }

        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let text = try await provider.stringObject(),
           !(text as String).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return NormalizedShareInput(value: .text(text as String))
        }
        return nil
    }

    private func file(_ url: URL, provider: NSItemProvider, type: UTType? = nil) -> NormalizedShareInput {
        let inferred = type ?? provider.registeredTypeIdentifiers.compactMap(UTType.init).first
        let name = provider.suggestedName.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
        return NormalizedShareInput(value: .file(url, name: name, mimeType: inferred?.preferredMIMEType ?? "application/octet-stream"))
    }
}

private extension NSItemProvider {
    func urlObject() async throws -> NSURL? {
        try await withCheckedThrowingContinuation { continuation in
            loadObject(ofClass: NSURL.self) { object, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: object as? NSURL) }
            }
        }
    }

    func stringObject() async throws -> NSString? {
        try await withCheckedThrowingContinuation { continuation in
            loadObject(ofClass: NSString.self) { object, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: object as? NSString) }
            }
        }
    }

    func item(for type: UTType) async throws -> NSSecureCoding? {
        try await withCheckedThrowingContinuation { continuation in
            loadItem(forTypeIdentifier: type.identifier, options: nil) { item, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: item) }
            }
        }
    }

    func file(for type: UTType) async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                if let error { return continuation.resume(throwing: error) }
                guard let url else { return continuation.resume(returning: nil) }
                do {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let copy = directory.appendingPathComponent(url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: copy)
                    continuation.resume(returning: copy)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
