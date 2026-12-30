import SwiftUI
import VideoLingoCore

/// 화면 속 글자를 읽어 번역 자막으로 붙이는 설정 창입니다.
struct ScreenCaptionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let editor = model.editor
        @Bindable var job = editor.screenCaptions
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("화면 글자 번역 자막").font(.headline)
                Text("간판·안내문·화면에 박힌 자막을 읽어, 그 글자가 보이는 동안 번역 자막을 띄웁니다.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .top], 20)
            Form {
                Picker("범위", selection: $job.scope) {
                    ForEach(ScreenCaptionModel.Scope.allCases) { Text(LocalizedStringKey($0.rawValue)).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("화면 글자 언어", selection: $job.sourceLanguage) {
                    Text("자동 감지").tag("auto")
                    Text("일본어").tag("ja")
                    Text("중국어").tag("zh")
                    Text("영어").tag("en")
                    Text("한국어").tag("ko")
                }
                Picker("번역 언어", selection: $job.targetLanguage) {
                    Text("한국어").tag("ko")
                    Text("영어").tag("en")
                    Text("일본어").tag("ja")
                    Text("중국어").tag("zh")
                }
                Picker("자막 위치", selection: $job.placesOnTop) {
                    Text("위쪽").tag(true)
                    Text("아래쪽").tag(false)
                }
                .pickerStyle(.segmented)
                Toggle(isOn: $job.skipsLogos) {
                    Text("계속 떠 있는 로고·워터마크 제외")
                    Text("영상의 대부분에서 같은 자리에 보이는 글자는 번역하지 않습니다.")
                }
                .disabled(job.scope == .current)
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            .disabled(job.running)

            VStack(alignment: .leading, spacing: 12) {
                if job.running {
                    ProgressView(value: job.progress) { Text(job.status).font(.caption).monospacedDigit() }
                } else if let error = job.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(job.status.isEmpty ? "다시 만들면 이 범위의 화면 글자 자막만 바뀝니다. 말 자막은 그대로 둡니다." : job.status)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    if job.running { Button("중지") { job.cancel() } }
                    Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("번역 자막 붙이기") { job.start(editor, appModel: model) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(job.running || editor.project.clips.isEmpty)
                }
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 480)
    }
}
