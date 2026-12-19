import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VideoLingoCore

/// 영상 포맷 변환(MP4 · MOV · MKV · WebM · GIF · M4A · MP3 · WAV + 무손실 리먹스) 네이티브 시트입니다.
struct VideoFormatConvertSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var isDropTargeted = false

    let initialURL: URL?

    private var converter: VideoFormatConverterModel { VideoFormatConverterModel.shared }

    var body: some View {
        @Bindable var converter = VideoFormatConverterModel.shared
        VStack(spacing: 0) {
            // 상단 헤더
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("영상 포맷 변환")
                        .font(.headline)
                    Text("Apple VideoToolbox 하드웨어 가속 · 무손실 리먹스(hev1→hvc1) · 백그라운드 실행 지원")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    // 창을 닫아도 진행 중인 포맷 변환은 백그라운드에서 안전하게 계속 동작합니다.
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(converter.isConverting ? "창 닫기 (백그라운드에서 변환 계속)" : "닫기")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            Form {
                quickPresetsSection
                filesQueueSection
                conversionOptionsSection
            }
            .formStyle(.grouped)

            Divider()

            // 하단 실행 바
            HStack(spacing: 12) {
                if converter.isConverting {
                    ProgressView(value: converter.overallProgress)
                        .frame(width: 140)
                    Text(converter.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if let error = converter.errorMessage, !error.isEmpty {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                } else if !converter.statusMessage.isEmpty {
                    Label(converter.statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                        .lineLimit(1)
                } else if !FFmpegToolLocator.isAvailable {
                    Label("FFmpeg가 필요합니다 (`brew install ffmpeg`)", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Text(converter.items.count > 1 ? "\(converter.items.count)개 파일 일괄 변환 준비됨" : "변환할 옵션을 선택하고 시작하세요.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if converter.isConverting {
                    Button("백그라운드에서 계속") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .help("시트를 닫고 다른 영상을 보거나 편집하는 동안 백그라운드에서 계속 변환합니다")

                    Button("변환 취소", role: .destructive) {
                        converter.cancelConversion()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("닫기", role: .cancel) {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)

                    Button {
                        converter.startConversion()
                    } label: {
                        Label(
                            converter.items.count > 1 ? "\(converter.items.count)개 파일 변환 시작" : "포맷 변환 시작",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(converter.items.isEmpty || !FFmpegToolLocator.isAvailable)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .frame(width: 660, height: 620)
        .onAppear {
            if !converter.isConverting {
                converter.seed(with: initialURL)
            }
        }
    }

    // MARK: - 빠른 프리셋 섹션

    private var quickPresetsSection: some View {
        Section("빠른 프리셋") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 8)], spacing: 8) {
                ForEach(VideoFormatQuickPreset.allCases) { preset in
                    let isSelected = converter.options == preset.options
                    Button {
                        converter.applyQuickPreset(preset)
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: preset.symbol)
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                .frame(width: 16)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(preset.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(isSelected ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(converter.isConverting)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - 대상 파일 목록 섹션

    private var filesQueueSection: some View {
        Section {
            if converter.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("변환할 영상을 추가하거나 여기로 끌어다 놓으세요")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("파일 선택…") {
                        converter.addFilesWithPanel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            } else {
                ForEach(converter.items) { item in
                    fileRow(item)
                }
            }
        } header: {
            HStack {
                Text("변환 대상 파일 (\(converter.items.count))")
                Spacer()
                Button("파일 추가…", systemImage: "plus") {
                    converter.addFilesWithPanel()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(converter.isConverting)

                if !converter.items.isEmpty {
                    Button("비우기") {
                        converter.clearItems()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .disabled(converter.isConverting)
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private func fileRow(_ item: VideoFormatConvertJobItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.inputURL.lastPathComponent)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if item.inputBytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: item.inputBytes, countStyle: .file))
                        }
                        if item.duration > 0 {
                            Text("· \(VideoEditorModel.formatTimestamp(item.duration))")
                        }
                        if !item.videoCodec.isEmpty {
                            let tagInfo = item.videoTag.isEmpty ? "" : " (\(item.videoTag))"
                            Text("· \(item.videoCodec.uppercased())\(tagInfo)")
                                .foregroundStyle(item.videoTag.lowercased() == "hev1" ? .orange : .secondary)
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                switch item.state {
                case .pending:
                    if item.videoTag.lowercased() == "hev1" || item.inputURL.pathExtension.lowercased() == "mkv" {
                        Button("무손실 리먹스") {
                            converter.applyQuickPreset(.appleLosslessRemux)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .help("재인코딩 없이 1~3초 만에 Apple 호환 MP4(hvc1)로 변환하는 프리셋 선택")
                    }
                    Button {
                        converter.removeItem(id: item.id)
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("목록에서 제거")
                    .buttonStyle(.borderless)
                    .disabled(converter.isConverting)
                    .help("목록에서 제거")

                case .converting(let progress, let speedLabel):
                    HStack(spacing: 6) {
                        ProgressView(value: progress)
                            .frame(width: 80)
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                        if !speedLabel.isEmpty {
                            Text(speedLabel)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                case .completed(let outputURL, _, let outBytes):
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        if outBytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: outBytes, countStyle: .file))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Button("Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([outputURL])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        if !converter.options.container.isAudioOnly && !converter.options.container.isGIF {
                            Button("열기") {
                                model.openLibraryVideo(outputURL)
                                dismiss()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                    }

                case .failed(let message):
                    Label(message, systemImage: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)

                case .cancelled:
                    Text("취소됨")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 상세 변환 옵션 섹션

    private var conversionOptionsSection: some View {
        @Bindable var converter = VideoFormatConverterModel.shared
        let containerBinding = Binding<VideoFormatContainer>(
            get: { converter.options.container },
            set: { newVal in
                converter.options.container = newVal
                converter.options.normalizeForContainer()
            }
        )

        return Section("변환 세부 설정") {
            Picker("출력 포맷", selection: containerBinding) {
                ForEach(VideoFormatContainer.allCases) { container in
                    Text(container.title).tag(container)
                }
            }
            .disabled(converter.isConverting)

            if !converter.options.container.isAudioOnly && !converter.options.container.isGIF {
                Picker("비디오 코덱", selection: $converter.options.codec) {
                    ForEach(converter.options.container.supportedCodecs) { codec in
                        Text(codec.title).tag(codec)
                    }
                }
                .disabled(converter.isConverting)

                if converter.options.codec == .streamCopy && (converter.options.container == .mp4 || converter.options.container == .mov) {
                    Toggle("Apple 호환 HEVC 태그 자동 보정 (hev1 → hvc1)", isOn: $converter.options.fixAppleHEVCTag)
                        .disabled(converter.isConverting)
                        .help("켜면 HEVC 영상을 재인코딩 없이 QuickTime·Safari·iPhone에서 바로 재생되는 hvc1 태그로 저장합니다")
                }

                if converter.options.codec.supportsVideoFilters {
                    if converter.options.codec != .proRes422 {
                        Picker("화질", selection: $converter.options.quality) {
                            ForEach(VideoConversionQuality.allCases) { q in
                                Text(q.title).tag(q)
                            }
                        }
                        .disabled(converter.isConverting)
                    }
                    Picker("해상도", selection: $converter.options.resolution) {
                        ForEach(VideoConversionResolution.allCases) { res in
                            Text(res.title).tag(res)
                        }
                    }
                    .disabled(converter.isConverting)

                    Picker("프레임레이트", selection: $converter.options.frameRate) {
                        ForEach(VideoConversionFrameRate.allCases) { fps in
                            Text(fps.title).tag(fps)
                        }
                    }
                    .disabled(converter.isConverting)
                }

                Picker("오디오", selection: $converter.options.audioMode) {
                    ForEach(VideoConversionAudioMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .disabled(converter.isConverting)
            } else if converter.options.container.isGIF {
                Picker("GIF 해상도", selection: $converter.options.resolution) {
                    ForEach(VideoConversionResolution.allCases) { res in
                        Text(res.title).tag(res)
                    }
                }
                .disabled(converter.isConverting)

                Picker("GIF 프레임레이트", selection: $converter.options.frameRate) {
                    ForEach(VideoConversionFrameRate.allCases) { fps in
                        Text(fps.title).tag(fps)
                    }
                }
                .disabled(converter.isConverting)
            }

            if converter.items.count > 1 || converter.outputDirectoryURL != nil {
                LabeledContent("저장 폴더") {
                    HStack(spacing: 6) {
                        Text(converter.outputDirectoryURL?.lastPathComponent ?? "원본 파일과 같은 폴더")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("선택…") {
                            converter.chooseOutputDirectoryWithPanel()
                        }
                        .controlSize(.small)
                        .disabled(converter.isConverting)
                        if converter.outputDirectoryURL != nil {
                            Button("초기화") {
                                converter.outputDirectoryURL = nil
                            }
                            .controlSize(.small)
                            .disabled(converter.isConverting)
                        }
                    }
                }
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL? = {
                    if let data = item as? Data {
                        return URL(dataRepresentation: data, relativeTo: nil)
                    }
                    return item as? URL
                }()
                guard let url else { return }
                Task { @MainActor in
                    converter.addFiles([url])
                }
            }
        }
        return accepted
    }
}
