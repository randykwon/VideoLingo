import SwiftUI
import VideoLingoCore

/// AI 탭: 자동 줌인·줌아웃과 움직이는 스티커.
struct CreatorToolsSection: View {
    @Bindable var editor: VideoEditorModel
    @SettingStorage("creator.zoomStyle") private var zoomStyle = AutoZoomPlanner.Style.punch.rawValue
    @SettingStorage("creator.zoomPerMinute") private var perMinute = 8.0
    @SettingStorage("creator.zoomOut") private var zoomOut = true
    @State private var replaceExisting = false
    @State private var animation: StickerLibrary.Animation? = nil
    @SettingStorage("creator.stickerSeconds") private var stickerSeconds = 2.0
    @SettingStorage("creator.stickerSound") private var withSound = true
    @SettingStorage("creator.stickerPlace") private var place = "topRight"

    private static let places: [(id: String, title: String, x: Double, y: Double)] = [
        ("topRight", "오른쪽 위", 0.78, 0.28), ("topLeft", "왼쪽 위", 0.22, 0.28),
        ("center", "가운데", 0.5, 0.45), ("bottomRight", "오른쪽 아래", 0.78, 0.66), ("bottomLeft", "왼쪽 아래", 0.22, 0.66),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("자동 줌 · 움직이는 스티커", systemImage: "sparkle.magnifyingglass")
                .font(.subheadline.weight(.semibold))

            // 자동 줌
            Picker("줌", selection: $zoomStyle) {
                ForEach(AutoZoomPlanner.Style.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            Text(style.detail).font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text("분당").font(.caption)
                Stepper(value: $perMinute, in: 2...20, step: 1) {
                    Text("\(Int(perMinute))회").font(.caption.monospacedDigit())
                }
                .controlSize(.small)
                Spacer()
            }
            Toggle("화자가 바뀌는 컷은 당겼다 풀기(줌아웃)", isOn: $zoomOut).font(.caption).controlSize(.small)
            Toggle("기존 키프레임 덮어쓰기", isOn: $replaceExisting).font(.caption).controlSize(.small)
            Button {
                editor.applyAutoZoom(AutoZoomPlanner.Options(style: style, perMinute: perMinute,
                                                             zoomOutOnSpeakerChange: zoomOut, replaceExisting: replaceExisting))
            } label: {
                Label("자막 강조 지점에 자동 줌", systemImage: "plus.magnifyingglass").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(editor.project.clips.isEmpty)
            .help("느낌표·강조어(진짜·대박·핵심…)·웃음·숫자가 나오는 자막에 줌인을 넣습니다. 클립 키프레임으로 들어가 미리보기·내보내기에 같이 보이고, 클립 설정에서 고칠 수 있습니다.")

            Divider().padding(.vertical, 2)

            // 움직이는 스티커
            HStack(spacing: 6) {
                Picker("위치", selection: $place) {
                    ForEach(Self.places, id: \.id) { Text($0.title).tag($0.id) }
                }
                .labelsHidden()
                .controlSize(.small)
                Stepper(value: $stickerSeconds, in: 0.6...8, step: 0.2) {
                    Text(String(format: "%.1f초", stickerSeconds)).font(.caption.monospacedDigit())
                }
                .controlSize(.small)
            }
            HStack(spacing: 6) {
                Picker("움직임", selection: $animation) {
                    Text("스티커 기본 움직임").tag(StickerLibrary.Animation?.none)
                    ForEach(StickerLibrary.Animation.allCases) { Text($0.title).tag(Optional($0)) }
                }
                .labelsHidden()
                .controlSize(.small)
                Toggle("효과음", isOn: $withSound).font(.caption).controlSize(.small)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 4) {
                ForEach(StickerLibrary.catalog) { preset in
                    Button {
                        let spot = Self.places.first { $0.id == place } ?? Self.places[0]
                        editor.insertAnimatedSticker(preset, animation: animation ?? preset.animation, duration: stickerSeconds,
                                                     x: spot.x, y: spot.y, withSound: withSound)
                    } label: {
                        Text(preset.isText ? String(preset.label.prefix(3)) : preset.label)
                            .font(preset.isText ? .caption2.weight(.bold) : .title3)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .frame(maxWidth: .infinity, minHeight: 28)
                            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("\(preset.title) · \((animation ?? preset.animation).title)\(preset.sound.map { " · 효과음 \($0)" } ?? "") — 재생 위치에 넣기")
                    .disabled(editor.project.clips.isEmpty)
                }
            }
            HStack {
                Text("재생 위치에 넣습니다. 미리보기 화면에서 끌어 옮길 수 있습니다.")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button("여기 스티커 지우기") { editor.removeStickersAtPlayhead() }
                    .buttonStyle(.borderless).font(.caption2)
            }
        }
    }

    private var style: AutoZoomPlanner.Style { AutoZoomPlanner.Style(rawValue: zoomStyle) ?? .punch }
}
