import AppKit
import Foundation

@MainActor
final class FlowCoordinator {
    let settings = FlowSettings()
    let store = TranscriptStore()
    let dictionary = CustomDictionaryStore()
    let audioRecorder = AudioRecorder()
    let asrEngine = TinyASREngine()
    let pasteEngine = PasteEngine()
    let liveInjector = LiveTextInjector()
    let hud = FloatingHUD()
    let hotkeyMonitor: HotkeyMonitor

    var onStateChange: ((FlowState) -> Void)?

    private(set) var state: FlowState = .loadingModel {
        didSet {
            hud.update(state: state, triggerSymbol: settings.triggerKey.shortSymbol, enabled: settings.showHUD)
            onStateChange?(state)
        }
    }

    private var activeRecordingID: UUID?
    private var activeLiveSessionID: UUID?
    private var activeRecordingUsesLiveTyping = false
    private var activeRecordingContext: TinyASRContext = .empty
    private var targetApp: NSRunningApplication?
    private var liveStreamContinuation: AsyncStream<[Float]>.Continuation?
    private var liveSessionTask: Task<TinyASRLiveSnapshot?, Never>?
    private var transcriptionTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var noticeDismissTask: Task<Void, Never>?

    init() {
        hotkeyMonitor = HotkeyMonitor(
            triggerKey: settings.triggerKey,
            triggerMode: settings.triggerMode,
            doubleTapHandsFree: settings.doubleTapHandsFree
        )

        audioRecorder.onAudioLevel = { [weak self] level in
            self?.hud.updateAudioLevel(level)
        }

        asrEngine.onReadyStateChange = { [weak self] ready, errorMsg in
            guard let self else { return }
            if ready {
                if case .loadingModel = self.state {
                    self.state = .idle
                }
                self.recoverPendingRecordingsIfNeeded()
            } else if let errorMsg, !self.state.isBusy {
                self.showTransientError(errorMsg, durationSeconds: 4.0)
            }
        }

        hotkeyMonitor.onStartRecording = { [weak self] handsFree in
            self?.startDictation(handsFree: handsFree)
        }
        hotkeyMonitor.onStopRecording = { [weak self] in
            self?.stopDictationAndPaste()
        }
        hotkeyMonitor.onCancelRecording = { [weak self] in
            self?.cancelDictation()
        }
        hotkeyMonitor.canCancelExternally = { [weak self] in
            self?.state.isBusy ?? false
        }
    }

    func bootEngine() {
        state = .loadingModel
        asrEngine.startIfNeeded(model: settings.modelChoice)
    }

    func reloadEngine() {
        state = .loadingModel
        asrEngine.restart(model: settings.modelChoice)
    }

    @discardableResult
    func startMonitoring() -> Bool {
        hotkeyMonitor.triggerKey = settings.triggerKey
        hotkeyMonitor.triggerMode = settings.triggerMode
        hotkeyMonitor.doubleTapHandsFree = settings.doubleTapHandsFree
        return hotkeyMonitor.start()
    }

    func updateHotkeySettings() {
        hotkeyMonitor.triggerKey = settings.triggerKey
        hotkeyMonitor.triggerMode = settings.triggerMode
        hotkeyMonitor.doubleTapHandsFree = settings.doubleTapHandsFree
        if hotkeyMonitor.isRunning {
            _ = hotkeyMonitor.start()
        }
    }

