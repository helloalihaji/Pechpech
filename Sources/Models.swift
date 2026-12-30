import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem

enum TriggerKey: String, CaseIterable, Sendable {
    case rightCommand
    case rightOption
    case leftOption
    case rightControl
    case fnGlobe

    var title: String {
        switch self {
        case .rightCommand: "Right Command (⌘)"
        case .rightOption: "Right Option (⌥)"
        case .leftOption: "Left Option (⌥)"
        case .rightControl: "Right Control (⌃)"
        case .fnGlobe: "Fn / Globe (🌐)"
        }
    }

    var shortSymbol: String {
        switch self {
        case .rightCommand: "Right ⌘"
        case .rightOption: "Right ⌥"
        case .leftOption: "Left ⌥"
        case .rightControl: "Right ⌃"
        case .fnGlobe: "Fn"
        }
    }

    var keyCode: UInt16 {
        switch self {
        case .rightCommand: 54
        case .rightOption: 61
        case .leftOption: 58
        case .rightControl: 62
        case .fnGlobe: 63
        }
    }

    var nsModifierFlag: NSEvent.ModifierFlags {
        switch self {
        case .rightCommand: .command
        case .rightOption, .leftOption: .option
        case .rightControl: .control
        case .fnGlobe: .function
        }
    }

    var deviceMask: NSEvent.ModifierFlags.RawValue {
        switch self {
        case .rightCommand: NSEvent.ModifierFlags.RawValue(NX_DEVICERCMDKEYMASK)
        case .rightOption: NSEvent.ModifierFlags.RawValue(NX_DEVICERALTKEYMASK)
        case .leftOption: NSEvent.ModifierFlags.RawValue(NX_DEVICELALTKEYMASK)
        case .rightControl: NSEvent.ModifierFlags.RawValue(NX_DEVICERCTLKEYMASK)
        case .fnGlobe: NSEvent.ModifierFlags.function.rawValue
        }
    }

    var oppositeSideMask: NSEvent.ModifierFlags.RawValue {
        switch self {
        case .rightCommand: NSEvent.ModifierFlags.RawValue(NX_DEVICELCMDKEYMASK)
        case .rightOption: NSEvent.ModifierFlags.RawValue(NX_DEVICELALTKEYMASK)
        case .leftOption: NSEvent.ModifierFlags.RawValue(NX_DEVICERALTKEYMASK)
        case .rightControl: NSEvent.ModifierFlags.RawValue(NX_DEVICELCTLKEYMASK)
        case .fnGlobe: 0
        }
    }

    var disallowedModifiers: NSEvent.ModifierFlags {
        let all: NSEvent.ModifierFlags = [.shift, .option, .command, .control]
        return all.subtracting(nsModifierFlag)
    }

    /// Hold activation delay in milliseconds.
    /// Right Command uses 320ms so CmdFlip's quick tap (<= 300ms) keeps switching keyboard language cleanly.
    var holdActivationDelayMs: UInt64 {
        switch self {
        case .rightCommand: 320
        default: 160
        }
    }

    func isPressed(flags: NSEvent.ModifierFlags) -> Bool {
        let raw = flags.rawValue
        if self == .fnGlobe {
            return flags.contains(.function)
        }
        return (raw & deviceMask) != 0 || (flags.contains(nsModifierFlag) && (raw & oppositeSideMask) == 0)
    }
}

enum TriggerMode: String, CaseIterable, Sendable {
    case holdToTalk
    case singleClickToggle

    var title: String {
        switch self {
        case .holdToTalk: "Hold to Talk (CmdFlip-safe)"
        case .singleClickToggle: "Single-Click Toggle"
        }
    }

    var shortHint: String {
        switch self {
        case .holdToTalk: "Hold"
        case .singleClickToggle: "Tap"
        }
    }
}

enum FlowState: Equatable, Sendable {
    case loadingModel
    case idle
    case recording(handsFree: Bool)
    case transcribing
    case notice(String)
    case error(String)

    var isActiveRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .recording, .transcribing: true
        case .loadingModel, .idle, .notice, .error: false
        }
    }
}

enum ASRModelChoice: String, CaseIterable, Sendable {
    case bilingualEnFa = "en-fa.tzf"
    case persianOnly = "fa.tzf"

    var fileName: String { rawValue }

    var title: String {
        switch self {
        case .bilingualEnFa: "Bilingual Persian + English (en-fa.tzf)"
        case .persianOnly: "Dedicated Persian (fa.tzf)"
        }
    }

    var shortName: String {
        switch self {
        case .bilingualEnFa: "en-fa.tzf (EN+FA)"
        case .persianOnly: "fa.tzf (FA)"
        }
    }
}

@MainActor
final class FlowSettings {
    private let defaults = UserDefaults.standard

