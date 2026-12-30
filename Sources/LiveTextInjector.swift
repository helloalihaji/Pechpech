import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct TextEditDiff: Equatable, Sendable {
    let commonPrefixScalars: Int
    let commonPrefixUTF16: Int
    let deleteScalars: Int
    let deleteUTF16: Int
    let insertText: String

    var isEmpty: Bool {
        deleteScalars == 0 && insertText.isEmpty
    }

    static func compute(from current: String, to target: String) -> TextEditDiff {
        let curScalars = Array(current.unicodeScalars)
        let tgtScalars = Array(target.unicodeScalars)
        let limit = min(curScalars.count, tgtScalars.count)

        var prefixScalars = 0
        var prefixUTF16 = 0
        while prefixScalars < limit && curScalars[prefixScalars] == tgtScalars[prefixScalars] {
            prefixUTF16 += curScalars[prefixScalars].utf16.count
            prefixScalars += 1
        }

        let deleteScalars = curScalars.count - prefixScalars
        let deleteUTF16 = current.utf16.count - prefixUTF16
        let insertText = String(String.UnicodeScalarView(tgtScalars[prefixScalars...]))

        return TextEditDiff(
            commonPrefixScalars: prefixScalars,
            commonPrefixUTF16: prefixUTF16,
            deleteScalars: deleteScalars,
            deleteUTF16: deleteUTF16,
            insertText: insertText
        )
    }
}

/// Sequence-aligned LocalAgreement-2 live transcript tracker (zero backspaces, zero timestamp drift).
///
/// TinyASR re-decodes the entire open sentence (up to 20s / several lines) every 320ms, and word
/// timestamps shift by 80–320ms across re-decodes as new audio arrives. Tracking progress by
/// word-sequence DP alignment (supporting 1:1, 1:2 split, and 2:1 merge on ZWNJ-normalized words)
/// while holding back a 2-word right-context buffer eliminates both timestamp-induced word drops
/// and word duplications, while letting TinyASR finalize nearby words before they are typed.
struct MonotonicLiveTranscript: Sendable {
    static let frontierHoldSeconds: Double = 0.42
    static let holdBackWords: Int = 2
    static let settleCommitSeconds: Double = 1.50

    let numberStyle: NumberDigitStyle

    private(set) var text: String = ""
    private var lockedOpen: [TinyASRWord] = []
    private var prevUnlockedNorms: [String] = []

    init(numberStyle: NumberDigitStyle = .latin) {
        self.numberStyle = numberStyle
    }

