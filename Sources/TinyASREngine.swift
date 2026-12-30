import Foundation

enum TinyASREngineError: LocalizedError, Equatable {
    case modelNotFound(String)
    case vadModelNotFound(String)
    case engineNotReady
    case loadFailed(String)
    case transcriptionFailed(String)
    case invalidAudio(String)
    case emptyTranscript
    case ffmpegNotFound

    var errorDescription: String? {
        switch self {
        case .modelNotFound(let dir): "TinyASR Persian model (fa.tzf) not found in \(dir)"
        case .vadModelNotFound(let dir): "Silero VAD model (silero_vad.onnx) not found in \(dir)"
        case .engineNotReady: "TinyASR engine is still loading…"
        case .loadFailed(let msg): "TinyASR load error: \(msg)"
        case .transcriptionFailed(let msg): "TinyASR error: \(msg)"
        case .invalidAudio(let msg): "Invalid audio: \(msg)"
        case .emptyTranscript: "No speech detected"
        case .ffmpegNotFound: "ffmpeg not found for audio conversion"
        }
    }
}

struct TinyASRWord: Decodable, Sendable, Equatable {
    let text: String
    let start: Double?
    let end: Double?
    let join: Bool?
}

enum WAVDecoder {
    static func decodeMono16kFloat(from wavData: Data) throws -> [Float] {
        guard wavData.count >= 44 else {
            throw TinyASREngineError.invalidAudio("WAV data too short (\(wavData.count) bytes)")
        }
        guard ascii(wavData, at: 0, count: 4) == "RIFF",
              ascii(wavData, at: 8, count: 4) == "WAVE" else {
            throw TinyASREngineError.invalidAudio("Not a RIFF/WAVE file")
        }

        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var fmtFound = false
        var dataRange: Range<Int>?

        var offset = 12
        while offset + 8 <= wavData.count {
            let chunkID = ascii(wavData, at: offset, count: 4)
            let chunkSize = Int(readUInt32LE(wavData, at: offset + 4))
            let payloadStart = offset + 8
            let payloadEnd = min(payloadStart + chunkSize, wavData.count)

            if chunkID == "fmt ", payloadEnd - payloadStart >= 16 {
                audioFormat = readUInt16LE(wavData, at: payloadStart)
                channels = readUInt16LE(wavData, at: payloadStart + 2)
                sampleRate = readUInt32LE(wavData, at: payloadStart + 4)
                bitsPerSample = readUInt16LE(wavData, at: payloadStart + 14)
                fmtFound = true
            } else if chunkID == "data" {
                dataRange = payloadStart..<payloadEnd
                break
            }

            let paddedSize = chunkSize + (chunkSize & 1)
            let nextOffset = payloadStart + paddedSize
            guard nextOffset > offset else { break }
            offset = nextOffset
        }

        guard fmtFound, let pcmRange = dataRange else {
            throw TinyASREngineError.invalidAudio("Missing fmt or data chunk")
        }
        guard channels == 1 else {
            throw TinyASREngineError.invalidAudio("Expected mono WAV, got \(channels) channels")
        }
        guard sampleRate == 16_000 else {
            throw TinyASREngineError.invalidAudio("Expected 16 kHz WAV, got \(sampleRate) Hz")
        }

        let payloadBytes = pcmRange.count
        if audioFormat == 1 && bitsPerSample == 16 {
            let sampleCount = payloadBytes / 2
            var samples = [Float](repeating: 0, count: sampleCount)
            wavData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.advanced(by: pcmRange.lowerBound) else { return }
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                for i in 0..<sampleCount {
                    let lo = UInt16(bytes[i * 2])
                    let hi = UInt16(bytes[i * 2 + 1]) << 8
                    let sample = Int16(bitPattern: lo | hi)
                    samples[i] = Float(sample) / 32768.0
                }
            }
            return samples
        }

