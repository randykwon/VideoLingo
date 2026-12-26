import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

/// 인물 탭의 "얼굴로 영상 찾기". 얼굴을 지정하면 그 사람이 나오는 영상과 클립 번호, 시각을 보여 줍니다.
struct FaceFinderSection: View {
    let editor: VideoEditorModel
    @State private var expanded: Set<String> = []
    @State private var isDropTarget = false

    private static let firstTimes = 6
    private var finder: FaceFinderModel { editor.faceFinder }
    private var models: FaceModelManager { .shared }
    private var blocked: Bool { finder.running || editor.isScanningPeople || editor.isExporting }

    var body: some View {
        @Bindable var finder = finder
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("얼굴로 영상 찾기", systemImage: "person.crop.badge.magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if !finder.target.isEmpty || !finder.choices.isEmpty {
                    Button("지우기") { finder.clear() }.buttonStyle(.borderless).font(.caption)
                        .help("지정한 얼굴과 결과를 지웁니다.")
                }
            }

            HStack(spacing: 8) {
                Button { finder.pickFromPreview(editor) } label: {
                    Label("화면에서 얼굴 지정", systemImage: "person.crop.rectangle").frame(maxWidth: .infinity)
                }
                .disabled(blocked || editor.project.clips.isEmpty)
                .help("지금 재생 위치의 화면에 보이는 얼굴을 골라, 그 사람이 나오는 영상을 모두 찾습니다.")
                Button("사진…") { finder.pickPhoto(editor) }
                    .disabled(blocked)
                    .help("얼굴 사진을 골라 찾습니다. 사진을 이곳에 끌어다 놓아도 됩니다.")
            }
            .buttonStyle(.bordered)

            if editor.project.mediaBin.contains(where: { !$0.isImage }) {
                Toggle("미디어 빈 영상도 찾기", isOn: $finder.includeMediaBin)
                    .toggleStyle(.checkbox).font(.caption).disabled(finder.running)
            }

            if !models.hasInstalledCoreMLModel { modelNotice }

