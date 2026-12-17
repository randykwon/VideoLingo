import AppKit
import SwiftUI
import VideoLingoCore

extension Notification.Name {
    static let vautolangOpenDownloadedVideo = Notification.Name("com.vvv.VideoLingo.openDownloadedVideo")
}

/// YouTube URI를 입력해 MP4로 다운로드하고 바로 재생·편집으로 연결할 수 있는 전용 툴 창입니다.
struct YouTubeDownloadView: View {
    @State private var manager = YouTubeDownloadManager.shared
    @FocusState private var isURLFocused: Bool

    var body: some View {
        @Bindable var manager = manager
        VStack(alignment: .leading, spacing: 14) {
            headerSection
            inputSection

            if !manager.isYtdlpAvailable {
                missingToolBanner
            }

            if let err = manager.inputError {
                Label(err, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Divider()

            queueSection
        }
        .padding(18)
        .frame(minWidth: 560, minHeight: 460)
        .onAppear {
            manager.refreshTools()
            isURLFocused = true
        }
    }

    // MARK: - 상단 헤더

    private var headerSection: some View {
        HStack(spacing: 10) {
            Label("YouTube MP4 다운로드", systemImage: "arrow.down.circle.fill")
                .font(.title3.weight(.semibold))
            Spacer()
            if manager.isYtdlpAvailable {
                Label(manager.ffmpegPath != nil ? "yt-dlp · FFmpeg 준비됨" : "yt-dlp 준비됨", systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            } else {
                Label("yt-dlp 미설치", systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    // MARK: - URI 입력 및 옵션

    private var inputSection: some View {
        @Bindable var manager = manager
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("YouTube URL 또는 영상 ID 입력 (예: https://youtu.be/...)", text: $manager.urlInput)
                    .textFieldStyle(.roundedBorder)
                    .focused($isURLFocused)
                    .onSubmit {
                        manager.startDownloadFromInput()
                    }

                Button("붙여넣기", systemImage: "doc.on.clipboard") {
                    manager.pasteFromClipboard()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
                .help("클립보드에서 YouTube URL 붙여넣기")

                Button {
                    manager.startDownloadFromInput()
                } label: {
                    Label("MP4 다운로드", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(manager.urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !manager.isYtdlpAvailable)
            }

            HStack(spacing: 12) {
                Picker("화질", selection: $manager.selectedQuality) {
                    ForEach(YouTubeDownloadQuality.allCases) { q in
                        Text(q.title).tag(q)
                    }
                }
                .frame(maxWidth: 220)
                .controlSize(.small)

                Toggle("자막(.srt) 함께 받기", isOn: $manager.downloadSubtitles)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Spacer()

                Button {
                    manager.chooseOutputDirectory()
                } label: {
                    Label(manager.outputDirectory.lastPathComponent, systemImage: "folder")
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("저장 폴더: \(manager.outputDirectory.path)")
            }
        }
    }

    private var missingToolBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("`yt-dlp` 도구가 필요합니다")
                    .font(.caption.weight(.semibold))
                Text("터미널에서 `brew install yt-dlp ffmpeg` 실행 후 새로고침하세요.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("명령 복사") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("brew install yt-dlp ffmpeg", forType: .string)
            }
            .controlSize(.small)
            Button("다시 확인") {
                manager.refreshTools()
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // MARK: - 다운로드 대기열 & 완료 목록

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("다운로드 목록 (\(manager.items.count))")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if manager.items.contains(where: { !$0.status.isActive }) {
                    Button("완료 항목 비우기") {
                        manager.clearFinished()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            if manager.items.isEmpty {
                ContentUnavailableView(
                    "다운로드 내역이 없습니다",
                    systemImage: "play.rectangle.on.rectangle",
                    description: Text("상단에 YouTube 주소를 붙여넣고 Enter 또는 MP4 다운로드를 누르세요.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(manager.items) { item in
                        downloadRow(item)
                    }
                }
                .listStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private func downloadRow(_ item: YouTubeDownloadItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                statusIcon(item.status)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.title)
                    HStack(spacing: 6) {
                        Text(item.quality.shortTitle)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                        Text(item.status.label)
                            .font(.caption2)
                            .foregroundStyle(statusColor(item.status))
                        if !item.sizeText.isEmpty {
                            Text("· \(item.sizeText)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if !item.speedText.isEmpty {
                            Text("· \(item.speedText)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if !item.etaText.isEmpty {
                            Text("· 남은 시간 \(item.etaText)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer(minLength: 6)

                rowActions(item)
            }

            if item.status.isActive {
                HStack(spacing: 8) {
                    if item.status == .fetchingInfo {
                        ProgressView()
                            .progressViewStyle(.linear)
                    } else {
                        ProgressView(value: item.progress)
                            .progressViewStyle(.linear)
                        Text("\(Int((item.progress * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }

            if let err = item.errorMessage {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func rowActions(_ item: YouTubeDownloadItem) -> some View {
        HStack(spacing: 4) {
            switch item.status {
            case .queued, .fetchingInfo, .downloading, .merging:
                Button("취소", systemImage: "xmark.circle") {
                    manager.cancel(id: item.id)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("다운로드 취소")

            case .completed:
                if let fileURL = item.outputFileURL {
                    Button("열기", systemImage: "play.fill") {
                        openInPlayer(fileURL, editMode: false)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("VAutoLang 플레이어에서 바로 재생")

                    Button("편집", systemImage: "scissors") {
                        openInPlayer(fileURL, editMode: true)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("VAutoLang 편집 모드에 바로 불러오기")
                }
                Button("Finder에서 보기", systemImage: "folder") {
                    manager.revealInFinder(id: item.id)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Finder에서 파일 위치 열기")

            case .failed, .cancelled:
                Button("재시도", systemImage: "arrow.clockwise") {
                    manager.retry(id: item.id)
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
                Button("삭제", systemImage: "trash") {
                    manager.remove(id: item.id)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
        }
    }

    private func openInPlayer(_ url: URL, editMode: Bool) {
        NotificationCenter.default.post(
            name: .vautolangOpenDownloadedVideo,
            object: nil,
            userInfo: ["url": url, "edit": editMode]
        )
        NSApp.activate(ignoringOtherApps: true)
    }

    private func statusIcon(_ status: YouTubeDownloadStatus) -> some View {
        let (symbol, color): (String, Color) = switch status {
        case .queued: ("clock", .secondary)
        case .fetchingInfo, .downloading: ("arrow.down.circle.fill", .accentColor)
        case .merging: ("film.stack", .orange)
        case .completed: ("checkmark.circle.fill", .green)
        case .failed: ("exclamationmark.triangle.fill", .red)
        case .cancelled: ("slash.circle", .secondary)
        }
        return Image(systemName: symbol).foregroundStyle(color)
    }

    private func statusColor(_ status: YouTubeDownloadStatus) -> Color {
        switch status {
        case .completed: .green
        case .failed: .red
        case .merging: .orange
        case .downloading, .fetchingInfo: .accentColor
        case .queued, .cancelled: .secondary
        }
    }
}
