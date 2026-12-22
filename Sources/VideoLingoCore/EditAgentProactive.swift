import Foundation

// MARK: - 능동형 편집 에이전트: 스스로 살펴보고(분석) → 제안하고 → 실행 뒤 확인(검증)

/// 에이전트가 프로젝트를 보고 스스로 찾은 개선점 하나. 바로 실행할 수 있는 도구 목록을 함께 들고 있습니다.
public struct EditAgentInsight: Sendable, Equatable, Identifiable {
    public enum Category: String, Sendable, CaseIterable {
        case hook, deadAir, filler, retake, staticShot, emphasis, caption, structure

        public var symbol: String {
            switch self {
            case .hook: "bolt.horizontal"
            case .deadAir: "pause.circle"
            case .filler: "text.badge.minus"
            case .retake: "arrow.triangle.2.circlepath"
            case .staticShot: "viewfinder"
            case .emphasis: "face.smiling"
            case .caption: "captions.bubble"
            case .structure: "list.bullet.rectangle"
            }
        }
    }

    public enum Severity: Int, Sendable, Comparable {
        case tip = 0, suggest = 1, warn = 2
        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    }

    /// 내용 기준 지문(같은 문제면 같은 값) — "다시 보지 않기"에 씁니다.
    public var id: String
    public var category: Category
    public var severity: Severity
    public var start: Double?
    public var title: String
    public var detail: String
    public var actions: [EditAgentAction]

    public var isActionable: Bool { actions.contains { $0.mutatesProject } }

    public static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.title == b.title && a.detail == b.detail && a.start == b.start
    }
}

public enum EditAgentAnalyst {
    public struct Options: Sendable {
        public var minimumGap: Double = 2.0
        public var hookDelay: Double = 1.5
        public var staticShotLength: Double = 15
        public var limit: Int = 6
        public init() {}
    }

    static let fillerWords: Set<String> = ["음", "어", "아", "그", "저", "에", "엄", "흠", "으음", "음음", "어어", "아아", "그그", "um", "uh", "er", "hmm", "erm"]