    func startDictation(handsFree: Bool, fromExternalMenu: Bool = false) {
        guard !state.isBusy else {
            hotkeyMonitor.resetExternalStop()
            return
        }

        if !asrEngine.isReady {
            asrEngine.startIfNeeded(model: settings.modelChoice)
            hotkeyMonitor.resetExternalStop()
            showTransientError("TinyASR is loading… try again in a moment")
            return
        }

        let frontApp = NSWorkspace.shared.frontmostApplication
        targetApp = (frontApp?.bundleIdentifier == Bundle.main.bundleIdentifier) ? nil : frontApp

        if AudioRecorder.authorizationStatus == .notDetermined {
            hotkeyMonitor.resetExternalStop()
            Task { @MainActor [weak self] in
                let granted = await AudioRecorder.requestPermission()
                guard let self else { return }
                if !granted {
                    self.showTransientError("Microphone permission denied (enable in System Settings)")
                } else if fromExternalMenu {
                    self.startDictation(handsFree: true, fromExternalMenu: false)
                }
            }
            return
        }

        if AudioRecorder.authorizationStatus != .authorized {
            hotkeyMonitor.resetExternalStop()
            showTransientError("Enable Microphone access for Pechpech in System Settings")
            return
        }

        do {
            noticeDismissTask?.cancel()
            let recordingID = UUID()
            let checkpointURL = store.liveCheckpointURL(for: recordingID)
            let useLiveTyping = settings.liveTyping && targetApp != nil
            let autoLevel = settings.autoLevelQuietAudio
            let numberStyle = settings.numberStyle
            let context = buildASRContext(for: targetApp)
            activeRecordingContext = context

            if useLiveTyping {
                activeLiveSessionID = recordingID
                liveInjector.beginSession(sessionID: recordingID, targetApp: targetApp)
                let (stream, continuation) = AsyncStream<[Float]>.makeStream()
                liveStreamContinuation = continuation

                let language = settings.language
                liveSessionTask = Task { @MainActor [weak self] () -> TinyASRLiveSnapshot? in
                    guard let self else { return nil }
                    do {
                        try await self.asrEngine.startLiveSession(
                            sessionID: recordingID,
                            language: language,
                            context: context,
                            autoLevel: autoLevel,
                            numberStyle: numberStyle
                        )
                    } catch {
                        FlowLog.write("Live session start failed (\(error.localizedDescription)); falling back to batch mode")
                        return nil
                    }

                    for await chunk in stream {
                        if Task.isCancelled {
                            await self.asrEngine.cancelLiveSession(sessionID: recordingID)
                            return nil
                        }
                        if let snapshot = await self.asrEngine.pushLiveAudio(chunk, sessionID: recordingID) {
                            if Task.isCancelled {
                                await self.asrEngine.cancelLiveSession(sessionID: recordingID)
                                return nil
                            }
                            self.liveInjector.enqueueUpdate(snapshot.liveText, sessionID: recordingID)
                        }
                    }

                    if Task.isCancelled {
                        await self.asrEngine.cancelLiveSession(sessionID: recordingID)
                        return nil
                    }
                    return await self.asrEngine.finishLiveSession(sessionID: recordingID)
                }

                try audioRecorder.start(checkpointURL: checkpointURL) { samples in
                    continuation.yield(samples)
                }
                activeRecordingUsesLiveTyping = true
            } else {
                activeLiveSessionID = nil
                activeRecordingUsesLiveTyping = false
                try audioRecorder.start(checkpointURL: checkpointURL)
            }

            activeRecordingID = recordingID
            hotkeyMonitor.setHandsFreeActive(handsFree)
            state = .recording(handsFree: handsFree)
            playCue(named: "Pop", volume: 0.22)
        } catch {
            liveStreamContinuation?.finish()
            liveStreamContinuation = nil
            liveSessionTask?.cancel()
            liveSessionTask = nil
            activeLiveSessionID = nil
            liveInjector.resetState()
            activeRecordingUsesLiveTyping = false
            hotkeyMonitor.resetExternalStop()
            showTransientError(error.localizedDescription)
        }
    }

