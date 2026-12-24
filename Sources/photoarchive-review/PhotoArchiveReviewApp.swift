import AppKit
import PhotoArchiveCore
import SwiftUI

@main
struct PhotoArchiveReviewApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("PhotoArchiveKit", id: "main") {
            MainView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 560)
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(after: .sidebar) {
                Button("폴더 검사") { model.scan() }
                    .keyboardShortcut("r")
                    .disabled(!model.canScan)
            }
        }

        Settings { SettingsView().environment(model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when the executable is started without its bundle, as in `swift run`.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var cacheSize: Int64?
    @State private var settings = (try? PhotoArchiveSettingsStore.load()) ?? PhotoArchiveSettings()
    @State private var isChoosingFolder = false
    @State private var errorMessage: String?

    var body: some View {
        Form {
            Picker("정리한 파일을 보낼 곳", selection: Binding(
                get: { settings.duplicateCleanupDestination.kind },
                set: { kind in
                    if kind == .systemTrash { save(.systemTrash) } else { isChoosingFolder = true }
                }
            )) {
                Text("휴지통").tag(DuplicateCleanupDestinationKind.systemTrash)
                Text("지정한 폴더").tag(DuplicateCleanupDestinationKind.customQuarantine)
            }
            .pickerStyle(.radioGroup)

            if let path = settings.duplicateCleanupDestination.path {
                LabeledContent("폴더") {
                    HStack {
                        Text(path).lineLimit(1).truncationMode(.middle).help(path)
                        Button("변경…") { isChoosingFolder = true }
                    }
                }
            }
            LabeledContent {
                HStack {
                    Text(cacheSize?.formatted(.byteCount(style: .file)) ?? "").monospacedDigit()
                    Button("비우기") { model.clearSimilarityCache() }
                        .disabled(model.isBusy || (cacheSize ?? 0) == 0)
                }
            } label: {
                Text("저장된 비교 결과")
                Text("비우면 다음에 찾을 때 다시 분석합니다.")
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: model.activity) { cacheSize = await model.similarityCacheSize() }
        .fileImporter(isPresented: $isChoosingFolder, allowedContentTypes: [.folder]) { result in
            if case let .success(url) = result { save(.customQuarantine(path: url.path)) }
        }
    }

    private func save(_ destination: DuplicateCleanupDestinationSetting) {
        var next = settings
        next.duplicateCleanupDestination = destination
        do {
            try PhotoArchiveSettingsStore.save(next)
            settings = next
            model.movesToTrash = destination.kind == .systemTrash
            errorMessage = nil
        } catch {
            errorMessage = UserMessage.text(for: error)
        }
    }
}
