import AppKit
import SwiftUI
import VideoLingoCore

/// 말하는 사람(화자)별로 음성을 독립 오디오 트랙(A2, A3…) 또는 WAV 파일로 분리하는 시트입니다.
struct SpeakerAudioSeparationSheetView: View {
    let editor: VideoEditorModel
    @Environment(\.dismiss) private var dismiss

    @State private var chosenIDs: Set<UUID> = []
    @State private var exportMode: SpeakerAudioStemMode = .timelineAligned

    var body: some View {
        @Bindable var editor = editor
        VStack(alignment: .leading, spacing: 14) {
            // 헤더
            HStack(spacing: 8) {
                Image(systemName: "waveform.and.person.filled")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("말하는 사람별 음성 분리")
                        .font(.headline)
                    Text("화자별 발화 구간을 독립 오디오 트랙(솔로·음소거·볼륨 개별 조절)이나 WAV 파일로 분리합니다.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    editor.stopSpeakerStemPreview()
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("닫기")
                .buttonStyle(.plain)
                .help("닫기")
            }

            Divider()

            // 화자 선택 목록
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("분리할 화자 선택")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if !editor.recognizedPeople.isEmpty {
                        Button(chosenIDs.count == editor.recognizedPeople.count ? "선택 해제" : "전체 선택") {
                            if chosenIDs.count == editor.recognizedPeople.count {
                                chosenIDs.removeAll()
                            } else {
                                chosenIDs = Set(editor.recognizedPeople.map(\.id))
                            }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                    }
                }

                if editor.recognizedPeople.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform.badge.magnifyingglass")
                            .foregroundStyle(Color.accentColor)
                        Text("아직 스캔된 화자가 없습니다. 아래 분리 버튼을 누르면 자동으로 목소리 화자 분석 후 음성을 분리합니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 5) {
                            ForEach(editor.recognizedPeople) { person in
                                let checked = chosenIDs.contains(person.id)
                                Button {
                                    if checked { chosenIDs.remove(person.id) } else { chosenIDs.insert(person.id) }
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(checked ? Color.accentColor : .secondary)
                                        Circle()
                                            .fill(Color(subtitleHex: person.colorHex))
                                            .frame(width: 8, height: 8)
                                        Text(person.name)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Text("\(person.appearances.count)구간 · \(String(format: "%.1f초", person.totalScreenTime))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        RoundedRectangle(cornerRadius: 7)
                                            .fill(checked ? Color.accentColor.opacity(0.1) : Color(nsColor: .controlBackgroundColor))
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 160)
                }
            }

            // 분리 옵션
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("타 화자 구간 감쇠")
                                .font(.caption.weight(.medium))
                            Spacer()
                            Text(editor.speakerSeparationBackgroundAttenuation <= 0.005
                                 ? "완전 무음 (0%)"
                                 : "\(Int((editor.speakerSeparationBackgroundAttenuation * 100).rounded()))% 유지")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $editor.speakerSeparationBackgroundAttenuation, in: 0.0...0.25, step: 0.05)
                            .controlSize(.mini)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("파일 저장 형식")
                            .font(.caption.weight(.medium))
                        Picker("형식", selection: $exportMode) {
                            ForEach(SpeakerAudioStemMode.allCases) { m in
                                Text(m == .timelineAligned ? "타임라인 동기" : "발화만 모음").tag(m)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .controlSize(.mini)
                    }
                }

                Toggle("타임라인 배치 시 원본 V1 오디오 자동 음소거 (소리 겹침 방지)", isOn: $editor.speakerSeparationMuteOriginalV1)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)

                Toggle("배경음 · 기타 구간 잔여 트랙 함께 분리", isOn: $editor.speakerSeparationIncludeResidual)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .font(.caption)
            }

            // 진행 상태 및 오류
            if editor.isSeparatingSpeakerAudio || !editor.speakerSeparationStatus.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    if editor.isSeparatingSpeakerAudio {
                        ProgressView(value: editor.speakerSeparationProgress, total: 1.0)
                            .progressViewStyle(.linear)
                    }
                    HStack(spacing: 6) {
                        if editor.isSeparatingSpeakerAudio {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                        Text(editor.speakerSeparationStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }

            if let err = editor.speakerSeparationError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
                    Text(err).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            // 분리 완료된 화자 스템 미리듣기 목록
            if !editor.separatedSpeakerStems.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("분리된 화자 음성 (\(editor.separatedSpeakerStems.count)트랙)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(editor.separatedSpeakerStems) { stem in
                                let playing = editor.previewingSpeakerStemID == stem.id
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(Color(subtitleHex: stem.colorHex))
                                        .frame(width: 8, height: 8)
                                    Text(stem.speakerName)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    Text("\(stem.segmentCount)구간 · 발화 \(String(format: "%.1f초", stem.activeSpeechDuration))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Button {
                                        editor.togglePreviewSpeakerStem(stem)
                                    } label: {
                                        Label(playing ? "정지" : "미리듣기", systemImage: playing ? "stop.fill" : "play.fill")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)

                                    Button {
                                        NSWorkspace.shared.activateFileViewerSelecting([stem.fileURL])
                                    } label: {
                                        Image(systemName: "folder")
                                    }
                                    .accessibilityLabel("Finder에서 WAV 파일 보기")
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .help("Finder에서 WAV 파일 보기")
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                            }
                        }
                    }
                    .frame(maxHeight: 130)
                }
            }

            Divider()

            // 하단 액션
            HStack(spacing: 8) {
                if editor.isSeparatingSpeakerAudio {
                    Button("중지") {
                        editor.cancelSpeakerAudioSeparation()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                Button("닫기") {
                    editor.stopSpeakerStemPreview()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    editor.exportSeparatedSpeakerStemsWithPanel(
                        targetPersonIDs: chosenIDs.isEmpty ? nil : chosenIDs,
                        mode: exportMode
                    )
                } label: {
                    Label("WAV 파일 저장…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
                .disabled(editor.isSeparatingSpeakerAudio || editor.project.clips.isEmpty)

                Button {
                    editor.separateSpeakerVoices(
                        targetPersonIDs: chosenIDs.isEmpty ? nil : chosenIDs,
                        mode: .timelineAligned,
                        applyToTimeline: true
                    )
                } label: {
                    Label("타임라인 화자별 트랙 분리", systemImage: "waveform.and.person.filled")
                }
                .buttonStyle(.borderedProminent)
                .disabled(editor.isSeparatingSpeakerAudio || editor.project.clips.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 540)
        .onAppear {
            if !editor.recognizedPeople.isEmpty {
                chosenIDs = Set(editor.recognizedPeople.map(\.id))
            }
        }
        .onDisappear {
            editor.stopSpeakerStemPreview()
        }
    }
}
