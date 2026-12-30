import Foundation

enum NumberDigitStyle: String, CaseIterable, Sendable {
    case latin
    case persian
    case off

    var title: String {
        switch self {
        case .latin: "English Digits (4205)"
        case .persian: "Persian Digits (۴۲۰۵)"
        case .off: "Off (Raw Words)"
        }
    }
}

/// Offline Persian Inverse Text Normalization (ITN) for spoken numbers.
///
/// Converts spoken/semi-numeric Persian number expressions emitted by TinyASR into clean digits:
/// - Compound numbers: "۴ هزار و ۲۰۵" / "چهار هزار و دویست و پنج" -> "4205"
/// - Large scales & halves: "۲ میلیون و ۵۰۰ هزار" / "۲ و نیم میلیون" -> "2500000", "سه و نیم" -> "3.5"
/// - Decimals: "دو ممیز پنج" / "۳ ممیز ۱۴" -> "2.5" / "3.14"
/// - Dictated codes & repeated zeros: "۴۲ دوصفر" / "۴۲ دو تا صفر" / "۴۲ دبل صفر" -> "4200"
/// - Phone / digit sequences: "صفر نهصد و دوازده سیصد و چهل و پنج" -> "0912345"
/// - Preserves ordinary Persian prose ("یه ذره", "دو تا وی‌پی‌ان", "یک اپ", "ساعت ۴ و ۲۰").
enum PersianNumberNormalizer {
    private static let units: [String: Int64] = [
        "صفر": 0, "یک": 1, "دو": 2, "سه": 3, "چهار": 4, "چار": 4,
        "پنج": 5, "شش": 6, "شیش": 6, "هفت": 7, "هشت": 8, "نه": 9,
    ]
    private static let teens: [String: Int64] = [
        "ده": 10, "یازده": 11, "دوازده": 12, "سیزده": 13, "چهارده": 14, "چارده": 14,
        "پانزده": 15, "پونزده": 15, "شانزده": 16, "شونزده": 16,
        "هفده": 17, "هیفده": 17, "هوده": 17, "هجده": 18, "هیجده": 18, "هژده": 18, "نوزده": 19,
    ]
    private static let tens: [String: Int64] = [
        "بیست": 20, "سی": 30, "چهل": 40, "چل": 40, "پنجاه": 50,
        "شصت": 60, "هفتاد": 70, "هشتاد": 80, "نود": 90,
    ]
    private static let hundreds: [String: Int64] = [
        "صد": 100, "یکصد": 100, "دویست": 200, "دیویست": 200, "سیصد": 300,
        "چهارصد": 400, "چارصد": 400, "پانصد": 500, "پونصد": 500,
        "ششصد": 600, "شیشصد": 600, "هفتصد": 700, "هفصد": 700,
        "هشتصد": 800, "هشصد": 800, "نهصد": 900, "نوصد": 900,
    ]
    private static let scales: [String: Int64] = [
        "هزار": 1_000,
        "میلیون": 1_000_000, "ملیون": 1_000_000,
        "میلیارد": 1_000_000_000, "ملیارد": 1_000_000_000,
        "تریلیون": 1_000_000_000_000,
    ]
    private static let repeatMultipliers: [String: Int] = [
        "دو": 2, "سه": 3, "چهار": 4, "چار": 4, "پنج": 5, "شش": 6, "شیش": 6,
    ]

    private struct Token {
        let raw: String
        let leadPunct: String
        let core: String
        let norm: String
        let trailPunct: String
    }

    private struct ParsedGroup {
        let endIndex: Int
        let text: String           // ASCII digits (may include leading zeros or decimal point)
        let numericValue: Int64?   // exact integer value when not decimal/repeat
        let isDigitRepeat: Bool
        let isPureZero: Bool
        let hasLeadingZero: Bool
        let isSmallStandaloneWord: Bool // bare "یک".."نه" or "یه" (don't convert alone in prose)
        let isBareScale: Bool           // bare "هزار"/"میلیون" without multiplier
        let hadScale: Bool
        let isSingleDigitWord: Bool     // single spoken word 0..9
        let tokenCount: Int
    }

