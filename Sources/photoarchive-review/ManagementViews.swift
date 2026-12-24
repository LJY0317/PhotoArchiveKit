import AppKit
import PhotoArchiveCore
import SwiftUI

/// Whether the stored files are still what they were, and what a scan leaves out.
struct ConditionView: View {
    @Environment(AppModel.self) private var model
    @State private var accepting: IntegrityFinding?

    var body: some View {
        Form {
            Section {
                if model.findings.isEmpty {
                    Label("이상한 변화가 발견되지 않았습니다", systemImage: "checkmark.circle")
                }
                ForEach(model.findings) { finding in
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading) {
                            Text(finding.fileURL.lastPathComponent)
                            Text(finding.fileURL.deletingLastPathComponent().path)
                                .font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.head)
                        }
                        Spacer()
                        Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([finding.fileURL]) }
                        Button("괜찮음…") { accepting = finding }
                    }
                }
                HStack {
                    Text("파일이 많으면 오래 걸립니다.")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Button("모든 파일 확인") { model.verifyContents() }.disabled(!model.canScan)
                }
            } header: {
                Text("파일 손상")
            } footer: {
                Text("수정 날짜는 그대로인데 내용이 달라진 파일입니다. 손상되었거나 다른 앱이 고쳤을 수 있습니다.")
            }

            Section {
                let folders = (model.report?.roots ?? []).filter { $0.excludedFileCount > 0 }
                if folders.isEmpty, model.skippedLibraries.isEmpty {
                    Text("제외된 파일이 없습니다").foregroundStyle(.secondary)
                }
                ForEach(folders, id: \.rootID) { folder in
                    LabeledContent(folder.label) {
                        Text(Self.summary(folder.excludedFileCounts)).textSelection(.enabled)
                    }
                }
                ForEach(model.skippedLibraries, id: \.self) { path in
                    LabeledContent(path) { Text("사진 앱 보관함") }
                }
            } header: {
                Text("검사에서 제외된 파일")
            } footer: {
                Text("사진 앱 보관함의 사진은 원본을 내보내면 검사할 수 있습니다.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("파일 상태")
        .confirmationDialog(
            "이 파일의 지금 내용을 정상으로 볼까요?",
            isPresented: Binding(get: { accepting != nil }, set: { if !$0 { accepting = nil } }),
            presenting: accepting
        ) { finding in
            Button("정상으로 보기") { model.accept(finding) }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("앞으로 지금 내용을 기준으로 비교합니다. 파일은 바뀌지 않습니다.")
        }
    }

    private static func summary(_ counts: [String: Int]) -> String {
        let sorted = counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
        let shown = sorted.prefix(6).map { "\($0.key.isEmpty ? "확장자 없음" : $0.key.uppercased()) \($0.value.formatted())개" }
        let rest = sorted.dropFirst(6).reduce(0) { $0 + $1.value }
        return (shown + (rest > 0 ? ["그 밖에 \(rest.formatted())개"] : [])).joined(separator: ", ")
    }
}

struct FoldersView: View {
    @Environment(AppModel.self) private var model
    @State private var isAdding = false
    @State private var removing: RegisteredRootReport?

    var body: some View {
        Form {
            Section {
                ForEach(model.roots, id: \.rootID) { root in
                    FolderRow(root: root) { removing = root }
                }
                Button("폴더 추가…", systemImage: "plus") { isAdding = true }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("**기본** — 겹치는 파일을 정리합니다.")
                    Text("**우선 보관** — 이 폴더의 파일을 먼저 남깁니다.")
                    Text("**잠금** — 비교만 하고 옮기지 않습니다.")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .disabled(model.isBusy)
        .navigationTitle("폴더 관리")
        .dropDestination(for: URL.self) { urls, _ in
            let folders = urls.filter(\.hasDirectoryPath)
            if !folders.isEmpty, !model.isBusy { model.addFolders(folders) }
            return !folders.isEmpty
        }
        .fileImporter(isPresented: $isAdding, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { model.addFolders(urls) }
        }
        .confirmationDialog(
            "'\(removing?.label ?? "")' 폴더를 목록에서 뺄까요?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { root in
            Button("목록에서 빼기", role: .destructive) { model.removeFolder(root) }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text("폴더와 안의 파일은 그대로 남습니다.")
        }
    }
}

private struct FolderRow: View {
    let root: RegisteredRootReport
    let remove: () -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 12) {
            Toggle("검사에 포함", isOn: Binding(
                get: { root.state == .active },
                set: { model.setIncluded($0, for: root) }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .help("검사에 포함")

            VStack(alignment: .leading) {
                Text(root.label)
                Text(root.canonicalPath)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(root.canonicalPath)
            }
            Spacer()
            if root.isAvailable {
                Text("파일 \(root.currentResourceCount.formatted())개")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            } else {
                Label("연결 안 됨", systemImage: "externaldrive.badge.xmark")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Picker("용도", selection: Binding(
                get: { root.usageRole.userPurpose },
                set: { model.setPurpose($0, for: root) }
            )) {
                Text("기본").tag(RootUserPurpose.standard)
                Text("우선 보관").tag(RootUserPurpose.archive)
                Text("잠금").tag(RootUserPurpose.readOnly)
            }
            .labelsHidden()
            // As wide as the longest purpose, so the column before it lines up in every row.
            .frame(width: 110, alignment: .trailing)
            Menu {
                Button("Finder에서 보기") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root.canonicalPath)])
                }
                .disabled(!root.isAvailable)
                Button("목록에서 빼기…", role: .destructive, action: remove)
            } label: {
                Label("더 보기", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }
}