    @discardableResult
    mutating func applyPartial(
        open: [TinyASRWord],
        tail: [TinyASRWord],
        audioDuration: Double
    ) -> String? {
        var stableOpen = Self.sanitize(open)
        guard !stableOpen.isEmpty else { return nil }

        // Drop the half-spoken cut-off word at the leading audio edge.
        if let last = stableOpen.last {
            let wordEnd = last.end ?? audioDuration
            let atFrontier = !tail.isEmpty || (audioDuration - wordEnd) < Self.frontierHoldSeconds
            if atFrontier {
                stableOpen.removeLast()
            }
        }
        guard !stableOpen.isEmpty else { return nil }

        // Normalize number spans BEFORE alignment so TinyASR flipping between
        // ["۴", "هزار", "و", "۲۰۵"] and ["۴۲۰۵"] across ticks aligns 1:1 with zero duplication.
        let normalizedOpen = PersianNumberNormalizer.normalizeWords(stableOpen, style: numberStyle)

        let prefixEnd = Self.alignLockedPrefix(locked: lockedOpen, incoming: normalizedOpen)
        let unlocked = Array(normalizedOpen[prefixEnd...])
        guard !unlocked.isEmpty else {
            prevUnlockedNorms = []
            return nil
        }

        // Hold back the last `holdBackWords` words so TinyASR has ~1s of right context to resolve
        // colloquial Persian/English words before locking, unless they have already settled in a pause.
        var lockableLimit = max(0, unlocked.count - Self.holdBackWords)
        while lockableLimit < unlocked.count {
            let wEnd = unlocked[lockableLimit].end ?? audioDuration
            if (audioDuration - wEnd) >= Self.settleCommitSeconds {
                lockableLimit += 1
            } else {
                break
            }
        }

        let curNorms = unlocked.map { Self.normalize($0.text) }

        // LocalAgreement-2: lock leading words whose normalized form matched the previous decode.
        var lockCount = 0
        let agreeLimit = min(lockableLimit, prevUnlockedNorms.count)
        while lockCount < agreeLimit {
            if !curNorms[lockCount].isEmpty && curNorms[lockCount] == prevUnlockedNorms[lockCount] {
                lockCount += 1
            } else {
                break
            }
        }

        // Stall-prevention / pause flush: words settled >= 1.5s behind live audio lock automatically
        // even if a word alternated spelling on the previous tick.
        while lockCount < lockableLimit {
            let wEnd = unlocked[lockCount].end ?? audioDuration
            if (audioDuration - wEnd) >= Self.settleCommitSeconds {
                lockCount += 1
            } else {
                break
            }
        }

        // Never split an in-progress Persian number phrase ("۴ هزار و ۲۰۵" or "۴۲ دوصفر") across a lock boundary.
        if numberStyle != .off && lockCount > 0 {
            lockCount = Self.adjustForNumberBoundary(
                lockCount: lockCount,
                unlocked: unlocked,
                audioDuration: audioDuration
            )
        }

        guard lockCount > 0 else {
            prevUnlockedNorms = curNorms
            return nil
        }

        let batch = Array(unlocked.prefix(lockCount))
        lockedOpen.append(contentsOf: batch)
        appendDisplay(normalizedWords: batch)
        prevUnlockedNorms = Array(curNorms.dropFirst(lockCount))
        return text
    }

    @discardableResult
    mutating func applyCommit(words rawWords: [TinyASRWord]) -> String? {
        defer { prevUnlockedNorms = [] }
        let sanitized = Self.sanitize(rawWords)
        guard !sanitized.isEmpty else { return nil }
        let words = PersianNumberNormalizer.normalizeWords(sanitized, style: numberStyle)

        let before = text

        if lockedOpen.isEmpty {
            appendDisplay(normalizedWords: words)
            return text != before ? text : nil
        }

        // Case 1: Mid-stream forced cut — TinyASR froze a prefix sentence while later words are already locked.
        if words.count < lockedOpen.count {
            let lockedPrefixEnd = Self.alignLockedPrefix(locked: words, incoming: lockedOpen)
            if lockedPrefixEnd > 0 && lockedPrefixEnd < lockedOpen.count {
                lockedOpen.removeFirst(lockedPrefixEnd)
                return nil
            }
        }

        // Case 2: Standard sentence end / finish — align locked prefix and append remaining finalized words.
        let prefixEnd = Self.alignLockedPrefix(locked: lockedOpen, incoming: words)
        if prefixEnd < words.count {
            appendDisplay(normalizedWords: Array(words[prefixEnd...]))
        } else if let lastCommitted = words.last, let lastLocked = lockedOpen.last,
                  let punct = Self.newTrailingPunctuation(from: lastCommitted.text, existing: lastLocked.text),
                  !text.isEmpty, !text.hasSuffix(punct) {
            text.append(punct)
        }

        lockedOpen.removeAll()
        return text != before ? text : nil
    }

    private mutating func appendDisplay(normalizedWords: [TinyASRWord]) {
        let piece = Self.joinWords(normalizedWords)
        guard !piece.isEmpty else { return }
        if !text.isEmpty && normalizedWords.first?.join != true {
            text.append(" ")
        }
        text.append(piece)
    }

