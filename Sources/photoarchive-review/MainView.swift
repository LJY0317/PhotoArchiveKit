import PhotoArchiveCore
import SwiftUI

struct MainView: View {
    enum Screen: Hashable {
        case review(ReviewCategory)
        case condition
        case folders
    }

    @Environment(AppModel.self) private var model
    @State private var screen: Screen? = .review(.duplicates)

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            List(selection: $screen) {
                Section("정리") {
                    ForEach(ReviewCategory.allCases) { category in
                        Label(category.title, systemImage: category.symbol)
                            .badge(model.groups[category]?.count ?? 0)
                            .tag(Screen.review(category))
                    }
                }
                Section("관리") {
                    Label("보관 상태", systemImage: "checkmark.shield")
                        .badge(model.findings.count)
                        .tag(Screen.condition)
                    Label("폴더", systemImage: "folder")
                        .badge(model.roots.count)
                        .tag(Screen.folders)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 215, max: 300)
            .safeAreaInset(edge: .bottom) { ActivityStatus() }
        } detail: {
            Group {
                switch screen ?? .review(.duplicates) {
                case let .review(category):
                    if model.roots.isEmpty, model.activity != .loading {
                        ContentUnavailableView {
                            Label("폴더를 추가해 시작하세요", systemImage: "folder.badge.plus")
                        } description: {
                            Text("사진과 동영상이 있는 폴더를 고르면 겹치는 파일을 찾아 줍니다. 검사만으로는 파일이 바뀌지 않습니다.")
                        } actions: {
                            Button("폴더 화면 열기") { screen = .folders }
                        }
                    } else {
                        ReviewView(category: category).id(category)
                    }
                case .condition: ConditionView()
                case .folders: FoldersView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("폴더 검사", systemImage: "arrow.clockwise") { model.scan() }
                        .help("추가한 폴더에서 바뀐 내용을 다시 찾습니다")
                        .disabled(!model.canScan)
                }
            }
        }
        .alert("완료하지 못했습니다", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("확인") {}
        } message: {
            Text(model.errorMessage ?? "")
        }
        .confirmationDialog(
            "선택한 파일을 옮길까요?",
            isPresented: Binding(
                get: { model.pendingCleanup != nil },
                set: { if !$0 { model.pendingCleanup = nil } }
            ),
            presenting: model.pendingCleanup
        ) { pending in
            Button("\(AppModel.destinationPhrase(pending.summary)) 옮기기", role: .destructive) {
                model.confirmCleanup(pending)
            }
            Button("취소", role: .cancel) {}
        } message: { pending in
            Text(Self.explanation(of: pending))
        }
    }

    private static func explanation(of pending: AppModel.PendingCleanup) -> String {
        let summary = pending.summary
        let size = summary.totalBytes.formatted(.byteCount(style: .file))
        let base = "파일 \(summary.resourceCount)개(\(size))를 \(AppModel.destinationPhrase(summary)) 옮깁니다."
        return pending.category.isSimilar
            ? base + " 남는 파일과 비슷하지만 똑같지는 않으니, 필요한 파일이 없는지 확인하세요."
            : base + " 묶음마다 똑같은 파일이 남습니다."
    }
}

/// What the app is doing now, at the bottom of the sidebar.
private struct ActivityStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let activity = model.activity {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(activity.title).font(.callout)
                    Spacer()
                    if model.canCancel {
                        Button("중지", systemImage: "xmark.circle.fill") { model.cancel() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("중지")
                    }
                }
                if let progress = model.progress, let total = progress.totalUnitCount, total > 0 {
                    ProgressView(value: Double(min(progress.completedUnitCount, total)), total: Double(total))
                    Text("\(progress.completedUnitCount.formatted()) / \(total.formatted())")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .padding(12)
        } else if let notice = model.notice {
            Text(notice)
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
    }
}
