import AppKit
import PhotoArchiveCore
import QuickLook
import SwiftUI

/// Groups on the left, the items of the chosen group side by side on the right.
struct ReviewView: View {
    let category: ReviewCategory
    @Environment(AppModel.self) private var model
    @State private var selection: String?
    @State private var search = ""

    private var groups: [ReviewGroup] {
        let all = model.groups[category] ?? []
        guard !search.isEmpty else { return all }
        return all.filter { group in
            group.items.contains {
                $0.name.localizedStandardContains(search) || $0.folder.localizedStandardContains(search)
            }
        }
    }

    var body: some View {
        let groups = groups
        Group {
            if model.groups[category]?.isEmpty ?? true {
                emptyState
            } else {
                HSplitView {
                    list(groups)
                        .frame(minWidth: 230, idealWidth: 290, maxWidth: 420, maxHeight: .infinity)
                    Group {
                        if let group = groups.first(where: { $0.id == selection }) {
                            ComparisonView(category: category, group: group).id(group.id)
                        } else {
                            ContentUnavailableView("비교할 묶음을 고르세요", systemImage: category.symbol)
                        }
                    }
                    .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
                .searchable(text: $search, prompt: "이름 또는 폴더")
            }
        }
        .navigationTitle(category.title)
        .navigationSubtitle(model.groups[category].map { $0.isEmpty ? "" : "\($0.count.formatted())개 묶음" } ?? "")
        .toolbar { toolbar }
        .onAppear { selectFirst(groups) }
        .onChange(of: groups.map(\.id)) { selectFirst(self.groups) }
    }

    private func selectFirst(_ groups: [ReviewGroup]) {
        if !groups.contains(where: { $0.id == selection }) { selection = groups.first?.id }
    }

    private func list(_ groups: [ReviewGroup]) -> some View {
        List(groups, selection: $selection) { group in
            HStack(spacing: 10) {
                MediaThumbnail(url: group.items[0].previewURL, size: 44)
                    .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.title).lineLimit(1).truncationMode(.middle)
                    Text(["\(group.items.count)개", group.kindLabel].compactMap(\.self).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let count = model.marked[category]?[group.id]?.count {
                    Label("\(count)", systemImage: "trash")
                        .font(.caption).foregroundStyle(.red)
                        .accessibilityLabel("\(count)개 선택됨")
                }
            }
            .padding(.vertical, 2)
        }
        .overlay { if groups.isEmpty { ContentUnavailableView.search(text: search) } }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if category.isSimilar, model.hasComparedSimilar {
            ToolbarItem {
                @Bindable var model = model
                Picker("비슷한 정도", selection: $model.sensitivity) {
                    Text("아주 비슷한 것만").tag(SimilaritySensitivity.strict)
                    Text("기본").tag(SimilaritySensitivity.standard)
                    Text("더 넓게").tag(SimilaritySensitivity.broad)
                }
                .help("얼마나 비슷해야 한 묶음으로 볼지 정합니다")
                .disabled(model.isBusy)
                .onChange(of: model.sensitivity) { model.compareSimilar() }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.activity == .loading {
            ProgressView()
        } else if model.report == nil {
            ContentUnavailableView {
                Label("아직 검사하지 않았습니다", systemImage: "magnifyingglass")
            } description: {
                Text("폴더를 검사하면 결과가 여기에 표시됩니다.")
            } actions: {
                Button("폴더 검사") { model.scan() }.disabled(!model.canScan)
            }
        } else if category.isSimilar, !model.hasComparedSimilar {
            ContentUnavailableView {
                Label("비슷한 사진과 동영상 찾기", systemImage: category.symbol)
            } description: {
                Text("크기나 형식만 다른 파일, 연속으로 찍은 사진을 찾습니다. 이 Mac 안에서만 비교하며, 처음에는 시간이 걸릴 수 있습니다.")
            } actions: {
                Button("찾기 시작") { model.compareSimilar() }.disabled(model.isBusy)
            }
        } else {
            ContentUnavailableView {
                Label("\(category.title)이 없습니다", systemImage: "checkmark.circle")
            } description: {
                if category.isSimilar, model.unreadableSimilarCount > 0 {
                    Text("열 수 없어서 비교하지 못한 항목이 \(model.unreadableSimilarCount)개 있습니다.")
                }
            }
        }
    }

    private var actionBar: some View {
        let items = model.markedItems(category)
        return HStack {
            if items.isEmpty {
                Text("옮길 파일을 고르세요").foregroundStyle(.secondary)
            } else {
                let size = items.reduce(0) { $0 + $1.byteSize }.formatted(.byteCount(style: .file))
                Text("\(items.count.formatted())개 선택됨 · \(size)").monospacedDigit()
                Button("선택 해제") { model.clearMarks(category) }.buttonStyle(.link)
            }
            Spacer()
            if model.hasSuggestions(category) {
                Button("추천대로 모두 선택") { model.markSuggested(category) }
                    .help(category == .duplicates
                        ? "묶음마다 '남길 파일'만 두고 나머지를 선택합니다"
                        : "'남길 동영상'에 모두 들어 있는 것만 선택합니다")
            }
            Button("정리하기…") { model.prepareCleanup(category) }
                .buttonStyle(.borderedProminent)
                .disabled(items.isEmpty)
        }
        .disabled(model.isBusy)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

private struct ComparisonView: View {
    let category: ReviewCategory
    let group: ReviewGroup
    @Environment(AppModel.self) private var model
    @State private var previewed: URL?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(group.explanation).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 230, maximum: 420), spacing: 16, alignment: .top)], spacing: 16) {
                    ForEach(group.items) { item in
                        ItemCard(
                            item: item,
                            isMarked: model.isMarked(item, in: group, category),
                            canMark: model.canMark(item, in: group, category),
                            toggle: { model.toggle(item, in: group, category) },
                            preview: { previewed = item.previewURL }
                        )
                    }
                }
            }
            .padding(20)
        }
        .quickLookPreview($previewed, in: group.items.map(\.previewURL))
    }
}

