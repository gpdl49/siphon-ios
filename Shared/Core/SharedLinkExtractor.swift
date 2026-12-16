import Foundation
import UniformTypeIdentifiers

/// Finds a web link in whatever the share sheet hands over.
///
/// Apps disagree on how they share a link: a `URL`, a string under
/// `public.url`, plain text with the link inside, an attributed string, or raw
/// data (UTF-8 or a property list). `NSItemProvider.loadObject(ofClass:
/// URL.self)` only copes with the first, so the extension loads each raw item
/// and runs it through `url(from:)`.
enum SharedLinkExtractor {
    /// Type identifiers worth loading, most specific first.
    static func candidateTypes(_ registered: [String]) -> [String] {
        let preferred = [UTType.url.identifier, UTType.plainText.identifier, UTType.text.identifier]
        let ordered = preferred.filter(registered.contains)
        let others = registered.filter { identifier in
            guard !ordered.contains(identifier), let type = UTType(identifier) else { return false }
            return type.conforms(to: .url) || type.conforms(to: .text)
        }
        return ordered + others
    }

    /// A cleaned web link from one item, or nil. File URLs are ignored.
    static func url(from item: Any?) -> URL? {
        switch item {
        case let url as URL:
            if URLCleaner.isWebURL(url) { return URLCleaner.clean(url) }
            return url.isFileURL ? nil : URLCleaner.prepare(url.absoluteString)
        case let string as String:
            return URLCleaner.prepare(string)
        case let attributed as NSAttributedString:
            return URLCleaner.prepare(attributed.string)
        case let data as Data:
            if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
               let url = url(from: plist) {
                return url
            }
            if let string = String(data: data, encoding: .utf8) { return URLCleaner.prepare(string) }
            return nil
        case let array as [Any]:
            return array.lazy.compactMap { url(from: $0) }.first
        default:
            return nil
        }
    }
}