    /// 지금 편집에서 다듬을 곳을 찾습니다(빠르고 결정적, LLM 없이).
    public static func scan(_ project: VideoEditProject, options: Options = .init()) -> [EditAgentInsight] {
        // 내용 없는 자리표시 자막은 말이 아닙니다. 이걸 말로 보면 나머지 영상 전체를 '빈 구간'으로 잘라 버립니다.
        let lines = EditAgentGrounding.transcript(of: project).filter { !isPlaceholder($0.text) }
        let duration = project.totalDuration
        guard duration > 0.5, !project.clips.isEmpty else { return [] }
        var out: [EditAgentInsight] = []

        guard !lines.isEmpty else {
            out.append(EditAgentInsight(id: "structure|nosub", category: .structure, severity: .tip, start: nil,
                                        title: "자막이 없어 내용을 볼 수 없어요",
                                        detail: "자막을 먼저 만들면 군말·빈 구간·반복 촬영을 찾아 드릴 수 있습니다.", actions: []))
            return out
        }

        let cutaways = project.overlayClips.filter { $0.layout == .fullCutaway && $0.videoHidden != true }
        func coveredByCutaway(_ a: Double, _ b: Double) -> Bool {
            cutaways.contains { $0.timelineStart < b && a < $0.timelineEnd }
        }

        // 자막이 한 줄도 없는 원본은 조용한 게 아니라 아직 받아쓰지 않은 것이라, 그 구간은 비었다고 판단하지 않습니다.
        var spans: [(start: Double, end: Double, path: String)] = []
        for clip in project.clips {
            let start = spans.last?.end ?? 0
            spans.append((start, start + clip.effectiveDuration, clip.sourcePath))
        }
        let transcribed = Set(spans.filter { span in lines.contains { $0.start < span.end && span.start < $0.end } }.map(\.path))
        func isKnownSilence(_ a: Double, _ b: Double) -> Bool {
            spans.allSatisfy { $0.start >= b - 0.01 || $0.end <= a + 0.01 || transcribed.contains($0.path) }
        }
        var silences: [(Double, Double)] = []
        if lines[0].start >= options.hookDelay { silences.append((0, max(0.3, lines[0].start - 0.25))) }
        for (a, b) in zip(lines, lines.dropFirst()) where b.start - a.end >= options.minimumGap {
            silences.append((a.end + 0.3, b.start - 0.3))
        }
        if let last = lines.last, duration - last.end >= options.minimumGap { silences.append((last.end + 0.4, duration)) }
        // 절반 넘게 잘라야 한다면 빈 구간이 아니라 자막이 덜 만들어진 영상입니다.
        let isSparse = silences.filter { isKnownSilence($0.0, $0.1) }.reduce(0) { $0 + $1.1 - $1.0 } > duration * 0.5
        if isSparse {
            out.append(EditAgentInsight(
                id: "structure|sparse", category: .structure, severity: .tip, start: nil,
                title: "자막이 일부에만 있어요",
                detail: "자막 없는 곳이 정말 조용한지 알 수 없어 빈 구간 자르기는 제안하지 않습니다. 자막을 만들면 다시 살펴볼게요.", actions: []))
        }

        // 1) 첫머리(자막이 드문 영상에서는 짧은 도입부만): 말이 늦게 시작하면 시청자가 빠져나갑니다.
        if !isSparse || lines[0].start <= 10, lines[0].start >= options.hookDelay, !coveredByCutaway(0, lines[0].start), isKnownSilence(0, lines[0].start) {
            let end = max(0.3, lines[0].start - 0.25)
            out.append(EditAgentInsight(
                id: "hook|" + key(lines[0].text), category: .hook, severity: .warn, start: 0,
                title: "첫 말까지 \(sec(lines[0].start))초 비어 있어요",
                detail: "첫 3초가 이탈을 좌우합니다. 앞 \(sec(end))초를 잘라 바로 시작하게 합니다.",
                actions: [EditAgentAction(kind: .cutRange(start: 0, end: end))]))
        }

        // 2) 군말만 있는 자막 줄.
        let fillers = lines.filter { isFiller($0.text) }
        if !fillers.isEmpty {
            let acts = fillers.prefix(10).map {
                EditAgentAction(kind: .cutRange(start: max(0, $0.start - 0.05), end: min(duration, $0.end + 0.05)),
                                summary: "군말 '\($0.text.prefix(8))' (\(sec($0.start))초) 삭제")
            }
            out.append(EditAgentInsight(
                id: "filler|" + fillers.map { sec($0.start) + key($0.text) }.joined(), category: .filler, severity: .suggest, start: fillers[0].start,
                title: "군말 \(fillers.count)곳",
                detail: fillers.prefix(4).map { "\(sec($0.start))초 '\($0.text.prefix(8))'" }.joined(separator: ", ") + (fillers.count > 4 ? " …" : ""),
                actions: Array(acts)))
        }

        // 3) 재촬영 반복: 바로 다음 줄이 거의 같은 말이면 앞의 것(실수한 쪽)을 자릅니다.
        var retakes = 0
        for (a, b) in zip(lines, lines.dropFirst()) where retakes < 3 && b.start - a.end < 4 && !isFiller(a.text) {
            guard similar(a.text, b.text) else { continue }
            let cutEnd = max(a.end, b.start - 0.05)
            out.append(EditAgentInsight(
                id: "retake|" + key(a.text) + "|" + key(b.text), category: .retake, severity: .warn, start: a.start,
                title: "같은 말을 두 번 했어요 (\(sec(a.start))초)",
                detail: "'\(a.text.prefix(24))' → '\(b.text.prefix(24))'. 앞쪽 시도를 잘라 깔끔하게 남깁니다.",
                actions: [EditAgentAction(kind: .cutRange(start: a.start, end: cutEnd), summary: "\(sec(a.start))~\(sec(cutEnd))초 앞선 시도 삭제")]))
            retakes += 1
        }

        // 4) 말 사이·끝의 빈 구간.
        var gaps: [(Double, Double)] = []
        for (a, b) in zip(lines, lines.dropFirst()) where b.start - a.end >= options.minimumGap {
            let s = a.end + 0.3, e = b.start - 0.3
            if e - s >= 1.0, !coveredByCutaway(s, e), isKnownSilence(s, e) { gaps.append((s, e)) }
        }
        if let last = lines.last, duration - last.end >= options.minimumGap, !coveredByCutaway(last.end, duration), isKnownSilence(last.end, duration) {
            gaps.append((last.end + 0.4, duration))
        }
        if !isSparse, !gaps.isEmpty {
            let total = gaps.reduce(0) { $0 + $1.1 - $1.0 }
            out.append(EditAgentInsight(
                id: "deadair|" + gaps.map { sec($0.0) }.joined(separator: ","), category: .deadAir, severity: .suggest, start: gaps[0].0,
                title: "말 없는 빈 구간 \(gaps.count)곳 (총 \(sec(total))초)",
                detail: gaps.prefix(4).map { "\(sec($0.0))~\(sec($0.1))초" }.joined(separator: ", ") + (gaps.count > 4 ? " …" : "") + " — 앞뒤 0.3초는 남기고 자릅니다.",
                actions: gaps.prefix(12).map { EditAgentAction(kind: .cutRange(start: $0.0, end: $0.1)) }))
        }

        // 5) 오래 그대로인 화면 → 강조 지점에 줌.
        let moments = AutoZoomPlanner.moments(in: project)
        var cursor = 0.0
        var staticClips = 0
        for clip in project.clips {
            let d = clip.effectiveDuration
            defer { cursor += d }
            guard d >= options.staticShotLength, clip.keyframes.isEmpty, clip.freezeFrame == nil, !coveredByCutaway(cursor, cursor + d) else { continue }
            staticClips += 1
        }
        if staticClips > 0, !moments.isEmpty {
            out.append(EditAgentInsight(
                id: "static|\(staticClips)|\(project.clips.count)", category: .staticShot, severity: .suggest, start: nil,
                title: "\(Int(options.staticShotLength))초 넘게 화면이 그대로인 클립 \(staticClips)개",
                detail: "강조·웃음 지점 \(moments.count)곳에 부드러운 줌을 넣어 지루함을 줄입니다.",
                actions: [EditAgentAction(kind: .autoZoom(style: "smooth"))]))
        }

        // 6) 웃음 지점에 리액션 스티커(이미 붙은 곳 제외).
        let laughs = moments.filter { m in
            m.kind == .laugh && !project.trackedAttachments.contains { $0.startTime - 1.5 < m.time && m.time < $0.endTime + 1.5 }
        }.prefix(3)
        if !laughs.isEmpty {
            out.append(EditAgentInsight(
                id: "laugh|" + laughs.map { sec($0.time) }.joined(separator: ","), category: .emphasis, severity: .tip, start: laughs.first?.time,
                title: "웃음 포인트 \(laughs.count)곳에 리액션이 없어요",
                detail: laughs.map { "\(sec($0.time))초 '\($0.text.prefix(12))'" }.joined(separator: ", "),
                actions: laughs.map { EditAgentAction(kind: .addSticker(id: "lol", time: $0.time, duration: 1.6, position: "topRight")) }))
        }

        // 7) 자막 가독성(방송 자막 규칙).
        if let track = project.subtitleTracks.first(where: { $0.isVisible && !$0.cues.isEmpty }) {
            let issues = BroadcastCaptionRules.review(track, rate: BroadcastFrameRate(30)).filter { $0.severity >= .warning }
            if let first = issues.first {
                out.append(EditAgentInsight(
                    id: "caption|\(issues.count)|" + first.message, category: .caption, severity: .tip, start: first.start,
                    title: "읽기 어려운 자막 \(issues.count)곳",
                    detail: first.message + (issues.count > 1 ? " 외 \(issues.count - 1)곳" : ""),
                    actions: first.start.map { [EditAgentAction(kind: .seek(time: $0), summary: "첫 번째 문제 위치로 이동")] } ?? []))
            }
        }

        // 8) 숏폼 길이.
        if project.aspectPreset == .shortForm9x16, duration > 60 {
            out.append(EditAgentInsight(
                id: "structure|shortlen", category: .structure, severity: .tip, start: nil,
                title: "세로 숏폼인데 \(Int(duration))초예요",
                detail: "쇼츠·릴스는 60초 이하가 유리합니다. '가장 재밌는 50초만 남겨줘'처럼 요청해 보세요.", actions: []))
        }

        return Array(out.sorted { a, b in
            a.severity != b.severity ? a.severity > b.severity : (a.start ?? .infinity) < (b.start ?? .infinity)
        }.prefix(options.limit))
    }