    /// Steps `lockCount` back before any trailing incomplete Persian number phrase so phrases like
    /// "۴ هزار و ۲۰۵" or "۴۲ دوصفر" are always locked and normalized together in one atomic forward append.
    private static func adjustForNumberBoundary(
        lockCount: Int,
        unlocked: [TinyASRWord],
        audioDuration: Double
    ) -> Int {
        guard lockCount > 0, lockCount <= unlocked.count else { return lockCount }
        let lastWord = unlocked[lockCount - 1]
        let lastEndsWithPunct = lastWord.text.last.map { "،.؟?!:؛".contains($0) } ?? false
        if lastEndsWithPunct { return lockCount }

        let lastIsNumPart = PersianNumberNormalizer.isNumberContinuationToken(lastWord.text)
        guard lastIsNumPart else { return lockCount }

        // Check whether the word right after the boundary could continue the number, OR we're at the live tail
        // and the last token hasn't settled in silence yet.
        let continuesAfter: Bool
        if lockCount < unlocked.count {
            continuesAfter = PersianNumberNormalizer.isNumberContinuationToken(unlocked[lockCount].text)
        } else {
            let wEnd = lastWord.end ?? audioDuration
            continuesAfter = (audioDuration - wEnd) < Self.settleCommitSeconds
        }
        guard continuesAfter else { return lockCount }

        // Step back to just before the start of this contiguous number phrase.
        var cut = lockCount - 1
        while cut > 0 {
            let prevText = unlocked[cut - 1].text
            let prevEndsPunct = prevText.last.map { "،.؟?!:؛".contains($0) } ?? false
            if prevEndsPunct || !PersianNumberNormalizer.isNumberContinuationToken(prevText) {
                break
            }
            cut -= 1
        }
        // Only hold back if the phrase actually contains a number value token (don't hold back bare "و").
        if (cut..<lockCount).contains(where: { PersianNumberNormalizer.isNumberValueToken(unlocked[$0].text) }) {
            return cut
        }
        return lockCount
    }

    /// Finds the index `j` in `incoming` (`0...incoming.count`) immediately after the prefix that best
    /// aligns to `locked`, using word-level DP (1:1 substitution, 1:2 split, 2:1 merge, skip/insert)
    /// on normalized ZWNJ-insensitive forms with zero dependency on word timestamps.
    static func alignLockedPrefix(locked: [TinyASRWord], incoming: [TinyASRWord]) -> Int {
        let n = locked.count
        let m = incoming.count
        if n == 0 || m == 0 { return 0 }

        let a = locked.map { normalize($0.text) }
        let b = incoming.map { normalize($0.text) }

        let inf = 1_000_000.0
        var dp = Array(repeating: Array(repeating: inf, count: m + 1), count: n + 1)
        dp[0][0] = 0.0
        for i in 1...n { dp[i][0] = Double(i) * 1.1 }
        for j in 1...m { dp[0][j] = Double(j) * 1.1 }

        for i in 1...n {
            for j in 1...m {
                var best = dp[i - 1][j - 1] + wordDistance(a[i - 1], b[j - 1])
                best = min(best, dp[i - 1][j] + 1.05)
                best = min(best, dp[i][j - 1] + 1.05)
                if j >= 2 {
                    let mergedB = b[j - 2] + b[j - 1]
                    best = min(best, dp[i - 1][j - 2] + wordDistance(a[i - 1], mergedB) + 0.15)
                }
                if i >= 2 {
                    let mergedA = a[i - 2] + a[i - 1]
                    best = min(best, dp[i - 2][j - 1] + wordDistance(mergedA, b[j - 1]) + 0.15)
                }
                dp[i][j] = best
            }
        }

        var bestJ = min(n, m)
        var bestCost = inf
        for j in 0...m {
            var cost = dp[n][j]
            if j > 0 && !a[n - 1].isEmpty && a[n - 1] == b[j - 1] {
                cost -= 0.05
            }
            if cost < bestCost - 1e-6 || (abs(cost - bestCost) <= 1e-6 && abs(j - n) < abs(bestJ - n)) {
                bestCost = cost
                bestJ = j
            }
        }
        return bestJ
    }