            if !finder.choices.isEmpty { choices }
            if finder.running {
                HStack {
                    ProgressView(value: finder.progress)
                    Button("중지", role: .cancel) { finder.cancel() }
                }
            }
            if !finder.status.isEmpty {
                Text(finder.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let error = finder.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !finder.target.isEmpty { results }
        }
        .controlSize(.small)
        .padding(10)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            if isDropTarget { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !blocked, let url = urls.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }) else { return false }
            finder.pickPhoto(url, editor)
            return true
        } isTargeted: { isDropTarget = $0 }
    }

    /// 얼굴 전용 모델이 없으면 같은 사람을 많이 놓칩니다.
    private var modelNotice: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("얼굴 전용 모델이 없어 많은 영상을 놓칠 수 있습니다.", systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if models.isInstalling {
                ProgressView(value: models.installProgress)
                Text(models.installStatus).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
            } else if let model = FaceModelManager.catalog.first(where: { $0.id == "SFace" }) {
                Button("얼굴 모델 설치 (\(model.sizeNote))") { models.downloadAndInstallCatalogModel(model) }
                    .disabled(blocked)
                    .help("\(model.displayName)를 내려받아 이 Mac에 맞게 변환합니다. 변환에 필요한 도구를 처음 한 번 더 내려받습니다.")
            }
            if let error = models.lastError {
                Text(error).font(.caption2).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var choices: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 6, alignment: .leading)], alignment: .leading, spacing: 6) {
            ForEach(Array(finder.choices.enumerated()), id: \.element.id) { i, face in
                Button { finder.choose(face, editor) } label: {
                    avatar(face.sample.thumbnailJPEGData.flatMap(NSImage.init(data:)), size: 52)
                }
                .buttonStyle(.plain)
                .help("이 사람이 나오는 영상 찾기")
                .accessibilityLabel("\(i + 1)번째 얼굴로 찾기")
            }
        }
        .disabled(blocked)
    }

    @ViewBuilder private var results: some View {
        @Bindable var finder = finder
        HStack(spacing: 8) {
            avatar(finder.targetImage, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(finder.targetName).font(.caption.weight(.semibold)).lineLimit(1)
                if let searched = finder.searched {
                    Text("영상 \(searched)개 중 \(finder.videos.count)개에 나옴")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Button("다시 찾기", systemImage: "arrow.clockwise") { finder.searchAgain(editor) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(blocked)
                .help("같은 얼굴로 지금 영상에서 다시 찾습니다. 이미 살펴본 영상은 바로 끝납니다.")
        }
        if finder.searched != nil {
            HStack(spacing: 6) {
                Text("엄격").foregroundStyle(.secondary)
                Slider(value: $finder.tolerance, in: 0.6...1.4).accessibilityLabel("닮은 정도")
                Text("넉넉").foregroundStyle(.secondary)
            }
            .font(.caption)
            .help("다른 사람이 섞이면 엄격 쪽으로, 빠진 장면이 있으면 넉넉 쪽으로 옮기세요. 바로 다시 고릅니다.")
            if finder.videos.isEmpty {
                Text("이 얼굴이 나오는 영상을 찾지 못했습니다. ‘넉넉’ 쪽으로 옮기거나 더 선명한 얼굴을 지정해 보세요.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(finder.videos) { row($0) }
            if !finder.unreadable.isEmpty {
                Text("읽지 못한 영상: " + finder.unreadable.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.orange).lineLimit(3)
            }
        }
    }

    private func row(_ video: FaceFinder.Video) -> some View {
        // 자르거나 옮긴 뒤에도 맞도록 지금 타임라인으로 계산합니다.
        let placed = FaceFinder.placements(of: video.segments, path: video.source.path, in: editor.project)
        let isOpen = expanded.contains(video.id)
        let count = placed.isEmpty ? video.segments.count : placed.count
        let shown = isOpen ? count : min(count, Self.firstTimes)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("#\(video.index)").font(.caption.weight(.bold).monospacedDigit()).foregroundStyle(Color.accentColor)
                Text(video.source.name).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .help(video.source.path)
                Spacer(minLength: 4)
                Text("\(max(1, Int(video.seconds.rounded())))초 · \(video.segments.count)곳")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            }
            Text(placed.isEmpty ? "타임라인에 없는 장면 · 누르면 V1 끝에 추가" : FaceFinder.clipSummary(placed))
                .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 62), spacing: 4, alignment: .leading)], alignment: .leading, spacing: 4) {
                if placed.isEmpty {
                    ForEach(video.segments.prefix(shown), id: \.self) { segment in
                        Button(PersonIndex.clock(segment.start), systemImage: "plus") { finder.append(segment, of: video, to: editor) }
                            .help("원본 \(PersonIndex.clock(segment.start))~\(PersonIndex.clock(segment.end)) 구간을 V1 끝에 추가")
                    }
                } else {
                    ForEach(placed.prefix(shown), id: \.self) { place in
                        Button((place.track > 1 ? "V\(place.track) " : "") + PersonIndex.clock(place.start)) {
                            editor.pause()
                            editor.seek(to: place.best)
                        }
                        .help("V\(place.track) 클립 \(place.clip) · \(PersonIndex.clock(place.start))~\(PersonIndex.clock(place.end)) · 이 위치로 이동")
                    }
                }
                if count > Self.firstTimes {
                    Button(isOpen ? "접기" : "+\(count - Self.firstTimes)") {
                        if isOpen { expanded.remove(video.id) } else { expanded.insert(video.id) }
                    }
                    .buttonStyle(.borderless)
                }
            }
            .font(.caption.monospacedDigit())
            .controlSize(.mini)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func avatar(_ image: NSImage?, size: CGFloat) -> some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "person.crop.square").resizable().scaledToFit().foregroundStyle(.secondary).padding(8)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
