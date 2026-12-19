import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

/// 여러 영상을 한 편으로 합치는 창: 고르고 → 순서를 정하고 → 화면 맞춤을 확인하고 → 타임라인을 만듭니다.
struct MergeVideosSheet: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss

    private struct Item: Identifiable, Equatable {
        let id = UUID()
        var info: MergeSourceInfo
    }

    private enum AspectChoice: String, CaseIterable, Identifiable {
        case auto, original, landscape, portrait, square
        var id: Self { self }
        var title: String {
            switch self {
            case .auto: "자동 추천"
            case .original: "첫 영상과 같게"
            case .landscape: "16:9 가로"
            case .portrait: "9:16 세로"
            case .square: "1:1 정사각"
            }
        }
    }

    @State private var items: [Item] = []
    @State private var selection: Set<Item.ID> = []
    @State private var thumbnails: [String: NSImage] = [:]
    @State private var loading = 0
    @State private var unreadable: [String] = []
    @State private var aspectChoice: AspectChoice = .auto
    @State private var fit: MixedSourceFit = .blurFill
    @State private var dissolve = false
    @State private var replaceTimeline = true
    @State private var isDropTargeted = false

    private var sources: [MergeSourceInfo] { items.map(\.info) }

    private var aspect: VideoEditAspectPreset {
        switch aspectChoice {
        case .auto: VideoMergePlanner.recommendedAspect(for: sources)
        case .original: .original
        case .landscape: .landscape16x9
        case .portrait: .shortForm9x16
        case .square: .square1x1
        }
    }

    private var isMixed: Bool { !VideoMergePlanner.isUniform(sources) }
    private var totalDuration: Double { sources.reduce(0) { $0 + $1.duration } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(alignment: .top, spacing: 0) {
                fileList
                    .frame(minWidth: 380, idealWidth: 420)
                Divider()
                settings
                    .frame(width: 320)
            }
            Divider()
            footer
        }
        .frame(width: 800, height: 580)
        .task {
            if items.isEmpty {
                replaceTimeline = editor.mergeShouldReplaceByDefault
                fit = editor.project.mixedSourceFit
                await add(editor.pendingMergeURLs)
                editor.pendingMergeURLs = []
            }
        }
    }

    // MARK: - 머리

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.stack.badge.plus")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("여러 영상 합치기").font(.headline)
                Text("순서대로 이어 붙여 한 편으로 만듭니다. 크기·방향이 달라도 한 화면에 맞춰 줍니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("영상 추가…", systemImage: "plus") {
                let urls = VideoEditorModel.chooseMergeFiles()
                Task { await add(urls) }
            }
            .keyboardShortcut("o", modifiers: .command)
        }
        .padding(16)
    }

    // MARK: - 목록

    @ViewBuilder private var fileList: some View {
        Group {
            if items.isEmpty && loading == 0 {
                ContentUnavailableView {
                    Label("합칠 영상을 넣어 주세요", systemImage: "film.stack")
                } description: {
                    Text("Finder에서 영상이나 폴더를 여기로 끌어 놓거나 ‘영상 추가…’를 누르세요.")
                } actions: {
                    Button("영상 고르기…") {
                        let urls = VideoEditorModel.chooseMergeFiles()
                        Task { await add(urls) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Menu("정렬", systemImage: "arrow.up.arrow.down") {
                            ForEach(MergeOrder.allCases.filter { $0 != .asAdded }) { order in
                                Button(order.title) { sort(by: order) }
                            }
                            Button("거꾸로") { withAnimation(.snappy) { items.reverse() } }
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                        Spacer()
                        if loading > 0 {
                            ProgressView().controlSize(.small)
                            Text("영상 \(loading)개 확인 중…").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("끌어서 순서를 바꿀 수 있습니다").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    List(selection: $selection) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            row(index: index, item: item)
                                .tag(item.id)
                                .contextMenu {
                                    Button("맨 앞으로") { move(item.id, to: 0) }
                                    Button("맨 뒤로") { move(item.id, to: items.count - 1) }
                                    Divider()
                                    Button("목록에서 빼기", role: .destructive) { remove([item.id]) }
                                }
                        }
                        .onMove { from, to in withAnimation(.snappy) { items.move(fromOffsets: from, toOffset: to) } }
                        .onDelete { offsets in remove(Set(offsets.map { items[$0].id })) }
                    }
                    .listStyle(.inset)
                    .onDeleteCommand { remove(selection) }
                    notesPanel
                }
            }
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .padding(6)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task { await add(urls) }
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    /// 합치기 전에 알아야 할 점: 목록 바로 아래에 두어 스크롤 없이 보이게 합니다.
    @ViewBuilder private var notesPanel: some View {
        let notes = VideoMergePlanner.review(sources, aspect: aspect, fit: fit)
            + unreadable.map { MergeNote(level: .warn, text: "열 수 없는 파일이라 뺐습니다: \($0)") }
        if !notes.isEmpty {
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(notes) { note in
                        Label {
                            Text(note.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: note.level == .warn ? "exclamationmark.triangle.fill" : "info.circle")
                                .foregroundStyle(note.level == .warn ? Color.orange : Color.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(maxHeight: 150)
            .background(.quaternary.opacity(0.4))
        }
    }

    private func row(index: Int, item: Item) -> some View {
        let info = item.info
        return HStack(spacing: 10) {
            Text("\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .trailing)
            thumbnail(for: info)
            VStack(alignment: .leading, spacing: 2) {
                Text(info.displayName).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 6) {
                    Text("\(info.width)×\(info.height) · \(info.shapeTitle) · \(Int(info.fps.rounded()))fps")
                    Text(VideoEditorModel.formatTimestamp(info.duration))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if info.rotation != 0 {
                Image(systemName: "rotate.right")
                    .foregroundStyle(.secondary)
                    .help("휴대폰 회전 정보(\(info.rotation)°)가 있어 바로 세워 붙입니다")
            }
            if !info.hasAudio {
                Image(systemName: "speaker.slash")
                    .foregroundStyle(.orange)
                    .help("소리가 없는 영상입니다")
            }
            Button {
                remove([item.id])
            } label: {
                Label("빼기", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("목록에서 빼기")
        }
        .padding(.vertical, 2)
    }

    private func thumbnail(for info: MergeSourceInfo) -> some View {
        let box = CGSize(width: 64, height: 36)
        let place = VideoMergePlanner.placement(sourceWidth: Double(info.width), sourceHeight: Double(info.height),
                                                canvasWidth: box.width, canvasHeight: box.height, fit: .fit)
        return ZStack {
            RoundedRectangle(cornerRadius: 4).fill(.quaternary)
            if let image = thumbnails[info.path] {
                Image(nsImage: image)
                    .resizable()
                    .frame(width: place.width, height: place.height)
            } else {
                Image(systemName: "film").foregroundStyle(.tertiary)
            }
        }
        .frame(width: box.width, height: box.height)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    // MARK: - 설정

    private var settings: some View {
        Form {
            Section("화면") {
                Picker("출력 비율", selection: $aspectChoice) {
                    ForEach(AspectChoice.allCases) { Text($0.title).tag($0) }
                }
                if !items.isEmpty {
                    let canvas = VideoMergePlanner.canvas(for: sources, aspect: aspect)
                    LabeledContent("결과 화면") {
                        Text("\(canvas.width)×\(canvas.height)").monospacedDigit()
                    }
                }
                Picker("모양이 다를 때", selection: $fit) {
                    ForEach(MixedSourceFit.allCases) { Text($0.title).tag($0) }
                }
                .disabled(!isMixed && !items.isEmpty)
            }
            Section("이어 붙이기") {
                Toggle("영상 사이 디졸브(0.5초)", isOn: $dissolve)
                Picker("타임라인", selection: $replaceTimeline) {
                    Text("새로 만들기(교체)").tag(true)
                    Text("지금 타임라인 끝에 붙이기").tag(false)
                }
                .pickerStyle(.radioGroup)
                .disabled(editor.project.clips.isEmpty)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 바닥

    private var footer: some View {
        HStack(spacing: 12) {
            if !items.isEmpty {
                Text("\(items.count)개 · 총 \(VideoEditorModel.formatTimestamp(totalDuration))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("취소", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(replaceTimeline || editor.project.clips.isEmpty ? "합쳐서 타임라인 만들기" : "타임라인 끝에 붙이기") {
                editor.applyMerge(sources, aspect: aspect, fit: fit,
                                  transition: dissolve ? VideoClipTransition(type: .crossDissolve, duration: 0.5) : VideoClipTransition(),
                                  replaceTimeline: replaceTimeline || editor.project.clips.isEmpty)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(items.isEmpty || loading > 0)
        }
        .padding(16)
    }

    // MARK: - 동작

    private func add(_ urls: [URL]) async {
        let files = VideoEditorModel.expandMergeURLs(urls)
        guard !files.isEmpty else { return }
        loading += files.count
        for url in files {
            if let info = await MergeSourceProbe.info(url: url), info.duration > 0.05 {
                withAnimation(.snappy) { items.append(Item(info: info)) }
                loadThumbnail(info)
            } else {
                unreadable.append(url.lastPathComponent)
            }
            loading -= 1
        }
    }

    private func loadThumbnail(_ info: MergeSourceInfo) {
        guard thumbnails[info.path] == nil else { return }
        Task {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: info.path)))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 160, height: 160)
            let time = CMTime(seconds: min(1, info.duration / 3), preferredTimescale: 600)
            if let cg = try? await generator.image(at: time).image {
                thumbnails[info.path] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }

    private func sort(by order: MergeOrder) {
        let sorted = VideoMergePlanner.ordered(sources, by: order)
        var pool = items
        var result: [Item] = []
        for info in sorted {
            if let index = pool.firstIndex(where: { $0.info == info }) { result.append(pool.remove(at: index)) }
        }
        withAnimation(.snappy) { items = result + pool }
    }

    private func move(_ id: Item.ID, to target: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        withAnimation(.snappy) {
            let item = items.remove(at: index)
            items.insert(item, at: min(max(0, target), items.count))
        }
    }

    private func remove(_ ids: Set<Item.ID>) {
        withAnimation(.snappy) { items.removeAll { ids.contains($0.id) } }
        selection.subtract(ids)
    }
}