    private static func wordDistance(_ x: String, _ y: String) -> Double {
        if x == y { return 0.0 }
        if x.isEmpty || y.isEmpty { return 1.0 }
        let xs = Array(x)
        let ys = Array(y)
        let nx = xs.count
        let ny = ys.count
        var prev = Array(0...ny)
        var cur = Array(repeating: 0, count: ny + 1)
        for i in 1...nx {
            cur[0] = i
            for j in 1...ny {
                let sub = xs[i - 1] == ys[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + sub)
            }
            swap(&prev, &cur)
        }
        return Double(prev[ny]) / Double(max(nx, ny))
    }

    private static func sanitize(_ raw: [TinyASRWord]) -> [TinyASRWord] {
        var out: [TinyASRWord] = []
        out.reserveCapacity(raw.count)
        for word in raw {
            if word.text == "\n" || word.text == "\n\n" || word.text.isEmpty { continue }
            var piece = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if piece.hasSuffix("...") {
                piece = String(piece.dropLast(3))
            }
            guard !piece.isEmpty else { continue }
            out.append(TinyASRWord(text: piece, start: word.start, end: word.end, join: word.join))
        }
        return out
    }

    private static func joinWords(_ words: [TinyASRWord]) -> String {
        var out = ""
        for word in words {
            if !out.isEmpty && word.join != true {
                out.append(" ")
            }
            out.append(word.text)
        }
        return out
    }

