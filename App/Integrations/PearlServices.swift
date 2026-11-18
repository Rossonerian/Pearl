import AppKit
import Foundation

/// macOS Services provided by Pearl ("Ask Pearl", "Summarize with Pearl").
///
/// The service entries are declared in the NSServices key of the release Info.plist
/// (scripts/build_release.sh). They appear in the Services menu of any app, including
/// Droppy's shelf. Services are only registered for a bundle built by the release script.
final class PearlServicesProvider: NSObject {
    typealias Handler = (String) -> Void

    private static var installed: PearlServicesProvider?

    private let askHandler: Handler
    private let summarizeHandler: Handler

    private static let maxTextCharacters = 4_000
    private static let maxFiles = 20

    private init(ask: @escaping Handler, summarize: @escaping Handler) {
        self.askHandler = ask
        self.summarizeHandler = summarize
        super.init()
    }

    /// Registers the provider as NSApp.servicesProvider. NSApp does not retain it, so it is kept here.
    /// - Parameters:
    ///   - askPearl: receives a HUD text-input prefill containing the selected files or text.
    ///   - summarize: receives a full utterance to run through the normal HUD pipeline.
    static func install(askPearl: @escaping Handler, summarize: @escaping Handler) {
        let provider = PearlServicesProvider(ask: askPearl, summarize: summarize)
        installed = provider
        NSApp.servicesProvider = provider
        NSUpdateDynamicServices()
    }

    // MARK: - NSServices entry points (selector = NSMessage + ":userData:error:")

    @objc func askPearl(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let content = Self.content(from: pboard) else {
            error.pointee = "Ask Pearl needs selected text or files." as NSString
            return
        }
        askHandler(Self.askPrefill(for: content))
    }

    @objc func summarizeWithPearl(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let content = Self.content(from: pboard) else {
            error.pointee = "Summarize with Pearl needs selected text or files." as NSString
            return
        }
        summarizeHandler("Summarize: \(Self.describe(content))")
    }

    // MARK: - Pasteboard parsing

    private enum Content {
        case files([String])
        case text(String)
    }

    private static func content(from pboard: NSPasteboard) -> Content? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pboard.readObjects(forClasses: [NSURL.self], options: options) as? [NSURL] {
            let paths = urls.compactMap { ($0 as URL).isFileURL ? ($0 as URL).path : nil }
            if !paths.isEmpty {
                return .files(Array(paths.prefix(maxFiles)))
            }
        }
        if let text = pboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return .text(String(text.prefix(maxTextCharacters)))
        }
        return nil
    }

    private static func describe(_ content: Content) -> String {
        switch content {
        case .files(let paths):
            return paths.joined(separator: ", ")
        case .text(let text):
            return text
        }
    }

    private static func askPrefill(for content: Content) -> String {
        switch content {
        case .files(let paths):
            return "About these files: \(paths.joined(separator: ", ")). "
        case .text(let text):
            return "About this text: \(text). "
        }
    }
}