    static func normalize(_ text: String, style: NumberDigitStyle) -> String {
        guard style != .off, !text.isEmpty else { return text }
        let paragraphs = text.components(separatedBy: "\n\n")
        return paragraphs.map { para in
            para.components(separatedBy: "\n")
                .map { normalizeLine($0, style: style) }
                .joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// Normalizes a sequence of TinyASR words in place, collapsing multi-word Persian numbers
    /// (e.g. ["۴", "هزار", "و", "۲۰۵"] -> ["4205"]) into single timed `TinyASRWord` entries.
    /// Aligning live partial/commit streams on normalized words guarantees that TinyASR flipping
    /// between "۴ هزار و ۲۰۵" and "۴۲۰۵" across re-decodes never duplicates the number.
    static func normalizeWords(_ words: [TinyASRWord], style: NumberDigitStyle) -> [TinyASRWord] {
        guard style != .off, !words.isEmpty else { return words }
        let tokens = words.map { makeToken($0.text) }
        var out: [TinyASRWord] = []
        out.reserveCapacity(words.count)

        var i = 0
        while i < tokens.count {
            let (rendered, nextIdx) = consumeNormalizedSpan(tokens: tokens, at: i, style: style)
            let firstW = words[i]
            let lastW = words[nextIdx - 1]
            out.append(TinyASRWord(text: rendered, start: firstW.start, end: lastW.end, join: firstW.join))
            i = nextIdx
        }
        return out
    }

    /// Returns true if a token can be part of an ongoing Persian number phrase (used by live typing
    /// to avoid locking the first half of "۴ هزار و ۲۰۵" or "۴۲ دوصفر" before it completes).
    static func isNumberContinuationToken(_ rawWord: String) -> Bool {
        let tok = makeToken(rawWord)
        let n = tok.norm
        if n.isEmpty { return false }
        if isPureASCIIInteger(n) || isPureASCIIDecimal(n) { return true }
        if n == "و" || n == "تا" || n == "نیم" || n == "ممیز" || n == "نقطه" || n == "دبل" || n == "دابل" || n == "یه" {
            return true
        }
        if units[n] != nil || teens[n] != nil || tens[n] != nil || hundreds[n] != nil || scales[n] != nil {
            return true
        }
        if parseJoinedRepeatZero(n) != nil || parseJoinedScaleWord(n) != nil {
            return true
        }
        return false
    }

    /// Returns true if a token can start a multi-word number expression (used to step back lock boundaries).
    static func isNumberValueToken(_ rawWord: String) -> Bool {
        let tok = makeToken(rawWord)
        let n = tok.norm
        if n.isEmpty { return false }
        if isPureASCIIInteger(n) || isPureASCIIDecimal(n) { return true }
        if n == "یه" || n == "نیم" || n == "دبل" || n == "دابل" { return true }
        if units[n] != nil || teens[n] != nil || tens[n] != nil || hundreds[n] != nil || scales[n] != nil {
            return true
        }
        if parseJoinedRepeatZero(n) != nil || parseJoinedScaleWord(n) != nil {
            return true
        }
        return false
    }

    private static func normalizeLine(_ line: String, style: NumberDigitStyle) -> String {
        let rawWords = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard !rawWords.isEmpty else { return line }
        let tokens = rawWords.map(makeToken)

        var output: [String] = []
        output.reserveCapacity(tokens.count)

        var i = 0
        while i < tokens.count {
            let (rendered, nextIdx) = consumeNormalizedSpan(tokens: tokens, at: i, style: style)
            output.append(rendered)
            i = nextIdx
        }

        return output.joined(separator: " ")
    }

    private static func consumeNormalizedSpan(
        tokens: [Token],
        at i: Int,
        style: NumberDigitStyle
    ) -> (text: String, nextIndex: Int) {
        if tokens[i].raw.isEmpty {
            return ("", i + 1)
        }

        guard let first = parseGroup(tokens, at: i) else {
            return (tokens[i].raw, i + 1)
        }

        // Collect adjacent dictated code/phone/repeat-zero groups (only across unpunctuated boundaries).
        var groups = [first]
        var cursor = first.endIndex
        while cursor < tokens.count,
              tokens[cursor - 1].trailPunct.isEmpty,
              tokens[cursor].leadPunct.isEmpty,
              let next = parseGroup(tokens, at: cursor),
              shouldConcatenate(groups: groups, next: next) {
            groups.append(next)
            cursor = next.endIndex
        }

        // If we collected multiple single-digit tokens without any zero/repeat anchor
        // (e.g. "یک دو سه" or "دو سه"), require >= 4 digits before concatenating so idioms stay intact.
        if groups.count > 1,
           groups.allSatisfy({ $0.isSingleDigitWord && !$0.isPureZero && !$0.isDigitRepeat }),
           groups.count < 4 {
            if first.isSmallStandaloneWord {
                return (tokens[i].raw, first.endIndex)
            }
            let formatted = formatDigits(first.text, style: style)
            return (tokens[i].leadPunct + formatted + tokens[i].trailPunct, first.endIndex)
        }

        // Single standalone small word ("یک", "یه", "دو", ...) or bare scale ("هزار", "میلیون") stays prose.
        if groups.count == 1 && (first.isSmallStandaloneWord || first.isBareScale) {
            return (tokens[i].raw, i + 1)
        }

        let lead = tokens[i].leadPunct
        let trail = tokens[cursor - 1].trailPunct
        let combinedASCII = groups.map(\.text).joined()
        let formatted = formatDigits(combinedASCII, style: style)
        return (lead + formatted + trail, cursor)
    }

    private static func shouldConcatenate(groups: [ParsedGroup], next: ParsedGroup) -> Bool {
        guard let first = groups.first, let last = groups.last else { return false }
        // Don't merge into a bare prose "یه" or bare scale ("هزار").
        if first.isBareScale || next.isBareScale { return false }
        if first.tokenCount == 1 && first.isSmallStandaloneWord && first.numericValue == 1 && first.text == "1" {
            // Allow "یک صفر ..." or "یک دو سه چهار" (>= 4 digits filtered later), skip "یه ..."
            if !next.isDigitRepeat && !next.isPureZero && !next.isSingleDigitWord {
                return false
            }
        }
        // Rule A: Explicit repeat-digit ("۴۲ دوصفر", "۴۲ دو تا صفر", "۴۲ دبل ۵", "چهل و دو دوصفر")
        if next.isDigitRepeat { return true }
        // Rule B: Bare zero appended to a number ("۴۲ صفر", "۴۲ صفر صفر")
        if next.isPureZero && !first.hadScale { return true }
        // Rule C: Phone / code starting with leading zero ("صفر نهصد و دوازده سیصد و چهل و پنج...")
        if first.hasLeadingZero && !next.hadScale && next.numericValue != nil { return true }
        // Rule D: Dictated digit sequence ("۴ ۲ ۰ ۵", "چهار دو صفر صفر", "۴۲ ۰۵")
        let lastSmall = (last.numericValue ?? 9999) < 100 && !last.hadScale
        let nextSmall = (next.numericValue ?? 9999) < 1000 && !next.hadScale
        if lastSmall && nextSmall && (next.hasLeadingZero || (last.isSingleDigitWord && next.isSingleDigitWord)) {
            return true
        }
        return false
    }

    private static func parseGroup(_ tokens: [Token], at start: Int) -> ParsedGroup? {
        if let repeatGroup = parseRepeatDigit(tokens, at: start) {
            return repeatGroup
        }
        return parseCardinalOrDecimal(tokens, at: start)
    }

    /// Parses repeat-digit patterns: "دوصفر", "دو صفر", "دو تا صفر", "سه تا ۵", "دبل صفر", "دبل ۵".
    private static func parseRepeatDigit(_ tokens: [Token], at start: Int) -> ParsedGroup? {
        guard start < tokens.count else { return nil }
        let t0 = tokens[start]

        // 1. Joined repeat-zero token: "دوصفر", "دو‌صفر", "سه‌صفر", ...
        if let zeros = parseJoinedRepeatZero(t0.norm) {
            return ParsedGroup(
                endIndex: start + 1,
                text: zeros,
                numericValue: nil,
                isDigitRepeat: true,
                isPureZero: false,
                hasLeadingZero: true,
                isSmallStandaloneWord: false,
                isBareScale: false,
                hadScale: false,
                isSingleDigitWord: false,
                tokenCount: 1
            )
        }

        // 2. "دبل <digit>" / "دابل <digit>" (e.g. "دبل صفر" -> "00", "دبل ۵" -> "55")
        if (t0.norm == "دبل" || t0.norm == "دابل"),
           t0.trailPunct.isEmpty,
           start + 1 < tokens.count,
           tokens[start + 1].leadPunct.isEmpty,
           let d = singleDigitChar(tokens[start + 1].norm) {
            return ParsedGroup(
                endIndex: start + 2,
                text: String(repeating: d, count: 2),
                numericValue: nil,
                isDigitRepeat: true,
                isPureZero: false,
                hasLeadingZero: d == "0",
                isSmallStandaloneWord: false,
                isBareScale: false,
                hadScale: false,
                isSingleDigitWord: false,
                tokenCount: 2
            )
        }

        // 3. "<دو..شش> [تا] <صفر | digit>"
        guard let count = repeatMultipliers[t0.norm], t0.trailPunct.isEmpty else { return nil }
        var idx = start + 1
        var sawTa = false
        if idx < tokens.count,
           tokens[idx].leadPunct.isEmpty,
           tokens[idx].trailPunct.isEmpty,
           tokens[idx].norm == "تا" {
            sawTa = true
            idx += 1
        }
        guard idx < tokens.count, tokens[idx].leadPunct.isEmpty else { return nil }
        let targetNorm = tokens[idx].norm
        // Without "تا", match space-separated "دو صفر" as "00" UNLESS we are inside a single-digit
        // sequence like "چهار دو صفر پنج" (preceded/followed by another single digit).
        let digitChar: Character?
        if targetNorm == "صفر" || targetNorm == "0" {
            if !sawTa {
                let prevIsSingleDigit = start > 0
                    && tokens[start - 1].trailPunct.isEmpty
                    && singleDigitChar(tokens[start - 1].norm) != nil
                let nextIsSingleDigit = tokens[idx].trailPunct.isEmpty
                    && idx + 1 < tokens.count
                    && tokens[idx + 1].leadPunct.isEmpty
                    && singleDigitChar(tokens[idx + 1].norm) != nil
                if prevIsSingleDigit || nextIsSingleDigit {
                    return nil
                }
            }
            digitChar = "0"
        } else if sawTa {
            digitChar = singleDigitChar(targetNorm)
        } else {
            digitChar = nil
        }
        guard let ch = digitChar else { return nil }
        return ParsedGroup(
            endIndex: idx + 1,
            text: String(repeating: ch, count: count),
            numericValue: nil,
            isDigitRepeat: true,
            isPureZero: false,
            hasLeadingZero: ch == "0",
            isSmallStandaloneWord: false,
            isBareScale: false,
            hadScale: false,
            isSingleDigitWord: false,
            tokenCount: (idx + 1) - start
        )
    }

    private static func parseCardinalOrDecimal(_ tokens: [Token], at start: Int) -> ParsedGroup? {
        guard start < tokens.count else { return nil }
        let t0 = tokens[start]

        // 1. "نیم میلیون" / "نیم میلیارد" / "نیم هزار"
        if t0.norm == "نیم",
           t0.trailPunct.isEmpty,
           start + 1 < tokens.count,
           tokens[start + 1].leadPunct.isEmpty,
           let scale = scales[tokens[start + 1].norm] {
            let val = scale / 2
            return ParsedGroup(
                endIndex: start + 2, text: String(val), numericValue: val,
                isDigitRepeat: false, isPureZero: false, hasLeadingZero: false,
                isSmallStandaloneWord: false, isBareScale: false, hadScale: true,
                isSingleDigitWord: false, tokenCount: 2
            )
        }

        // 2. Pure decimal token ("۲.۵" or "2.5"), optionally followed by a scale ("۲.۵ میلیون" -> "2500000")
        if isPureASCIIDecimal(t0.norm) {
            if t0.trailPunct.isEmpty,
               start + 1 < tokens.count,
               tokens[start + 1].leadPunct.isEmpty,
               let scale = scales[tokens[start + 1].norm],
               let dbl = Double(t0.norm) {
                let val = Int64((dbl * Double(scale)).rounded())
                return ParsedGroup(
                    endIndex: start + 2, text: String(val), numericValue: val,
                    isDigitRepeat: false, isPureZero: false, hasLeadingZero: false,
                    isSmallStandaloneWord: false, isBareScale: false, hadScale: true,
                    isSingleDigitWord: false, tokenCount: 2
                )
            }
            return ParsedGroup(
                endIndex: start + 1, text: t0.norm, numericValue: nil,
                isDigitRepeat: false, isPureZero: false, hasLeadingZero: false,
                isSmallStandaloneWord: false, isBareScale: false, hadScale: false,
                isSingleDigitWord: false, tokenCount: 1
            )
        }

        // 3. Cardinal / scaled / half / decimal parser
        var total: Int64 = 0
        var current: Int64 = 0
        var currentRank = 1000
        var lastScale: Int64 = Int64.max
        var hadScale = false
        var sawAny = false
        var idx = start

        // Remember if token 0 was a pure numeric string with leading zero (e.g. "۰۹۱۲") or "یه"
        let firstIsYe = (t0.norm == "یه")
        let firstIsBareScale = (scales[t0.norm] != nil)
        let firstIsSingleDigitWord = (units[t0.norm] != nil)
        let firstIsPureZero = (t0.norm == "صفر" || t0.norm == "0")
        let firstNumericText = isPureASCIIInteger(t0.norm) ? t0.norm : nil

        while idx < tokens.count {
            if idx > start && (!tokens[idx - 1].trailPunct.isEmpty || !tokens[idx].leadPunct.isEmpty) {
                break
            }
            let norm = tokens[idx].norm

            // Handle "یه" ONLY at start when immediately followed by scale/صد/و نیم
            if idx == start && firstIsYe {
                let canUseYe: Bool = {
                    guard tokens[idx].trailPunct.isEmpty, idx + 1 < tokens.count, tokens[idx + 1].leadPunct.isEmpty else { return false }
                    let nxt = tokens[idx + 1].norm
                    if scales[nxt] != nil || nxt == "صد" { return true }
                    if nxt == "و", idx + 2 < tokens.count, tokens[idx + 2].norm == "نیم" { return true }
                    return false
                }()
                guard canUseYe else { return nil }
                current = 1
                currentRank = 1
                sawAny = true
                idx += 1
                continue
            }

            // Conjunction "و" inside a number (must be followed by a strictly smaller place value, scale, or "نیم")
            if norm == "و" && sawAny {
                guard tokens[idx].trailPunct.isEmpty, idx + 1 < tokens.count, tokens[idx + 1].leadPunct.isEmpty else { break }
                let nxt = tokens[idx + 1].norm

                // "و نیم" (+ optional scale like "۲ و نیم میلیون")
                if nxt == "نیم" {
                    let base = total + current
                    if tokens[idx + 1].trailPunct.isEmpty,
                       idx + 2 < tokens.count,
                       tokens[idx + 2].leadPunct.isEmpty,
                       let sc = scales[tokens[idx + 2].norm],
                       sc < lastScale, total == 0 {
                        let scaledVal = current * sc + sc / 2
                        return ParsedGroup(
                            endIndex: idx + 3, text: String(scaledVal), numericValue: scaledVal,
                            isDigitRepeat: false, isPureZero: false, hasLeadingZero: false,
                            isSmallStandaloneWord: false, isBareScale: false, hadScale: true,
                            isSingleDigitWord: false, tokenCount: (idx + 3) - start
                        )
                    }
                    let decText = "\(base).5"
                    return ParsedGroup(
                        endIndex: idx + 2, text: decText, numericValue: nil,
                        isDigitRepeat: false, isPureZero: false, hasLeadingZero: false,
                        isSmallStandaloneWord: false, isBareScale: false, hadScale: hadScale,
                        isSingleDigitWord: false, tokenCount: (idx + 2) - start
                    )
                }

                // Look ahead: can the token(s) after "و" validly add to this number?
                if let peekVal = atomicValue(nxt) {
                    // Check if the peeked value is heading into a smaller scale (e.g. "۲ میلیون و ۵۰۰ هزار")
                    let nextScale: Int64? = {
                        if idx + 2 < tokens.count, tokens[idx + 1].trailPunct.isEmpty, tokens[idx + 2].leadPunct.isEmpty {
                            return scales[tokens[idx + 2].norm]
                        }
                        return nil
                    }()
                    if let ns = nextScale {
                        if ns < lastScale && current == 0 {
                            idx += 1 // consume "و" and let loop parse "<peekVal> <scale>"
                            continue
                        }
                        break
                    }
                    // Otherwise it's a sub-thousand additive part: must be strictly smaller than currentRank & lastScale
                    if peekVal < Int64(currentRank) && peekVal < lastScale {
                        idx += 1 // consume "و"
                        continue
                    }
                    break
                } else if let (_, sc) = parseJoinedScaleWord(nxt), sc < lastScale && current == 0 {
                    idx += 1
                    continue
                } else {
                    break
                }
            }

            // Joined scale word: "دوهزار", "سه‌هزار", "صدهزار", "دومیلیون"
            if let (mult, sc) = parseJoinedScaleWord(norm) {
                guard sc < lastScale, current == 0 else { break }
                total += mult * sc
                lastScale = sc
                currentRank = 1000
                hadScale = true
                sawAny = true
                idx += 1
                continue
            }

            // Scale word: "هزار", "میلیون", "میلیارد", "تریلیون"
            if let sc = scales[norm] {
                guard sc < lastScale else { break }
                let mult = (current > 0) ? current : 1
                total += mult * sc
                current = 0
                lastScale = sc
                currentRank = 1000
                hadScale = true
                sawAny = true
                idx += 1
                continue
            }

            // "چهار صد" -> 4 * 100 (unit 2..9 directly before "صد")
            if norm == "صد" && sawAny && current >= 2 && current <= 9 && currentRank == 1 {
                current *= 100
                currentRank = 100
                idx += 1
                continue
            }

            // Atomic value (digits, units, teens, tens, hundreds, or ZWNJ-joined "بیست‌وپنج")
            if let val = atomicValue(norm) {
                if !sawAny {
                    current = val
                    currentRank = rankAfter(val)
                    sawAny = true
                    idx += 1
                    continue
                }
                // After a scale ("۴ هزار ۲۰۵" without "و", or after "و" which reset current to 0).
                // IMPORTANT: require `hadScale` so leading "صفر"/"۰" (current == 0) never swallows the next number!
                if hadScale && current == 0 && val < lastScale {
                    current = val
                    currentRank = rankAfter(val)
                    idx += 1
                    continue
                }
                // Direct additive after "و" (e.g. "دویست و پنج", "بیست و پنج")
                if tokens[idx - 1].norm == "و" && val < Int64(currentRank) {
                    current += val
                    currentRank = rankAfter(val)
                    idx += 1
                    continue
                }
                break
            }

            break
        }

        guard sawAny else { return nil }

        // Optional decimal separator: "ممیز" or "نقطه" followed by fractional digits/number
        if idx < tokens.count,
           tokens[idx - 1].trailPunct.isEmpty,
           tokens[idx].leadPunct.isEmpty,
           tokens[idx].trailPunct.isEmpty,
           (tokens[idx].norm == "ممیز" || tokens[idx].norm == "نقطه"),
           idx + 1 < tokens.count,
           tokens[idx + 1].leadPunct.isEmpty,
           let frac = parseFraction(tokens, at: idx + 1) {
            let intVal = total + current
            let decText = "\(intVal).\(frac.digits)"
            return ParsedGroup(
                endIndex: frac.endIndex, text: decText, numericValue: nil,
                isDigitRepeat: false, isPureZero: false, hasLeadingZero: false,
                isSmallStandaloneWord: false, isBareScale: false, hadScale: hadScale,
                isSingleDigitWord: false, tokenCount: frac.endIndex - start
            )
        }

        let tokenCount = idx - start
        let finalValue = total + current

        // Preserve leading zeros on single pure-numeric tokens (e.g. "۰۹۱۲" -> "0912", "۰۵" -> "05")
        let outText: String
        let hasLeadingZero: Bool
        if tokenCount == 1, let rawNum = firstNumericText {
            outText = rawNum
            hasLeadingZero = rawNum.hasPrefix("0")
        } else {
            outText = String(finalValue)
            hasLeadingZero = (finalValue == 0)
        }

        let isSmallStandalone = (tokenCount == 1) && (firstIsSingleDigitWord || firstIsYe)
        let isBareScale = (tokenCount == 1) && firstIsBareScale

        return ParsedGroup(
            endIndex: idx,
            text: outText,
            numericValue: finalValue,
            isDigitRepeat: false,
            isPureZero: tokenCount == 1 && firstIsPureZero,
            hasLeadingZero: hasLeadingZero,
            isSmallStandaloneWord: isSmallStandalone,
            isBareScale: isBareScale,
            hadScale: hadScale,
            isSingleDigitWord: tokenCount == 1 && (firstIsSingleDigitWord || (firstNumericText?.count == 1)),
            tokenCount: tokenCount
        )
    }

    private static func parseFraction(_ tokens: [Token], at start: Int) -> (digits: String, endIndex: Int)? {
        guard start < tokens.count else { return nil }
        let t = tokens[start]
        if isPureASCIIInteger(t.norm) {
            return (t.norm, start + 1)
        }
        // Spoken fraction like "ممیز پنج" or "ممیز بیست و پنج" or "ممیز صفر پنج"
        if t.norm == "صفر" && t.trailPunct.isEmpty && start + 1 < tokens.count && tokens[start + 1].leadPunct.isEmpty {
            if let rest = parseFraction(tokens, at: start + 1) {
                return ("0" + rest.digits, rest.endIndex)
            }
        }
        if let grp = parseCardinalOrDecimal(tokens, at: start), let val = grp.numericValue, !grp.hadScale {
            return (String(val), grp.endIndex)
        }
        return nil
    }

    private static func rankAfter(_ value: Int64) -> Int {
        if value >= 100 && value % 100 == 0 { return 100 }
        if value >= 20 && value % 10 == 0 { return 10 }
        return 1
    }

    private static func atomicValue(_ norm: String) -> Int64? {
        if isPureASCIIInteger(norm), let v = Int64(norm), v >= 0, norm.count <= 15 { return v }
        if let v = units[norm] { return v }
        if let v = teens[norm] { return v }
        if let v = tens[norm] { return v }
        if let v = hundreds[norm] { return v }
        return parseZWNJCompound(norm)
    }

    /// Parses ZWNJ-joined compounds like "بیست‌وپنج" -> 25, "چهل‌و‌دو" -> 42, "صدوبیست" -> 120.
    private static func parseZWNJCompound(_ norm: String) -> Int64? {
        guard norm.unicodeScalars.contains("\u{200C}") else { return nil }
        let parts = norm
            .replacingOccurrences(of: "\u{200C}و\u{200C}", with: "|")
            .replacingOccurrences(of: "\u{200C}و", with: "|")
            .replacingOccurrences(of: "و\u{200C}", with: "|")
            .split(separator: "|")
            .map { String($0).replacingOccurrences(of: "\u{200C}", with: "") }
        guard parts.count >= 2 else { return nil }
        var sum: Int64 = 0
        var prevRank = 1000
        for p in parts {
            guard let v = units[p] ?? teens[p] ?? tens[p] ?? hundreds[p], v < Int64(prevRank) else {
                return nil
            }
            sum += v
            prevRank = rankAfter(v)
        }
        return sum
    }

    private static func parseJoinedRepeatZero(_ norm: String) -> String? {
        let clean = norm.replacingOccurrences(of: "\u{200C}", with: "")
        guard clean.hasSuffix("صفر"), clean.count > 3 else { return nil }
        let prefix = String(clean.dropLast(3))
        guard let count = repeatMultipliers[prefix] else { return nil }
        return String(repeating: "0", count: count)
    }

    private static func parseJoinedScaleWord(_ norm: String) -> (Int64, Int64)? {
        let clean = norm.replacingOccurrences(of: "\u{200C}", with: "")
        for (suffix, sc) in scales {
            guard clean.hasSuffix(suffix), clean.count > suffix.count else { continue }
            let prefix = String(clean.dropLast(suffix.count))
            if let v = units[prefix] ?? teens[prefix] ?? tens[prefix] ?? hundreds[prefix], v > 0 {
                return (v, sc)
            }
            if isPureASCIIInteger(prefix), let v = Int64(prefix), v > 0 {
                return (v, sc)
            }
        }
        return nil
    }

    private static func singleDigitChar(_ norm: String) -> Character? {
        if norm.count == 1, let ch = norm.first, ch >= "0" && ch <= "9" { return ch }
        if let v = units[norm], v >= 0 && v <= 9 { return Character(String(v)) }
        return nil
    }

    private static func makeToken(_ raw: String) -> Token {
        let punctSet = CharacterSet(charactersIn: "،.؟?!:؛«»()[]{}\"'…–—-")
        let scalars = Array(raw.unicodeScalars)
        var lo = 0
        while lo < scalars.count && punctSet.contains(scalars[lo]) { lo += 1 }
        var hi = scalars.count
        while hi > lo && punctSet.contains(scalars[hi - 1]) { hi -= 1 }

        let lead = String(String.UnicodeScalarView(scalars[0..<lo]))
        let core = String(String.UnicodeScalarView(scalars[lo..<hi]))
        let trail = String(String.UnicodeScalarView(scalars[hi..<scalars.count]))
        return Token(raw: raw, leadPunct: lead, core: core, norm: normalizeLookup(core), trailPunct: trail)
    }

    private static func normalizeLookup(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            let v = scalar.value
            // Strip Arabic diacritics
            if (0x064B...0x065F).contains(v) || v == 0x0670 { continue }
            switch scalar {
            case "\u{064A}", "\u{0649}": out.append("ی") // Arabic Yeh -> Persian Yeh
            case "\u{0643}": out.append("ک")             // Arabic Kaf -> Persian Kaf
            case "\u{0629}", "\u{06C0}": out.append("ه")
            case "\u{066B}": out.append(".")             // Arabic decimal separator
            case "\u{06F0}"..."\u{06F9}":                // Persian digits ۰-۹ -> 0-9
                out.unicodeScalars.append(UnicodeScalar(0x30 + (v - 0x06F0))!)
            case "\u{0660}"..."\u{0669}":                // Arabic-Indic digits ٠-٩ -> 0-9
                out.unicodeScalars.append(UnicodeScalar(0x30 + (v - 0x0660))!)
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func isPureASCIIInteger(_ s: String) -> Bool {
        !s.isEmpty && s.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    private static func isPureASCIIDecimal(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && isPureASCIIInteger(String(parts[0])) && isPureASCIIInteger(String(parts[1]))
    }

    private static func formatDigits(_ asciiDigits: String, style: NumberDigitStyle) -> String {
        guard style == .persian else { return asciiDigits }
        var out = ""
        out.reserveCapacity(asciiDigits.count)
        for scalar in asciiDigits.unicodeScalars {
            if scalar.value >= 0x30 && scalar.value <= 0x39 {
                out.unicodeScalars.append(UnicodeScalar(0x06F0 + (scalar.value - 0x30))!)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