private struct ItemCard: View {
    let item: ReviewItem
    let isMarked: Bool
    let canMark: Bool
    let toggle: () -> Void
    let preview: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: preview) {
                MediaThumbnail(url: item.previewURL, size: 420)
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)
                    .opacity(isMarked ? 0.45 : 1)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("크게 보기")
            .accessibilityLabel("\(item.name) 크게 보기")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(item.name)
                    if item.isLivePhoto {
                        Image(systemName: "livephoto").foregroundStyle(.secondary).help("Live Photo")
                            .accessibilityLabel("Live Photo")
                    }
                }
                Text(item.folder).lineLimit(1).truncationMode(.head).help(item.folder)
                Text(facts).lineLimit(1).monospacedDigit()
                if let date = item.captureDate { Text(date).monospacedDigit() }
                if let note = item.note { Text(note).foregroundStyle(.primary) }
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            HStack {
                if let reason = item.lockReason {
                    Label(reason, systemImage: "lock").foregroundStyle(.secondary)
                } else {
                    Toggle("정리하기", isOn: Binding(get: { isMarked }, set: { _ in toggle() }))
                        .toggleStyle(.checkbox)
                        .disabled(!canMark)
                        .help(canMark ? "" : "묶음마다 하나는 남겨야 합니다")
                }
                Spacer()
                if let highlight = item.highlight {
                    Label(highlight, systemImage: "star.fill").foregroundStyle(.tint)
                }
            }
            .font(.callout)
        }
        .padding(12)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isMarked ? AnyShapeStyle(.red) : AnyShapeStyle(.separator), lineWidth: isMarked ? 2 : 1)
        }
        .contextMenu {
            Button("크게 보기", action: preview)
            Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting(item.files) }
        }
    }

    private var facts: String {
        [
            item.dimensions,
            item.duration.map { Duration.seconds($0).formatted(.time(pattern: .minuteSecond)) },
            item.byteSize.formatted(.byteCount(style: .file)),
            item.files.count > (item.isLivePhoto ? 2 : 1) ? "사본 포함 파일 \(item.files.count)개" : nil
        ].compactMap(\.self).joined(separator: " · ")
    }
}