    /// LLM 조회 도구(review_edit) 결과 글.
    public static func report(_ project: VideoEditProject) -> String {
        let found = scan(project)
        guard !found.isEmpty else { return "review_edit: 눈에 띄는 문제 없음" }
        return "review_edit:\n" + found.map { insight in
            let tools = insight.actions.map { "\($0.summary)" }.joined(separator: "; ")
            return "- [\(insight.category.rawValue)] \(insight.title) — \(insight.detail)\(tools.isEmpty ? "" : " (제안: \(tools))")"
        }.joined(separator: "\n")
    }

    // MARK: 도우미

    static func normalized(_ text: String) -> String {
        text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    /// '새 자막을 입력하세요'처럼 내용 대신 들어간 자리표시 글인지.
    static func isPlaceholder(_ text: String) -> Bool {
        ["", "자막없음", "새자막을입력하세요", "nosubtitle", "nosubtitles"].contains(normalized(text))
    }

    static func isFiller(_ text: String) -> Bool {
        let words = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return !words.isEmpty && words.count <= 4 && words.allSatisfy { fillerWords.contains($0) }
    }

    /// 거의 같은 문장인지(앞부분 반복 또는 글자 짝 겹침 70% 이상).
    static func similar(_ a: String, _ b: String) -> Bool {
        let x = normalized(a), y = normalized(b)
        guard x.count >= 4, y.count >= 4 else { return false }
        if x == y { return true }
        let shorter = x.count <= y.count ? x : y, longer = x.count <= y.count ? y : x
        if shorter.count >= 6, longer.hasPrefix(shorter) { return true }
        func pairs(_ s: String) -> Set<String> {
            let c = Array(s)
            return Set(zip(c, c.dropFirst()).map { String([$0, $1]) })
        }
        let p = pairs(x), q = pairs(y)
        let inter = Double(p.intersection(q).count), union = Double(p.union(q).count)
        return union > 0 && inter / union >= 0.7
    }

    static func key(_ text: String) -> String { String(normalized(text).prefix(16)) }
    static func sec(_ t: Double) -> String { String(format: "%.1f", max(0, t)) }
}

// MARK: - 실행 뒤 확인

public enum EditAgentVerifier {
    /// 실행 전 계획을 미리 살핍니다(말 중간을 자르는지 등).
    public static func preflight(_ actions: [EditAgentAction], project: VideoEditProject) -> [String] {
        let lines = EditAgentGrounding.transcript(of: project)
        var notes: [String] = []
        for action in actions where action.isEnabled {
            let bounds: [Double]
            switch action.kind {
            case .cutRange(let s, let e): bounds = [s, e]
            case .keepRange(let s, let e): bounds = [s, e]
            default: continue
            }
            for t in bounds where t > 0.05 && t < project.totalDuration - 0.05 {
                if let line = lines.first(where: { $0.start + 0.3 < t && t < $0.end - 0.3 }) {
                    notes.append("\(EditAgentAnalyst.sec(t))초가 말 중간이에요: '\(line.text.prefix(20))'")
                }
            }
        }
        return Array(Set(notes)).sorted()
    }

