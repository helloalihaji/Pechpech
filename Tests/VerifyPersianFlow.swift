import AppKit
import Foundation
import IOKit.hidsystem

@main
@MainActor
enum VerifyPersianFlow {
    private static var passed = 0
    private static var failed = 0

    static func main() async {
        FlowLog.isEnabled = false
        testTriggerKeyDefinitions()
        testTranscriptCleaning()
        testWordAssembly()
        testPersianNumberNormalizer()
        testLiveDiffAndStabilizer()
        testAudioLevelers()
        testCustomDictionaryStore()
        testWAVEncoderHeader()
        testWAVDecoder()
        testTranscriptVaultAndCrashRecovery()
        await testTinyASRNativeSmoke()
        await testHoldToTalkAndCmdFlipGuard()
        await testChordCancellation()
        await testEscapeCancelsRecording()
        testSingleClickToggleMode()

        print("\nPersianFlow verification: \(passed) passed, \(failed) failed")
        if failed > 0 {
            exit(1)
        }
    }

    private static func expect(_ condition: Bool, _ label: String) {
        if condition {
            passed += 1
            print("  ✓ \(label)")
        } else {
            failed += 1
            print("  ✗ FAIL: \(label)")
        }
    }

    private static func testTriggerKeyDefinitions() {
        print("TriggerKey definitions:")
        expect(TriggerKey.rightCommand.keyCode == 54, "Right Command keyCode is 54")
        expect(TriggerKey.rightCommand.holdActivationDelayMs == 320, "Right Command hold delay is 320ms (CmdFlip-safe)")
        expect(TriggerKey.rightOption.holdActivationDelayMs == 160, "Right Option hold delay is 160ms")

        let rightCmdFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))
        let leftCmdFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICELCMDKEYMASK))
        expect(TriggerKey.rightCommand.isPressed(flags: rightCmdFlags), "Right Command mask detected")
        expect(!TriggerKey.rightCommand.isPressed(flags: leftCmdFlags), "Left Command ignored by Right Command trigger")
    }

    private static func testTranscriptCleaning() {
        print("TinyASR transcript cleaning:")
        let sample = "  سلام، نمی‌دونم چرا این‌طوری می‌شه.\n [BLANK_AUDIO] (موسیقی)\n خوبه!  "
        let cleaned = TinyASREngine.cleanTranscript(sample)
        expect(cleaned == "سلام، نمی‌دونم چرا این‌طوری می‌شه. خوبه!", "Preserves Persian ZWNJ, punctuation, and strips artifacts")

        let blankOnly = TinyASREngine.cleanTranscript("  [BLANK_AUDIO]  ")
        expect(blankOnly.isEmpty, "Blank audio marker cleans to empty string")

        let paragraphed = TinyASREngine.cleanTranscript("پاراگراف اول.\n\n  پاراگراف   دوم!  ", preserveParagraphs: true)
        expect(paragraphed == "پاراگراف اول.\n\nپاراگراف دوم!", "Preserves paragraph breaks when preserveParagraphs is enabled")
    }

    private static func testWordAssembly() {
        print("TinyASR word assembly:")
        let words = [
            TinyASRWord(text: "سلام،", start: 0.0, end: 0.4, join: nil),
            TinyASRWord(text: "خوبی؟", start: 0.4, end: 0.8, join: false),
            TinyASRWord(text: "\n\n", start: 0.8, end: 0.8, join: true),
            TinyASRWord(text: "عالی", start: 1.0, end: 1.4, join: nil),
            TinyASRWord(text: "هستم.", start: 1.4, end: 1.9, join: nil),
        ]
        let joined = TinyASREngine.assembleWords(words, preserveParagraphs: true)
        expect(joined == "سلام، خوبی؟\n\nعالی هستم.", "Joins TinyASR words with spaces and paragraph breaks cleanly")
    }

    private static func testPersianNumberNormalizer() {
        print("Persian Number Normalizer (ITN):")
        let n: (String) -> String = { PersianNumberNormalizer.normalize($0, style: .latin) }

        // User's exact real-world examples
        expect(n("مثلا اگه می‌گم ۴ هزار و ۲۰۵ عدد بنویسه") == "مثلا اگه می‌گم 4205 عدد بنویسه",
               "Converts mixed '۴ هزار و ۲۰۵' -> '4205'")
        expect(n("یا می‌گم ۴۲ دوصفر، اینا رو کامل بنویس") == "یا می‌گم 4200، اینا رو کامل بنویس",
               "Converts dictated repeat-zero '۴۲ دوصفر،' -> '4200،'")
        expect(n("۴۲ دو صفر") == "4200", "Converts '۴۲ دو صفر' -> '4200'")
        expect(n("۴۲ دو تا صفر") == "4200", "Converts '۴۲ دو تا صفر' -> '4200'")
        expect(n("۴۲ دبل صفر") == "4200", "Converts '۴۲ دبل صفر' -> '4200'")
        expect(n("۴۲ سه صفر") == "42000", "Converts '۴۲ سه صفر' -> '42000'")
        expect(n("۴۲ صفر") == "420", "Converts '۴۲ صفر' -> '420'")
        expect(n("چهل و دو دوصفر") == "4200", "Converts 'چهل و دو دوصفر' -> '4200'")
        expect(n("۴۲ دو تا ۵") == "4255", "Converts '۴۲ دو تا ۵' -> '4255'")

        // Spoken Persian compounds & colloquial forms
        expect(n("چهار هزار و دویست و پنج") == "4205", "Converts pure word 'چهار هزار و دویست و پنج' -> '4205'")
        expect(n("دوهزار و بیست و شش") == "2026", "Converts joined 'دوهزار و بیست و شش' -> '2026'")
        expect(n("پونصد و بیست") == "520", "Converts colloquial 'پونصد و بیست' -> '520'")
        expect(n("بیست‌وپنج") == "25", "Converts ZWNJ-joined 'بیست‌وپنج' -> '25'")
        expect(n("چهار صد و پنج") == "405", "Converts split 'چهار صد و پنج' -> '405'")

        // Large scales, halves & decimals
        expect(n("۲ میلیون و ۵۰۰ هزار") == "2500000", "Converts '۲ میلیون و ۵۰۰ هزار' -> '2500000'")
        expect(n("دو و نیم میلیون") == "2500000", "Converts 'دو و نیم میلیون' -> '2500000'")
        expect(n("یک و نیم هزار") == "1500", "Converts 'یک و نیم هزار' -> '1500'")
        expect(n("یه میلیون") == "1000000", "Converts colloquial 'یه میلیون' -> '1000000'")
        expect(n("نیم میلیون") == "500000", "Converts 'نیم میلیون' -> '500000'")
        expect(n("سه و نیم") == "3.5", "Converts 'سه و نیم' -> '3.5'")
        expect(n("دو ممیز پنج") == "2.5", "Converts 'دو ممیز پنج' -> '2.5'")
        expect(n("۳ ممیز ۰۵") == "3.05", "Preserves leading fractional zero '۳ ممیز ۰۵' -> '3.05'")
        expect(n("۲.۵ میلیون") == "2500000", "Converts decimal scale '۲.۵ میلیون' -> '2500000'")

        // Phone numbers & digit codes
        expect(n("صفر نهصد و دوازده سیصد و چهل و پنج شصت و هفت هشتاد و نه") == "09123456789",
               "Converts dictated phone number preserving leading 0")
        expect(n("چهار دو صفر پنج") == "4205", "Converts spoken 4-digit code 'چهار دو صفر پنج' -> '4205'")
        expect(n("۴ ۲ ۰ ۵") == "4205", "Converts spaced digit code '۴ ۲ ۰ ۵' -> '4205'")

        // Persian digits & Off modes + paragraph preservation
        expect(PersianNumberNormalizer.normalize("۴ هزار و ۲۰۵ و ۴۲ دوصفر", style: .persian) == "۴۲۰۵ و ۴۲۰۰",
               "Supports Persian digit output style")
        expect(PersianNumberNormalizer.normalize("۴ هزار و ۲۰۵", style: .off) == "۴ هزار و ۲۰۵",
               "Off mode leaves transcript untouched")
        expect(n("پاراگراف اول: ۴ هزار و ۲۰۵.\n\nپاراگراف دوم: ۴۲ دوصفر!") == "پاراگراف اول: 4205.\n\nپاراگراف دوم: 4200!",
               "Preserves paragraph breaks and punctuation")

        // Critical false-positive protection on normal Persian prose
        expect(n("یه ذره یه جایی یک اپ PWA") == "یه ذره یه جایی یک اپ PWA",
               "Never converts 'یه' or standalone 'یک' in prose")
        expect(n("دو تا وی‌پی‌ان و سه تا فایل") == "دو تا وی‌پی‌ان و سه تا فایل",
               "Never converts 'دو تا' / 'سه تا' before ordinary nouns")
        expect(n("ساعت ۴ و ۲۰") == "ساعت 4 و 20", "Does NOT add non-monotonic 'ساعت ۴ و ۲۰' into 24")
        expect(n("بین ۲۰ و ۳۰") == "بین 20 و 30", "Does NOT add same-rank '۲۰ و ۳۰' into 50")
        expect(n("۴ هزار و ۵ هزار") == "4000 و 5000", "Does NOT add equal-scale '۴ هزار و ۵ هزار' into 9000")
        expect(n("یک دو سه داریم تست می‌کنیم") == "یک دو سه داریم تست می‌کنیم",
               "Does NOT merge 'یک دو سه' into 123")
        expect(n("از صفر شروع کن") == "از صفر شروع کن", "Leaves standalone prose 'صفر' untouched")
        expect(n("GPT-4o و iOS18 و v2") == "GPT-4o و iOS18 و v2", "Leaves alphanumeric identifiers untouched")

        // Live streaming number hold-back: emits "4205" and "4200،" atomically with ZERO backspaces!
        var liveNum = MonotonicLiveTranscript(numberStyle: .latin)
        var shown = ""
        var liveBackspaces = 0
        let streamTicks: [([String], Double)] = [
            (["اگه", "می‌گم", "۴", "هزار", "و"], 1.40),
            (["اگه", "می‌گم", "۴", "هزار", "و", "۲۰۵"], 1.80),
            (["اگه", "می‌گم", "۴", "هزار", "و", "۲۰۵", "عدد", "بنویسه", "یا"], 2.60),
            (["اگه", "می‌گم", "۴", "هزار", "و", "۲۰۵", "عدد", "بنویسه", "یا", "۴۲", "دوصفر،", "اینا"], 3.40),
        ]
        for (ws, dur) in streamTicks {
            let words = ws.enumerated().map { TinyASRWord(text: $1, start: Double($0) * 0.25, end: Double($0) * 0.25 + 0.20, join: nil) }
            if let out = liveNum.applyPartial(open: words, tail: [], audioDuration: dur) {
                liveBackspaces += TextEditDiff.compute(from: shown, to: out).deleteScalars
                shown = out
            }
        }
        let finalWords = ["اگه", "می‌گم", "۴", "هزار", "و", "۲۰۵", "عدد", "بنویسه", "یا", "۴۲", "دوصفر،", "اینا"]
            .enumerated().map { TinyASRWord(text: $1, start: Double($0) * 0.25, end: Double($0) * 0.25 + 0.20, join: nil) }
        if let out = liveNum.applyCommit(words: finalWords) {
            liveBackspaces += TextEditDiff.compute(from: shown, to: out).deleteScalars
            shown = out
        }
        expect(liveBackspaces == 0 && shown == "اگه می‌گم 4205 عدد بنویسه یا 4200، اینا",
               "Live streaming holds incomplete numbers and emits '4205' & '4200،' with 0 backspaces")

        // Regression test: TinyASR flipping between ["۴", "هزار", "و", "۲۰۵"] and ["۴۲۰۵"] must NEVER duplicate "4205 4205"!
        var flipNum = MonotonicLiveTranscript(numberStyle: .latin)
        _ = flipNum.applyPartial(open: [
            TinyASRWord(text: "می‌گم", start: 0.10, end: 0.30, join: nil),
            TinyASRWord(text: "۴", start: 0.35, end: 0.50, join: nil),
            TinyASRWord(text: "هزار", start: 0.50, end: 0.75, join: nil),
            TinyASRWord(text: "و", start: 0.75, end: 0.85, join: nil),
            TinyASRWord(text: "۲۰۵", start: 0.85, end: 1.10, join: nil),
            TinyASRWord(text: "عدد", start: 1.15, end: 1.35, join: nil),
            TinyASRWord(text: "بنویسه", start: 1.40, end: 1.65, join: nil),
            TinyASRWord(text: "این.", start: 1.70, end: 1.80, join: nil),
        ], tail: [], audioDuration: 1.95)
        _ = flipNum.applyPartial(open: [
            TinyASRWord(text: "می‌گم", start: 0.10, end: 0.30, join: nil),
            TinyASRWord(text: "۴", start: 0.35, end: 0.50, join: nil),
            TinyASRWord(text: "هزار", start: 0.50, end: 0.75, join: nil),
            TinyASRWord(text: "و", start: 0.75, end: 0.85, join: nil),
            TinyASRWord(text: "۲۰۵", start: 0.85, end: 1.10, join: nil),
            TinyASRWord(text: "عدد", start: 1.15, end: 1.35, join: nil),
            TinyASRWord(text: "بنویسه", start: 1.40, end: 1.65, join: nil),
            TinyASRWord(text: "این.", start: 1.70, end: 1.80, join: nil),
        ], tail: [], audioDuration: 2.05) // locks "می‌گم 4205"
        // Next tick: TinyASR collapses ["۴", "هزار", "و", "۲۰۵"] into single token ["۴۲۰۵"]!
        _ = flipNum.applyCommit(words: [
            TinyASRWord(text: "می‌گم", start: 0.10, end: 0.30, join: nil),
            TinyASRWord(text: "۴۲۰۵", start: 0.35, end: 1.10, join: nil),
            TinyASRWord(text: "عدد", start: 1.15, end: 1.35, join: nil),
            TinyASRWord(text: "بنویسه.", start: 1.40, end: 1.65, join: nil),
        ])
        expect(flipNum.text == "می‌گم 4205 عدد بنویسه.",
               "Flipping between '۴ هزار و ۲۰۵' (4 tokens) and '۴۲۰۵' (1 token) never duplicates '4205 4205'")
    }

    private static func testLiveDiffAndStabilizer() {
        print("Live typing diff & stabilizer:")
        // Pure append
        let appendDiff = TextEditDiff.compute(from: "سلام", to: "سلام خوبی")
        expect(appendDiff.deleteScalars == 0 && appendDiff.insertText == " خوبی", "Pure append produces 0 backspaces")

        // Persian ZWNJ scalar accuracy: "می‌خوام" has 7 scalars (including ZWNJ) -> "می‌خواهم" shares "می‌خوا" (6 scalars)
        let zwnjDiff = TextEditDiff.compute(from: "می‌خوام", to: "می‌خواهم")
        expect(zwnjDiff.commonPrefixScalars == 6 && zwnjDiff.deleteScalars == 1 && zwnjDiff.insertText == "هم",
               "ZWNJ diff counts exact Unicode scalars (1 backspace, not grapheme mismatch)")

        // Punctuation refinement in open sentence
        let punctDiff = TextEditDiff.compute(from: "سلام خوبی", to: "سلام، خوبی؟")
        expect(punctDiff.commonPrefixScalars == 4 && punctDiff.deleteScalars == 5 && punctDiff.insertText == "، خوبی؟",
               "Punctuation refinement replaces only the changed tail")

        // Emoji surrogate pair (1 scalar, 2 UTF-16 code units)
        let emojiDiff = TextEditDiff.compute(from: "تست 😀", to: "تست")
        expect(emojiDiff.deleteScalars == 2 && emojiDiff.deleteUTF16 == 3,
               "Emoji diff distinguishes 1 scalar (Backspace) vs 2 UTF-16 units (AX CFRange)")

        // Sequence-aligned MonotonicLiveTranscript: zero backspaces, zero timestamp drops/dupes!
        var tracker = MonotonicLiveTranscript()

        // Tick 1: first partial (frontier word "تای." dropped) -> waits for LocalAgreement-2
        let tick1 = tracker.applyPartial(open: [
            TinyASRWord(text: "ببین", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "توی", start: 0.44, end: 0.68, join: nil),
            TinyASRWord(text: "لایو", start: 0.72, end: 1.00, join: nil),
            TinyASRWord(text: "تای.", start: 1.04, end: 1.12, join: nil),
        ], tail: [], audioDuration: 1.20)
        expect(tick1 == nil && tracker.text.isEmpty, "First tick waits for LocalAgreement-2 before typing")

        // Tick 2: "ببین،" & "توی" agree behind 2-word hold-back buffer -> locks forward
        let tick2 = tracker.applyPartial(open: [
            TinyASRWord(text: "ببین،", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "توی", start: 0.44, end: 0.68, join: nil),
            TinyASRWord(text: "لایو", start: 0.72, end: 1.04, join: nil),
            TinyASRWord(text: "تایپ", start: 1.08, end: 1.36, join: nil),
            TinyASRWord(text: "مسئ.", start: 1.40, end: 1.52, join: nil),
        ], tail: [], audioDuration: 1.64)
        expect(tick2 == "ببین، توی", "Locks agreed prefix behind 2-word right-context buffer")

        // Tick 3: earlier word #0 flips back ("ببین" without comma) while new words arrive -> ZERO backspaces!
        let beforeTick3 = tracker.text
        let tick3 = tracker.applyPartial(open: [
            TinyASRWord(text: "ببین", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "توی", start: 0.44, end: 0.68, join: nil),
            TinyASRWord(text: "لایو", start: 0.72, end: 1.04, join: nil),
            TinyASRWord(text: "تایپ", start: 1.08, end: 1.36, join: nil),
            TinyASRWord(text: "مسئله‌ش", start: 1.40, end: 1.84, join: nil),
            TinyASRWord(text: "این.", start: 1.88, end: 1.96, join: nil),
        ], tail: [], audioDuration: 2.08)
        let diff3 = TextEditDiff.compute(from: beforeTick3, to: tick3 ?? beforeTick3)
        expect(diff3.deleteScalars == 0 && tick3 == "ببین، توی لایو",
               "Flipping comma/ZWNJ earlier in sentence causes ZERO backspaces (pure forward append)")

        // Tick 4: word splits into two ("مسئله" + "اش") & word #0 flips again -> still ZERO backspaces, no dupes!
        let beforeTick4 = tracker.text
        let tick4 = tracker.applyPartial(open: [
            TinyASRWord(text: "ببین،", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "توی", start: 0.44, end: 0.68, join: nil),
            TinyASRWord(text: "لایف", start: 0.72, end: 1.04, join: nil),
            TinyASRWord(text: "تایپ", start: 1.08, end: 1.36, join: nil),
            TinyASRWord(text: "مسئله", start: 1.40, end: 1.72, join: nil),
            TinyASRWord(text: "اش", start: 1.72, end: 1.84, join: nil),
            TinyASRWord(text: "اینه...", start: 1.88, end: 2.16, join: nil),
        ], tail: [], audioDuration: 3.80)
        let diff4 = TextEditDiff.compute(from: beforeTick4, to: tick4 ?? beforeTick4)
        expect(diff4.deleteScalars == 0 && (tick4?.hasPrefix(beforeTick4) == true),
               "Word oscillation and trailing '...' never rewind or backspace locked text")

        // Commit adds final sentence punctuation onto last locked word without duplicating it
        let beforeCommit = tracker.text
        let commitText = tracker.applyCommit(words: [
            TinyASRWord(text: "ببین،", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "توی", start: 0.44, end: 0.68, join: nil),
            TinyASRWord(text: "لایو", start: 0.72, end: 1.04, join: nil),
            TinyASRWord(text: "تایپ", start: 1.08, end: 1.36, join: nil),
            TinyASRWord(text: "مسئله‌ش", start: 1.40, end: 1.84, join: nil),
            TinyASRWord(text: "اینه.", start: 1.88, end: 2.24, join: nil),
        ])
        let diffCommit = TextEditDiff.compute(from: beforeCommit, to: commitText ?? beforeCommit)
        expect(diffCommit.deleteScalars == 0 && (commitText?.hasSuffix(".") == true),
               "Commit appends only final punctuation/words with 0 backspaces")

        // Regression test: timestamp drift forward (+0.16s) must NEVER duplicate a locked word ("وجود وجود")
        var driftTracker = MonotonicLiveTranscript()
        _ = driftTracker.applyPartial(open: [
            TinyASRWord(text: "مشکل", start: 21.40, end: 21.88, join: nil),
            TinyASRWord(text: "پروژه", start: 21.88, end: 22.24, join: nil),
            TinyASRWord(text: "وجود", start: 22.24, end: 22.28, join: nil),
            TinyASRWord(text: "نداره", start: 22.28, end: 22.32, join: nil),
            TinyASRWord(text: "اصلا", start: 22.40, end: 22.50, join: nil),
            TinyASRWord(text: "کج.", start: 22.55, end: 22.65, join: nil),
        ], tail: [], audioDuration: 22.80)
        _ = driftTracker.applyPartial(open: [
            TinyASRWord(text: "مشکل", start: 21.40, end: 21.88, join: nil),
            TinyASRWord(text: "پروژه", start: 21.88, end: 22.24, join: nil),
            TinyASRWord(text: "وجود", start: 22.24, end: 22.28, join: nil),
            TinyASRWord(text: "نداره", start: 22.28, end: 22.32, join: nil),
            TinyASRWord(text: "اصلا", start: 22.40, end: 22.50, join: nil),
            TinyASRWord(text: "کج.", start: 22.55, end: 22.65, join: nil),
        ], tail: [], audioDuration: 22.90) // locks "مشکل پروژه وجود" (holds back last 2 words + frontier)
        _ = driftTracker.applyPartial(open: [
            TinyASRWord(text: "مشکل", start: 21.52, end: 21.84, join: nil),
            TinyASRWord(text: "پروژه", start: 21.84, end: 22.12, join: nil),
            TinyASRWord(text: "وجود", start: 22.36, end: 22.52, join: nil), // shifted +0.16s!
            TinyASRWord(text: "نداشته", start: 22.52, end: 22.84, join: nil),
            TinyASRWord(text: "باشه", start: 22.84, end: 22.88, join: nil),
            TinyASRWord(text: "کجاست.", start: 22.88, end: 22.92, join: nil),
        ], tail: [], audioDuration: 23.20)
        _ = driftTracker.applyCommit(words: [
            TinyASRWord(text: "مشکل", start: 21.52, end: 21.84, join: nil),
            TinyASRWord(text: "پروژه", start: 21.84, end: 22.32, join: nil),
            TinyASRWord(text: "وجود", start: 22.32, end: 22.48, join: nil),
            TinyASRWord(text: "نداشته", start: 22.48, end: 22.80, join: nil),
            TinyASRWord(text: "باشه.", start: 22.80, end: 22.84, join: nil),
        ])
        expect(driftTracker.text == "مشکل پروژه وجود نداشته باشه.",
               "Timestamp drift (+0.16s) never duplicates locked words ('وجود وجود')")

        // Regression test: timestamp stretch of previous word must NEVER swallow short adjacent word ("الان")
        var swallowTracker = MonotonicLiveTranscript()
        _ = swallowTracker.applyPartial(open: [
            TinyASRWord(text: "سوالم", start: 0.68, end: 0.96, join: nil),
            TinyASRWord(text: "اینه", start: 0.96, end: 1.00, join: nil),
            TinyASRWord(text: "که", start: 1.28, end: 1.44, join: nil),
            TinyASRWord(text: "الان", start: 1.44, end: 1.48, join: nil),
            TinyASRWord(text: "چون", start: 1.48, end: 1.52, join: nil),
            TinyASRWord(text: "د.", start: 1.56, end: 1.60, join: nil),
        ], tail: [], audioDuration: 1.72)
        _ = swallowTracker.applyPartial(open: [
            TinyASRWord(text: "سوالم", start: 0.68, end: 0.96, join: nil),
            TinyASRWord(text: "اینه", start: 0.96, end: 1.00, join: nil),
            TinyASRWord(text: "که", start: 1.28, end: 1.44, join: nil),
            TinyASRWord(text: "الان", start: 1.44, end: 1.48, join: nil),
            TinyASRWord(text: "چون", start: 1.48, end: 1.52, join: nil),
            TinyASRWord(text: "د.", start: 1.56, end: 1.60, join: nil),
        ], tail: [], audioDuration: 1.84) // locks "سوالم اینه که"
        _ = swallowTracker.applyCommit(words: [
            TinyASRWord(text: "سوالم", start: 0.68, end: 0.92, join: nil),
            TinyASRWord(text: "اینه", start: 0.92, end: 0.96, join: nil),
            TinyASRWord(text: "که", start: 1.24, end: 1.40, join: nil),
            TinyASRWord(text: "الان", start: 1.40, end: 1.44, join: nil), // end <= previous locked end!
            TinyASRWord(text: "چرا.", start: 1.72, end: 1.76, join: nil),
        ])
        expect(swallowTracker.text == "سوالم اینه که الان چرا.",
               "Timestamp compression never drops short words ('الان')")

        // Forced-cut safety: committing first half while second half stays in partial must NEVER duplicate words
        var forcedTracker = MonotonicLiveTranscript()
        _ = forcedTracker.applyPartial(open: [
            TinyASRWord(text: "جمله", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "اول", start: 0.50, end: 0.80, join: nil),
            TinyASRWord(text: "ادامه", start: 1.00, end: 1.30, join: nil),
            TinyASRWord(text: "داره", start: 1.40, end: 1.70, join: nil),
        ], tail: [], audioDuration: 3.40) // all 4 settled >= 1.5s
        _ = forcedTracker.applyCommit(words: [
            TinyASRWord(text: "جمله", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "اول.", start: 0.50, end: 0.80, join: nil),
        ])
        _ = forcedTracker.applyPartial(open: [
            TinyASRWord(text: "ادامه", start: 1.00, end: 1.30, join: nil),
            TinyASRWord(text: "داره", start: 1.40, end: 1.70, join: nil),
            TinyASRWord(text: "هنوز", start: 1.80, end: 2.10, join: nil),
        ], tail: [], audioDuration: 3.80)
        expect(forcedTracker.text == "جمله اول ادامه داره هنوز",
               "Forced mid-stream commit never duplicates already-typed words in next partial")

        // Intentional repeated word ("بله بله") stays preserved
        var repeatTracker = MonotonicLiveTranscript()
        _ = repeatTracker.applyCommit(words: [
            TinyASRWord(text: "بله", start: 0.10, end: 0.40, join: nil),
            TinyASRWord(text: "بله", start: 0.60, end: 0.90, join: nil),
        ])
        expect(repeatTracker.text == "بله بله", "Preserves intentional repeated words cleanly")

        let sanitized = LiveTextInjector.sanitizeForCGEvent("خط اول\n\nخط دوم")
        expect(sanitized == "خط اول خط دوم", "CGEvent sanitizer strips newlines so chat apps never auto-submit")
    }

    private static func testAudioLevelers() {
        print("Auto-leveling (quiet speech & noise floor safety):")
        // 1. Normal-volume tone (~0.14 RMS) must pass through untouched bit-for-bit
        let normal = (0..<16_000).map { Float(0.20 * sin(Double($0) * 0.17)) }
        let normalOut = AudioLeveler.levelBatch(normal)
        expect(normalOut == normal, "Batch leveler leaves normal-volume audio untouched bit-for-bit")

        // 2. Dead silence stays zero
        let silent = [Float](repeating: 0, count: 16_000)
        expect(AudioLeveler.levelBatch(silent) == silent, "Batch leveler leaves dead silence untouched")

        // 3. Quiet speech (~0.002 RMS, -54 dBFS) gets lifted toward -32 dBFS without clipping
        let quiet = (0..<16_000).map { Float(0.0028 * sin(Double($0) * 0.17)) }
        let quietOut = AudioLeveler.levelBatch(quiet)
        let boostedRMS = AudioLeveler.rms(quietOut)
        let boostedPeak = AudioLeveler.peakMagnitude(quietOut)
        expect(boostedRMS > 0.018 && boostedPeak <= AudioLeveler.maxPeak,
               "Batch leveler raises quiet speech (-54 dBFS) safely toward -32 dBFS without clipping")

        // 4. Streaming leveler: steady low room noise does NOT get amplified, quiet speech rising above floor DOES
        var streamLeveler = StreamingAudioLeveler()
        let steadyNoise = (0..<1_280).map { Float(0.0015 * sin(Double($0) * 0.31)) }
        var noiseOut = steadyNoise
        for _ in 0..<5 {
            noiseOut = streamLeveler.process(steadyNoise)
        }
        expect(AudioLeveler.rms(noiseOut) < 0.003, "Streaming leveler does not amplify steady room noise floor")

        let quietVoice = (0..<1_280).map { Float(0.005 * sin(Double($0) * 0.17)) }
        var voiceOut = quietVoice
        for _ in 0..<5 {
            voiceOut = streamLeveler.process(quietVoice)
        }
        let voiceGain = AudioLeveler.rms(voiceOut) / max(AudioLeveler.rms(quietVoice), 1e-9)
        expect(AudioLeveler.rms(voiceOut) > 0.015 && AudioLeveler.peakMagnitude(voiceOut) <= StreamingAudioLeveler.maxPeak,
               "Streaming leveler lifts quiet speech rising above noise floor cleanly")

        // Regression test: pauses after speech must NEVER pump noise gain higher than speech gain!
        let roomFloor = (0..<1_280).map { Float(0.0005 * sin(Double($0) * 0.31)) }
        var maxPauseGain: Float = 0
        for _ in 0..<25 {
            let pauseOut = streamLeveler.process(roomFloor)
            let g = AudioLeveler.rms(pauseOut) / max(AudioLeveler.rms(roomFloor), 1e-9)
            if g > maxPauseGain { maxPauseGain = g }
        }
        expect(maxPauseGain <= voiceGain + 0.5,
               "Streaming leveler never pumps room noise higher than speech gain during pauses")

        // Regression test: immediate quiet speech on chunk 0 must still boost cleanly (no chunk-0 noise lockout)
        var immediateStream = StreamingAudioLeveler()
        var immOut = quietVoice
        for _ in 0..<5 {
            immOut = immediateStream.process(quietVoice)
        }
        expect(AudioLeveler.rms(immOut) > 0.015,
               "Streaming leveler boosts immediate quiet speech starting on chunk 0")

        // 5. Streaming leveler leaves normal voice untouched
        var normalStream = StreamingAudioLeveler()
        let loudChunk = (0..<1_280).map { Float(0.18 * sin(Double($0) * 0.17)) }
        expect(normalStream.process(loudChunk) == loudChunk, "Streaming leveler leaves normal speech untouched")
    }

    private static func testCustomDictionaryStore() {
        print("Custom dictionary & context biasing:")
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("persianflow-dict-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dict = CustomDictionaryStore(baseDirectory: tmpDir)
        let sample = """
        # My custom terms
        AllinGo
        PersianFlow، اپن‌کد
        علی‌رضا حاجی
        allingo
        """
        dict.save(rawText: sample)
        expect(dict.terms == ["AllinGo", "PersianFlow", "اپن‌کد", "علی‌رضا حاجی"],
               "Parses Persian/English/ZWNJ terms, skips comments, and deduplicates case-insensitively")
        expect(dict.formattedContextTitle == "AllinGo | PersianFlow | اپن‌کد | علی‌رضا حاجی",
               "Joins separate dictionary terms with ' | ' to prevent false cross-line bigrams")

        let reloaded = CustomDictionaryStore(baseDirectory: tmpDir)
        expect(reloaded.terms == dict.terms, "Custom dictionary persists across restarts")
    }

    private static func testWAVEncoderHeader() {
        print("WAV encoder:")
        let pcm = Data(repeating: 0x01, count: 3200)
        let wav = WAVEncoder.wrap(pcmData: pcm, sampleRate: 16000, channels: 1, bitsPerSample: 16)
        expect(wav.count == 44 + 3200, "WAV byte length is 44-byte header + PCM payload")
        expect(String(data: wav.subdata(in: 0..<4), encoding: .ascii) == "RIFF", "Starts with RIFF")
        expect(String(data: wav.subdata(in: 8..<12), encoding: .ascii) == "WAVE", "Contains WAVE marker")
        expect(String(data: wav.subdata(in: 36..<40), encoding: .ascii) == "data", "Contains data chunk header")
    }

    private static func testWAVDecoder() {
        print("WAV decoder:")
        var pcm = Data()
        let samplesIn: [Int16] = [0, 16384, -16384, 32767]
        for s in samplesIn {
            var le = s.littleEndian
            Swift.withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        let wav = WAVEncoder.wrap(pcmData: pcm, sampleRate: 16000, channels: 1, bitsPerSample: 16)
        let decoded = try? WAVDecoder.decodeMono16kFloat(from: wav)
        expect(decoded?.count == 4, "Decodes 4 Int16 samples into 4 Float samples")
        expect(abs((decoded?[1] ?? 0) - 0.5) < 0.001, "Positive sample normalized to +0.5")
        expect(abs((decoded?[2] ?? 0) + 0.5) < 0.001, "Negative sample normalized to -0.5")

        // Verify non-44-byte WAV with an extra LIST metadata chunk (like ffmpeg emits)
        var wavWithList = Data()
        let listPayload = Data("INFOISFTLavf".utf8) // 12 bytes
        let totalChunkSize = UInt32(4 + 24 + (8 + listPayload.count) + (8 + pcm.count))
        wavWithList.append(contentsOf: "RIFF".utf8)
        var leTotal = totalChunkSize.littleEndian
        Swift.withUnsafeBytes(of: &leTotal) { wavWithList.append(contentsOf: $0) }
        wavWithList.append(contentsOf: "WAVE".utf8)
        wavWithList.append(wav.subdata(in: 12..<36)) // fmt chunk
        wavWithList.append(contentsOf: "LIST".utf8)
        var leList = UInt32(listPayload.count).littleEndian
        Swift.withUnsafeBytes(of: &leList) { wavWithList.append(contentsOf: $0) }
        wavWithList.append(listPayload)
        wavWithList.append(wav.subdata(in: 36..<wav.count)) // data chunk
        let decodedList = try? WAVDecoder.decodeMono16kFloat(from: wavWithList)
        expect(decodedList?.count == 4 && abs((decodedList?[1] ?? 0) - 0.5) < 0.001, "Skips LIST chunk and decodes data payload accurately")
    }

    private static func testTinyASRNativeSmoke() async {
        print("TinyASR native library:")
        expect(tinyasr_version() >= 10, "Linked libtinyasr.a reports API version >= 10")
        guard FlowSettings.resolveModelURL() != nil, FlowSettings.resolveVADModelURL() != nil else {
            print("  (skipped live model load — model files not downloaded)")
            return
        }

        let engine = TinyASREngine()
        engine.startIfNeeded()
        for _ in 0..<60 {
            if engine.isReady || engine.lastError != nil { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        expect(engine.isReady && engine.lastError == nil, "Loads fa.tzf + silero_vad.onnx in-process with zero errors")

        // 1s of pure silence must cleanly throw emptyTranscript
        let silenceWav = WAVEncoder.wrap(pcmData: Data(repeating: 0, count: 32_000), sampleRate: 16_000, channels: 1, bitsPerSample: 16)
        var gotEmpty = false
        do {
            _ = try await engine.transcribe(wavData: silenceWav, language: "fa")
        } catch TinyASREngineError.emptyTranscript {
            gotEmpty = true
        } catch {
            gotEmpty = false
        }
        expect(gotEmpty, "Silent clip cleanly returns emptyTranscript via Silero VAD")

        // Live streaming session smoke test with silence + Persian/English Context Biasing + Session ID isolation
        var liveOK = false
        var sessionIsolationOK = false
        do {
            let ctx = TinyASRContext(
                customTermsTitle: "AllinGo | PersianFlow | PWA | AI | UI | Next.js | اپن‌کد | علی‌رضا",
                windowTitle: "OpenCode — PWA",
                appName: "OpenCode"
            )
            let oldID = UUID()
            let activeID = UUID()
            try await engine.startLiveSession(sessionID: activeID, language: "fa", context: ctx, autoLevel: true)
            // Cancelling a stale session ID must NEVER destroy the currently active live session!
            await engine.cancelLiveSession(sessionID: oldID)
            _ = await engine.pushLiveAudio([Float](repeating: 0, count: 6_400), sessionID: activeID)
            let staleFin = await engine.finishLiveSession(sessionID: oldID)
            let fin = await engine.finishLiveSession(sessionID: activeID)
            liveOK = (fin != nil && fin?.isFinal == true && fin?.liveText.isEmpty == true)
            sessionIsolationOK = (staleFin == nil && fin != nil)
        } catch {
            liveOK = false
            sessionIsolationOK = false
        }
        expect(liveOK, "Live streaming session with Context Biasing (incl. PWA/AI/Next.js) & Auto-Leveling runs cleanly")
        expect(sessionIsolationOK, "Cancelling or finishing a stale session ID never clobbers the active live session")

        // If both en-fa.tzf and fa.tzf are installed, verify clean hot-switching between models with zero race!
        if FlowSettings.isModelInstalled(.bilingualEnFa) && FlowSettings.isModelInstalled(.persianOnly) {
            engine.restart(model: .persianOnly)
            for _ in 0..<60 {
                if engine.isReady || engine.lastError != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let loadedFa = engine.isReady && engine.activeModelName.contains("fa.tzf") && !engine.activeModelName.contains("en-fa")

            engine.restart(model: .bilingualEnFa)
            for _ in 0..<60 {
                if engine.isReady || engine.lastError != nil { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            let loadedEnFa = engine.isReady && engine.activeModelName.contains("en-fa.tzf")
            expect(loadedFa && loadedEnFa, "Hot-switches cleanly between fa.tzf and bilingual en-fa.tzf without race")
        }
        engine.stop()
    }

    private static func testTranscriptVaultAndCrashRecovery() {
        print("Transcript Vault & Crash Recovery:")
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("persianflow-vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = TranscriptStore(baseDirectory: tmpDir)
        let id = UUID()
        let wav = WAVEncoder.wrap(pcmData: Data(repeating: 0x02, count: 32_000), sampleRate: 16_000, channels: 1, bitsPerSample: 16)
        let pending = store.savePendingRecording(id: id, wavData: wav, durationSeconds: 1.0, targetAppName: "Notes")
        expect(pending.status == .transcribing, "New recording saved as pending before transcription")
        expect(store.audioURL(for: pending) != nil, "WAV file persisted on disk before transcription")

        // Simulate crash mid-transcription & cold restart
        let reloaded = TranscriptStore(baseDirectory: tmpDir)
        expect(reloaded.pendingRecoveryEntries().count == 1, "Reloaded store detects interrupted pending recording for auto-recovery")

        // Simulate crash mid-live-recording with leftover .pcm stream checkpoint (1 second = 32000 bytes)
        let liveID = UUID()
        let pcmURL = reloaded.liveCheckpointURL(for: liveID)
        try? Data(repeating: 0x03, count: 32_000).write(to: pcmURL)
        let recoveredStore = TranscriptStore(baseDirectory: tmpDir)
        let recoveredEntry = recoveredStore.entries.first { $0.id == liveID }
        expect(recoveredEntry != nil && recoveredEntry?.status == .transcribing, "Interrupted live .pcm checkpoint auto-converted to recoverable entry")
        expect(recoveredEntry.flatMap { recoveredStore.audioURL(for: $0) } != nil, "Recovered .pcm checkpoint converted to valid .wav on disk")

        // Mark completed and verify persistence
        recoveredStore.markCompleted(id: id, text: "سلام دنیا، تست ذخیره امن!")
        let finalStore = TranscriptStore(baseDirectory: tmpDir)
        expect(finalStore.latestCompleted?.text == "سلام دنیا، تست ذخیره امن!", "Completed transcript persisted permanently across restarts")
    }

    private static func testHoldToTalkAndCmdFlipGuard() async {
        print("Hold-to-Talk & CmdFlip-safe quick-tap guard:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .holdToTalk, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var starts = 0
        var stops = 0
        monitor.onStartRecording = { _ in starts += 1 }
        monitor.onStopRecording = { stops += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))

        // Quick tap (< 300ms): must NOT start dictation (stays free for CmdFlip)
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(120))
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 0 && stops == 0, "Quick tap (<300ms) does not start dictation")

        // Real hold (> 320ms): starts dictation, release stops dictation
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(380))
        expect(starts == 1, "Hold (>=320ms) starts dictation")
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(stops == 1, "Releasing Right Command stops dictation")
    }

    private static func testChordCancellation() async {
        print("Chord safety:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .holdToTalk, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var starts = 0
        monitor.onStartRecording = { _ in starts += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(80))
        monitor.handleKeyDown(keyCode: 8) // Right Cmd + C
        try? await Task.sleep(for: .milliseconds(320))
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 0, "Right Cmd + C chord never starts dictation")
    }

    private static func testEscapeCancelsRecording() async {
        print("Escape cancellation:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .holdToTalk, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var cancelled = 0
        monitor.onCancelRecording = { cancelled += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        try? await Task.sleep(for: .milliseconds(380))
        monitor.handleKeyDown(keyCode: 53) // Escape
        expect(cancelled == 1, "Escape cancels active recording")
    }

    private static func testSingleClickToggleMode() {
        print("Single-Click Toggle mode:")
        let monitor = HotkeyMonitor(triggerKey: .rightCommand, triggerMode: .singleClickToggle, doubleTapHandsFree: false)
        monitor.checkSystemActivity = false

        var starts = 0
        var stops = 0
        monitor.onStartRecording = { _ in starts += 1 }
        monitor.onStopRecording = { stops += 1 }

        let downFlags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | UInt(NX_DEVICERCMDKEYMASK))

        // First tap starts
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 1 && stops == 0, "First tap starts hands-free recording")

        // Second tap stops
        monitor.handleFlagsChanged(keyCode: 54, flags: downFlags)
        monitor.handleFlagsChanged(keyCode: 54, flags: [])
        expect(starts == 1 && stops == 1, "Second tap stops recording without restarting")
    }
}
