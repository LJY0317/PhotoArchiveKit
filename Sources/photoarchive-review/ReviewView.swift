import AppKit
import PhotoArchiveCore
import QuickLook
import SwiftUI

/// Groups on the left, the items of the chosen group side by side on the right.
struct ReviewView: View {
    let category: ReviewCategory
    let pane: FocusState<Pane?>.Binding
    @Environment(AppModel.self) private var model
    @State private var selection: String?
    /// Where the chosen group was, so that its neighbour follows when it is gone.
    @State private var position = 0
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
                // Below the split, not inset into it: a split does not pass the inset on, so the bar would cover the last rows.
                VStack(spacing: 0) {
                    HSplitView {
                        list(groups)
                            .frame(minWidth: 260, idealWidth: 320, maxWidth: 360, maxHeight: .infinity)
                        // One lasting view, or the split would be laid out anew for every group.
                        ZStack {
                            if let group = groups.first(where: { $0.id == selection }) {
                                ComparisonView(category: category, group: group).id(group.id)
                            } else {
                                ContentUnavailableView("비교할 묶음을 고르세요", systemImage: category.symbol)
                            }
                        }
                        .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                    }
                    actionBar
                }
                .searchable(text: $search, prompt: "이름 또는 폴더")
            }
        }
        .navigationTitle(category.title)
        .navigationSubtitle(model.groups[category].map { $0.isEmpty ? "" : "\($0.count.formatted())개 묶음" } ?? "")
        .toolbar { toolbar }
        .onChange(of: groups.map(\.id), initial: true) { _, ids in
            guard !ids.isEmpty else { return }
            if let index = ids.firstIndex(where: { $0 == selection }) {
                position = index
            } else {
                selection = ids[min(position, ids.count - 1)]
            }
        }
        .onChange(of: selection) {
            position = self.groups.firstIndex { $0.id == selection } ?? position
        }
    }

    private func list(_ groups: [ReviewGroup]) -> some View {
        List(groups, selection: $selection) { group in
            HStack(spacing: 10) {
                // Larger than the frame, so a cropped wide picture stays sharp.
                MediaThumbnail(url: group.items[0].previewURL, size: 80, fills: true)
                    .frame(width: 44, height: 44)
                    .clipShape(.rect(cornerRadius: 6))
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
        .focused(pane, equals: .groups)
        .onKeyPress(.leftArrow) {
            pane.wrappedValue = .sidebar
            return .handled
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
                Text("폴더를 검사하면 결과가 표시됩니다.")
            } actions: {
                Button("폴더 검사") { model.scan() }.disabled(!model.canScan)
            }
        } else if category.isSimilar, !model.hasComparedSimilar {
            ContentUnavailableView {
                Label("비슷한 사진과 동영상 찾기", systemImage: category.symbol)
            } description: {
                Text("처음에는 시간이 걸릴 수 있습니다.")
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
            Button("추천대로 모두 선택") { model.markSuggested(category) }
                .disabled(!model.hasSuggestions(category))
                .help(model.hasSuggestions(category) ? category.suggestionHelp : "추천할 것이 없습니다")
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
    @State private var size = CGSize.zero
    @State private var details: [String: MediaDetails] = [:]
    /// Shared by all groups, so moving through the list keeps the information open.
    @AppStorage("showsItemInfo") private var showsInfo = false

    private static let spacing: CGFloat = 16
    private static let margin: CGFloat = 20

    /// Always leaves room for a scroll bar that takes up space, so cards keep their size when it comes and goes.
    private var contentWidth: CGFloat {
        let isOverlay = NSScroller.preferredScrollerStyle == .overlay
        return max(0, size.width - (isOverlay ? 0 : NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)))
    }

    private var columnCount: Int {
        let fitting = Int((contentWidth - 2 * Self.margin + Self.spacing) / (230 + Self.spacing))
        return max(1, min(fitting, group.items.count))
    }

    /// Pictures that fit in one row use the height of the window, so details can be compared.
    private var pictureHeight: CGFloat {
        guard group.items.count <= columnCount else { return 220 }
        let count = CGFloat(columnCount)
        let cardWidth = (contentWidth - 2 * Self.margin - (count - 1) * Self.spacing) / count
        return max(220, min(size.height - 286, cardWidth, 640))
    }

    var body: some View {
        let info = showsInfo ? ItemInfo.compare(group.items, details, in: category) : [:]
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(group.explanation).foregroundStyle(.secondary)
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.flexible(minimum: 0, maximum: 680), spacing: Self.spacing, alignment: .top),
                        count: columnCount
                    ),
                    alignment: .leading, spacing: Self.spacing
                ) {
                    ForEach(group.items) { item in card(item, info[item.id]) }
                }
            }
            .padding(Self.margin)
            .frame(maxWidth: size == .zero ? .infinity : contentWidth)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .task(id: group) {
            for item in group.items where !Task.isCancelled {
                details[item.id] = await MediaDetails.read(item.previewURL)
            }
        }
        .quickLookPreview($previewed, in: group.items.map(\.previewURL))
    }

    /// Kinds of facts that are not the same on every card.
    private var differing: Set<ReviewFact.Kind> {
        let facts = group.items.map { Set($0.facts(details[$0.id], in: category).joined()) }
        guard let first = facts.first, group.items.allSatisfy({ details[$0.id] != nil }) else { return [] }
        let shared = facts.reduce(first) { $0.intersection($1) }
        return Set(facts.joined().filter { !shared.contains($0) }.map(\.kind))
    }

    private func card(_ item: ReviewItem, _ info: ItemInfo?) -> some View {
        ItemCard(
            item: item,
            facts: item.facts(details[item.id], in: category),
            differing: differing,
            info: info,
            pictureHeight: pictureHeight,
            showsNote: group.items.contains { $0.note != nil },
            isMarked: model.isMarked(item, in: group, category),
            canMark: model.canMark(item, in: group, category),
            toggleInfo: { showsInfo.toggle() },
            toggle: { model.toggle(item, in: group, category) },
            preview: { previewed = item.previewURL },
            remove: { model.prepareCleanup(of: item, in: group, category) }
        )
    }
}

