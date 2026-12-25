import Foundation

/// 모델이나 말 풀이가 만든 계획이 사용자가 한 말과 맞는지 실행 전에 따지고, 실행 뒤에는 실제로 바뀐 것만 말하게 합니다.
/// 모델을 믿지 않고 요청 글·대사·타임라인만 보고 정하므로 모델이 바뀌어도 그대로 씁니다.
public enum EditAgentIntent {
    public struct Problem: Sendable, Equatable {
        public let actionID: UUID
        public let message: String
        /// 이것 하나만 빼고 나머지를 하면 뜻이 달라지는 경우. 계획 전체를 멈춥니다.
        public let stopsAll: Bool
    }

    // MARK: 요청 읽기

    /// 따옴표 안은 자막에 쓸 글이지 지시가 아니므로 비웁니다.
    static func unquoted(_ text: String) -> String {
        text.replacingOccurrences(of: #"‘[^’]*’|“[^”]*”|"[^"]*"|'[^']*'"#, with: "‘’", options: .regularExpression)
    }

    static func has(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    static func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }

    /// "~하고", 쉼표로 이어진 말을 나눕니다. "~말고"는 앞쪽이 하지 말라는 말이라는 표시를 남깁니다.
    static func clauses(_ text: String) -> [String] {
        unquoted(text)
            .replacingOccurrences(of: #"(?<=[가-힣])[.!?]+\s*"#, with: "⟂", options: .regularExpression)
            .replacingOccurrences(of: #"(?:지\s*)?말고|지\s*않고"#, with: " 하지마⟂", options: .regularExpression)
            .replacingOccurrences(of: #"\s그리고\s|\s하고\s|(?<=[가-힣])(?<!어둡|밝|따뜻하|차갑|시원하|선명하|환하|진하)고\s+(?!할|하는|한\s|한다|말(?!소리|투|풍선|자막)|했|부르|얘기)|(?<!까)지만\s+|,\s*"#, with: "⟂", options: .regularExpression)
            // "앞에 5초는 따뜻하게 뒤에 5초는 차갑게"
            .replacingOccurrences(of: #"(?<=게)\s+(?=(?:앞|뒤|처음|마지막|끝|[0-9]+초)[^⟂]*[가-힣]게(?:\s|⟂|$))"#, with: "⟂", options: .regularExpression)
            .components(separatedBy: "⟂").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    public static func clauseCount(_ text: String) -> Int { clauses(text).count }

    static let prohibition = #"지(?:는)?(?:마|말|않)|하지마|금지|건드리지|안돼|안해|안(?:바꿔|넣어|지워|잘라|올려)"#

    static func prohibited(_ text: String) -> [String] { clauses(text).filter { has(compact($0), prohibition) } }

    /// 하지 말라는 말과 해 달라는 말이 함께 있는지. 한쪽만 보고 답하면 안 되므로 모델에게 맡깁니다.
    public static func isMixed(_ text: String) -> Bool {
        let all = clauses(text)
        let wanted = all.filter { !has(compact($0), prohibition) }
        guard wanted.count < all.count || has(compact(unquoted(text)), "빼고|제외") else { return false }
        return wanted.contains {
            let c = compact($0)
            return has(c, #"(?:줘|주세요|줄래|해라|하자|부탁해|부탁드려요|게|으로)[.!~]*$"#) && !has(c, "그대로(?:둬|두|놔|해)|놔둬|유지해")
        }
    }

    /// 화면이나 대사로 가리킨 곳("맛있다고 하는 순간에")인지. 재생 위치에 바로 넣으면 엉뚱한 곳에 들어갑니다.
    public static func pointsElsewhere(_ text: String) -> Bool {
        let c = compact(unquoted(text))
        guard !has(c, "^(?:자막|여기|현재|지금|이장면|이부분)|여기에|현재위치|재생위치") else { return false }
        return has(c, "(?:부분|장면|대목|순간|구간|얘기|이야기|때)(?:에|에서|쯤|마다)|[가-힣](?<!이)때(?!문)")
            || has(c, "^(?!이|현재|지금).+자막(?:을|를|은).*(?:바꿔|고쳐|수정|변경)")
    }

    /// 앞서 나눈 말이 없는데 "그거 좀 더 세게"처럼 가리키기만 한 말인지.
    public static func pointsAtNothing(_ text: String) -> Bool {
        has(compact(text), "^(?:그거|그것|그건|아까(?:그거|그것|꺼|거)?|방금(?:그거|그것|꺼|거)?)(?:을|를|은|는|도|만)?(?:좀|조금|더|덜|다시|많이|살짝)*(?:세게|강하게|약하게|크게|작게|길게|짧게|빠르게|느리게|밝게|어둡게|진하게|연하게|해)")
    }

    /// "시장 장면도 똑같이 해줘"처럼 앞서 한 일이 있어야 뜻이 정해지는 말인지.
    public static func repeatsPrevious(_ text: String) -> Bool {
        clauseCount(text) == 1 && has(compact(unquoted(text)), ".도(?:똑같이|그렇게|이렇게|같게|마찬가지로)(?:해|바꿔|만들|부탁)")
    }

    // MARK: 낱말 바꾸기

    /// "흑돼지를 흑우로 바꿔줘": 자막에 그 낱말이 있으면 문장은 두고 그 낱말만 바꿉니다.
    public static func wordReplacement(_ request: String, project: VideoEditProject) -> [EditAgentAction]? {
        let word = #"['"‘“]?([^\s,'"‘’“”]+?)['"’”]?"#
        guard let match = try? Regex(#"^\s*(?:자막(?:에서|에|의)\s*)?"# + word + #"(?:을|를)\s+['"‘“]?([^,'"‘’“”]+?)['"’”]?(?:으로|로)\s*(?:모두\s*|다\s*|전부\s*)?(?:바꿔|고쳐|수정해|변경해|교체해)\s*(?:줘|주세요)?[.!]?\s*$"#).wholeMatch(in: request),
              let from = match.output[1].substring.map(String.init), let to = match.output[2].substring.map(String.init),
              from != to, !has(from, "자막|문구|글자|글씨|제목|내용") else { return nil }
        let track = project.subtitleTracks.first { $0.isVisible && !$0.cues.isEmpty } ?? project.subtitleTracks.first { !$0.cues.isEmpty }
        let actions = (track?.cues ?? []).filter { $0.text.contains(from) }.map {
            EditAgentAction(kind: .editSubtitle(time: $0.startTime, text: $0.text.replacingOccurrences(of: from, with: to)))
        }
        return actions.isEmpty ? nil : actions
    }

    // MARK: 뜻이 분명한 말 바로 풀기

    /// "마지막 자막 지워줘", "자막 크게 하고 배경음악은 반으로", "10~15초만 흑백으로"처럼 뜻이 하나인 말은 모델 없이 풉니다.
    /// 한 절이라도 풀지 못하면 nil이라 모델에게 넘어갑니다.
    public static func direct(_ request: String, project: VideoEditProject, playhead: Double) -> [EditAgentAction]? {
        if let cuts = requestedCuts(request) { return cuts }
        if let pair = pairedActions(request, project: project) { return pair }
        // "크게 할 수 있어?", "올려줄 수 있어?"는 해 달라는 말입니다.
        let request = request.replacingOccurrences(of: #"줄\s*수\s*(?:있어|있나|있을까)요?\s*\??\s*$"#, with: "줘", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=게\s?)할\s*수\s*(?:있어|있나|있을까)요?\s*\??\s*$"#, with: "해줘", options: .regularExpression)
        let c = compact(request)
        // "첫 자막을 ‘…’로 바꿔줘", "두 번째 클립 지워줘"처럼 한 절로 끝나는 말.
        if c.count <= 80, !request.contains("?"), !has(compact(unquoted(request)), prohibition + "|말고|방법|어떻게|어때|할까|되나"), clauses(request).count == 1, let made = phrase(request, project: project) { return made }
        if let made = wholeTone(request) ?? startsLater(request, project: project) { return made }
        // "여기서 잘라서 나눠줘"
        if has(c, "^(?:여기|지금여기|지금|현재위치|재생위치)(?:에서|서)?(?:클립(?:을)?)?(?:잘라서|끊어서)?(?:둘로|두개로)?(?:나눠|분할해|쪼개)(?:줘|주세요|줄래)?[.!~]*$") { return [.init(kind: .splitAt(time: playhead))] }
        guard c.count <= 60, !request.contains(where: { "‘’“”\"'?".contains($0) }), !has(c, prohibition + "|말고|빼고|제외|방법|어떻게|어때|할까|되나|돼$"),
              has(c, #"(?:줘|주세요|줄래|해라|하자|부탁해|게|로|기|해|요|아|어|커|제거|삭제|색|흑백|여|바|봐|라|꺼|켜|딩동|우쉬|셔터|비프|효과음|하트|스티커)[.!~]*$"#) else { return nil }
        let parts = clauses(request)
        var out: [EditAgentAction] = [], topic = "", own = false
        func add(_ actions: [EditAgentAction]) {
            for new in actions where !out.contains(where: { $0.kind == new.kind }) {
                if case .styleSubtitles(let more) = new.kind, let i = out.firstIndex(where: { if case .styleSubtitles = $0.kind { true } else { false } }), case .styleSubtitles(let old) = out[i].kind {
                    out[i] = .init(kind: .styleSubtitles(old.adding(more)))
                } else { out.append(new) }
            }
        }
        for part in parts {
            let pc = compact(part)
            // "20초부터 40초까지 들어내고 앞뒤를 이어줘": 자르면 저절로 이어집니다.
            if has(pc, "^(?:앞뒤|나머지|남은(?:거|것|부분))[^0-9]*(?:이어|붙여|연결)"), out.contains(where: \.isDestructiveCut) { continue }
            if let made = phrase(part, project: project) { add(made); own = true; continue }
            if has(pc, "자막|글씨|글자") { topic = "자막 " } else if let sound = EditSoundCommand.target(pc) { topic = sound == .all ? "소리 " : sound.rawValue + " " }
            func solve(_ text: String) -> EditAgentAction.Kind? {
                if let range = subtitleRemoval(text, project: project, playhead: playhead) { return range }
                if let style = EditSubtitleStyle.parse(text) { return .styleSubtitles(style) }
                if let sound = EditSoundCommand.parse(text) { return .setVolume(sound) }
                if let range = colorRange(text, project: project, playhead: playhead) { return .colorRange(range) }
                return nil
            }
            // "배경음악만 들리게"는 다른 쪽을 끄라는 말입니다.
            if has(pc, "만(?:들리|나오|남|틀)"), let sound = EditSoundCommand.target(pc), sound == .music || sound == .original {
                add([.init(kind: .setVolume(.init(sound == .music ? .original : .music, .mute(true))))])
                own = true
            } else if let kind = solve(part) ?? (out.isEmpty || has(pc, "자막|글씨|글자") ? nil : solve(topic + part)) {
                add([.init(kind: kind)])
                own = true
            } else if parts.count > 1 {
                // "맛있네요 할 때 딩동, 바다 얘기 나올 때 우쉬 소리"처럼 절마다 가리킨 곳에 넣습니다.
                let spot = place(part, project: project)
                func parse(_ text: String) -> [EditAgentAction]? { EditAgentLocalParser.parse(text, duration: project.totalDuration, playhead: spot ?? playhead, placed: spot != nil)?.actions }
                let sound = has(pc, "딩동|우쉬|셔터|글리치|비프|라이저|붐") && !has(pc, "넣어|추가")
                guard let more = (sound ? parse(part.replacingOccurrences(of: #"\s*넣$"#, with: "", options: .regularExpression) + " 효과음 넣어줘") : nil) ?? parse(part), !more.isEmpty else { return nil }
                add(spot.flatMap { placing(more, at: $0) } ?? more)
                if spot != nil { own = true }
            } else { return nil }
        }
        return own ? out : nil
    }

    /// 자막만 지워 달라는 말이면 어느 자막인지까지. 여러 줄이 걸려 정할 수 없으면 nil.
    static func subtitleRemoval(_ text: String, project: VideoEditProject, playhead: Double) -> EditAgentAction.Kind? {
        let c = compact(unquoted(text))
        guard removesSubtitles(c), let at = c.range(of: "자막") else { return nil }
        let lines = EditAgentGrounding.transcript(of: project)
        let before = String(c[..<at.lowerBound])
        if has(before, "^(?:모든|전체|전부|영상(?:에)?(?:있는)?|화면(?:에)?(?:있는)?|이영상)?$") { return .removeSubtitles(start: nil, end: nil) }
        func one(_ line: EditAgentGrounding.Line?) -> EditAgentAction.Kind? { line.map { .removeSubtitles(start: $0.start, end: nil) } }
        if has(before, "^(?:맨)?(?:첫|첫번째|처음|앞)(?:줄)?$") { return one(lines.first) }
        if has(before, "^(?:맨)?(?:마지막|끝|뒤)(?:에|에있는|줄)?$") { return one(lines.last) }
        if has(before, "^\\S{1,2}번째(?:줄)?$"), let n = ordinals(before).first { return one(n < lines.count ? lines[n] : nil) }
        if has(before, "^(?:이|현재|지금|여기|여기있는|지금보이는)$") { return one(lines.first { $0.start - 0.05 <= playhead && playhead < $0.end }) }
        if let range = saidRange(before + "자막", total: project.totalDuration) ?? saidRange(before, total: project.totalDuration) { return .removeSubtitles(start: range.lowerBound, end: range.upperBound) }
        if let time = spokenTime(before, total: project.totalDuration) { return one(lines.first { $0.start - 0.05 <= time && time < $0.end }) }
        guard !before.contains(where: \.isNumber) else { return nil }
        let hits = mentioned(String(text[..<(text.range(of: "자막")?.lowerBound ?? text.endIndex)]), lines: lines)
        return hits.count == 1 ? one(hits[0]) : nil
    }

    /// "두 번째랑 세 번째" → [1, 2].
    static func ordinals(_ c: String) -> [Int] {
        c.matches(of: /(첫|두|세|네|다섯|여섯|일곱|여덟|아홉|열|[0-9]+)번째/).compactMap { m in
            Int(m.1).map { $0 - 1 } ?? ["첫", "두", "세", "네", "다섯", "여섯", "일곱", "여덟", "아홉", "열"].firstIndex(of: String(m.1))
        }.filter { $0 >= 0 }
    }

    /// "자막을 다 지워줘". 자막이 나오는 '부분'이나 자막 배경을 지우는 말은 아닙니다.
    static func removesSubtitles(_ c: String) -> Bool {
        has(c, "자막(?:들)?(?:만|을|은|도)?(?:좀|다|전부|모두|싹|전체|한줄|하나|만)*(?:지워|지우|삭제|없애|없앨|제거|빼(?!고))")
    }

    /// 구간만 색을 바꾸라는 말이면 그 구간과 값.
    static func colorRange(_ text: String, project: VideoEditProject, playhead: Double?) -> EditColorRange? {
        guard var tone = EditColorRange.tone(text), let range = colorSpan(text, project: project, playhead: playhead) else { return nil }
        tone.start = range.lowerBound
        tone.end = range.upperBound
        return tone
    }

    static func colorSpan(_ text: String, project: VideoEditProject, playhead: Double?) -> Range<Double>? {
        let c = compact(unquoted(text)), total = project.totalDuration
        if let range = saidRange(c, total: total) { return range.upperBound - range.lowerBound < total - 0.1 ? range : nil }
        let clips = EditTimelineEngine.clipPlacements(in: project.clips)
        if clips.count > 1 {
            if has(c, "첫(?:번째)?(?:장면|클립|컷)"), let first = clips.first { return first.timelineStart..<first.timelineEnd }
            if has(c, "마지막(?:장면|클립|컷)"), let last = clips.last { return last.timelineStart..<last.timelineEnd }
            if let named = clipNumbers(c, count: clips.count), named.count == 1 { return clips[named[0]].timelineStart..<clips[named[0]].timelineEnd }
            if let playhead, has(c, "(?:이|현재|지금|여기)(?:장면|클립|컷|부분|구간)|여기만"),
               let now = clips.first(where: { $0.timelineStart <= playhead && playhead < $0.timelineEnd }) { return now.timelineStart..<now.timelineEnd }
        }
        // "바다 나올 때부터 끝까지"
        if has(c, "부터(?:쭉|계속|맨)*끝까지"), !c.contains(where: \.isNumber) {
            let hits = mentioned(text, lines: EditAgentGrounding.transcript(of: project))
            return hits.count == 1 ? hits[0].start..<total : nil
        }
        guard has(c, "부분|장면|대목|구간|얘기|이야기|때|동안|(?:데|곳)(?:만|에|서)"), !c.contains(where: \.isNumber), !has(c, "뒤|이후|전까지|부터") else { return nil }
        let hits = mentioned(text, lines: EditAgentGrounding.transcript(of: project))
        return hits.count == 1 ? hits[0].start..<max(hits[0].start + 0.2, hits[0].end) : nil
    }

    /// "10초에", "10초쯤"처럼 적은 시각이 하나뿐이면 그 시각.
    static func spokenTime(_ text: String, total: Double) -> Double? {
        let times = Set(compact(unquoted(text)).matches(of: /([0-9]+(?:\.[0-9]+)?)초(?:에|쯤|지점|부분|$)/).compactMap { Double($0.1) }.filter { $0 <= total })
        return times.count == 1 ? times.first : nil
    }

    // MARK: 저절로 바로잡기

    /// 뜻이 하나로 정해지는 실수만 고칩니다.
    public static func corrected(_ actions: [EditAgentAction], request: String, project: VideoEditProject) -> [EditAgentAction] {
        if let paired = freezeCaption(actions, request: request) { return paired }
        let actions = placedByClause(titled(actions, request: request, project: project), request: request, project: project)
        let c = compact(unquoted(request))
        let cues = project.subtitleTracks.flatMap(\.cues)
        let resets = has(c, "초기화|원래|되돌|리셋|해제|기본|없애|꺼|끄")
        let shown = EditAgentGrounding.transcript(of: project)
        // 색을 말한 절이 구간을 가리키면, 전체에 거는 작업도 그 구간에만 겁니다.
        let toned = clauses(request).filter { has(compact($0), EditAgentRelevance.evidence["adjust_color"]!) && !has(compact($0), "자막|글씨|글자") }
        // "마지막 8초는 점점 말고 그냥 어둡게"는 구간이 앞 절에만 있습니다.
        let spot = toned.count == 1 ? colorSpan(toned[0], project: project, playhead: nil)
            ?? prohibited(request).compactMap { colorSpan($0, project: project, playhead: nil) }.first : nil
        // 같은 도구를 두 번 부르면 크기나 볼륨이 두 번 바뀌므로 하나로 합칩니다.
        var once: [EditAgentAction] = []
        for action in actions {
            if case .styleSubtitles(let more) = action.kind, let i = once.firstIndex(where: { if case .styleSubtitles = $0.kind { true } else { false } }), case .styleSubtitles(let first) = once[i].kind {
                once[i] = .init(id: once[i].id, kind: .styleSubtitles(more.adding(first)), isEnabled: once[i].isEnabled)
            } else if case .setVolume = action.kind, once.contains(where: { $0.kind == action.kind }) { continue } else { once.append(action) }
        }
        // "영상 끝을 3초 동안 멈춘 화면으로"의 3초는 길이입니다. 끝에서 3초 앞이 아니라 맨 끝에서 멈춥니다.
        let holdsEnd = has(c, "(?:영상|맨|화면)?(?:끝|마지막)(?:을|에|에서|은)?[^,]{0,14}(?:멈춘|멈춰|정지)") && !has(c, "자막|클립|장면|끝나|초에|전에|말할|할때") && project.totalDuration > 0.1
        let holds = clauses(request).filter { has(compact($0), "멈|정지|프리즈|스톱") }
            .flatMap { compact($0).matches(of: /([0-9]+(?:\.[0-9]+)?)초(?:만|간|동안|정도)/).compactMap { Double($0.1) } }
        return withoutRepeats(once.map { action in
            func with(_ kind: EditAgentAction.Kind) -> EditAgentAction { .init(id: action.id, kind: kind, isEnabled: action.isEnabled) }
            func fixedSubtitle(_ action: EditAgentAction) -> EditAgentAction {
                guard case .editSubtitle(let time, let text) = action.kind else { return action }
                if has(c, "(?:첫|첫번째|맨처음|마지막|맨끝)자막(?:을|은|만)"), let line = has(c, "(?:마지막|맨끝)자막") ? shown.last : shown.first, abs(line.start - time) > 0.05 {
                    return with(.editSubtitle(time: line.start, text: text))
                }
                if has(c, "넣|추가|달아|띄워"), !has(c, "바꿔|고쳐|수정|변경"), !cues.contains(where: { $0.startTime <= time + 0.05 && $0.endTime >= time - 0.05 }) {
                    return with(.addSubtitleAt(time: time, text: text))
                }
                return action
            }
            switch action.kind {
            case .insertFreezeFrame(let duration, _) where holdsEnd:
                return with(.insertFreezeFrame(duration: holds.count == 1 && (0.5...10).contains(holds[0]) ? holds[0] : duration, time: project.totalDuration - 0.05))
            case .applyLUTPreset where spot != nil && EditColorRange.tone(toned[0]) != nil:
                var range = EditColorRange.tone(toned[0])!
                range.start = spot!.lowerBound
                range.end = spot!.upperBound
                return with(.colorRange(range))
            case .adjustColor(let b, let k, let s, let w, false) where spot != nil && (b ?? k ?? s ?? w) != nil:
                let (bright, warm) = tone(c, b, w)
                return with(.colorRange(.init(start: spot!.lowerBound, end: spot!.upperBound, brightness: bright, contrast: k, saturation: c.contains("흑백") ? -1 : s, warmth: warm)))
            case .editSubtitle(_, let text), .addSubtitleAt(_, let text), .addSubtitleAtPlayhead(let text):
                // "자막은 노란색"을 글로 받아 적은 계획은 색을 바꾸는 작업으로 고칩니다.
                if has(compact(text), "^(?:\(EditSubtitleStyle.colorWords))[가-힣]{0,2}$"),
                   let style = clauses(request).lazy.compactMap(EditSubtitleStyle.parse).first(where: { $0.color != nil }) { return with(.styleSubtitles(style)) }
                return fixedSubtitle(action)
            case .insertFreezeFrame(let duration, let time) where holds.count == 1 && holds[0] != duration && (0.5...10).contains(holds[0]):
                return with(.insertFreezeFrame(duration: holds[0], time: time))
            case .styleSubtitles(let style): return with(.styleSubtitles(style.limited(to: request)))
            case .graphic(let command): return with(.graphic(placedGraphic(command, c, request: request, project: project)))
            case .setVolume(let command):
                // "음악은 건드리지 말고 원본 소리만"의 음악은 바꿀 것이 아닙니다.
                let kept = prohibited(request)
                let said = clauses(request).filter { !kept.contains($0) }.compactMap { EditSoundCommand.target(compact($0)) }
                guard said.count == 1, said[0] != command.target else { return action }
                return with(.setVolume(.init(said[0], command.change)))
            case .adjustColor(let b, let k, let s, let w, let reset) where !(reset && resets) && !c.contains("너무") && tone(c, b, w) != (b, w):
                let (bright, warm) = tone(c, b, w)
                return .init(id: action.id, kind: .adjustColor(brightnessDelta: bright, contrastDelta: k, saturationDelta: s, warmthDelta: warm, reset: false), isEnabled: action.isEnabled)
            case .adjustColor(let b, let k, let s, let w, true) where !resets && (b ?? k ?? s ?? w) != nil:
                return .init(id: action.id, kind: .adjustColor(brightnessDelta: b, contrastDelta: k, saturationDelta: s, warmthDelta: w, reset: false), isEnabled: action.isEnabled)
            case .configureVoiceEnhancement(let n, let v, let d, let s, true) where !resets && (n ?? v ?? d) != nil:
                return .init(id: action.id, kind: .configureVoiceEnhancement(noiseReduction: n, voiceRestoration: v, dereverb: d, strength: s, reset: false), isEnabled: action.isEnabled)
            default: return action
            }
        })
    }

    /// 같은 것을 같은 곳에 두 번 넣는 작업은 하나만 남깁니다.
    static func withoutRepeats(_ actions: [EditAgentAction]) -> [EditAgentAction] {
        func text(_ kind: EditAgentAction.Kind) -> (words: String, time: Double?)? {
            switch kind {
            case .addSubtitleAtPlayhead(let text): (compact(text), nil)
            case .addSubtitleAt(let time, let text): (compact(text), time)
            default: nil
            }
        }
        var out: [EditAgentAction] = []
        for action in actions {
            switch action.kind {
            case .addSubtitleAtPlayhead, .addSubtitleAt:
                let new = text(action.kind)!
                if let i = out.firstIndex(where: { old in
                    guard let old = text(old.kind), old.words == new.words else { return false }
                    guard let a = old.time, let b = new.time else { return true }
                    return abs(a - b) < 1
                }) {
                    // 시각을 적은 쪽을 남깁니다.
                    if text(out[i].kind)?.time == nil { out[i] = action }
                    continue
                }
            case .addSticker, .insertSFX, .insertFreezeFrame, .graphic, .cutRange, .splitAt:
                if out.contains(where: { $0.kind == action.kind }) { continue }
            default: break
            }
            out.append(action)
        }
        return out
    }

    /// "제목 ‘먹방 시작’ 띄우고"를 자막으로 넣는 계획은 제목 그래픽으로 고칩니다. 자막으로 넣으면 그 자리의 자막과 겹칩니다.
    private static func titled(_ actions: [EditAgentAction], request: String, project: VideoEditProject) -> [EditAgentAction] {
        guard let m = request.firstMatch(of: /제목(?:으로|을|은|도)?\s*[‘'“"]([^’'”"]+)[’'”"]|[‘'“"]([^’'”"]+)[’'”"]\s*(?:이라는|라는|이라고|라고)?\s*제목/),
              let said = m.1 ?? m.2 else { return actions }
        let wanted = compact(String(said))
        guard !has(compact(unquoted(request)), "제목(?:을|은)?(?:바꿔|바꾸|고쳐|고치|수정|변경|지워|삭제)|자막으로") else { return actions }
        let about = clauses(request).filter { $0.contains("제목") }
        let spot = about.count == 1 ? place(about[0], project: project) : nil
        return actions.map { action in
            var time: Double?
            switch action.kind {
            case .addSubtitleAtPlayhead(let text) where compact(text) == wanted: break
            case .addSubtitleAt(let at, let text) where compact(text) == wanted: time = at
            case .graphic(let command) where command.mode == .add && command.kind == .title && compact(command.text ?? "") == wanted && spot != nil:
                var moved = command
                moved.time = spot
                return .init(id: action.id, kind: .graphic(moved), isEnabled: action.isEnabled)
            default: return action
            }
            var title = GraphicCommand(.add, kind: .title)
            title.text = String(said)
            title.time = spot ?? time
            return .init(id: action.id, kind: .graphic(title), isEnabled: action.isEnabled)
        }
    }

    /// "따뜻하고 밝게"라고 했는데 빠졌거나 반대로 준 값을 채웁니다(빠른 말 풀이와 같은 세기).
    private static func tone(_ c: String, _ bright: Double?, _ warm: Double?) -> (Double?, Double?) {
        func fix(_ value: Double?, up: Bool, down: Bool, by step: Double) -> Double? {
            guard up != down else { return value }
            if up { return (value ?? 0) > 0 ? value : step }
            return (value ?? 0) < 0 ? value : -step
        }
        return (fix(bright, up: has(c, "밝게|밝고|밝은|환하게"), down: has(c, "어둡게|어둡고|어두운"), by: 0.08),
                fix(warm, up: has(c, "따뜻하|따뜻한"), down: has(c, "차갑게|차가운|시원하|시원한"), by: 0.28))
    }

    // MARK: 요청과 견주기

    static let keepWords = "만(?:딱|좀)?(?:남겨|남기|살려|살리|놔두|뽑아)|빼고(?:다|전부|모두|나머지|싹)"
    static let cutWords = "들어내|덜어내|지워|지우|잘라|짤라|자르|삭제|없애|빼줘|빼고|빼버|빼$|날려|날리"

    static let keepsSound = "(?:소리|음성|목소리|오디오|원음)(?:는|은|를|을)?(?:그대로|유지|건드리지|놔)"

    public static func problems(_ actions: [EditAgentAction], request: String, project: VideoEditProject, playhead: Double) -> [Problem] {
        let c = compact(unquoted(request))
        let total = project.totalDuration
        let lines = EditAgentGrounding.transcript(of: project)
        let parts = clauses(request)
        // "흑돼지만 빼고 다 지워"는 나누면 뜻이 뒤집히므로 통째로 봅니다.
        let whole = has(c, "빼고(?:다|전부|모두|나머지|싹)")
        let keep = targets(whole ? [request] : parts.filter { has(compact($0), keepWords) }, lines: lines, total: total)
        let cutParts = whole ? [] : parts.filter { has(compact($0), cutWords) && !has(compact($0), keepWords) && !aboutLayer(compact($0)) }
        let cut = targets(cutParts, lines: lines, total: total)
        // "처음 10초는 자르지 마"처럼 구간을 말한 금지는 그 구간만 막습니다(EditRequestPlan). 도구 전체를 막지 않습니다.
        let banned = Set(prohibited(request).filter { saidRange(compact($0), total: total) == nil }.flatMap { clause in
            EditAgentRelevance.evidence.filter { has(compact(clause), $0.value) }.map(\.key)
        })
        let wantedText = compact(parts.filter { !has(compact($0), prohibition) }.joined(separator: " "))
        let wanted = Set(EditAgentRelevance.evidence.filter { has(wantedText, $0.value) }.map(\.key))
        // 숫자로 말한 구간은 그대로 지켜야 합니다. 내용으로 말한 구간은 앞뒤를 가리키는 말이 없을 때만 견줍니다.
        let said = parts.compactMap { saidRange(compact($0), total: total) }
        // 대사로 가리킨 곳. 그 앞뒤를 말한 것이면 견주지 않습니다.
        let namedCut = targets(cutParts.filter { !has(compact($0), "앞|뒤|이후|다음|직전|전까지|부터|까지|사이|전에") }, lines: lines, total: total)
        let saidCut = cutParts.compactMap { saidRange(compact($0), total: total) }.first
        let colored = targets(parts.filter { has(compact($0), EditAgentRelevance.evidence["adjust_color"]!) && !has(compact($0), "뒤(?!에?[0-9])|이후|전까지|부터(?!.*까지)|부터.*끝까지") }, lines: lines, total: total)
        let slow = has(c, "느리|느려|천천|슬로"), fast = has(c, "빠르|빨리|빨라")
        let paced = targets(parts.filter { has(compact($0), EditAgentRelevance.evidence["set_speed_range"]!) && !has(compact($0), "뒤|다음|이후|직전|까지") }, lines: lines, total: total)
        let cool = has(c, "시원한|시원하|차가운|차갑")
        let lutSpot = parts.filter { has(compact($0), "색|필터|느낌|톤|룩") }.compactMap { colorSpan($0, project: project, playhead: playhead) }.first
        // "끄지 말고 조금만 줄여줘"는 끄지만 말라는 말입니다.
        let onlyMuteBanned = prohibited(request).contains { has(compact($0), "(?:끄|없애|지우)(?:지|기|하지마)") }
        // 색을 말한 절이 모두 구간을 가리키면 영상 전체 색을 건드리면 안 됩니다.
        let tonedParts = parts.filter { has(compact($0), EditAgentRelevance.evidence["adjust_color"]!) && !has(compact($0), "자막|글씨|글자") }
        let tonedSpot = !tonedParts.isEmpty && tonedParts.allSatisfy { colorSpan($0, project: project, playhead: playhead) != nil }
        var out: [Problem] = []
        func add(_ action: EditAgentAction, _ message: String, stop: Bool = false) {
            out.append(.init(actionID: action.id, message: message, stopsAll: stop))
        }
        func span(_ a: Double, _ b: Double) -> String { "\(sec(a))~\(sec(b))초" }

        let removed = union(actions.compactMap { if case .cutRange(let a, let b) = $0.kind, $0.isEnabled { a..<max(a, b) } else { nil } })
        for action in actions where action.isEnabled {
            if let tool = EditAgentRelevance.tool(of: action), banned.contains(tool), !wanted.contains(tool), !(onlyMuteBanned && action.changesVolume) {
                add(action, "하지 말라고 하신 작업입니다: \(action.summary)")
                continue
            }
            let styles = has(c, "(?:자막|글씨|글자)[^,]*(?:크게|작게|키워|키우|크기|굵게|위치|위로|아래로)") && !has(c, "넣|추가|달아|띄워|써줘|적어")
            if has(c, "글꼴|폰트|서체"), !has(c, "(?:글꼴|폰트|서체)[^,]*(?:커|크|작|키워|줄여|굵)"), EditAgentRelevance.tool(of: action).map({ $0.contains("subtitle") }) == true {
                add(action, "채팅에서 글꼴을 바꾸는 기능은 아직 없습니다. 자막 트랙의 스타일에서 바꿀 수 있습니다.")
                continue
            }
            switch action.kind {
            case .cutRange(let a, let b), .keepRange(let a, let b), .setSpeedRange(let a, let b, _):
                if a >= b - 0.01 || a >= total {
                    add(action, "시작과 끝 시각이 맞지 않습니다. 영상은 \(sec(total))초까지입니다.", stop: true)
                    continue
                }
                if action.isDestructiveCut, cutParts.isEmpty, removesSubtitles(c) {
                    add(action, "자막만 지우는 요청인데 영상을 자르는 계획입니다. delete_subtitle을 쓰세요.", stop: true)
                    continue
                }
            case .toggleReverseSelectedClip, .applySpeedCurvePreset, .setStabilizationSelectedClip:
                if let range = said.first, !project.clips.isEmpty, project.clips.count == 1 || !project.clips.contains(where: { abs($0.effectiveDuration - (range.upperBound - range.lowerBound)) < 0.5 }) {
                    add(action, "클립 전체에 적용되는 작업입니다. \(span(range.lowerBound, range.upperBound))만 바꾸려면 먼저 그곳에서 클립을 나눠 주세요.", stop: true)
                    continue
                }
            case .addSubtitleAtPlayhead, .addSubtitleAt, .editSubtitle:
                if has(c, "자막[^,]*색(?:으로|을|은|깔|$)"), !has(c, "넣|추가|달아|띄워|써줘|적어") {
                    add(action, "자막 색을 바꾸는 요청인데 글을 넣거나 고치는 작업입니다. style_subtitle의 color를 쓰세요.")
                    continue
                }
                if styles {
                    add(action, "자막의 크기·위치를 바꾸는 요청인데 글을 넣거나 고치는 작업입니다. style_subtitle을 쓰세요.")
                    continue
                }
            default: break
            }
            switch action.kind {
            case .cutRange(let a, let b):
                if total > 1, removed.reduce(0, { $0 + $1.upperBound - $1.lowerBound }) >= total - 0.5 {
                    add(action, "영상을 거의 다 지우는 계획입니다.", stop: true)
                } else if actions.contains(where: { if case .keepRange(let s, let e) = $0.kind, $0.isEnabled { overlap(a..<max(a, b), s..<max(s, e)) > 0.5 } else { false } }) {
                    add(action, "\(span(a, b))를 지우면서 남기기도 하는 앞뒤가 안 맞는 계획입니다.", stop: true)
                } else if cut.allSatisfy({ overlap(a..<max(a, b), $0) < 0.1 }), let hit = paced.first(where: { overlap($0, a..<max(a, b)) > 0.5 }) {
                    add(action, "속도를 바꿔 달라고 하신 \(span(hit.lowerBound, hit.upperBound))를 지우는 계획입니다.", stop: true)
                } else if let hit = keep.first(where: { overlap($0, a..<max(a, b)) > 0.5 }) {
                    add(action, "남겨 달라고 하신 \(span(hit.lowerBound, hit.upperBound))를 지우는 계획입니다. 남길 때는 keep_range를 씁니다.", stop: true)
                } else if let saidCut, !actions.contains(where: { if case .cutRange(let s, let e) = $0.kind { overlap(saidCut, s..<max(s, e)) > 0.8 } else { false } }) {
                    add(action, "\(span(saidCut.lowerBound, saidCut.upperBound))를 지워 달라고 하셨는데 \(span(a, b))를 지우는 계획입니다.", stop: true)
                } else if saidCut == nil, let want = namedCut.first, !removed.contains(where: { r in namedCut.contains { overlap($0, r) > 0.3 } }) {
                    add(action, "\(span(want.lowerBound, want.upperBound))에 나오는 부분을 지워 달라고 하셨는데 \(span(a, b))를 지우는 계획입니다.", stop: true)
                } else if has(c, "앞(?:부분)?(?:은|을|만)?(?:다|전부|모두|싹)?(?:\(cutWords))"), let first = removed.first, first.lowerBound > 0.5 {
                    add(action, "앞부분을 지워 달라고 하셨는데 \(span(a, b))를 지우는 계획입니다.", stop: true)
                } else if has(c, "(?:뒤|뒷)(?:부분)?(?:은|는|을|만)?(?:다|전부|모두|싹)?(?:\(cutWords))"), let last = removed.last, last.upperBound < total - 0.5 {
                    add(action, "뒷부분을 지워 달라고 하셨는데 \(span(a, b))를 지우는 계획입니다.", stop: true)
                } else if onlySplits(c) {
                    add(action, "나눠 달라고 하셨는데 \(span(a, b))를 지우는 계획입니다. 나눌 때는 split_at을 씁니다.", stop: true)
                }
            case .keepRange(let a, let b):
                if onlySplits(c) {
                    add(action, "나눠 달라고 하셨는데 \(span(a, b))만 남기는 계획입니다. 나눌 때는 split_at을 씁니다.", stop: true)
                } else if !namedCut.isEmpty, !has(c, "만|남|뽑|살려|살리|나머지|요약|하이라이트") {
                    add(action, "일부를 지워 달라고 하셨는데 \(span(a, b))만 남기고 다 지우는 계획입니다. 지울 때는 cut_range를 씁니다.", stop: true)
                } else if keep.isEmpty, let hit = cut.first(where: { overlap($0, a..<max(a, b)) > 0.5 && overlap(a..<max(a, b), $0) > 0.5 }) {
                    add(action, "지워 달라고 하신 \(span(hit.lowerBound, hit.upperBound))만 남기는 계획입니다. 지울 때는 cut_range를 씁니다.", stop: true)
                }
            case .setSpeedRange where has(c, keepsSound), .applySpeedCurvePreset where has(c, keepsSound):
                add(action, "배속을 바꾸면 소리도 함께 빨라지거나 느려집니다. 소리는 그대로 두고 화면만 바꾸는 기능은 아직 없습니다.", stop: true)
            case .setSpeedRange(_, _, let rate) where slow != fast && (slow ? rate > 1 : rate < 1):
                add(action, slow ? "느리게 해 달라고 하셨는데 빠르게 하는 계획입니다. rate를 1보다 작게 쓰세요." : "빠르게 해 달라고 하셨는데 느리게 하는 계획입니다. rate를 1보다 크게 쓰세요.", stop: true)
            case .setSpeedRange(let a, let b, _) where !paced.isEmpty && !paced.contains(where: { overlap($0, a..<b) > 0.5 }):
                add(action, "\(span(paced[0].lowerBound, paced[0].upperBound))의 속도를 바꿔 달라고 하셨는데 \(span(a, b))를 바꾸는 계획입니다.", stop: true)
            case .applyLUTPreset where lutSpot != nil:
                add(action, "필터는 구간에 걸 수 없습니다. 구간에는 밝기·대비·채도·색온도를 바꿀 수 있습니다. adjust_color에 start와 end를 쓰세요.", stop: true)
            case .applyLUTPreset(.kodakFilm) where cool:
                add(action, "시원한 색을 원하셨는데 따뜻한 필터입니다. adjust_color의 warmth를 음수로 쓰세요.")
            case .randomCut:
                if RandomTrackCut.read(request) == nil, !has(c, "랜덤|랜던|무작위|아무|섞|트랙|v[1-9]|여러영상") {
                    add(action, "내용을 보고 고르는 것이 아니라 무작위로 뽑는 계획입니다. 남길 구간이나 내용을 알려 주시거나 ‘랜덤으로’라고 말해 주세요.", stop: true)
                }
            case .addSubtitleAtPlayhead(let text), .addSubtitleAt(_, let text):
                let new = compact(text)
                if text.contains(where: { "‘“\"".contains($0) }), text.contains(where: { "’”".contains($0) }) || text.filter({ $0 == "\"" }).count > 1 {
                    add(action, "넣을 글과 요청이 섞였습니다. 따옴표 안의 글만 넣으세요.", stop: true)
                } else if has(c, "자막[을은도][^,]*(?:고쳐|고치|바꿔|바꾸|수정|변경)"), !has(c, "넣|추가|달아|띄워|써줘|적어|새로") {
                    add(action, "있는 자막을 고쳐 달라고 하셨는데 새 자막을 넣는 계획입니다. edit_subtitle을 쓰세요.", stop: true)
                } else if ["자막내용", "고친자막"].contains(new), !compact(request).contains(new) {
                    add(action, "자막에 넣을 말이 정해지지 않았습니다.")
                } else if new.count >= 4, !compact(request).contains(new), !has(c, "복사|한번더|반복|다시넣|똑같이"),
                   lines.contains(where: { let old = compact($0.text); return old == new || (new.count >= 6 && old.hasPrefix(new)) }) {
                    add(action, "이미 있는 자막 ‘\(text.prefix(16))’을 또 넣는 작업입니다.")
                }
            case .editSubtitle(let time, _):
                if !project.subtitleTracks.flatMap(\.cues).contains(where: { abs($0.startTime - time) < 1.5 || ($0.startTime...max($0.startTime, $0.endTime)).contains(time) }) {
                    add(action, "\(sec(time))초에는 고칠 자막이 없습니다. [대사]에 있는 시작 시각을 쓰세요.")
                }
            case .adjustColor(nil, nil, nil, nil, let reset):
                if !reset { add(action, "색을 얼마나 바꿀지 값이 없습니다.") }
                else if !has(c, "초기화|원래|되돌|리셋|해제|기본|없애|꺼|끄") { add(action, "색 초기화는 요청에 없습니다. brightness·warmth 같은 값으로 조정하세요.") }
            case .insertFreezeFrame(_, let time), .insertSFX(_, _, let time):
                let name = if case .insertSFX = action.kind { "효과음" } else { "정지 화면" }
                // "시장 얘기할 때 우쉬 넣고 55초에 멈춰줘"의 우쉬는 55초와 견주면 안 됩니다. 그 작업을 말한 절이 가리킨 곳을 먼저 봅니다.
                let own = parts.count < 2 ? [] : parts.filter { part in EditAgentRelevance.tool(of: action).flatMap { EditAgentRelevance.evidence[$0] }.map { has(compact(part), $0) } ?? false }
                    .flatMap { places($0, lines: lines, total: total) }
                let spots = own.isEmpty ? places(request, lines: lines, total: total) : own
                if let time {
                    if !spots.isEmpty, !spots.contains(where: { abs($0 - time) < 3 }) {
                        add(action, "\(name)을 \(sec(time))초에 넣는 계획인데 말씀하신 곳은 \(spots.prefix(3).map(sec).joined(separator: "·"))초입니다. time을 그 시각으로 쓰세요.")
                    }
                } else if spots.count > 1 {
                    add(action, "\(name)을 넣을 곳이 여러 군데라 정하지 못했습니다. ‘15초에’처럼 시각을 말해 주세요. time을 하나씩 적어 여러 번 넣으세요.")
                }
            case .adjustColor where tonedSpot:
                add(action, "말씀하신 구간만이 아니라 영상 전체의 색을 바꾸는 계획입니다. adjust_color에 start와 end를 쓰세요.", stop: true)
            case .autoZoom where !has(c, "자동|강조|전체|곳곳") && (!said.isEmpty || !places(request, lines: lines, total: total).isEmpty):
                add(action, "자동 줌은 자막의 강조 지점마다 들어갑니다. 말씀하신 곳만 확대하는 기능은 아직 없습니다.", stop: true)
            case .styleSubtitles(let style):
                if style.isEmpty { add(action, "자막 모양에서 무엇을 바꿀지 정해지지 않았습니다.") }
                else if parts.contains(where: { EditSubtitleStyle.pointsAtOne($0) }), style != EditSubtitleStyle(color: style.color) {
                    add(action, "크기·위치·굵기는 자막 전체에 함께 적용됩니다. 한 줄만 바꾸는 기능은 아직 없습니다.", stop: true)
                } else if parts.contains(where: { EditSubtitleStyle.pointsAtOne($0) }) {
                    add(action, "한 줄의 색만 바꾸는 요청인데 자막 전체의 색을 바꾸는 계획입니다. graphic의 mode ‘자막색’과 time을 쓰세요.", stop: true)
                } else if has(c, "원래|기본|되돌|초기화"), style.size != nil {
                    add(action, "자막의 원래 크기를 알 수 없습니다. 방금 바꾼 것이면 실행 취소로 되돌리고, 아니면 ‘조금 작게’처럼 말해 주세요.", stop: true)
                } else if has(c, "배경색|바탕색"), style.color != nil {
                    add(action, "채팅에서 자막 배경 상자의 색을 바꾸는 기능은 아직 없습니다.")
                }
            case .removeStickers where !has(c, "지워|지우|빼|없애|삭제|제거|취소|치워|떼"):
                add(action, "스티커를 지워 달라는 말이 없는데 스티커를 지우는 계획입니다. 붙이는 도구는 add_sticker입니다.", stop: true)
            case .removeSubtitles(let start, let end):
                // "자막이랑 음악 둘 다 없애줘"
                if has(c, "자막(?:이랑|하고|과|랑)[^,]*(?:지워|삭제|없애|제거|빼줘)") { break }
                let asked = parts.filter { removesSubtitles(compact($0)) }
                let nth = Set(asked.flatMap { subtitleNumbers(compact($0), count: lines.count) })
                if nth.count > 1 {
                    var left = project
                    for case .removeSubtitles(let a?, let b) in actions.map(\.kind) { _ = left.removeSubtitles(in: a...max(a, b ?? a)) }
                    let kept = EditAgentGrounding.transcript(of: left).map(\.start)
                    let hit = Set(lines.indices.filter { !kept.contains(lines[$0].start) })
                    if hit != nth { add(action, "\(nth.sorted().map { "\($0 + 1)번째(\(sec(lines[$0].start))초)" }.joined(separator: "·")) 자막을 지워 달라고 하셨는데 계획이 다릅니다. delete_subtitle을 한 줄에 하나씩 쓰세요.", stop: true) }
                    break
                }
                if asked.isEmpty, has(c, "자막[^,]*(?:지워|삭제|없애|제거|빼)") {
                    add(action, "어느 자막을 지울지 정하지 못했습니다. ‘두 번째랑 세 번째 자막’처럼 말해 주세요.", stop: true)
                    break
                }
                if asked.isEmpty { add(action, "자막을 지워 달라는 말이 없는데 자막을 지우는 계획입니다.", stop: true); break }
                let exact = asked.compactMap { part -> (Double?, Double?)? in
                    if case .removeSubtitles(let a, let b)? = subtitleRemoval(part, project: project, playhead: playhead) { (a, b) } else { nil }
                }.first
                if let exact {
                    if exact.0 == nil ? start != nil : start.map({ abs($0 - exact.0!) > 1 && exact.1 == nil }) ?? true {
                        add(action, "지워 달라고 하신 자막과 다른 자막을 지우는 계획입니다.", stop: true)
                    }
                } else if start == nil {
                    add(action, "자막 전부를 지우는 계획인데 어느 자막인지 분명하지 않습니다. 시각이나 자막에 있는 말을 알려 주세요.", stop: true)
                } else if let a = start, !lines.contains(where: { $0.start - 1 <= max(a, end ?? a) && $0.end + 1 >= a }) {
                    add(action, "\(sec(a))초에는 지울 자막이 없습니다.")
                }
            case .setVolume(let command):
                let about = parts.filter { EditSoundCommand.target(compact($0)) != nil }.map(compact).joined(separator: ",")
                if case .fade = command.change {} else if EditSoundCommand.isPartial(about) {
                    add(action, "소리 크기는 영상 전체에만 바꿀 수 있습니다. 일부 구간만 바꾸는 기능은 아직 없습니다.", stop: true)
                } else if command.change == .mute(true), parts.contains(where: { EditSoundCommand.target(compact($0)) == command.target && has(compact($0), "들리|틀어|나오게|켜|그대로|놔|두고|키워|크게|끄지|없애지") }) {
                    add(action, "\(command.target.rawValue)는 들리게 해 달라고 하셨는데 끄는 계획입니다.", stop: true)
                } else if case .scale(let x) = command.change, case .scale(let y)? = parts.compactMap(EditSoundCommand.parse).first(where: { $0.target == command.target })?.change, (x > 1) != (y > 1) {
                    add(action, y > 1 ? "소리를 키워 달라고 하셨는데 줄이는 계획입니다." : "소리를 줄여 달라고 하셨는데 키우는 계획입니다.", stop: true)
                }
            case .colorRange(let range):
                if !colored.isEmpty, !colored.contains(where: { overlap($0, range.start..<max(range.start, range.end)) > 0.5 && overlap(range.start..<max(range.start, range.end), $0) > 0.4 }) {
                    add(action, "\(span(colored[0].lowerBound, colored[0].upperBound))의 색을 바꿔 달라고 하셨는데 \(span(range.start, range.end))를 바꾸는 계획입니다.", stop: true)
                }
            default: break
            }
        }
        // "시장은 빼고 바다는 느리게"에서 한쪽만 하면 안 됩니다.
        if let missed = cut.first, let first = actions.first(where: { $0.isEnabled && $0.mutatesProject }), !actions.contains(where: { $0.isEnabled && $0.isDestructiveCut }) {
            add(first, "지워 달라고 하신 \(span(missed.lowerBound, missed.upperBound))를 지우는 작업이 빠졌습니다. cut_range도 넣으세요.", stop: true)
        }
        // "15초짜리로 만들어줘"인데 결과 길이가 크게 다르면 고른 곳이 틀린 것입니다.
        if let m = c.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)(초|분)(?:짜리(?:영상|쇼츠|숏츠|숏폼|릴스|하이라이트|예고편|요약|로(?:줄|만들|편집|압축))|로(?:줄|만들|편집|압축|맞))/), let n = Double(m.1),
           let first = actions.first(where: { $0.isEnabled && $0.mutatesProject }), let length = plannedLength(actions, project: project) {
            let asked = m.2 == "분" ? n * 60 : n
            if asked < total, abs(length - asked) > max(2, asked * 0.3) {
                add(first, "\(sec(asked))초를 원하셨는데 결과가 \(sec(length))초가 되는 계획입니다.", stop: true)
            }
        }
        return out
    }

    /// 자르기·남기기·배속만 적용했을 때의 길이. 따로 계산할 수 없는 작업이 섞였으면 nil.
    private static func plannedLength(_ actions: [EditAgentAction], project: VideoEditProject) -> Double? {
        let ops = timelineOperations(actions)
        if actions.contains(where: { switch $0.kind { case .randomCut, .removeSilences: true; default: false } }) { return nil }
        let plan = AIEditPlan(summary: "", operations: ops)
        guard !ops.isEmpty else { return project.totalDuration }
        guard AIEditConform(plan, project: project).issue == nil else { return nil }
        return AIEditPlanExecutor.apply(plan, to: project).project.totalDuration
    }

    static func timelineOperations(_ actions: [EditAgentAction]) -> [AIEditOperation] {
        var ops: [AIEditOperation] = []
        for action in actions where action.isEnabled {
            switch action.kind {
            case .cutRange(let a, let b): ops.append(.init(kind: .cutRange(start: a, end: b), reason: ""))
            case .keepRange(let a, let b): ops.append(.init(kind: .keepRanges([.init(start: a, end: b)]), reason: ""))
            case .setSpeedRange(let a, let b, let rate): ops.append(.init(kind: .setSpeed(start: a, end: b, rate: rate), reason: ""))
            default: break
            }
        }
        return ops
    }

    /// 문제가 있는 작업을 빼거나 계획을 멈춥니다. 멈추면 actions가 비고 답에 이유가 들어갑니다.
    public static func enforced(_ response: EditAgentResponse, request: String, project: VideoEditProject, playhead: Double) -> EditAgentResponse {
        var out = response
        out.actions = corrected(response.actions, request: request, project: project)
        let found = problems(out.actions, request: request, project: project, playhead: playhead)
        guard !found.isEmpty else { return out }
        var seen = Set<String>()
        // 도구 이름이 든 문장은 모델에게 하는 말이므로 사용자에게는 뺍니다.
        let reasons = found.map { forUser($0.message) }.filter { seen.insert($0).inserted }
        let bad = Set(found.map(\.actionID))
        out.rawJSON = nil
        out.actions.removeAll { bad.contains($0.id) }
        if found.contains(where: \.stopsAll) || out.actions.isEmpty {
            var stopped = EditAgentResponse(reply: "요청과 맞지 않아 아무것도 바꾸지 않았습니다.\n" + reasons.prefix(3).map { "• " + $0 }.joined(separator: "\n"),
                                            actions: [], source: response.source)
            stopped.lookups = response.lookups
            return stopped
        }
        out.adjustments += reasons.prefix(3).map { "뺀 작업: " + $0 }
        return out
    }

    public static func forUser(_ message: String) -> String {
        message.components(separatedBy: ". ").filter { !has($0, "[a-z]+_[a-z]+|brightness|graphic|rate|time을|\\[대사\\]") }
            .joined(separator: ". ").trimmingCharacters(in: .whitespaces)
    }

    /// 영상이 아니라 자막·소리·그래픽을 지우라는 말인지("배경음악 없애줘").
    static func aboutLayer(_ c: String) -> Bool {
        has(c, "자막|글씨|글자|배경음|음악|bgm|브금|효과음|소리|스티커|그래픽|제목|배경|상자|필터|전환|색|채도") && !has(c, "부분|장면|구간|클립|영상|얘기|이야기|대목")
    }

    private static func onlySplits(_ c: String) -> Bool {
        has(c, "나눠|나누|분할|쪼개") && !has(c, cutWords + "|남겨|남기")
    }

    /// 말로 가리킨 구간들: 적은 시각이 있으면 그것, 없으면 말한 낱말이 나오는 대사.
    private static func targets(_ parts: [String], lines: [EditAgentGrounding.Line], total: Double) -> [Range<Double>] {
        parts.flatMap { part -> [Range<Double>] in
            let c = compact(unquoted(part))
            if let range = saidRange(c, total: total) { return [range] }
            guard !c.contains(where: \.isNumber) else { return [] }
            return mentioned(part, lines: lines).map { $0.start..<max($0.start + 0.01, $0.end) }
        }
    }

    /// 숫자로 말한 구간: "5초부터 9초", "처음 2초", "마지막 5초", "30초 뒤".
    static func saidRange(_ c: String, total: Double) -> Range<Double>? {
        func range(_ a: Double, _ b: Double) -> Range<Double>? { let e = min(b, total); return a >= 0 && a < e ? a..<e : nil }
        if let m = c.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)초(?:부터|에서)([0-9]+(?:\.[0-9]+)?)초(?:간|동안)/), let a = Double(m.1), let n = Double(m.2) { return range(a, a + n) }
        if let m = c.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)초?(?:부터|에서|~|-)([0-9]+(?:\.[0-9]+)?)초/), let a = Double(m.1), let b = Double(m.2) { return range(a, b) }
        if let m = c.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)초?(?:부터|에서)(?:맨)?끝/), let a = Double(m.1) { return range(a, total) }
        if let m = c.firstMatch(of: /(?:처음|첫|앞|앞부분|시작|오프닝|인트로)에?([0-9]+(?:\.[0-9]+)?)초/), let n = Double(m.1) { return range(0, n) }
        if let m = c.firstMatch(of: /(?:마지막|끝|끝부분|뒷부분|엔딩|아웃트로|맨뒤|^뒤)(?:에|에서|의|쪽)?([0-9]+(?:\.[0-9]+)?)초/), let n = Double(m.1) { return range(max(0, total - n), total) }
        if let m = c.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)초(?:뒤|이후)(?:는|은|로|부터|를|전부|다)/), let a = Double(m.1) { return range(a, total) }
        return nil
    }

    static func mentioned(_ text: String, lines: [EditAgentGrounding.Line]) -> [EditAgentGrounding.Line] {
        let words = unquoted(text).components(separatedBy: CharacterSet.alphanumerics.inverted).flatMap { word -> [String] in
            guard word.count >= 2 else { return [] }
            // 조사를 뗀 말도 봅니다("흑돼지만" → "흑돼지").
            let bare = word.replacingOccurrences(of: "(?:에서|으로|이라고|라고|다고|다는|하는|부터|까지|이|가|을|를|은|는|만|도|에|로|의|랑|과|와)$", with: "", options: .regularExpression)
            return bare.count >= 2 ? [bare] : []
        }.filter { !has($0, "^(?:영상|자막|화면|클립|구간|부분|장면|나오|얘기|이야기|말하|전부|모두|나머지|남겨|남기|지워|잘라|삭제|시작|마지막|빼고|빼줘|처음|조금|해줘|주세요)") }
        return lines.filter { line in words.contains { line.text.contains($0) } }
    }

    /// 재생 위치 말고 다른 곳을 말로 가리켰으면 그 시각들.
    static func places(_ request: String, lines: [EditAgentGrounding.Line], total: Double) -> [Double] {
        let c = compact(unquoted(request))
        guard !has(c, "여기|현재|지금") else { return [] }
        let times = c.matches(of: /([0-9]+(?:\.[0-9]+)?)초(?:에|쯤|지점|부분)/).compactMap { Double($0.1) }.filter { $0 <= total }
        if !times.isEmpty { return Array(Set(times)).sorted() }
        // "첫 자막 빨간색으로"
        if has(c, EditSubtitleStyle.colorWords), let line = has(c, "(?:마지막|맨끝)자막") ? lines.last : has(c, "(?:첫|첫번째|맨처음|처음)자막") ? lines.first : nil { return [line.start] }
        // 맨 끝에는 클립이 없으므로 바로 앞을 씁니다.
        if has(c, "(?:끝|마지막)(?:에|을|부분|장면)") { return [max(0, total - 0.05)] }
        if has(c, "맨앞|맨처음|시작(?:에|할때|부분|하자)|첫(?:화면|장면|부분)|처음에") { return [0] }
        // "인사할 때"의 인사는 대사에 "안녕하세요"로 나옵니다.
        if has(c, "(?<!마지막|끝)인사(?:할때|하는|하면|부분|장면)") {
            let hello = lines.filter { $0.text.contains("안녕") }
            if hello.count == 1 { return [hello[0].start] }
        }
        // "먹는 장면", "웃는 부분"은 대사에 "먹어 볼게요"처럼 활용되어 나옵니다.
        if let verb = c.firstMatch(of: /(먹|걷|웃|울|뛰)는(?:장면|부분|데|곳|순간|대목)/) {
            let hits = lines.filter { $0.text.contains(String(verb.1)) }
            if hits.count == 1 { return [hits[0].start] }
        }
        // "맛있네요 자막만 분홍색으로"도 그 대사를 가리킨 말입니다.
        return pointsElsewhere(request) || (EditSubtitleStyle.pointsAtOne(request) && has(c, EditSubtitleStyle.colorWords)) ? mentioned(request, lines: lines).map(\.start) : []
    }

    /// 가리킨 곳이 하나로 정해지면 그 시각. 시각을 받지 못하는 도구도 재생 위치 대신 여기에 넣습니다.
    public static func place(_ request: String, project: VideoEditProject) -> Double? {
        let found = places(request, lines: EditAgentGrounding.transcript(of: project), total: project.totalDuration)
        return found.count == 1 ? found[0] : nil
    }

    /// "40초부터 빠르게 하고 인사할 때 하트"처럼 절마다 곳이 다르면, 효과음·스티커를 제 절이 가리킨 곳에 놓습니다.
    static func placedByClause(_ actions: [EditAgentAction], request: String, project: VideoEditProject) -> [EditAgentAction] {
        let parts = clauses(request)
        var out = actions
        for tool in ["add_sticker", "insert_sfx"] {
            let mine = out.indices.filter { EditAgentRelevance.tool(of: out[$0]) == tool }
            let about = parts.filter { part in EditAgentRelevance.evidence[tool].map { has(compact(part), $0) } ?? false }
            // 어느 절의 것인지 하나로 정해질 때만 옮깁니다.
            guard mine.count == 1, about.count == 1, !has(compact(about[0]), "뒤|다음|이후|직후|나서|끝나|전에|직전|부터|까지|사이"),
                  // "흑돼지 나올 때 불꽃 붙이고 붐 소리도"처럼 제 절에 곳이 없으면 앞에서 말한 곳입니다.
                  let time = place(about[0], project: project) ?? place(request, project: project) else { continue }
            var action = out[mine[0]]
            switch action.kind {
            case .addSticker(let id, _, let duration, let position): action = .init(id: action.id, kind: .addSticker(id: id, time: time, duration: duration, position: position), isEnabled: action.isEnabled)
            case .insertSFX(let id, let title, _): action = .init(id: action.id, kind: .insertSFX(sfxID: id, title: title, time: time), isEnabled: action.isEnabled)
            default: continue
            }
            out[mine[0]] = action
        }
        return out
    }

    /// 재생 위치에 넣는 작업들을 그 시각에 넣는 작업으로 고쳐 적습니다. 그런 작업이 없으면 nil.
    public static func placing(_ actions: [EditAgentAction], at time: Double) -> [EditAgentAction]? {
        var moved = false
        let out = actions.map { action -> EditAgentAction in
            var action = action
            switch action.kind {
            case .addSubtitleAtPlayhead(let text): action = .init(id: action.id, kind: .addSubtitleAt(time: time, text: text), isEnabled: action.isEnabled)
            case .addSticker(let id, nil, let duration, let position): action = .init(id: action.id, kind: .addSticker(id: id, time: time, duration: duration, position: position), isEnabled: action.isEnabled)
            case .insertSFX(let id, let title, nil): action = .init(id: action.id, kind: .insertSFX(sfxID: id, title: title, time: time), isEnabled: action.isEnabled)
            case .insertFreezeFrame(let duration, nil): action = .init(id: action.id, kind: .insertFreezeFrame(duration: duration, time: time), isEnabled: action.isEnabled)
            case .graphic(var command) where command.mode == .caption && command.time == nil:
                command.time = time
                action = .init(id: action.id, kind: .graphic(command), isEnabled: action.isEnabled)
            case .graphic(let command) where command.mode == .add && command.time == nil: break
            default: return action
            }
            moved = true
            return action
        }
        return moved ? out : nil
    }

    private static func overlap(_ a: Range<Double>, _ b: Range<Double>) -> Double {
        let size = a.upperBound - a.lowerBound
        return size > 0 ? max(0, min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound)) / size : 0
    }

    private static func union(_ ranges: [Range<Double>]) -> [Range<Double>] {
        ranges.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { out, r in
            if let last = out.last, r.lowerBound <= last.upperBound { out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound) } else { out.append(r) }
        }
    }

    static func sec(_ t: Double) -> String { String(format: "%.1f", max(0, t)) }

    // MARK: 사실대로 말하기

    private static let claim = "(?:줄였|바꿨|바꾸었|넣었|잘랐|잘라냈|잘라버렸|키웠|높였|낮췄|조정했|적용했|만들었|드렸|나눴|나누었|분리했|지웠|삭제했|추가했|맞췄|정리했|변경했|완료했|수정했|설정했|옮겼|붙였|남겼|처리했|제거했|띄웠|늘렸|편집했|끝냈|마무리했|느리게했|빠르게했|배속했|골랐)"

    private static let promise = "(?:겠습니다|겠어요|할게요|드릴게요|겠음)[.!~]*$"

    /// 모델의 말에서 "~했어요"라고 결과를 단정한 문장을 뺍니다. 결과는 앱이 직접 견줘 말합니다.
    public static func withoutClaims(_ reply: String) -> String {
        reply.replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\n", options: .regularExpression).components(separatedBy: "\n")
            .filter { !has(compact($0), claim) && !has(compact($0), promise) && !$0.trimmingCharacters(in: .whitespaces).isEmpty }.joined(separator: "\n")
    }

    /// 아무 작업도 없으면서 했다고 말하는 답인지.
    public static func claimsWork(_ reply: String) -> Bool {
        // "추가했는지 확인해 주세요"는 묻는 말입니다.
        let c = compact(reply).replacingOccurrences(of: claim + "는지", with: "", options: .regularExpression)
        return (has(c, claim) || has(c, "(?:겠습니다|할게요|드릴게요)[.!~]*$")) && !has(c, "못했|않았|없습니다|없어|주시면|알려|말씀")
    }

    /// 실행 전 계획을 사실만으로 적습니다: 지워지는 대사와 예상 길이.
    public static func planSummary(_ actions: [EditAgentAction], project: VideoEditProject) -> String {
        let lines = EditAgentGrounding.transcript(of: project)
        var ops: [AIEditOperation] = [], cuts: [Range<Double>] = [], keeps: [Range<Double>] = []
        for action in actions where action.isEnabled {
            switch action.kind {
            case .cutRange(let a, let b):
                ops.append(.init(kind: .cutRange(start: a, end: b), reason: ""))
                cuts.append(a..<max(a, b))
            case .keepRange(let a, let b):
                ops.append(.init(kind: .keepRanges([.init(start: a, end: b)]), reason: ""))
                keeps.append(a..<max(a, b))
            case .setSpeedRange(let a, let b, let rate): ops.append(.init(kind: .setSpeed(start: a, end: b, rate: rate), reason: ""))
            default: break
            }
        }
        let losing = lines.filter { line in
            let r = line.start..<max(line.start + 0.01, line.end)
            return cuts.contains { overlap(r, $0) > 0.5 } || (!keeps.isEmpty && !keeps.contains { overlap(r, $0) > 0.5 })
        }
        var out = ["편집 \(actions.filter(\.isEnabled).count)개를 준비했습니다."]
        if !ops.isEmpty {
            let plan = AIEditPlan(summary: "", operations: ops)
            if AIEditConform(plan, project: project).issue == nil {
                out.append("예상 길이: \(sec(project.totalDuration))초 → \(sec(AIEditPlanExecutor.apply(plan, to: project).project.totalDuration))초")
            }
        }
        if !losing.isEmpty {
            out.append("지워지는 대사 \(losing.count)줄: " + losing.prefix(3).map { "‘\($0.text.prefix(18))’" }.joined(separator: ", ") + (losing.count > 3 ? " …" : ""))
        }
        return out.joined(separator: "\n")
    }

    /// 실행 전후를 견줘 실제로 바뀐 것만 적습니다.
    public static func outcome(before: VideoEditProject, after: VideoEditProject, succeeded: Int) -> String {
        var same = after
        same.updatedAt = before.updatedAt
        guard same != before else { return "실행했지만 바뀐 내용이 없습니다." }
        var facts: [String] = []
        if abs(before.totalDuration - after.totalDuration) >= 0.05 { facts.append("길이 \(sec(before.totalDuration))초 → \(sec(after.totalDuration))초") }
        if before.clips.count != after.clips.count { facts.append("클립 \(before.clips.count)개 → \(after.clips.count)개") }
        let old = before.subtitleTracks.flatMap(\.cues).count, new = after.subtitleTracks.flatMap(\.cues).count
        if old != new { facts.append("자막 \(old)개 → \(new)개") }
        return "편집 \(succeeded)개를 적용했습니다." + (facts.isEmpty ? "" : " " + facts.joined(separator: " · "))
    }
}

extension EditAgentAction {
    /// 소리를 끄는 것이 아니라 크기만 바꾸는 작업인지.
    var changesVolume: Bool {
        if case .setVolume(let command) = kind, command.change != .mute(true) { true } else { false }
    }
}