    /// 실행 전후를 비교해 이상한 점을 알려 줍니다. 비어 있으면 통과.
    public static func check(before: VideoEditProject, after: VideoEditProject, actions: [EditAgentAction], steps: [EditAgentExecutionStep]) -> [String] {
        var notes: [String] = []
        let enabled = actions.filter(\.isEnabled)
        let cutRequested = enabled.contains { if case .cutRange = $0.kind { return true }; if case .keepRange = $0.kind { return true }; return false }
        let rangeSucceeded = steps.contains { $0.succeeded && ($0.summary.contains("삭제") || $0.summary.contains("남기기")) }
        if cutRequested, rangeSucceeded, after.totalDuration >= before.totalDuration - 0.05 {
            notes.append("자르기를 했는데 전체 길이가 줄지 않았습니다.")
        }
        let remade = enabled.contains { if case .randomCut = $0.kind { return true }; return false }
        for case .randomCut(let cut) in enabled.map(\.kind) where after.totalDuration < cut.duration - 0.5 {
            notes.append("요청한 \(RandomTrackCut.clock(cut.duration))보다 짧은 \(RandomTrackCut.clock(after.totalDuration)) 영상입니다. 트랙에 영상을 더 올리고 다시 요청해 보세요.")
        }
        if !remade, before.totalDuration > 3, after.totalDuration < max(1, before.totalDuration * 0.15) {
            notes.append("영상이 \(EditAgentAnalyst.sec(before.totalDuration))초 → \(EditAgentAnalyst.sec(after.totalDuration))초로 거의 다 잘렸습니다. 의도가 아니면 되돌리세요.")
        }
        let tinyBefore = before.clips.filter { $0.effectiveDuration < 0.3 }.count
        let tinyAfter = after.clips.filter { $0.effectiveDuration < 0.3 }.count
        if tinyAfter > tinyBefore {
            notes.append("아주 짧은 조각 클립이 \(tinyAfter - tinyBefore)개 생겼습니다(깜빡임처럼 보일 수 있음).")
        }
        let outside = after.subtitleTracks.flatMap(\.cues).filter { $0.startTime >= after.totalDuration - 0.01 }.count
        let outsideBefore = before.subtitleTracks.flatMap(\.cues).filter { $0.startTime >= before.totalDuration - 0.01 }.count
        if outside > outsideBefore {
            notes.append("영상 끝 뒤로 밀려난 자막이 \(outside - outsideBefore)개 있습니다.")
        }
        if overlaps(after) > overlaps(before) {
            notes.append("겹치는 자막이 \(overlaps(after) - overlaps(before))곳 생겼습니다.")
        }
        return notes
    }