private struct ItemCard: View {
    let item: ReviewItem
    let facts: [[ReviewFact]]
    let differing: Set<ReviewFact.Kind>
    /// Set while the information of this group is unfolded.
    let info: ItemInfo?
    let pictureHeight: CGFloat
    /// Keeps cards of one group equally tall when only some have a note.
    let showsNote: Bool
    let isMarked: Bool
    let canMark: Bool
    let toggleInfo: () -> Void
    let toggle: () -> Void
    let preview: () -> Void
    let remove: () -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: preview) {
                MediaThumbnail(url: item.previewURL, size: 640)
                    .frame(maxWidth: .infinity)
                    .frame(height: pictureHeight)
                    .opacity(isMarked ? 0.45 : 1)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("크게 보기")
            .accessibilityLabel("\(item.name) 크게 보기")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name).fontWeight(.medium).foregroundStyle(.primary).lineLimit(1).truncationMode(.middle).help(item.name)
                    if item.isLivePhoto {
                        Image(systemName: "livephoto").foregroundStyle(.secondary).help("Live Photo")
                            .accessibilityLabel("Live Photo")
                    }
                }
                Text(item.folder).lineLimit(1).truncationMode(.head).help(item.folder)
                ForEach(facts, id: \.self) { line in
                    text(of: line).lineLimit(1).monospacedDigit().help(line.map(\.text).joined(separator: " · "))
                }
                if showsNote { Text(item.note ?? " ").lineLimit(1).foregroundStyle(.primary).help(item.note ?? "") }
            }
            .font(.callout)
            .foregroundStyle(.secondary)

            Button(action: toggleInfo) {
                HStack(spacing: 4) {
                    Image(systemName: info == nil ? "chevron.right" : "chevron.down").imageScale(.small).frame(width: 12)
                    Text(infoTitle)
                }
                .foregroundStyle(.secondary)
                // The whole row: a click just beside the text would mark the card for cleanup.
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 5)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .font(.callout)
            .padding(.vertical, -5)
            if let info { ItemInfoView(info: info) }

            HStack {
                if let reason = item.lockReason {
                    Label(reason, systemImage: "lock").foregroundStyle(.secondary).help(hint)
                } else {
                    Toggle("정리하기", isOn: Binding(get: { isMarked }, set: { _ in toggle() }))
                        .toggleStyle(.checkbox)
                        .disabled(!canMark)
                        .help(hint)
                }
                Spacer()
                if let highlight = item.highlight {
                    Label(highlight, systemImage: "star.fill").foregroundStyle(.tint)
                }
            }
            .lineLimit(1)
            .frame(height: 20)
            .font(.callout)
        }
        .padding(12)
        .background(.background.secondary, in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(isMarked ? AnyShapeStyle(.red) : AnyShapeStyle(.separator), lineWidth: isMarked ? 2 : 1)
        }
        .contentShape(.rect(cornerRadius: 12))
        .onTapGesture(perform: toggle)
        .contextMenu {
            Button("크게 보기", action: preview)
            Button(infoTitle, action: toggleInfo)
            Button("열기") { NSWorkspace.shared.open(item.previewURL) }
            Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting(item.files) }
            Divider()
            ShareLink("공유…", items: item.files)
            Button("이름 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.name, forType: .string)
            }
            Divider()
            Button(isMarked ? "정리할 항목에서 빼기" : "정리할 항목으로 선택", action: toggle).disabled(!canMark)
            Button(model.movesToTrash ? "휴지통으로 이동…" : "지정한 폴더로 이동…", role: .destructive, action: remove).disabled(!canMark)
        }
    }

    private var infoTitle: String { info == nil ? "자세한 정보 보기" : "자세한 정보 접기" }

    private var hint: String {
        if let reason = item.lockReason {
            return "\(reason)에 있어 옮기지 않습니다. 용도는 '폴더 관리'에서 바꿀 수 있습니다."
        }
        return canMark ? "" : "묶음마다 하나는 남겨야 합니다"
    }

    /// An empty line keeps its height, so cards stay level while details are being read.
    private func text(of line: [ReviewFact]) -> Text {
        guard let first = line.first else { return Text(verbatim: " ") }
        func styled(_ fact: ReviewFact) -> Text {
            differing.contains(fact.kind) ? Text(fact.text).bold().foregroundStyle(.primary) : Text(fact.text)
        }
        return line.dropFirst().reduce(styled(first)) { Text("\($0) · \(styled($1))") }
    }
}