    static func normalize(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.lowercased().unicodeScalars {
            if scalar == "\u{200C}" { continue } // ignore ZWNJ differences when matching locked words
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func newTrailingPunctuation(from candidate: String, existing: String) -> String? {
        let sentenceEnds: Set<Character> = [".", "؟", "?", "!", "…"]
        guard let last = candidate.last, sentenceEnds.contains(last) else { return nil }
        if let existingLast = existing.last, sentenceEnds.contains(existingLast) {
            return nil
        }
        return String(last)
    }
}

enum LiveFinalizeOutcome: Equatable, Sendable {
    case liveCompleted
    case fallbackToPaste
    case copiedOnly(reason: String)
}

@MainActor
final class LiveTextInjector {
    /// Magic user-data tag stamped on every synthetic CGEvent so HotkeyMonitor ignores our own keystrokes.
    static let syntheticEventTag: Int64 = 0x5046_4C56 // "PFLV"

    private enum Mode {
        case idle
        case accessibility(element: AXUIElement, anchorUTF16: Int, verified: Bool)
        case cgEvent
        case disabled(reason: String)
    }

    private var mode: Mode = .idle
    private var sessionID: UUID?
    private var targetPID: pid_t?
    private(set) var insertedText: String = ""
    private var pendingTargetText: String?
    private var drainTask: Task<Void, Never>?
    private var isCancelled = false

    var hasInjectedAnything: Bool { !insertedText.isEmpty }

    func beginSession(sessionID: UUID, targetApp: NSRunningApplication?) {
        drainTask?.cancel()
        drainTask = nil
        pendingTargetText = nil
        insertedText = ""
        isCancelled = false
        self.sessionID = sessionID
        targetPID = targetApp?.processIdentifier

        if AXHelpers.isSecureEventInputEnabled() {
            mode = .disabled(reason: "Secure Input active")
            FlowLog.write("LiveTextInjector: disabled (Secure Input active)")
            return
        }
        guard AXHelpers.isTrusted(prompt: false) else {
            mode = .disabled(reason: "Accessibility not trusted")
            return
        }
        guard let pid = targetPID else {
            mode = .disabled(reason: "No target app")
            return
        }

        if let (element, anchor) = probeNativeAXTextInput(expectedPID: pid) {
            mode = .accessibility(element: element, anchorUTF16: anchor, verified: false)
            FlowLog.write("LiveTextInjector: started in native AX mode (anchor=\(anchor))")
        } else if targetApp?.bundleIdentifier == "com.apple.finder" {
            mode = .disabled(reason: "No text input focused")
            FlowLog.write("LiveTextInjector: skipped live CGEvent in Finder without focused text field")
        } else {
            mode = .cgEvent
            FlowLog.write("LiveTextInjector: started in CGEvent mode (pid=\(pid))")
        }
    }

    func enqueueUpdate(_ text: String, sessionID: UUID) {
        guard self.sessionID == sessionID, !isCancelled else { return }
        if case .idle = mode { return }
        if case .disabled = mode { return }
        pendingTargetText = text
        if drainTask == nil {
            drainTask = Task { @MainActor [weak self] in
                await self?.runDrainLoop(for: sessionID)
            }
        }
    }

    func finalize(
        sessionID: UUID,
        finalText: String,
        vaultText: String,
        paragraphText: String?
    ) async -> LiveFinalizeOutcome {
        guard self.sessionID == sessionID else {
            return .copiedOnly(reason: "Session replaced · Full transcript copied")
        }
        pendingTargetText = nil
        if let existing = drainTask {
            await existing.value
        }
        guard self.sessionID == sessionID else {
            return .copiedOnly(reason: "Session replaced · Full transcript copied")
        }

        switch mode {
        case .accessibility:
            let preferred = paragraphText ?? (vaultText.isEmpty ? finalText : vaultText)
            await applyTarget(preferred)
            switch mode {
            case .accessibility where insertedText == preferred:
                resetState()
                return .liveCompleted
            case .cgEvent where insertedText == Self.sanitizeForCGEvent(preferred):
                resetState()
                return .liveCompleted
            default:
                break
            }
        case .cgEvent:
            let sanitized = Self.sanitizeForCGEvent(finalText)
            await applyTarget(sanitized)
            if case .cgEvent = mode, insertedText == sanitized {
                resetState()
                return .liveCompleted
            }
        case .disabled, .idle:
            break
        }

        let injectedBefore = hasInjectedAnything
        let reason: String
        if case .disabled(let r) = mode {
            reason = r
        } else {
            reason = "Input focus changed"
        }
        resetState()

        if !injectedBefore {
            return .fallbackToPaste
        }
        return .copiedOnly(reason: "\(reason) · Full transcript copied")
    }

    func cancelAndClear(sessionID: UUID) async {
        guard self.sessionID == sessionID else { return }
        isCancelled = true
        pendingTargetText = nil
        if let existing = drainTask {
            await existing.value
        }
        guard self.sessionID == sessionID else { return }

        if hasInjectedAnything, isTargetStillFocused() {
            isCancelled = false
            await applyTarget("")
        }
        if self.sessionID == sessionID {
            resetState()
        }
    }

    func resetState() {
        drainTask?.cancel()
        drainTask = nil
        pendingTargetText = nil
        insertedText = ""
        sessionID = nil
        targetPID = nil
        mode = .idle
        isCancelled = false
    }

    private func runDrainLoop(for activeSessionID: UUID) async {
        defer {
            if self.sessionID == activeSessionID {
                drainTask = nil
            }
        }
        while self.sessionID == activeSessionID, !isCancelled, let next = pendingTargetText {
            pendingTargetText = nil
            await applyTarget(next)
        }
    }

    private func isTargetStillFocused() -> Bool {
        guard let pid = targetPID else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    private func applyTarget(_ rawTarget: String) async {
        guard !isCancelled else { return }
        if AXHelpers.isSecureEventInputEnabled() {
            mode = .disabled(reason: "Secure Input active")
            return
        }
        guard isTargetStillFocused() else {
            mode = .disabled(reason: "Focus changed")
            return
        }

        switch mode {
        case .idle, .disabled:
            return
        case .accessibility(let element, let anchor, let verified):
            if applyViaAX(element: element, anchor: anchor, verified: verified, target: rawTarget) {
                return
            }
            if case .cgEvent = mode {
                await applyViaCGEvent(rawTarget)
            }
        case .cgEvent:
            await applyViaCGEvent(rawTarget)
        }
    }

    private func applyViaAX(element: AXUIElement, anchor: Int, verified: Bool, target: String) -> Bool {
        let diff = TextEditDiff.compute(from: insertedText, to: target)
        if diff.isEmpty { return true }

        let valueBefore = readAXString(element, kAXValueAttribute)

        // If we already inserted text via AX, confirm the slice wasn't manually edited before replacing it.
        if !insertedText.isEmpty, let valueBefore {
            let expectedSlice = utf16Slice(of: valueBefore, location: anchor, length: insertedText.utf16.count)
            if expectedSlice != insertedText {
                mode = .disabled(reason: "Field edited externally")
                return true
            }
        }

        // Before attempting an unverified AX write, require a readable AXValue baseline so we can prove
        // whether the write mutated the field (prevents double-typing on async web/Electron views).
        if !verified, valueBefore == nil {
            FlowLog.write("LiveTextInjector: AXValue unreadable before first write; switching to CGEvent mode")
            mode = .cgEvent
            return false
        }

        var replaceRange = CFRange(location: anchor + diff.commonPrefixUTF16, length: diff.deleteUTF16)
        guard let axRange = AXValueCreate(.cfRange, &replaceRange) else {
            fallbackOrDisableAX(verified: verified, fieldUntouched: true)
            return false
        }

        let rangeErr = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, axRange)
        let textErr = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, diff.insertText as CFTypeRef)
        guard rangeErr == .success, textErr == .success else {
            let untouched = (valueBefore != nil && readAXString(element, kAXValueAttribute) == valueBefore)
            fallbackOrDisableAX(verified: verified, fieldUntouched: untouched)
            return false
        }

        if !verified {
            let valueAfter = readAXString(element, kAXValueAttribute)
            let valueMatches = valueAfter.flatMap {
                utf16Slice(of: $0, location: anchor, length: target.utf16.count)
            } == target

            if valueMatches {
                mode = .accessibility(element: element, anchorUTF16: anchor, verified: true)
            } else if valueAfter == valueBefore {
                // Confirmed 0 bytes changed in the field -> safe to fall back to CGEvent without double-typing.
                FlowLog.write("LiveTextInjector: AX write was a no-op; falling back to CGEvent mode")
                mode = .cgEvent
                return false
            } else {
                // The field DID mutate (e.g. async web editor or custom offset). NEVER re-type via CGEvent!
                FlowLog.write("LiveTextInjector: AX mutated field asynchronously; skipping CGEvent fallback to prevent duplication")
                insertedText = target
                mode = .disabled(reason: "AX editor mismatch")
                return true
            }
        }

        insertedText = target
        return true
    }

    private func fallbackOrDisableAX(verified: Bool, fieldUntouched: Bool) {
        if !verified && insertedText.isEmpty && fieldUntouched {
            FlowLog.write("LiveTextInjector: AX write unsupported; falling back to CGEvent mode")
            mode = .cgEvent
        } else {
            mode = .disabled(reason: "AX edit interrupted")
        }
    }

    private func applyViaCGEvent(_ rawTarget: String) async {
        let target = Self.sanitizeForCGEvent(rawTarget)
        let diff = TextEditDiff.compute(from: insertedText, to: target)
        if diff.isEmpty { return }

        guard let eventSource = CGEventSource(stateID: .privateState) else { return }
        var scalars = Array(insertedText.unicodeScalars)

        if diff.deleteScalars > 0 {
            let safeDelete = min(diff.deleteScalars, scalars.count)
            for _ in 0..<safeDelete {
                guard !isCancelled, isTargetStillFocused() else {
                    insertedText = String(String.UnicodeScalarView(scalars))
                    if !isCancelled { mode = .disabled(reason: "Focus changed") }
                    return
                }
                Self.postBackspace(source: eventSource)
                scalars.removeLast()
                insertedText = String(String.UnicodeScalarView(scalars))
                try? await Task.sleep(for: .microseconds(1800))
            }
        }

        for scalar in diff.insertText.unicodeScalars {
            guard !isCancelled, isTargetStillFocused() else {
                insertedText = String(String.UnicodeScalarView(scalars))
                if !isCancelled { mode = .disabled(reason: "Focus changed") }
                return
            }
            Self.postUnicodeScalar(scalar, source: eventSource)
            scalars.append(scalar)
            insertedText = String(String.UnicodeScalarView(scalars))
            try? await Task.sleep(for: .microseconds(1400))
        }
    }

    static func sanitizeForCGEvent(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " ")
    }