        if audioFormat == 3 && bitsPerSample == 32 {
            let sampleCount = payloadBytes / 4
            var samples = [Float](repeating: 0, count: sampleCount)
            wavData.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.advanced(by: pcmRange.lowerBound) else { return }
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                for i in 0..<sampleCount {
                    let b0 = UInt32(bytes[i * 4])
                    let b1 = UInt32(bytes[i * 4 + 1]) << 8
                    let b2 = UInt32(bytes[i * 4 + 2]) << 16
                    let b3 = UInt32(bytes[i * 4 + 3]) << 24
                    samples[i] = Float(bitPattern: b0 | b1 | b2 | b3)
                }
            }
            return samples
        }

        throw TinyASREngineError.invalidAudio("Unsupported WAV format=\(audioFormat), bits=\(bitsPerSample)")
    }

    private static func ascii(_ data: Data, at offset: Int, count: Int) -> String {
        guard offset + count <= data.count else { return "" }
        return String(decoding: data[offset..<(offset + count)], as: UTF8.self)
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}

struct TinyASRLoadInfo: Sendable {
    let modelName: String
    let languages: [String]
    let threads: UInt32
    let hasParagraphModel: Bool
    let loadSeconds: Double
}

struct TinyASRTranscriptResult: Sendable {
    let text: String
    let elapsedSeconds: Double
    let audioSeconds: Double
}

struct TinyASRLiveSnapshot: Sendable, Equatable {
    /// Monotonic live text streamed into the focused input field (never backspaces earlier lines).
    let liveText: String
    /// Full-context transcript saved to the Vault (and optionally paragraphed by TinyPar).
    let vaultText: String
    let paragraphText: String?
    let isFinal: Bool
    let elapsedSeconds: Double
    let audioSeconds: Double
}

private struct TinyASRSessionEvent: Decodable {
    let type: String
    let words: [TinyASRWord]?
    let open: [TinyASRWord]?
    let tail: [TinyASRWord]?
}

private final class TinyASRModelsHandle: @unchecked Sendable {
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        tinyasr_free(pointer)
    }
}

private final class TinyASRLiveSessionHandle: @unchecked Sendable {
    let id: UUID
    let pointer: OpaquePointer
    let modelsHandle: TinyASRModelsHandle
    let numberStyle: NumberDigitStyle
    var leveler: StreamingAudioLeveler?
    var liveTracker: MonotonicLiveTranscript
    var committedWords: [TinyASRWord] = []
    var paragraphWords: [TinyASRWord]?
    var audioSamplesPushed: Int = 0
    var lastEmittedLiveText: String = ""
    let startedAt: Date

    init(
        id: UUID,
        pointer: OpaquePointer,
        modelsHandle: TinyASRModelsHandle,
        autoLevel: Bool,
        numberStyle: NumberDigitStyle
    ) {
        self.id = id
        self.pointer = pointer
        self.modelsHandle = modelsHandle
        self.numberStyle = numberStyle
        self.leveler = autoLevel ? StreamingAudioLeveler() : nil
        self.liveTracker = MonotonicLiveTranscript(numberStyle: numberStyle)
        self.startedAt = Date()
    }

    deinit {
        tinyasr_session_free(pointer)
    }
}