    func stopDictationAndPaste() {
        guard state.isActiveRecording else { return }

        hotkeyMonitor.resetExternalStop()
        playCue(named: "Tink", volume: 0.20)

        let recordingID = activeRecordingID ?? UUID()
        activeRecordingID = nil
        let usedLiveTyping = activeRecordingUsesLiveTyping
        activeRecordingUsesLiveTyping = false
        let streamContinuation = liveStreamContinuation
        liveStreamContinuation = nil
        let activeLiveTask = liveSessionTask
        liveSessionTask = nil

        let clip: RecordedClip
        do {
            clip = try audioRecorder.stop()
        } catch AudioRecorderError.audioTooShort {
            streamContinuation?.finish()
            activeLiveTask?.cancel()
            activeLiveSessionID = nil
            cleanupCancelledLiveSession(sessionID: recordingID, usedLiveTyping: usedLiveTyping)
            store.removeLiveCheckpoint(for: recordingID)
            state = .idle
            return
        } catch {
            streamContinuation?.finish()
            activeLiveTask?.cancel()
            activeLiveSessionID = nil
            cleanupCancelledLiveSession(sessionID: recordingID, usedLiveTyping: usedLiveTyping)
            store.removeLiveCheckpoint(for: recordingID)
            showTransientError(error.localizedDescription)
            return
        }

        // Flush stream now that AudioRecorder emitted any trailing samples.
        streamContinuation?.finish()

        if clip.peakLevel < 0.0012 {
            FlowLog.write("Ignored silent clip (peak=\(clip.peakLevel))")
            activeLiveTask?.cancel()
            activeLiveSessionID = nil
            cleanupCancelledLiveSession(sessionID: recordingID, usedLiveTyping: usedLiveTyping)
            store.removeLiveCheckpoint(for: recordingID)
            state = .idle
            return
        }

        let capturedApp = targetApp
        let appName = capturedApp?.localizedName ?? NSWorkspace.shared.frontmostApplication?.localizedName ?? "Active App"
        let language = settings.language
        let restoreClipboard = settings.restoreClipboard
        let autoLevel = settings.autoLevelQuietAudio
        let numberStyle = settings.numberStyle
        let context = activeRecordingContext
        activeRecordingContext = .empty

        // Persist the WAV to disk BEFORE finalizing TinyASR so audio can NEVER be lost on crash/restart
        let pending = store.savePendingRecording(
            id: recordingID,
            wavData: clip.wavData,
            durationSeconds: clip.durationSeconds,
            targetAppName: appName
        )

        state = .transcribing
        transcriptionTask?.cancel()
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeLiveSessionID == recordingID {
                    self.activeLiveSessionID = nil
                }
            }
            do {
                if usedLiveTyping, let activeLiveTask {
                    let snapshot = await activeLiveTask.value
                    guard !Task.isCancelled else {
                        self.store.markFailed(id: pending.id, error: "Cancelled — audio saved, click Retry anytime")
                        await self.liveInjector.cancelAndClear(sessionID: recordingID)
                        self.state = .idle
                        return
                    }

                    if let snapshot {
                        if snapshot.liveText.isEmpty && snapshot.vaultText.isEmpty {
                            await self.liveInjector.cancelAndClear(sessionID: recordingID)
                            // Rescue short/quiet speech clips where streaming VAD missed onset before AGC settled.
                            if clip.peakLevel >= 0.012 && clip.durationSeconds >= 0.45 {
                                FlowLog.write(String(format: "Live session empty on non-silent clip (peak=%.3f, dur=%.2fs); retrying batch pass…", clip.peakLevel, clip.durationSeconds))
                            } else {
                                self.store.removeEmptyPending(id: pending.id)
                                self.state = .idle
                                return
                            }
                        } else {
                            let vaultText = snapshot.vaultText.isEmpty ? snapshot.liveText : snapshot.vaultText
                            self.store.markCompleted(id: pending.id, text: vaultText)

                            let liveOutcome = await self.liveInjector.finalize(
                                sessionID: recordingID,
                                finalText: snapshot.liveText,
                                vaultText: vaultText,
                                paragraphText: snapshot.paragraphText
                            )

                            switch liveOutcome {
                            case .liveCompleted:
                                self.state = .idle
                                return
                            case .copiedOnly(let reason):
                                self.pasteEngine.copyToClipboard(vaultText)
                                self.showTransientNotice(reason, durationSeconds: 2.6)
                                return
                            case .fallbackToPaste:
                                let pasteOutcome = await self.pasteEngine.paste(
                                    text: vaultText,
                                    into: capturedApp,
                                    restoreClipboard: restoreClipboard
                                )
                                switch pasteOutcome {
                                case .pasted:
                                    self.state = .idle
                                case .copiedOnly(let reason):
                                    self.showTransientNotice(reason, durationSeconds: 2.5)
                                }
                                return
                            }
                        }
                    } else {
                        // Live session failed to initialize; reset injector and fall through to batch transcribe.
                        await self.liveInjector.cancelAndClear(sessionID: recordingID)
                    }
                }

                let text = try await self.asrEngine.transcribeWithAutoRetry(
                    wavData: clip.wavData,
                    language: language,
                    context: context,
                    autoLevel: autoLevel,
                    numberStyle: numberStyle
                )
                guard !Task.isCancelled else { return }

                // Save transcript permanently to Vault BEFORE attempting paste
                self.store.markCompleted(id: pending.id, text: text)

                let outcome = await self.pasteEngine.paste(
                    text: text,
                    into: capturedApp,
                    restoreClipboard: restoreClipboard
                )

                switch outcome {
                case .pasted:
                    self.state = .idle
                case .copiedOnly(let reason):
                    self.showTransientNotice(reason, durationSeconds: 2.5)
                }
            } catch is CancellationError {
                // Keep WAV on disk as failed/retryable if cancelled during long transcription
                self.store.markFailed(id: pending.id, error: "Cancelled — audio saved, click Retry anytime")
                self.state = .idle
            } catch TinyASREngineError.emptyTranscript {
                self.store.removeEmptyPending(id: pending.id)
                self.state = .idle
            } catch {
                self.store.markFailed(id: pending.id, error: error.localizedDescription)
                self.showTransientError("Audio saved safely — click Menu Bar to retry", durationSeconds: 4.0)
            }
        }
    }

    func cancelDictation() {
        let wasRecording = state.isActiveRecording
        let cancelledLiveID = activeLiveSessionID ?? activeRecordingID
        let usedLiveTyping = activeRecordingUsesLiveTyping || liveInjector.hasInjectedAnything
        activeRecordingUsesLiveTyping = false
        activeLiveSessionID = nil
        liveStreamContinuation?.finish()
        liveStreamContinuation = nil
        liveSessionTask?.cancel()
        liveSessionTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        if wasRecording {
            audioRecorder.cancel()
            if let id = activeRecordingID {
                store.removeLiveCheckpoint(for: id)
                activeRecordingID = nil
            }
        }
        if let cancelledLiveID {
            cleanupCancelledLiveSession(sessionID: cancelledLiveID, usedLiveTyping: usedLiveTyping)
        }
        hotkeyMonitor.resetExternalStop()
        state = .idle
        FlowLog.write("Dictation cancelled")
    }

    private func cleanupCancelledLiveSession(sessionID: UUID, usedLiveTyping: Bool) {
        guard usedLiveTyping else { return }
        Task { @MainActor [weak self] in
            await self?.asrEngine.cancelLiveSession(sessionID: sessionID)
            await self?.liveInjector.cancelAndClear(sessionID: sessionID)
        }
    }

    func retryTranscription(entryID: UUID) {
        guard let entry = store.entries.first(where: { $0.id == entryID }),
              let audioURL = store.audioURL(for: entry),
              let wavData = try? Data(contentsOf: audioURL) else {
            showTransientError("Saved audio file not found")
            return
        }

        let language = settings.language
        let context = buildASRContext(for: nil)
        let autoLevel = settings.autoLevelQuietAudio
        let numberStyle = settings.numberStyle
        store.markTranscribing(id: entryID)
        if !state.isBusy {
            state = .transcribing
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let text = try await self.asrEngine.transcribeWithAutoRetry(
                    wavData: wavData,
                    language: language,
                    context: context,
                    autoLevel: autoLevel,
                    numberStyle: numberStyle
                )
                self.store.markCompleted(id: entryID, text: text)
                self.pasteEngine.copyToClipboard(text)
                if !self.state.isActiveRecording {
                    self.showTransientNotice("Transcribed & copied to clipboard", durationSeconds: 2.6)
                }
            } catch {
                self.store.markFailed(id: entryID, error: error.localizedDescription)
                if !self.state.isActiveRecording {
                    self.showTransientError("Retry failed — audio still saved", durationSeconds: 3.5)
                }
            }
        }
    }

    func recoverPendingRecordingsIfNeeded() {
        let pending = store.pendingRecoveryEntries()
        guard !pending.isEmpty else { return }
        guard recoveryTask == nil else { return }

        FlowLog.write("Auto-recovering \(pending.count) interrupted recording(s) from vault…")
        let language = settings.language
        let context = buildASRContext(for: nil)
        let autoLevel = settings.autoLevelQuietAudio
        let numberStyle = settings.numberStyle

        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.recoveryTask = nil }

            var recoveredCount = 0
            var latestRecoveredText: String?

            for entry in pending {
                guard let url = self.store.audioURL(for: entry),
                      let wavData = try? Data(contentsOf: url) else {
                    self.store.markFailed(id: entry.id, error: "Audio file missing")
                    continue
                }
                do {
                    let text = try await self.asrEngine.transcribeWithAutoRetry(
                        wavData: wavData,
                        language: language,
                        context: context,
                        autoLevel: autoLevel,
                        numberStyle: numberStyle
                    )
                    self.store.markCompleted(id: entry.id, text: text)
                    recoveredCount += 1
                    latestRecoveredText = text
                    FlowLog.write("Recovered recording \(entry.id.uuidString) (\(text.count) chars)")
                } catch TinyASREngineError.emptyTranscript {
                    self.store.removeEmptyPending(id: entry.id)
                } catch {
                    self.store.markFailed(id: entry.id, error: error.localizedDescription)
                }
            }

            if recoveredCount > 0, let text = latestRecoveredText {
                self.pasteEngine.copyToClipboard(text)
                if !self.state.isBusy {
                    self.showTransientNotice("Recovered \(recoveredCount) recording & copied", durationSeconds: 3.5)
                }
            }
        }
    }

    func copyTextWithConfirmation(_ text: String) {
        pasteEngine.copyToClipboard(text)
        if !state.isBusy {
            showTransientNotice("Copied to clipboard", durationSeconds: 1.6)
        }
    }

    func transcribeFileAndCopy(url: URL) {
        guard !state.isBusy else { return }
        if !asrEngine.isReady {
            asrEngine.startIfNeeded(model: settings.modelChoice)
            showTransientError("TinyASR is loading…")
            return
        }

        let language = settings.language
        let context = buildASRContext(for: nil)
        let autoLevel = settings.autoLevelQuietAudio
        let numberStyle = settings.numberStyle
        state = .transcribing
        transcriptionTask?.cancel()
        transcriptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let text = try await self.asrEngine.transcribeMediaFile(
                    url: url,
                    language: language,
                    context: context,
                    autoLevel: autoLevel,
                    numberStyle: numberStyle
                )
                guard !Task.isCancelled else { return }

                self.store.saveFileTranscript(text: text, fileName: url.lastPathComponent)
                self.pasteEngine.copyToClipboard(text)
                self.state = .idle

                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.messageText = "Transcribed & Saved to Vault"
                alert.informativeText = String(text.prefix(600)) + (text.count > 600 ? "\n…" : "")
                alert.addButton(withTitle: "OK")
                alert.runModal()
            } catch {
                self.showTransientError(error.localizedDescription, durationSeconds: 4.0)
            }
        }
    }

    func clearHistory() {
        store.clearAll()
    }

    func handleSystemSleep() {
        if state.isActiveRecording {
            // Preserve spoken audio instead of discarding it if the lid closes mid-recording!
            stopDictationAndPaste()
        }
    }

    func shutdown() {
        liveStreamContinuation?.finish()
        liveStreamContinuation = nil
        liveSessionTask?.cancel()
        liveSessionTask = nil
        transcriptionTask?.cancel()
        recoveryTask?.cancel()
        noticeDismissTask?.cancel()
        liveInjector.resetState()
        audioRecorder.cancel()
        hotkeyMonitor.stop()
        asrEngine.stop()
        hud.hide()
    }

    private func showTransientNotice(_ message: String, durationSeconds: Double = 2.0) {
        state = .notice(message)
        scheduleDismiss(after: durationSeconds)
    }

    private func showTransientError(_ message: String, durationSeconds: Double = 2.8) {
        FlowLog.write("HUD notice: \(message)")
        state = .error(message)
        scheduleDismiss(after: durationSeconds)
    }

    private func scheduleDismiss(after durationSeconds: Double) {
        noticeDismissTask?.cancel()
        noticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(durationSeconds * 1000)))
            guard let self, !Task.isCancelled else { return }
            switch self.state {
            case .error, .notice:
                self.state = self.asrEngine.isReady ? .idle : .loadingModel
            default:
                break
            }
        }
    }

    private func buildASRContext(for app: NSRunningApplication?) -> TinyASRContext {
        let customTitle = dictionary.formattedContextTitle
        let windowTitle: String
        let appName: String
        if settings.useWindowContext, let app {
            windowTitle = WindowContextHelper.focusedWindowTitle(for: app) ?? ""
            appName = app.localizedName ?? ""
        } else {
            windowTitle = ""
            appName = ""
        }
        return TinyASRContext(customTermsTitle: customTitle, windowTitle: windowTitle, appName: appName)
    }

    private func playCue(named name: String, volume: Float) {
        guard settings.playSounds else { return }
        if let sound = NSSound(named: NSSound.Name(name)) {
            sound.volume = volume
            sound.play()
        }
    }
}
