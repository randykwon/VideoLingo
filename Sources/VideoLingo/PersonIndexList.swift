import SwiftUI
import VideoLingoCore

/// 편집 도우미 대화에 붙는 인물 색인. 얼굴·이름·나오는 시각을 보여 주고, 시각을 누르면 그 위치로 갑니다.
struct PersonIndexList: View {
    let editor: VideoEditorModel
    /// 답을 만들 때의 색인. 이름과 시각은 지금 편집에 맞춰 다시 계산합니다.
    let saved: [PersonIndex.Entry]
    /// 정보를 찾아 달라는 답이면 스스로 찾은 후보를 사람마다 붙입니다.
    var findsNames = false
    @State private var showsAll = false
    @State private var profiling: Profiling?

    private struct Profiling: Identifiable {
        let id: UUID
        var name: String?
    }
    @State private var expanded: Set<UUID> = []

    private static let firstPeople = 8
    private static let firstTimes = 6

    var body: some View {
        let ids = Set(saved.map(\.id))
        let entries = PersonIndex.entries(people: editor.recognizedPeople.filter { ids.contains($0.id) }, in: editor.project)
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let live = saved.compactMap { byID[$0.id] }
        if live.isEmpty {
            Text("이 색인은 새 색인이나 편집으로 바뀌었습니다. 다시 요청하면 지금 타임라인으로 만듭니다.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                PersonAutoFillControls(editor: editor)
                ForEach(showsAll ? live : Array(live.prefix(Self.firstPeople))) { entry in row(entry) }
                if live.count > Self.firstPeople {
                    Button(showsAll ? "접기" : "나머지 \(live.count - Self.firstPeople)명 보기") { showsAll.toggle() }
                        .controlSize(.small)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sheet(item: $profiling) { PersonProfileSheet(editor: editor, personID: $0.id, startName: $0.name) }
            .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func row(_ entry: PersonIndex.Entry) -> some View {
        let person = editor.recognizedPeople.first { $0.id == entry.id }
        let isOpen = expanded.contains(entry.id)
        let times = isOpen ? entry.spans : Array(entry.spans.prefix(Self.firstTimes))
        return HStack(alignment: .top, spacing: 8) {
            Group {
                if let image = editor.personThumbnails[entry.id] {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "person.crop.square").resizable().aspectRatio(contentMode: .fit)
                        .foregroundStyle(.secondary).padding(8)
                }
            }
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(entry.name).font(.caption.weight(.semibold)).lineLimit(1)
                    Text("\(max(1, Int(entry.seconds.rounded())))초 · \(entry.spans.count)곳")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button(person?.profile == nil ? "정보 찾기" : "정보", systemImage: person?.profile == nil ? "magnifyingglass" : "info.circle") { profiling = .init(id: entry.id) }
                        .font(.caption)
                        .controlSize(.mini)
                        .buttonStyle(.borderless)
                        .help(person?.profile == nil ? "이 사람의 공개 정보를 찾거나 직접 입력합니다." : "붙인 정보를 보거나 고칩니다.")
                }
                if person?.profile == nil, let found = editor.personAutoFill.results[entry.id] ?? (findsNames ? editor.editChat.suggestions[entry.id] : nil) {
                    suggestion(found, for: entry)
                }
                if let headline = person?.profile?.headline, !headline.isEmpty {
                    Text(headline).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 58), spacing: 4, alignment: .leading)], alignment: .leading, spacing: 4) {
                    ForEach(times, id: \.self) { span in
                        Button((span.track > 1 ? "V\(span.track) " : "") + PersonIndex.clock(span.start)) {
                            editor.pause()
                            editor.seek(to: min(span.start + 0.05, editor.project.totalDuration))
                        }
                        .font(.caption.monospacedDigit())
                        .controlSize(.mini)
                        .help("\(PersonIndex.clock(span.start))~\(PersonIndex.clock(span.end)) · 이 위치로 이동")
                        .accessibilityLabel("\(entry.name) \(PersonIndex.clock(span.start))로 이동")
                    }
                    if entry.spans.count > Self.firstTimes {
                        Button(isOpen ? "접기" : "+\(entry.spans.count - Self.firstTimes)") {
                            if isOpen { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
                        }
                        .font(.caption.monospacedDigit())
                        .controlSize(.mini)
                        .buttonStyle(.borderless)
                        .help(isOpen ? "시각 접기" : "나머지 시각 보기")
                    }
                }
            }
        }
    }

    @ViewBuilder private func suggestion(_ found: PersonSuggestion, for entry: PersonIndex.Entry) -> some View {
        if !found.evidence.isEmpty {
            Text(found.evidence).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if let match = found.match {
            HStack(alignment: .top, spacing: 8) {
                AsyncImage(url: PersonLookupService.imageURL(match.imageFile)) { $0.resizable().aspectRatio(contentMode: .fill) } placeholder: {
                    Image(systemName: "person.crop.square").foregroundStyle(.secondary)
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("혹시 \(match.name)?").font(.caption.weight(.semibold))
                    let facts = match.profile.headline
                    if !facts.isEmpty { Text(facts).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    HStack(spacing: 4) {
                        Button("맞아요") { editor.setPersonProfile(entry.id, name: match.name, profile: match.profile) }
                            .help("‘\(match.name)’의 이름과 정보를 이 사람에게 저장합니다.")
                        Button("아니에요") { editor.personAutoFill.reject(entry.id, match: match); editor.editChat.suggestions[entry.id] = PersonSuggestion(names: found.names, reason: "‘\(match.name)’은(는) 아니라고 하셨습니다.") }
                            .help("이 후보를 지웁니다.")
                    }
                    .controlSize(.mini)
                }
            }
        } else {
            Text("미확인 · " + found.reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 4) {
            if !found.names.isEmpty { Text(found.match == nil ? "이름 단서" : "다른 후보").font(.caption).foregroundStyle(.secondary) }
            ForEach(found.names.prefix(3), id: \.self) { name in
                Button(name) { profiling = .init(id: entry.id, name: name) }
                    .help("‘\(name)’의 정보를 찾아 이 사람이 맞는지 확인합니다.")
            }
            if found.match == nil { Button("직접 입력") { profiling = .init(id: entry.id) }.help("이름을 넣어 다시 찾거나 정보를 직접 적습니다.") }
        }
        .font(.caption)
        .controlSize(.mini)
        .lineLimit(1)
    }
}


struct PersonAutoFillControls: View {
    @Environment(AppModel.self) private var app
    let editor: VideoEditorModel
    var body: some View {
        let batch = editor.personAutoFill
        let count = PersonAutoFill.targets(editor.recognizedPeople).count
        VStack(alignment: .leading, spacing: 5) {
            if batch.running {
                HStack {
                    ProgressView(value: Double(batch.completed), total: Double(max(1, batch.total)))
                    Text("\(min(batch.total, batch.completed + 1))/\(batch.total)").monospacedDigit()
                    Button("중지", role: .cancel) { batch.cancel() }
                }
            } else {
                Button {
                    batch.start(editor: editor, app: app)
                } label: {
                    Label("전체 인물 이름·정보 자동 입력 (\(count)명)", systemImage: "person.2.badge.gearshape")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(count == 0 || editor.isScanningPeople || editor.isReclusteringPeople || editor.editChat.busy)
                .help("전체 얼굴에서 공개 사진과 일치 근거가 충분한 인물만 저장합니다. 기존 이름과 정보는 유지합니다.")
            }
            if !batch.status.isEmpty {
                Text(batch.status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !batch.running && editor.lastPersonEditUndoLabel == PersonAutoFill.action {
                Button("자동 입력 되돌리기", systemImage: "arrow.uturn.backward") { editor.undoPersonEdit() }
                    .buttonStyle(.borderless).disabled(editor.isScanningPeople || editor.isReclusteringPeople)
            }
        }.controlSize(.small)
    }
}