private actor TinyASRRuntime {
    private var handle: TinyASRModelsHandle?
    private var liveSession: TinyASRLiveSessionHandle?
    private var supportedLanguages: [String] = []

    var isLoaded: Bool { handle != nil }

    func unload() {
        liveSession = nil
        handle = nil
        supportedLanguages = []
    }

    func load(modelURL: URL, vadURL: URL, paraURL: URL?) throws -> TinyASRLoadInfo {
        unload()
        let startedAt = Date()

        var errBuf = [CChar](repeating: 0, count: 512)
        let loadedPtr: OpaquePointer? = modelURL.path.withCString { asrPath in
            vadURL.path.withCString { vadPath in
                errBuf.withUnsafeMutableBufferPointer { errPtr in
                    tinyasr_load_file(asrPath, vadPath, errPtr.baseAddress, errPtr.count)
                }
            }
        }

        guard let ptr = loadedPtr else {
            let reason = Self.cString(from: errBuf)
            throw TinyASREngineError.loadFailed(reason.isEmpty ? "Unable to load \(modelURL.lastPathComponent)" : reason)
        }
        let newHandle = TinyASRModelsHandle(ptr)

        var paraLoaded = false
        if let paraURL {
            var paraErr = [CChar](repeating: 0, count: 256)
            let ok: Int32 = paraURL.path.withCString { paraPath in
                paraErr.withUnsafeMutableBufferPointer { errPtr in
                    tinyasr_set_para_file(ptr, paraPath, errPtr.baseAddress, errPtr.count)
                }
            }
            if ok == 1 {
                paraLoaded = true
            } else {
                let reason = Self.cString(from: paraErr)
                FlowLog.write("TinyPar optional load skipped (\(reason))")
            }
        }

        let threads = persianflow_tinyasr_configure_threads(ptr)
        let langCount = tinyasr_lang_count(ptr)
        var langs: [String] = []
        langs.reserveCapacity(Int(langCount))
        for i in 0..<langCount {
            if let cLang = tinyasr_lang(ptr, i) {
                langs.append(String(cString: cLang))
            }
        }

        handle = newHandle
        supportedLanguages = langs

        return TinyASRLoadInfo(
            modelName: modelURL.lastPathComponent,
            languages: langs,
            threads: threads,
            hasParagraphModel: paraLoaded,
            loadSeconds: Date().timeIntervalSince(startedAt)
        )
    }

    func transcribe(
        wavData: Data,
        preferredLanguage: String,
        preserveParagraphs: Bool,
        context: TinyASRContext,
        autoLevel: Bool,
        numberStyle: NumberDigitStyle
    ) throws -> TinyASRTranscriptResult {
        guard let activeHandle = handle else {
            throw TinyASREngineError.engineNotReady
        }
        let ptr = activeHandle.pointer
        try Task.checkCancellation()
        let decodedSamples = try WAVDecoder.decodeMono16kFloat(from: wavData)
        guard !decodedSamples.isEmpty else {
            throw TinyASREngineError.emptyTranscript
        }
        let pcmSamples = autoLevel ? AudioLeveler.levelBatch(decodedSamples) : decodedSamples

        let resolvedLang = resolveLanguage(preferredLanguage)
        let startedAt = Date()

        var errBuf = [CChar](repeating: 0, count: 512)
        let createdFile: OpaquePointer? = resolvedLang.withCString { langC in
            errBuf.withUnsafeMutableBufferPointer { errPtr in
                tinyasr_file_new(ptr, langC, 0, errPtr.baseAddress, errPtr.count)
            }
        }

        guard let filePtr = createdFile else {
            let reason = Self.cString(from: errBuf)
            throw TinyASREngineError.transcriptionFailed(reason.isEmpty ? "Failed to initialize decoder" : reason)
        }
        defer { tinyasr_file_free(filePtr) }

        if !context.isEmpty {
            context.customTermsTitle.withCString { titleC in
                context.appName.withCString { descC in
                    context.windowTitle.withCString { captionC in
                        tinyasr_file_set_context(filePtr, titleC, descC, captionC, 0)
                    }
                }
            }
        }

        let decoder = JSONDecoder()
        var allWords: [TinyASRWord] = []

        try pcmSamples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            let chunkSize = 80_000 // 5 seconds at 16 kHz
            var offset = 0
            while offset < buf.count {
                try Task.checkCancellation()
                let count = min(chunkSize, buf.count - offset)
                tinyasr_file_push(filePtr, base.advanced(by: offset), count)
                offset += count
                try Self.drainPieces(from: filePtr, decoder: decoder, into: &allWords)
            }
        }

        try Task.checkCancellation()
        tinyasr_file_finish(filePtr)
        try Self.drainPieces(from: filePtr, decoder: decoder, into: &allWords)

        let rawText = TinyASREngine.assembleWords(allWords, preserveParagraphs: preserveParagraphs)
        let cleaned = PersianNumberNormalizer.normalize(
            TinyASREngine.cleanTranscript(rawText, preserveParagraphs: preserveParagraphs),
            style: numberStyle
        )
        let elapsed = Date().timeIntervalSince(startedAt)
        let audioSeconds = Double(pcmSamples.count) / 16_000.0

        if cleaned.isEmpty {
            throw TinyASREngineError.emptyTranscript
        }

        return TinyASRTranscriptResult(text: cleaned, elapsedSeconds: elapsed, audioSeconds: audioSeconds)
    }

    private static func drainPieces(
        from filePtr: OpaquePointer,
        decoder: JSONDecoder,
        into allWords: inout [TinyASRWord]
    ) throws {
        while let jsonPtr = tinyasr_file_next(filePtr) {
            try Task.checkCancellation()
            let jsonStr = String(cString: jsonPtr)
            guard let data = jsonStr.data(using: .utf8) else { continue }
            let pieceWords = try decoder.decode([TinyASRWord].self, from: data)
            allWords.append(contentsOf: pieceWords)
        }
    }

    func startLiveSession(
        id: UUID,
        preferredLanguage: String,
        context: TinyASRContext,
        autoLevel: Bool,
        numberStyle: NumberDigitStyle
    ) throws {
        liveSession = nil
        guard let activeHandle = handle else {
            throw TinyASREngineError.engineNotReady
        }
        let resolvedLang = resolveLanguage(preferredLanguage)
        var errBuf = [CChar](repeating: 0, count: 512)
        let sessionPtr: OpaquePointer? = resolvedLang.withCString { langC in
            errBuf.withUnsafeMutableBufferPointer { errPtr in
                tinyasr_session_new(activeHandle.pointer, langC, nil, 0, 0, errPtr.baseAddress, errPtr.count)
            }
        }
        guard let ptr = sessionPtr else {
            let reason = Self.cString(from: errBuf)
            throw TinyASREngineError.transcriptionFailed(reason.isEmpty ? "Failed to start live session" : reason)
        }
        if !context.isEmpty {
            context.customTermsTitle.withCString { titleC in
                context.appName.withCString { descC in
                    context.windowTitle.withCString { captionC in
                        tinyasr_session_set_context(ptr, titleC, descC, captionC, 0)
                    }
                }
            }
        }
        liveSession = TinyASRLiveSessionHandle(
            id: id,
            pointer: ptr,
            modelsHandle: activeHandle,
            autoLevel: autoLevel,
            numberStyle: numberStyle
        )
    }

    func pushLiveAudio(_ samples: [Float], sessionID: UUID) -> TinyASRLiveSnapshot? {
        guard let session = liveSession, session.id == sessionID, !samples.isEmpty else { return nil }
        let inputSamples: [Float]
        if session.leveler != nil {
            inputSamples = session.leveler!.process(samples)
        } else {
            inputSamples = samples
        }
        session.audioSamplesPushed += inputSamples.count

        let jsonPtr: UnsafePointer<CChar>? = inputSamples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return tinyasr_session_push(session.pointer, base, buf.count)
        }
        guard let jsonPtr else { return nil }

        let audioSec = Double(session.audioSamplesPushed) / 16_000.0
        Self.applySessionEvents(from: jsonPtr, to: session, audioDuration: audioSec)

        let liveText = session.liveTracker.text
        guard liveText != session.lastEmittedLiveText else { return nil }
        session.lastEmittedLiveText = liveText
        return TinyASRLiveSnapshot(
            liveText: liveText,
            vaultText: liveText,
            paragraphText: nil,
            isFinal: false,
            elapsedSeconds: Date().timeIntervalSince(session.startedAt),
            audioSeconds: audioSec
        )
    }

    func finishLiveSession(sessionID: UUID) -> TinyASRLiveSnapshot? {
        guard let session = liveSession, session.id == sessionID else { return nil }
        liveSession = nil

        let finishStarted = Date()
        let audioSec = Double(session.audioSamplesPushed) / 16_000.0
        if let jsonPtr = tinyasr_session_finish(session.pointer) {
            Self.applySessionEvents(from: jsonPtr, to: session, audioDuration: audioSec)
        }

        let fullCommitRaw = TinyASREngine.assembleWords(session.committedWords, preserveParagraphs: false)
        let fullCommitClean = PersianNumberNormalizer.normalize(
            TinyASREngine.cleanTranscript(fullCommitRaw, preserveParagraphs: false),
            style: session.numberStyle
        )

        let paragraphText: String? = session.paragraphWords.map { words in
            let raw = TinyASREngine.assembleWords(words, preserveParagraphs: true)
            let cleaned = TinyASREngine.cleanTranscript(raw, preserveParagraphs: true)
            return PersianNumberNormalizer.normalize(cleaned, style: session.numberStyle)
        }

        let liveFinal = session.liveTracker.text.isEmpty ? fullCommitClean : session.liveTracker.text
        let vaultFinal = (paragraphText?.isEmpty == false) ? paragraphText! : (fullCommitClean.isEmpty ? liveFinal : fullCommitClean)

        return TinyASRLiveSnapshot(
            liveText: liveFinal,
            vaultText: vaultFinal,
            paragraphText: paragraphText,
            isFinal: true,
            elapsedSeconds: Date().timeIntervalSince(finishStarted),
            audioSeconds: audioSec
        )
    }

    func cancelLiveSession(sessionID: UUID) {
        if liveSession?.id == sessionID {
            liveSession = nil
        }
    }

    private static func applySessionEvents(
        from jsonPtr: UnsafePointer<CChar>,
        to session: TinyASRLiveSessionHandle,
        audioDuration: Double
    ) {
        let jsonStr = String(cString: jsonPtr)
        guard jsonStr != "[]", let data = jsonStr.data(using: .utf8),
              let events = try? JSONDecoder().decode([TinyASRSessionEvent].self, from: data) else {
            return
        }
        for event in events {
            switch event.type {
            case "commit":
                if let words = event.words {
                    session.committedWords.append(contentsOf: words)
                    session.liveTracker.applyCommit(words: words)
                }
            case "replace":
                if let words = event.words {
                    session.paragraphWords = words
                }
            case "partial":
                session.liveTracker.applyPartial(
                    open: event.open ?? [],
                    tail: event.tail ?? [],
                    audioDuration: audioDuration
                )
            default:
                break
            }
        }
    }

    private func resolveLanguage(_ preferred: String) -> String {
        if let exact = supportedLanguages.first(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }) {
            return exact
        }
        return supportedLanguages.first ?? preferred
    }

    private static func cString(from buffer: [CChar]) -> String {
        buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
    }
}