    private enum Key {
        static let triggerKey = "pf.triggerKey"
        static let triggerMode = "pf.triggerMode"
        static let doubleTapHandsFree = "pf.doubleTapHandsFree"
        static let restoreClipboard = "pf.restoreClipboard"
        static let showHUD = "pf.showHUD"
        static let playSounds = "pf.playSounds"
        static let liveTyping = "pf.liveTyping"
        static let autoLevelQuietAudio = "pf.autoLevelQuietAudio"
        static let useWindowContext = "pf.useWindowContext"
        static let modelChoice = "pf.modelChoice"
        static let numberStyle = "pf.numberStyle"
        static let language = "pf.language"
    }

    var triggerKey: TriggerKey {
        get {
            guard let raw = defaults.string(forKey: Key.triggerKey),
                  let parsed = TriggerKey(rawValue: raw) else {
                return .rightCommand
            }
            return parsed
        }
        set { defaults.set(newValue.rawValue, forKey: Key.triggerKey) }
    }

    var triggerMode: TriggerMode {
        get {
            guard let raw = defaults.string(forKey: Key.triggerMode),
                  let parsed = TriggerMode(rawValue: raw) else {
                return .holdToTalk
            }
            return parsed
        }
        set { defaults.set(newValue.rawValue, forKey: Key.triggerMode) }
    }

    var doubleTapHandsFree: Bool {
        get { defaults.object(forKey: Key.doubleTapHandsFree) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.doubleTapHandsFree) }
    }

    var restoreClipboard: Bool {
        get { defaults.object(forKey: Key.restoreClipboard) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.restoreClipboard) }
    }

    var showHUD: Bool {
        get { defaults.object(forKey: Key.showHUD) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.showHUD) }
    }

    var playSounds: Bool {
        get { defaults.object(forKey: Key.playSounds) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Key.playSounds) }
    }

    var liveTyping: Bool {
        get { defaults.object(forKey: Key.liveTyping) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.liveTyping) }
    }

    var autoLevelQuietAudio: Bool {
        get { defaults.object(forKey: Key.autoLevelQuietAudio) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.autoLevelQuietAudio) }
    }

    var useWindowContext: Bool {
        get { defaults.object(forKey: Key.useWindowContext) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.useWindowContext) }
    }

    var modelChoice: ASRModelChoice {
        get {
            if let raw = defaults.string(forKey: Key.modelChoice),
               let parsed = ASRModelChoice(rawValue: raw),
               Self.isModelInstalled(parsed) {
                return parsed
            }
            if Self.isModelInstalled(.bilingualEnFa) {
                return .bilingualEnFa
            }
            return .persianOnly
        }
        set { defaults.set(newValue.rawValue, forKey: Key.modelChoice) }
    }

    var numberStyle: NumberDigitStyle {
        get {
            guard let raw = defaults.string(forKey: Key.numberStyle),
                  let parsed = NumberDigitStyle(rawValue: raw) else {
                return .latin
            }
            return parsed
        }
        set { defaults.set(newValue.rawValue, forKey: Key.numberStyle) }
    }

    var language: String {
        get { defaults.string(forKey: Key.language) ?? "fa" }
        set { defaults.set(newValue, forKey: Key.language) }
    }

    static var modelsDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("PersianFlow/models", isDirectory: true)
    }

    static var bundledModelsDirectoryURL: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("models", isDirectory: true)
    }

    private static var modelSearchDirectories: [URL] {
        var dirs = [modelsDirectoryURL]
        if let bundled = bundledModelsDirectoryURL {
            dirs.append(bundled)
        }
        return dirs
    }

    static func isModelInstalled(_ choice: ASRModelChoice) -> Bool {
        modelSearchDirectories.contains {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent(choice.fileName).path)
        }
    }

    static func resolveModelURL(preferred: ASRModelChoice? = nil) -> URL? {
        for dir in modelSearchDirectories {
            if let preferred {
                let candidate = dir.appendingPathComponent(preferred.fileName)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            let fallbackOrder = [
                ASRModelChoice.bilingualEnFa.fileName,
                ASRModelChoice.persianOnly.fileName,
            ]
            for name in fallbackOrder {
                let candidate = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
            if let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil),
               let first = contents.first(where: { $0.pathExtension == "tzf" }) {
                return first
            }
        }
        return nil
    }

    static func resolveVADModelURL() -> URL? {
        for dir in modelSearchDirectories {
            let candidate = dir.appendingPathComponent("silero_vad.onnx")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    static func resolveParagraphModelURL() -> URL? {
        for dir in modelSearchDirectories {
            let candidate = dir.appendingPathComponent("tinypar.tpar")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }
}

enum FlowLog {
    private static let lock = NSLock()
    private static let maxBytes: UInt64 = 1_048_576
    nonisolated(unsafe) static var isEnabled: Bool = true

    static var logURL: URL {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs", isDirectory: true)
        return logs.appendingPathComponent("PersianFlow.log")
    }

    static func write(_ message: String) {
        guard isEnabled else { return }
        lock.lock()
        defer { lock.unlock() }

        let url = logURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64, size > maxBytes {
            let backup = url.appendingPathExtension("old")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.moveItem(at: url, to: backup)
        }

        let formatter = ISO8601DateFormatter()
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }
}