    /// 0.4초보다 가깝게 붙은 자르기들은 하나로 합칩니다(사이에 깜빡이는 조각이 남지 않게).
    public static func mergeNearbyCuts(_ ops: [(op: AIEditOperation, summary: String)], gap: Double = 0.4) -> [(op: AIEditOperation, summary: String)] {
        var cuts: [(s: Double, e: Double, summary: String)] = []
        var others: [(op: AIEditOperation, summary: String)] = []
        for item in ops {
            if case .cutRange(let s, let e) = item.op.kind { cuts.append((s, e, item.summary)) } else { others.append(item) }
        }
        cuts.sort { $0.s < $1.s }
        var merged: [(s: Double, e: Double, summary: String)] = []
        for c in cuts {
            if let last = merged.last, c.s - last.e < gap {
                merged[merged.count - 1].e = max(last.e, c.e)
                merged[merged.count - 1].summary += " · " + c.summary
            } else {
                merged.append(c)
            }
        }
        return merged.map { (AIEditOperation(kind: .cutRange(start: $0.s, end: $0.e), reason: $0.summary), $0.summary) } + others
    }

    static func overlaps(_ project: VideoEditProject) -> Int {
        project.subtitleTracks.reduce(0) { total, track in
            let cues = track.cues.sorted { $0.startTime < $1.startTime }
            return total + zip(cues, cues.dropFirst()).filter { $1.startTime < $0.endTime - 0.05 }.count
        }
    }
}


/// A deterministic, reviewable plan. Each role proposes tools against the same timeline.
public enum EditDirector {
    public struct Plan: Sendable {
        public var actions: [EditAgentAction] = []
        public var roles: [UUID: String] = [:]
        public var notes: [String] = []
    }