@MainActor
final class TinyASREngine {
    var onReadyStateChange: ((Bool, String?) -> Void)?

    private(set) var isReady = false
    private(set) var isStarting = false
    private(set) var lastError: String?
    private(set) var activeModelName: String = "TinyASR"
    private(set) var preferredModel: ASRModelChoice?

    private let runtime = TinyASRRuntime()
    private var startupTask: Task<Bool, Never>?

    static func resolveFFmpegBinary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func startIfNeeded(model: ASRModelChoice? = nil) {
        if let model {
            preferredModel = model
        }
        if isReady { return }
        if isStarting { return }

        guard let modelURL = FlowSettings.resolveModelURL(preferred: preferredModel) else {
            markNotReady(error: TinyASREngineError.modelNotFound(FlowSettings.modelsDirectoryURL.path).localizedDescription)
            return
        }
        guard let vadURL = FlowSettings.resolveVADModelURL() else {
            markNotReady(error: TinyASREngineError.vadModelNotFound(FlowSettings.modelsDirectoryURL.path).localizedDescription)
            return
        }
        let paraURL = FlowSettings.resolveParagraphModelURL()

        activeModelName = "TinyASR · \(modelURL.lastPathComponent)"
        isStarting = true
        lastError = nil
        onReadyStateChange?(false, nil)

        FlowLog.write("Loading TinyASR v\(tinyasr_version()) model \(modelURL.lastPathComponent)…")

        let actorRuntime = runtime
        startupTask = Task(priority: .userInitiated) { [weak self] () -> Bool in
            do {
                let info = try await actorRuntime.load(modelURL: modelURL, vadURL: vadURL, paraURL: paraURL)
                guard !Task.isCancelled else { return false }
                await MainActor.run {
                    guard let self else { return }
                    self.isStarting = false
                    self.isReady = true
                    self.lastError = nil
                    self.activeModelName = "TinyASR · \(info.modelName)"
                    let langs = info.languages.joined(separator: ",")
                    FlowLog.write(String(
                        format: "TinyASR READY in %.2fs (model=%@, langs=[%@], threads=%u, tinypar=%@)",
                        info.loadSeconds, info.modelName, langs, info.threads, info.hasParagraphModel ? "on" : "off"
                    ))
                    self.onReadyStateChange?(true, nil)
                }
                return true
            } catch {
                guard !Task.isCancelled else { return false }
                await MainActor.run {
                    self?.markNotReady(error: error.localizedDescription)
                }
                return false
            }
        }
    }

