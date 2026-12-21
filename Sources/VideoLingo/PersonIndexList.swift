import SwiftUI
import VideoLingoCore

/// 편집 도우미 대화에 붙는 인물 색인. 얼굴·이름·나오는 시각을 보여 주고, 시각을 누르면 그 위치로 갑니다.
struct PersonIndexList: View {
    let editor: VideoEditorModel
    /// 답을 만들 때의 색인. 이름과 시각은 지금 편집에 맞춰 다시 계산합니다.
    let saved: [PersonIndex.Entry]
    /// 이름을 찾아 달라는 답이면 보이는 사람마다 화면 자막에서 이름 후보를 읽어 붙입니다.
    var findsNames = false
    @State private var showsAll = false
    @State private var profiling: Profiling?
    @State private var hints: [UUID: [PersonLookup.NameHint]] = [:]
    @State private var reading: String?

    private struct Profiling: Identifiable {
        let id: UUID
        var name: String?
    }
    @State private var expanded: Set<UUID> = []

    private static let firstPeople = 8
    private static let firstTimes = 6

    var body: some View {
        let ids = Set(saved.map(\.id))
        let live = PersonIndex.entries(people: editor.recognizedPeople.filter { ids.contains($0.id) }, in: editor.project)
        if live.isEmpty {
            Text("이 색인은 새 색인이나 편집으로 바뀌었습니다. 다시 요청하면 지금 타임라인으로 만듭니다.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            let shown = showsAll ? live : Array(live.prefix(Self.firstPeople))
            VStack(alignment: .leading, spacing: 8) {
                if let reading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(reading).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                ForEach(showsAll ? live : Array(live.prefix(Self.firstPeople))) { entry in row(entry) }
                if live.count > Self.firstPeople {
                    Button(showsAll ? "접기" : "나머지 \(live.count - Self.firstPeople)명 보기") { showsAll.toggle() }
                        .controlSize(.small)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sheet(item: $profiling) { PersonProfileSheet(editor: editor, personID: $0.id, startName: $0.name) }
            .task(id: findsNames ? shown.map(\.id) : []) { if findsNames { await readNames(shown.map(\.id)) } }
            .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func readNames(_ ids: [UUID]) async {
        // 처음 여덟 명 뒤로는 '나머지 보기'를 눌렀을 때도 너무 오래 걸리지 않게 나온 시간이 긴 서른 명까지만 읽습니다.
        let waiting = editor.recognizedPeople.filter { ids.prefix(30).contains($0.id) && PersonIndex.isAutomaticName($0.name) && hints[$0.id] == nil }
        for (n, person) in waiting.enumerated() {
            reading = "화면 자막에서 이름을 읽는 중… \(n + 1)/\(waiting.count)" + (n == 0 ? " (처음에는 30초쯤)" : "")
            let found = await PersonLookupService.hints(for: person, among: editor.recognizedPeople)
            guard !Task.isCancelled else { return }
            hints[person.id] = found
        }
        reading = nil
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
                if findsNames, person?.profile == nil, PersonIndex.isAutomaticName(entry.name), let names = hints[entry.id] {
                    let likely = names.filter(\.isLikely).prefix(3)
                    if likely.isEmpty {
                        Text("뚜렷한 이름 후보가 없습니다. ‘정보 찾기’에서 입력하세요.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 4) {
                            Text("혹시").font(.caption).foregroundStyle(.secondary)
                            ForEach(likely, id: \.name) { hint in
                                Button(hint.name + "?") { profiling = .init(id: entry.id, name: hint.name) }
                                    .font(.caption)
                                    .controlSize(.mini)
                                    .help("‘\(hint.name)’의 정보를 찾아 이 사람이 맞는지 확인합니다.")
                            }
                        }
                    }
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
}