    public static func plan(_ p: VideoEditProject, brief: String, choices: [String:Int] = [:]) -> Plan {
        var result = Plan()
        guard !p.clips.isEmpty else { return result }
        let style = brief.filter { !$0.isWhitespace }
        let short = style.contains("숏폼") || style.contains("쇼츠")
        let documentary = style.contains("다큐") || style.contains("인터뷰")
        let comedy = style.contains("예능") || style.contains("시트콤")
        let preserve = style.contains("길이유지") || style.contains("전체길이") || style.contains("무삭제")
        let noAudio = style.contains("원음") || style.contains("오디오유지")
        let speech = EditAgentGrounding.transcript(of: p)
        func add(_ role: String, _ action: EditAgentAction) {
            var item = action
            item.summary = "〔\(role)〕 " + item.summary
            item.isEnabled = (choices[role] ?? 0) >= 0
            result.roles[item.id] = role
            result.actions.append(item)
        }
        var cuts: [Range<Double>] = []
        var removed = 0.0
        let budget = p.totalDuration * (short ? 0.35 : documentary ? 0.10 : 0.20)
        for suggestion in EditAgentAnalyst.scan(p) {
            for action in suggestion.actions where action.mutatesProject {
                switch action.kind {
                case .cutRange(let a, let b):
                    guard !preserve, b > a, removed + b - a <= budget, cuts.count < 6,
                          !cuts.contains(where: { $0.overlaps(a..<b) }),
                          EditAgentVerifier.preflight([action], project: p).isEmpty else { continue }
                    if documentary && [.retake,.filler].contains(suggestion.category) { continue }
                    cuts.append(a..<b)
                    removed += b-a
                    add("구성", action)
                case .autoZoom:
                    if short || comedy { add("카메라", action) }
                case .addSticker:
                    if comedy && !noAudio && result.roles.values.filter({$0 == "그래픽"}).count < 3 { add("그래픽", action) }
                default: break
                }
            }
        }
        if short && p.aspectPreset != .shortForm9x16 { add("화면", .init(kind: .setAspectRatio(.shortForm9x16))) }
        if p.colorEffect.isIdentity && !style.contains("색감유지") {
            if short || comedy { add("색감", .init(kind: .applyLUTPreset(.vividShorts))) }
            else if style.contains("영화") { add("색감", .init(kind: .applyLUTPreset(.kodakFilm))) }
        }
        if !speech.isEmpty && !noAudio && !p.exportOptions.voiceEnhancement.enableNoiseReduction {
            add("음성", .init(kind: .configureVoiceEnhancement(noiseReduction: true, voiceRestoration: nil, dereverb: nil, strength: 0.35, reset: false)))
        }
        if speech.isEmpty { result.notes.append("대사 자막이 없어 대화 기반 컷은 생략했습니다.") }
        if preserve { result.notes.append("전체 길이를 유지합니다.") }
        if noAudio { result.notes.append("음성 보정과 효과음 추가를 생략합니다.") }
        if !cuts.isEmpty { result.notes.append(String(format: "구성 제안 전체 선택 시 약 %.1f초를 줄입니다.", removed)) }
        result.notes += review(p).prefix(3)
        return result
    }

