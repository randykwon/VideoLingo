import AppKit
import SwiftUI
import VideoLingoCore

/// 설정 › 읽기 캐시: 느린 저장장치의 영상을 빠른 SSD 사본으로 읽는 기능을 관리합니다.
struct MediaReadCacheSettingsView: View {
    @State private var cache = MediaReadCache.shared

    var body: some View {
        Form {
            Section {
                Picker("캐시 사용", selection: $cache.mode) {
                    ForEach(MediaReadCacheMode.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("느린 저장장치 기준") {
                    HStack {
                        Slider(value: $cache.thresholdMBps, in: 50...800, step: 50)
                        Text("\(Int(cache.thresholdMBps)) MB/s 미만").monospacedDigit().frame(width: 96, alignment: .trailing)
                    }
                }
                .disabled(cache.mode != .automatic)
            } header: {
                Text("동작")
            } footer: {
                Text("외장 HDD·NAS·네트워크·SD 카드처럼 느린 곳의 영상을 편집할 때, 타임라인에 쓰인 원본을 재생 위치 가까운 것부터 빠른 SSD로 복사해 두고 그 사본을 읽습니다. 복사가 끝나기 전에는 플레이어가 메모리에 30초 정도를 미리 읽어 끊김을 줄입니다. 원본 파일은 바꾸지 않으며, 원본이 바뀌면 옛 사본은 쓰지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("저장 위치와 용량") {
                LabeledContent("캐시 위치") {
                    HStack {
                        Text(cache.folderURL.path).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                        Button("변경…") { chooseFolder() }
                        if cache.customFolderPath != nil {
                            Button("기본값") { cache.setFolder(nil) }
                        }
                        Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([cache.folderURL]) }
                    }
                }
                LabeledContent("최대 용량") {
                    HStack {
                        Slider(value: $cache.capacityGB, in: 20...1000, step: 10)
                        Text("\(Int(cache.capacityGB)) GB").monospacedDigit().frame(width: 64, alignment: .trailing)
                    }
                }
                LabeledContent("사용 중") {
                    Text("\(bytes(cache.usedBytes)) / \(bytes(cache.capacityBytes)) · \(cache.index.entries.count)개")
                        .monospacedDigit()
                }
                LabeledContent("캐시 디스크 여유") {
                    Text(cache.freeBytes.map(bytes) ?? "알 수 없음").monospacedDigit()
                }
                Text("공간이 모자라면 오래 안 쓴 사본부터 지웁니다. 캐시 디스크에는 늘 10GB 이상을 남겨 둡니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("진행 상황") {
                if let job = cache.current {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("복사 중: \(job.name)").lineLimit(1).truncationMode(.middle)
                        ProgressView(value: job.fraction)
                        Text("\(bytes(job.copied)) / \(bytes(job.total)) · \(Int(job.mbps)) MB/s · 대기 \(cache.queue.count)개")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    Button("복사 멈추기", role: .cancel) { cache.pause() }
                } else {
                    Text(cache.lastMessage.isEmpty ? "복사 중인 영상이 없습니다." : cache.lastMessage)
                        .font(.callout).foregroundStyle(.secondary)
                    if cache.isPaused {
                        Button("다시 시작") { cache.resume() }
                    }
                }
                if !cache.probes.isEmpty {
                    ForEach(cache.probes.sorted(by: { $0.key < $1.key }), id: \.key) { path, probe in
                        HStack {
                            Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(probeText(probe)).font(.caption).foregroundStyle(probe.wantsCache ? .orange : .secondary)
                        }
                    }
                }
            }

            Section("캐시된 영상") {
                if cache.sortedEntries.isEmpty {
                    Text("아직 없습니다.").foregroundStyle(.secondary)
                } else {
                    ForEach(cache.sortedEntries, id: \.key) { entry in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: entry.sourcePath).lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Text("\(entry.storage.title) · \(bytes(entry.sourceSize))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("지우기") { cache.remove(entry.key) }.buttonStyle(.borderless)
                        }
                    }
                    Button("캐시 모두 비우기", role: .destructive) { cache.clearAll() }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func probeText(_ probe: MediaReadCache.Probe) -> String {
        let speed = probe.mbps.map { "\(Int($0)) MB/s" } ?? "측정 안 함"
        return "\(probe.storage.title) · \(speed) · \(probe.wantsCache ? "캐시함" : "그대로 읽음")"
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "캐시 위치로 사용"
        panel.message = "빠른 SSD의 폴더를 고르세요. 사본이 이 폴더에 저장됩니다."
        if panel.runModal() == .OK, let url = panel.url { cache.setFolder(url) }
    }
}

/// 편집 화면 막대에 보이는 작은 복사 진행 표시.
struct MediaReadCacheBadge: View {
    let cache = MediaReadCache.shared

    var body: some View {
        if let job = cache.current {
            HStack(spacing: 4) {
                Image(systemName: "internaldrive")
                ProgressView(value: job.fraction).frame(width: 44)
                Text("\(Int(job.fraction * 100))%").monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .help("느린 저장장치의 영상을 SSD 캐시로 복사 중: \(job.name) · \(Int(job.mbps)) MB/s · 대기 \(cache.queue.count)개")
        }
    }
}