    func restart(model: ASRModelChoice? = nil) {
        if let model {
            preferredModel = model
        }
        startupTask?.cancel()
        startupTask = nil
        isReady = false
        isStarting = false
        // TinyASRRuntime.load() atomically unloads the previous model inside the actor,
        // avoiding an unordered unload/load race when restarting.
        startIfNeeded(model: preferredModel)
    }

    func stop() {
        startupTask?.cancel()
        startupTask = nil
        isReady = false
        isStarting = false
        let actorRuntime = runtime
        Task {
            await actorRuntime.unload()
        }
    }

    func startLiveSession(
        sessionID: UUID = UUID(),
        language: String,
        context: TinyASRContext = .empty,
        autoLevel: Bool = true,
        numberStyle: NumberDigitStyle = .latin
    ) async throws {
        guard await ensureReady() else {
            throw TinyASREngineError.engineNotReady
        }
        try await runtime.startLiveSession(
            id: sessionID,
            preferredLanguage: language,
            context: context,
            autoLevel: autoLevel,
            numberStyle: numberStyle
        )
    }

    func pushLiveAudio(_ samples: [Float], sessionID: UUID) async -> TinyASRLiveSnapshot? {
        await runtime.pushLiveAudio(samples, sessionID: sessionID)
    }

    func finishLiveSession(sessionID: UUID) async -> TinyASRLiveSnapshot? {
        let snapshot = await runtime.finishLiveSession(sessionID: sessionID)
        if let snapshot {
            FlowLog.write(String(
                format: "TinyASR live session finalized %d chars (%.1fs audio, finish=%.2fs)",
                snapshot.liveText.count, snapshot.audioSeconds, snapshot.elapsedSeconds
            ))
        }
        return snapshot
    }