    public static func review(_ p: VideoEditProject) -> [String] {
        let rate = BroadcastFrameRate.nearestStandard(to: Double(p.exportOptions.frameRate.numericValue ?? 30))
        var notes = BroadcastQC.reviewProject(p, rate: rate).filter { $0.severity >= .warning }.map {
            ($0.start.map { String(format: "%.1f초 · ", $0) } ?? "") + $0.message
        }
        let end = p.totalDuration
        let outside = p.subtitleTracks.flatMap(\.cues).filter { $0.endTime > end + 0.01 }.count
        if let index = p.footageIndex, index.covers(p) {
            for interval in index.eventRanges(in: p, labels: ["검은 화면", "정지"]).prefix(8) {
                notes.append(String(format: "%.1f–%.1f초 · 검은 화면 또는 정지 구간 확인", interval.start, interval.end))
            }
        }
        if outside > 0 { notes.insert("영상 끝을 넘는 자막 \(outside)개", at: 0) }
        return notes
    }

    /// Never drop text, change timed words, or shorten a cue below the editor minimum.
    public static func repair(_ p: VideoEditProject) -> VideoEditProject {
        var output = p
        let end = p.totalDuration
        let rate = BroadcastFrameRate.nearestStandard(to: Double(p.exportOptions.frameRate.numericValue ?? 30))
        for (i, track) in p.subtitleTracks.enumerated() {
            guard !track.cues.isEmpty, track.cues.allSatisfy({ $0.wordStarts == nil }) else { continue }
            var candidate = BroadcastCaptionRules.conform(track, rate: rate).track
            let sourceText = track.cues.map(\.text).joined().filter { !$0.isWhitespace }
            guard candidate.cues.map(\.text).joined().filter({ !$0.isWhitespace }) == sourceText,
                  candidate.cues.count >= track.cues.count else { continue }
            for j in candidate.cues.indices {
                let next = j+1 < candidate.cues.count ? candidate.cues[j+1].startTime : end
                candidate.cues[j].endTime = min(end, next, candidate.cues[j].endTime)
            }
            guard candidate.cues.allSatisfy({ $0.startTime >= 0 && $0.endTime - $0.startTime >= EditTimelineEngine.minimumCueDuration }) else { continue }
            func count(_ t: EditableSubtitleTrack) -> Int {
                BroadcastCaptionRules.review(t, rate: rate).filter { $0.severity >= .warning }.count +
                    t.cues.filter { $0.endTime > end + 0.01 }.count
            }
            if count(candidate) < count(track) { output.subtitleTracks[i] = candidate }
        }
        return output
    }
}

extension EditAgentVerifier {
    public struct Preview: Sendable {
        public var project: VideoEditProject
        public var problems: [String]
        public var pairedFreeze = false
    }

