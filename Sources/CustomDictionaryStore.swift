import AppKit
import ApplicationServices
import Foundation
import Observation

struct TinyASRContext: Sendable, Equatable {
    /// Highest-priority biasing source (weight 2.0 in TinyASR): user's custom dictionary terms.
    let customTermsTitle: String
    /// Medium-priority biasing source (weight 1.3 in TinyASR): active window/chat/document title.
    let windowTitle: String
    /// Background biasing source (weight 1.0 in TinyASR): active application name.
    let appName: String

    static let empty = TinyASRContext(customTermsTitle: "", windowTitle: "", appName: "")

    var isEmpty: Bool {
        customTermsTitle.isEmpty && windowTitle.isEmpty && appName.isEmpty
    }
}

enum WindowContextHelper {
    /// Reads the title of the focused window of `app` using existing Accessibility permission.
    /// Returns nil silently if Accessibility is unavailable or the window has no title.
    @MainActor
    static func focusedWindowTitle(for app: NSRunningApplication?) -> String? {
        guard let pid = app?.processIdentifier, AXHelpers.isTrusted(prompt: false) else {
            return nil
        }
        let appElement = AXUIElementCreateApplication(pid)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let ref = winRef,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        let windowElement = unsafeDowncast(ref, to: AXUIElement.self)
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(windowElement, kAXTitleAttribute as CFString, &titleRef) == .success,
              let title = titleRef as? String else {
            return nil
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(160))
    }
}

@MainActor
@Observable
final class CustomDictionaryStore {
    private(set) var rawText: String = ""
    private(set) var terms: [String] = []

    let fileURL: URL

    init(baseDirectory: URL? = nil) {
        let dir = baseDirectory ?? {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            return appSupport.appendingPathComponent("PersianFlow", isDirectory: true)
        }()
        self.fileURL = dir.appendingPathComponent("dictionary.txt")
        reload()
    }

    /// Formats user terms for TinyASR's `title` parameter (weight 2.0).
    /// Entries are separated with `" | "` so TinyASR's extractor keeps multi-word phrases on the
    /// same line together without creating accidental bigrams across unrelated lines.
    var formattedContextTitle: String {
        terms.joined(separator: " | ")
    }

    func reload() {
        if let loaded = try? String(contentsOf: fileURL, encoding: .utf8) {
            rawText = loaded
        } else {
            rawText = ""
        }
        terms = Self.parseTerms(from: rawText)
    }

    func save(rawText newText: String) {
        let normalized = newText.replacingOccurrences(of: "\r\n", with: "\n")
        rawText = normalized
        terms = Self.parseTerms(from: normalized)

        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try normalized.write(to: fileURL, atomically: true, encoding: .utf8)
            FlowLog.write("CustomDictionary saved (\(terms.count) terms)")
        } catch {
            FlowLog.write("Warning: failed to save dictionary.txt: \(error.localizedDescription)")
        }
    }

    nonisolated static func parseTerms(from raw: String) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []

        for line in raw.components(separatedBy: .newlines) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty || trimmedLine.hasPrefix("#") {
                continue
            }
            // Allow comma / Persian comma separated entries on one line or one phrase per line
            let parts = trimmedLine.split(whereSeparator: { $0 == "," || $0 == "،" || $0 == ";" })
            for part in parts {
                let term = part.split(whereSeparator: { $0 == " " || $0 == "\t" })
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty else { continue }
                let key = term.lowercased()
                if seen.insert(key).inserted {
                    result.append(term)
                }
            }
        }
        return result
    }
}