    func cancelLiveSession(sessionID: UUID) async {
        await runtime.cancelLiveSession(sessionID: sessionID)
    }

    func transcribeWithAutoRetry(
        wavData: Data,
        language: String,
        context: TinyASRContext = .empty,
        autoLevel: Bool = true,
        numberStyle: NumberDigitStyle = .latin
    ) async throws -> String {
        do {
            return try await transcribe(
                wavData: wavData,
                language: language,
                preserveParagraphs: true,
                context: context,
                autoLevel: autoLevel,
                numberStyle: numberStyle
            )
        } catch TinyASREngineError.emptyTranscript {
            throw TinyASREngineError.emptyTranscript
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            FlowLog.write("TinyASR transcribe attempt 1 failed (\(error.localizedDescription)); reloading model and retrying once…")
            restart()
            guard await ensureReady() else { throw error }
            return try await transcribe(
                wavData: wavData,
                language: language,
                preserveParagraphs: true,
                context: context,
                autoLevel: autoLevel,
                numberStyle: numberStyle
            )
        }
    }

    func transcribe(
        wavData: Data,
        language: String,
        preserveParagraphs: Bool = true,
        context: TinyASRContext = .empty,
        autoLevel: Bool = true,
        numberStyle: NumberDigitStyle = .latin
    ) async throws -> String {
        guard await ensureReady() else {
            throw TinyASREngineError.engineNotReady
        }

        let result = try await runtime.transcribe(
            wavData: wavData,
            preferredLanguage: language,
            preserveParagraphs: preserveParagraphs,
            context: context,
            autoLevel: autoLevel,
            numberStyle: numberStyle
        )

        let rtfx = result.elapsedSeconds > 0 ? result.audioSeconds / result.elapsedSeconds : 0
        FlowLog.write(String(
            format: "TinyASR transcribed %d chars (%.1fs audio) in %.2fs (%.1fx realtime)",
            result.text.count, result.audioSeconds, result.elapsedSeconds, rtfx
        ))
        return result.text
    }