    /// Pure timeline rehearsal. No editor mutation, undo entry, network or media writes.
    public static func preview(_ actions: [EditAgentAction], project: VideoEditProject, request: String = "",
                               trackID: UUID? = nil) -> Preview {
        let active = actions.filter(\.isEnabled)
        func stop(_ message: String) -> Preview { .init(project: project, problems: [message]) }
        if EditAgentIntent.readOnlyQuestion(request), active.contains(where: \.mutatesProject) {
            return stop("조회 요청에 편집 작업이 포함되었습니다.")
        }
        if let required = EditAgentIntent.requestedCuts(request) {
            var remaining = active.map(\.kind)
            for cut in required {
                guard let i = remaining.firstIndex(of: cut.kind) else { return stop("누락된 작업 · " + cut.summary) }
                remaining.remove(at: i)
            }
            if !remaining.isEmpty { return stop("요청한 삭제 구간 외의 작업이 있습니다.") }
        }
        var draft = project
        for action in active {
            switch action.kind {
            case .cutRange(let a,let b), .keepRange(let a,let b), .setSpeedRange(let a,let b,_):
                guard a >= 0, b > a, b <= project.totalDuration + 0.01 else { return stop("영상 길이를 벗어난 구간입니다.") }
            case .splitAt(let t):
                let result = EditTimelineEngine.splitClip(in: draft, at: t)
                guard result.rightClipID != nil else { return stop("분할 시각이 클립 경계와 너무 가깝습니다.") }
                draft = result.project
            case .addSubtitleAt(let t, let text):
                guard t >= 0, t < project.totalDuration, !text.isEmpty else { return stop("새 자막의 시각 또는 내용이 잘못되었습니다.") }
            default: break
            }
        }
        let ops = EditAgentIntent.timelineOperations(active)
        if !ops.isEmpty {
            let plan = AIEditPlan(summary: "미리 검증", operations: ops)
            let conform = AIEditConform(plan, project: draft)
            if let issue = conform.issue { return stop(issue) }
            draft = AIEditPlanExecutor.apply(plan, to: draft, rippleSubtitles: true).project
            guard !draft.clips.isEmpty, draft.totalDuration.isFinite, draft.totalDuration > 0 else {
                return stop("편집 후 남는 영상이 없습니다.")
            }
            if let cuts = EditAgentIntent.requestedCuts(request) {
                let removed = cuts.reduce(0.0) { sum, action in
                    if case .cutRange(let a, let b) = action.kind { return sum + b - a }
                    return sum
                }
                if abs(project.totalDuration - removed - draft.totalDuration) > 0.05 {
                    return stop("삭제 구간이 겹치거나 예상 길이와 일치하지 않습니다.")
                }
            }
        }
        // A new title on a held frame must be inserted after rippling the original cues.
        if active.count == 2,
           let freeze = active.first(where: { if case .insertFreezeFrame = $0.kind { true } else { false } }),
           case .insertFreezeFrame(let duration, let time?) = freeze.kind,
           let title = active.first(where: { $0.id != freeze.id }),
           case .addSubtitleAt(let start, let text) = title.kind, abs(start-time) < 0.01 {
            guard (0.5...30).contains(duration), time >= 0, time < draft.totalDuration,
                  let located = EditTimelineEngine.locate(timelineTime: time, placements: EditTimelineEngine.clipPlacements(in: draft.clips)) else {
                return stop("정지 화면을 넣을 위치와 길이를 확인하세요.")
            }
            var index = located.placement.clipIndex
            if abs(located.placement.timelineStart-time) > 0.001 {
                let split = EditTimelineEngine.splitClip(in: draft, at: time)
                guard split.rightClipID != nil else { return stop("정지 위치가 클립 경계와 너무 가깝습니다.") }
                draft = split.project
                index += 1
            }
            let clip = located.placement.clip, source = located.sourceTime
            var still = VideoClipSegment(sourcePath: clip.sourcePath, displayName: "정지 화면", sourceDuration: clip.sourceDuration,
                sourceStart: source, sourceEnd: min(clip.sourceDuration, source + 0.2), volume: 0, isMuted: true)
            still.freezeFrame = FreezeFrameConfig(sourceTime: source, duration: duration)
            draft.clips.insert(still, at: index)
            draft.shiftOverlays(after: time, by: duration)
            let track = draft.subtitleTracks.first { $0.id == trackID } ?? draft.subtitleTracks.first ?? EditableSubtitleTrack(name: "편집 도우미")
            if !draft.subtitleTracks.contains(where: { $0.id == track.id }) { draft.subtitleTracks.append(track) }
            let result = EditTimelineEngine.addCue(in: draft, trackID: track.id, startTime: time, duration: duration, text: text)
            guard let id = result.cueID,
                  let cue = result.project.subtitleTracks.flatMap(\.cues).first(where: { $0.id == id }),
                  abs(cue.startTime-time) < 0.01, abs(cue.endTime-time-duration) < 0.01,
                  abs(result.project.totalDuration-project.totalDuration-duration) < 0.05 else {
                return stop("정지 화면과 새 자막이 일치하지 않습니다.")
            }
            return .init(project: result.project, problems: [], pairedFreeze: true)
        }
        return .init(project: draft, problems: [])
    }
}
