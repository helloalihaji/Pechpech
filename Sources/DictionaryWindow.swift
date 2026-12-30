import AppKit
import SwiftUI

private struct DictionaryRootView: View {
    var dictionary: CustomDictionaryStore
    let initialUseWindowContext: Bool
    let onToggleWindowContext: (Bool) -> Void
    let onOpenFile: () -> Void
    let onClose: () -> Void

    @State private var draftText: String
    @State private var useWindowContext: Bool
    @State private var savedBanner = false

    init(
        dictionary: CustomDictionaryStore,
        initialUseWindowContext: Bool,
        onToggleWindowContext: @escaping (Bool) -> Void,
        onOpenFile: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.dictionary = dictionary
        self.initialUseWindowContext = initialUseWindowContext
        self.onToggleWindowContext = onToggleWindowContext
        self.onOpenFile = onOpenFile
        self.onClose = onClose
        self._draftText = State(initialValue: dictionary.rawText)
        self._useWindowContext = State(initialValue: initialUseWindowContext)
    }

    private var parsedCount: Int {
        CustomDictionaryStore.parseTerms(from: draftText).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Custom Dictionary & Context Biasing")
                    .font(.system(size: 14, weight: .semibold))
                Text("Add names, brands, Persian compounds, or English tech terms (one per line or comma-separated). TinyASR boosts these terms during recognition.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $draftText)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .padding(8)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                    }

                if draftText.isEmpty {
                    Text("Example:\nPechpech\nFigma\nSupabase\nعلیرضا\nاپن‌کد")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
            }
            .frame(minHeight: 190)

            Toggle("Also boost words from the active window title (chat/contact/repo name)", isOn: $useWindowContext)
                .font(.system(size: 12.5))
                .onChange(of: useWindowContext) { _, newValue in
                    onToggleWindowContext(newValue)
                }

            Divider()

            HStack(spacing: 10) {
                Text("\(parsedCount) active term\(parsedCount == 1 ? "" : "s")")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)

                if savedBanner {
                    Label("Saved", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.green)
                }

                Spacer()

                Button("Open File", action: onOpenFile)
                    .buttonStyle(.link)
                    .font(.system(size: 12))

                Button("Save") {
                    dictionary.save(rawText: draftText)
                    savedBanner = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.5))
                        savedBanner = false
                    }
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Done") {
                    dictionary.save(rawText: draftText)
                    onClose()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(minWidth: 460, minHeight: 360)
        .onChange(of: dictionary.rawText) { _, latest in
            if draftText != latest {
                draftText = latest
            }
        }
    }
}

@MainActor
final class DictionaryWindowController {
    private var window: NSWindow?

    func show(coordinator: FlowCoordinator) {
        coordinator.dictionary.reload()

        let root = DictionaryRootView(
            dictionary: coordinator.dictionary,
            initialUseWindowContext: coordinator.settings.useWindowContext,
            onToggleWindowContext: { enabled in
                coordinator.settings.useWindowContext = enabled
            },
            onOpenFile: {
                let url = coordinator.dictionary.fileURL
                if !FileManager.default.fileExists(atPath: url.path) {
                    coordinator.dictionary.save(rawText: coordinator.dictionary.rawText)
                }
                NSWorkspace.shared.open(url)
            },
            onClose: { [weak self] in
                self?.window?.close()
            }
        )

        if let existing = window {
            existing.contentView = NSHostingView(rootView: root)
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingView(rootView: root)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 390),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.title = "Pechpech · Custom Dictionary"
        w.contentView = hosting
        w.center()
        w.isReleasedWhenClosed = false
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    func close() {
        window?.close()
    }
}
