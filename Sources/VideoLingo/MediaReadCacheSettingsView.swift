import AppKit
import SwiftUI
import VideoLingoCore

/// 설정 › 읽기 캐시: 1차 메모리 · 2차 SSD · 3차 USB 디스크로 느린 원본을 빠르게 읽습니다.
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
                Text("느린 원본은 세 단계로 보충합니다. 재생 위치에 걸치거나 곧 나올 영상은 SSD에, 나머지는 원본과 다른 USB 디스크에 담고, 곧 읽을 구간은 메모리에 미리 읽어 둡니다. 재생 위치가 옮겨 가면 USB 사본을 SSD로 올리고, SSD가 차면 오래 안 쓴 사본을 USB로 내립니다. V1·V2 이상·멀티캠 영상 모두 같은 방식입니다. 원본 파일은 바꾸지 않습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("곧 재생할 구간 미리 읽기", isOn: $cache.memoryEnabled)
                LabeledContent("메모리 한도") {
                    HStack {
                        Slider(value: $cache.memoryBudgetMB, in: 256...8192, step: 256)
                        Text(bytes(Int64(cache.memoryBudgetMB * 1_048_576))).monospacedDigit().frame(width: 72, alignment: .trailing)
                    }
                }
                .disabled(!cache.memoryEnabled)
                LabeledContent("미리 읽어 둔 양") {
                    Text(cache.memoryEnabled ? bytes(cache.warmedBytes) : "꺼짐").monospacedDigit()
                }
                if !cache.lastWarmNote.isEmpty {
                    Text(cache.lastWarmNote).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
            } header: {
                Text(MediaCacheTier.memory.title)
            } footer: {
                Text("재생 위치부터 20초와 다음 컷에서 넘어갈 영상의 머리 부분을 먼저 읽어 둡니다. SSD 사본은 이미 빨라서 건너뜁니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            tierSection(cache.ssd, footer: "지금 쓰는 영상을 둡니다. 내장 디스크에는 늘 10GB 이상을 남깁니다.") {
                Stepper("지금 쓰는 영상 \(cache.hotLimit)개까지 SSD에", value: $cache.hotLimit, in: 1...6)
            }
            tierSection(cache.usb, footer: "원본과 다른 USB·외장 디스크를 고르세요. 프로젝트의 나머지 영상을 담고, SSD에서 내리는 사본도 여기 남깁니다. 원본과 같은 디스크이거나 원본보다 충분히 빠르지 않으면 쓰지 않습니다.") {
                EmptyView()
            }

            Section("진행 상황") {
                if let job = cache.current {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(job.routeText) · \(job.name)").lineLimit(1).truncationMode(.middle)
                        ProgressView(value: job.fraction)
                        Text("\(bytes(job.copied)) / \(bytes(job.total)) · \(Int(job.mbps)) MB/s")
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
                ForEach(cache.probes.sorted(by: { $0.key < $1.key }), id: \.key) { path, probe in
                    HStack {
                        Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(probeText(path, probe)).font(.caption)
                            .foregroundStyle(probe.wantsCache ? .orange : .secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func tierSection<Extra: View>(_ tier: MediaReadCache.DiskTier, footer: String,
                                          @ViewBuilder extra: () -> Extra) -> some View {
        Section {
            Toggle("사용", isOn: Bindable(tier).enabled)
            LabeledContent("위치") {
                HStack {
                    Text(tier.folderPath ?? "고르지 않음").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Button("변경…") { chooseFolder(for: tier) }
                    if tier.tier == .usb, tier.folderPath != nil {
                        Button("빼기") { cache.setFolder(nil, for: tier) }
                    } else if tier.tier == .ssd, tier.folderPath != MediaReadCache.defaultSSDFolder().path {
                        Button("기본값") { cache.setFolder(nil, for: tier) }
                    }
                    if let url = tier.folderURL {
                        Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
            }
            LabeledContent("최대 용량") {
                HStack {
                    Slider(value: Bindable(tier).capacityGB, in: 10...2000, step: 10)
                    Text("\(Int(tier.capacityGB)) GB").monospacedDigit().frame(width: 64, alignment: .trailing)
                }
            }
            LabeledContent("사용 중") {
                Text("\(bytes(tier.usedBytes)) · \(tier.index.entries.count)개 · 디스크 여유 \(tier.freeBytes.map(bytes) ?? "알 수 없음")")
                    .monospacedDigit()
            }
            LabeledContent("읽기 속도") {
                Text(tier.measuring ? "재는 중…" : tier.readMBps.map { "\(Int($0)) MB/s" } ?? "모름").monospacedDigit()
            }
            extra()
            ForEach(tier.sortedEntries, id: \.key) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(URL(fileURLWithPath: entry.sourcePath).lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text("\(entry.storage.title) 원본 · \(bytes(entry.sourceSize))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if cache.hotPaths.contains(entry.sourcePath) {
                        Text("지금 쓰는 중").font(.caption).foregroundStyle(.green)
                    }
                    Button("지우기") { cache.remove(entry.key, from: tier) }.buttonStyle(.borderless)
                }
            }
            if !tier.index.entries.isEmpty {
                Button("\(tier.tier == .ssd ? "SSD" : "USB") 캐시 비우기", role: .destructive) { cache.clear(tier) }
            }
        } header: {
            Text(tier.tier.title)
        } footer: {
            Text(footer).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func probeText(_ path: String, _ probe: MediaReadCache.Probe) -> String {
        let speed = probe.mbps.map { "\(Int($0)) MB/s" } ?? "측정 안 함"
        guard probe.wantsCache else { return "\(probe.storage.title) · \(speed) · 그대로 읽음" }
        return "\(probe.storage.title) · \(speed) · 지금 \(cache.servingTier(for: path).title)에서 읽음"
    }

    private func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func chooseFolder(for tier: MediaReadCache.DiskTier) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "캐시 위치로 사용"
        panel.message = tier.tier == .ssd
            ? "빠른 SSD의 폴더를 고르세요."
            : "원본과 다른 USB·외장 디스크의 폴더를 고르세요."
        if panel.runModal() == .OK, let url = panel.url { cache.setFolder(url, for: tier) }
    }
}

/// 편집 화면 막대에 보이는 작은 복사 진행 표시.
struct MediaReadCacheBadge: View {
    let cache = MediaReadCache.shared

    var body: some View {
        if let job = cache.current {
            HStack(spacing: 4) {
                Image(systemName: job.move.to == .ssd ? "internaldrive" : "externaldrive")
                ProgressView(value: job.fraction).frame(width: 44)
                Text("\(Int(job.fraction * 100))%").monospacedDigit()
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .help("읽기 캐시 \(job.routeText) 복사 중: \(job.name) · \(Int(job.mbps)) MB/s")
        }
    }
}