    private static func postBackspace(source: CGEventSource) {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false) else {
            return
        }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }

    private static func postUnicodeScalar(_ scalar: UnicodeScalar, source: CGEventSource) {
        let utf16 = Array(String(scalar).utf16)
        guard !utf16.isEmpty,
              let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            return
        }
        down.flags = []
        up.flags = []
        down.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        up.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
    }

    // MARK: - AX Helpers

    private func probeNativeAXTextInput(expectedPID: pid_t) -> (AXUIElement, Int)? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let ref = focusedRef,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        let element = unsafeDowncast(ref, to: AXUIElement.self)

        var elementPID: pid_t = 0
        guard AXUIElementGetPid(element, &elementPID) == .success, elementPID == expectedPID else {
            return nil
        }

        guard let role = readAXString(element, kAXRoleAttribute),
              ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"].contains(role) else {
            return nil
        }

        // Skip Chromium/WebKit/Electron/Tauri DOM elements (including elements nested inside an AXWebArea)
        // so web editors always receive real keyboard input events via CGEvent instead of async AX writes.
        if isInsideWebAreaOrDOM(element) {
            return nil
        }

        var rangeSettable: DarwinBoolean = false
        var textSettable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &rangeSettable) == .success,
              rangeSettable.boolValue,
              AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &textSettable) == .success,
              textSettable.boolValue else {
            return nil
        }

        guard let value = readAXString(element, kAXValueAttribute),
              let range = readAXRange(element),
              range.location >= 0,
              range.location <= value.utf16.count else {
            return nil
        }

        // If the user has existing selected text before dictating, use CGEvent (which naturally replaces selection on first insert).
        if range.length > 0 {
            return nil
        }

        return (element, range.location)
    }

    private func isInsideWebAreaOrDOM(_ startElement: AXUIElement) -> Bool {
        var current: AXUIElement? = startElement
        for _ in 0..<16 {
            guard let el = current else { break }
            if let role = readAXString(el, kAXRoleAttribute), role == "AXWebArea" {
                return true
            }
            var attrNamesRef: CFArray?
            if AXUIElementCopyAttributeNames(el, &attrNamesRef) == .success,
               let attrNames = attrNamesRef as? [String],
               attrNames.contains(where: { $0.hasPrefix("AXDOM") }) {
                return true
            }
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parentRef) == .success,
                  let pRef = parentRef,
                  CFGetTypeID(pRef) == AXUIElementGetTypeID() else {
                break
            }
            current = unsafeDowncast(pRef, to: AXUIElement.self)
        }
        return false
    }

    private func readAXString(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? String
    }

    private func readAXRange(_ element: AXUIElement) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &ref) == .success,
              let val = ref,
              CFGetTypeID(val) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeDowncast(val, to: AXValue.self)
        guard AXValueGetType(axVal) == .cfRange else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axVal, .cfRange, &range) else { return nil }
        return range
    }

    private func utf16Slice(of string: String, location: Int, length: Int) -> String? {
        guard location >= 0, length >= 0 else { return nil }
        let utf16 = string.utf16
        guard location + length <= utf16.count else { return nil }
        let start = utf16.index(utf16.startIndex, offsetBy: location)
        let end = utf16.index(start, offsetBy: length)
        return String(utf16[start..<end])
    }
}