    func transcribeMediaFile(
        url: URL,
        language: String,
        context: TinyASRContext = .empty,
        autoLevel: Bool = true,
        numberStyle: NumberDigitStyle = .latin
    ) async throws -> String {
        guard let ffmpeg = Self.resolveFFmpegBinary() else {
            throw TinyASREngineError.ffmpegNotFound
        }

        let tmpWav = FileManager.default.temporaryDirectory
            .appendingPathComponent("persianflow-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }

        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: ffmpeg)
            proc.arguments = [
                "-y", "-i", url.path,
                "-vn", "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
                tmpWav.path,
            ]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                throw TinyASREngineError.transcriptionFailed("ffmpeg failed to decode \(url.lastPathComponent)")
            }
        }.value

        let wavData = try Data(contentsOf: tmpWav)
        return try await transcribe(
            wavData: wavData,
            language: language,
            preserveParagraphs: true,
            context: context,
            autoLevel: autoLevel,
            numberStyle: numberStyle
        )
    }

    private func ensureReady() async -> Bool {
        if isReady { return true }
        if !isStarting {
            startIfNeeded()
        }
        if let task = startupTask {
            return await task.value
        }
        return isReady
    }

    private func markNotReady(error: String) {
        isReady = false
        isStarting = false
        lastError = error
        FlowLog.write("TinyASREngine error: \(error)")
        onReadyStateChange?(false, error)
    }

    nonisolated static func assembleWords(_ words: [TinyASRWord], preserveParagraphs: Bool = true) -> String {
        var out = ""
        for word in words {
            if word.text == "\n" || word.text == "\n\n" {
                if preserveParagraphs, !out.isEmpty, !out.hasSuffix("\n") {
                    out.append(word.text)
                }
                continue
            }
            guard !word.text.isEmpty else { continue }
            if !out.isEmpty && !out.hasSuffix("\n") && word.join != true {
                out.append(" ")
            }
            out.append(word.text)
        }
        return out
    }

    nonisolated static func cleanTranscript(_ raw: String, preserveParagraphs: Bool = false) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let artifacts = ["[BLANK_AUDIO]", "(موسیقی)", "[موسیقی]", "[MUSIC]", "[SILENCE]"]
        for artifact in artifacts {
            text = text.replacingOccurrences(of: artifact, with: "")
        }

        if preserveParagraphs {
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            let paragraphs = normalized.components(separatedBy: "\n\n")
                .map { para -> String in
                    para.components(separatedBy: "\n")
                        .map { collapseHorizontalSpaces($0) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                }
                .filter { !$0.isEmpty }
            return paragraphs.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let lines = text.components(separatedBy: .newlines)
            .map { collapseHorizontalSpaces($0) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func collapseHorizontalSpaces(_ line: String) -> String {
        line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
