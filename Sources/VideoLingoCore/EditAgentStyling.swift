import Foundation

// MARK: - 채팅으로 바꾸는 자막 모양 · 소리 크기 · 구간별 색
// 말 풀이와 실제로 바꾸는 일을 함께 둡니다. 바꾼 뒤에는 실제 값을 돌려줘 답에 사실만 적게 합니다.

/// 바꾼 결과. 실패면 이유, 성공이면 실제로 바뀐 값.
public struct EditChange: Sendable, Equatable {
    public let done: Bool
    public let detail: String
    /// 바꿀 것 없이 이미 부탁한 대로인지. 함께 부탁한 다른 일까지 막을 이유가 아닙니다.
    public var satisfied = false
    static func already(_ detail: String) -> EditChange { .init(done: false, detail: detail, satisfied: true) }
    static func ok(_ detail: String) -> EditChange { .init(done: true, detail: detail) }
    static func no(_ detail: String) -> EditChange { .init(done: false, detail: detail) }
}

private func squeezed(_ text: String) -> String { EditAgentIntent.unquoted(text).lowercased().filter { !$0.isWhitespace } }
private func has(_ text: String, _ pattern: String) -> Bool { EditAgentIntent.has(text, pattern) }

/// 화면에 보이는 자막 전체의 모양. nil인 값은 그대로 둡니다.
public struct EditSubtitleStyle: Sendable, Equatable {
    public enum Position: String, CaseIterable, Sendable {
        case top = "위", middle = "가운데", bottom = "아래", higher = "조금 위", lower = "조금 아래"
    }
    /// 지금 크기의 몇 배.
    public var size: Double?
    public var position: Position?
    public var color: GraphicInk?
    public var bold: Bool?
    /// 글자 뒤 상자.
    public var background: Bool?
    public var visible: Bool?

    public init(size: Double? = nil, position: Position? = nil, color: GraphicInk? = nil, bold: Bool? = nil, background: Bool? = nil, visible: Bool? = nil) {
        self.size = size.flatMap { $0.isFinite ? min(3, max(0.3, $0)) : nil }
        self.position = position
        self.color = color
        self.bold = bold
        self.background = background
        self.visible = visible
    }

    public var isEmpty: Bool { self == EditSubtitleStyle() }

    public var summary: String {
        var parts: [String] = []
        if let size { parts.append(size >= 1 ? "글자 크게" : "글자 작게") }
        if let position { parts.append("위치 \(position.rawValue)") }
        if let color { parts.append(color.rawValue) }
        if let bold { parts.append(bold ? "굵게" : "얇게") }
        if let background { parts.append(background ? "배경 상자 켜기" : "배경 상자 끄기") }
        if let visible { parts.append(visible ? "보이기" : "숨기기") }
        if let visible, parts.count == 1 { return visible ? "자막 표시" : "자막 숨기기 (삭제 없이 표시만 끄기)" }
        return "자막 전체 모양 변경 (\(parts.joined(separator: " · ")))"
    }

    static let sizeWords = "크게|작게|키워|키우|크기|작아|커서|너무커|큼직|커지|작아지"
    static let positionWords = "위로|위쪽|위에|상단|맨위|아래|하단|가운데|중앙|중간|위치|올려|내려"
    static let colorWords = "색|노란|노랑|노랗|빨간|빨강|빨갛|파란|파랑|파랗|민트|초록|흰|하얀|하얗|핑크|분홍|보라|검정|검은|까만"

    static func ink(_ c: String) -> GraphicInk? {
        let names: [(GraphicInk, String)] = [
            (.yellow, "노란|노랑|노랗"), (.red, "빨간|빨강|빨갛|붉은"), (.blue, "파란|파랑|파랗"), (.mint, "민트|초록"),
            (.white, "흰|하얀|하얗"), (.pink, "핑크|분홍"), (.purple, "보라"), (.black, "검정|검은|까만")]
        let found = names.filter { has(c, $0.1) }
        return found.count == 1 ? found[0].0 : nil
    }

    /// "자막 글씨가 너무 작아 크게 키워줘". 한 줄만 가리키거나 글을 넣고 고치는 말이면 nil.
    public static func parse(_ text: String) -> EditSubtitleStyle? {
        let c = squeezed(text)
        guard !text.contains(where: { "‘’“”\"'".contains($0) }), has(c, "자막|글씨|글자|캡션"),
              !has(c, "넣|추가|달아|띄워|써줘|적어|제목|말풍선|번역|오타|스티커|효과음|음악|소리|글꼴|폰트|서체|화자|사람마다|단어|키워드|핵심|강조|효과|지워|지우|삭제"),
              !pointsAtOne(text) else { return nil }
        var style = EditSubtitleStyle()
        // "너무 작아"는 바꿀 방향의 반대말이므로 떼고 봅니다.
        let small = has(c, "너무작|작아(?:서|요)?|안보여|잘안보"), large = has(c, "너무(?:크|커|큼)|커서")
        let rest = c.replacingOccurrences(of: "너무작[은아다]?(?:서|요)?|너무[크커큼]다?(?:서|요)?|작아(?:서|요)?|커서", with: "", options: .regularExpression)
        let up = has(rest, "크게|키워|키우|큼직"), down = has(rest, "작게|(?:글씨|글자|크기)[^,]*줄[여이]")
        let much = has(c, "많이|훨씬|아주|엄청|두배|2배"), little = has(c, "조금|살짝|약간")
        if up != down { style.size = up ? (much ? 2 : little ? 1.15 : 1.35) : (much ? 0.5 : little ? 0.87 : 0.75) }
        else if !up, small != large { style.size = small ? 1.35 : 0.75 }
        let raise = has(c, "위로|위쪽|위에|상단|맨위|올려"), lower = has(c, "아래|하단|내려")
        // "너무 아래에 있어"는 올려 달라는 말입니다.
        if has(c, "너무(?:아래|밑|낮)") { style.position = has(c, "가운데|중앙|중간") ? .middle : .higher }
        else if has(c, "너무(?:위|높)") { style.position = has(c, "가운데|중앙|중간") ? .middle : .lower }
        else if has(c, "가운데|중앙|중간") { style.position = .middle }
        else if raise != lower { style.position = raise ? (little ? .higher : .top) : (little ? .lower : .bottom) }
        if has(c, "배경|바탕|박스|상자") {
            if has(c, "없애|빼|투명|끄|꺼|제거") { style.background = false } else if has(c, "깔아|켜|보이게") { style.background = true } else { return nil }
        } else { style.color = ink(c) }
        if has(c, "굵게|두껍게|볼드") { style.bold = true } else if has(c, "얇게|가늘게") { style.bold = false }
        if style.background == nil {
            if has(c, "숨겨|숨기|안보이게|꺼줘|꺼$|끄기") { style.visible = false } else if has(c, "다시보이|보이게|켜줘|다시켜") { style.visible = true }
        }
        return style.isEmpty ? nil : style
    }

    /// 자막 하나만 가리키는 말인지.
    static func pointsAtOne(_ text: String) -> Bool {
        let plain = EditAgentIntent.unquoted(text)
        guard let at = plain.range(of: "자막|글씨|글자|캡션", options: .regularExpression) else { return false }
        let words = plain[..<at.lowerBound].split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        guard let last = words.last else { return false }
        if words.count > 1, has(words[words.count - 2], "^화면|^영상"), has(last, "^(?:나오는|보이는|있는|달린|뜨는)$") { return false }
        // 꾸미는 말("인사말", "흑돼지 나오는")이 바로 앞에 있으면 그 자막만 가리키는 것으로 봅니다.
        return !has(last, "^(?:모든|모두|전체|전부|전체적으로|영상|화면|화면에|영상에|그냥|그리고|좀|조금|근데|일단|먼저|제발|밑에|아래|하단|이제|그럼|혹시|기존|큰|작은)$|(?:니까|어서|아서|여서|워서|면|게|고|데|로|은|만|도|줘|색|란|간|얀)$|^(?:노란|빨간|파란|하얀|흰|검은|분홍)")
    }

    /// 두 말을 하나로 합칩니다("크게 하고 노랗게").
    func adding(_ other: EditSubtitleStyle) -> EditSubtitleStyle {
        .init(size: other.size ?? size, position: other.position ?? position, color: other.color ?? color, bold: other.bold ?? bold,
              background: other.background ?? background, visible: other.visible ?? visible)
    }

    /// 모델이 덧붙인, 요청에 없는 값은 뺍니다.
    public func limited(to request: String) -> EditSubtitleStyle {
        let c = squeezed(request)
        var s = self
        if !has(c, Self.sizeWords) { s.size = nil }
        if !has(c, Self.positionWords) { s.position = nil }
        if !has(c, Self.colorWords) { s.color = nil }
        if !has(c, "굵|두껍|볼드|진하|얇|가늘") { s.bold = nil }
        if !has(c, "배경|박스|상자|바탕") { s.background = nil } else if has(c, "(?:배경|박스|상자|바탕)[^,]*(?:없애|빼|투명|끄|꺼|제거)") { s.background = false }
        if !has(c, "숨|보이|보여|꺼|끄|켜|없애|지워") { s.visible = nil }
        // 말에서 분명한 값은 말을 따릅니다.
        if let said = Self.parse(request) {
            if let size = said.size { s.size = s.size.flatMap { ($0 > 1) == (size > 1) && abs($0 - 1) > 0.02 ? $0 : nil } ?? size }
            s.position = said.position ?? s.position
            s.color = said.color ?? s.color
        }
        return s
    }

    public func apply(to project: inout VideoEditProject) -> EditChange {
        let all = project.subtitleTracks.indices.filter { !project.subtitleTracks[$0].cues.isEmpty }
        guard !all.isEmpty else { return .no("자막이 없습니다.") }
        if let visible {
            let changed = all.filter { project.subtitleTracks[$0].isVisible != visible }
            guard !changed.isEmpty else { return .already(visible ? "자막이 이미 보이고 있습니다." : "자막이 이미 숨겨져 있습니다.") }
            for i in changed { project.subtitleTracks[i].isVisible = visible }
            if EditSubtitleStyle(visible: visible) == self { return .ok("자막 트랙 \(changed.count)개") }
        }
        let shown = all.filter { project.subtitleTracks[$0].isVisible }
        guard let main = shown.max(by: { project.subtitleTracks[$0].style.fontSize < project.subtitleTracks[$1].style.fontSize }) else {
            return .no("보이는 자막이 없습니다. ‘자막 다시 보이게 해줘’라고 먼저 말해 주세요.")
        }
        let before = shown.map { project.subtitleTracks[$0] }
        // 번역과 원문이 함께 보이면 서로 겹치지 않게 간격을 유지한 채 함께 옮깁니다.
        let heights = shown.map { project.subtitleTracks[$0].style.positionY }
        var shift = 0.0
        if let position, let low = heights.min(), let high = heights.max() {
            switch position {
            case .top: shift = 0.12 - low
            case .middle: shift = 0.5 - (low + high) / 2
            case .bottom: shift = 0.9 - high
            case .higher: shift = max(0.08 - low, -0.08)
            case .lower: shift = min(0.95 - high, 0.08)
            }
        }
        for i in shown {
            var style = project.subtitleTracks[i].style
            if let size { style.fontSize = min(64, max(12, (style.fontSize * size).rounded())) }
            style.positionY = min(0.95, max(0.08, style.positionY + shift))
            if let bold { style.isBold = bold }
            if let background { style.backgroundOpacity = background ? max(0.55, style.backgroundOpacity) : 0 }
            if let color {
                style.textColorHex = color.hex
                // 줄마다 정한 색이 남아 있으면 전체 색이 보이지 않습니다.
                for j in project.subtitleTracks[i].cues.indices { project.subtitleTracks[i].cues[j].ink = nil }
            }
            project.subtitleTracks[i].style = style
        }
        guard shown.map({ project.subtitleTracks[$0] }) != before else {
            if let size { return .no(size > 1 ? "이미 가장 큰 크기(64)입니다." : "이미 가장 작은 크기(12)입니다.") }
            return .already("이미 그렇게 되어 있습니다.")
        }
        var facts: [String] = []
        let old = before[shown.firstIndex(of: main)!].style, new = project.subtitleTracks[main].style
        if old.fontSize != new.fontSize { facts.append("크기 \(Int(old.fontSize)) → \(Int(new.fontSize))") }
        if abs(old.positionY - new.positionY) > 0.001 { facts.append("세로 위치 \(Int((old.positionY * 100).rounded()))% → \(Int((new.positionY * 100).rounded()))%") }
        if shown.count > 1 { facts.append("자막 트랙 \(shown.count)개") }
        return .ok(facts.joined(separator: " · "))
    }
}

/// 소리 크기.
public struct EditSoundCommand: Sendable, Equatable {
    public enum Target: String, CaseIterable, Sendable { case all = "전체", music = "배경음악", original = "원본 소리", effects = "효과음" }
    public enum Change: Sendable, Equatable {
        /// 지금의 몇 배.
        case scale(Double)
        /// 맞출 크기(1 = 100%).
        case set(Double)
        case mute(Bool)
        /// 처음에 서서히 커지거나 끝에 서서히 작아지는 시간(초). nil이면 그대로 둡니다.
        case fade(in: Double?, out: Double?)
    }
    public var target: Target
    public var change: Change
    public init(_ target: Target, _ change: Change) {
        self.target = target
        self.change = change
    }

    public var summary: String {
        switch change {
        case .scale(let x): "\(target.rawValue) 크기를 지금의 \(Int((x * 100).rounded()))%로"
        case .set(let x): "\(target.rawValue) 크기를 \(Int((x * 100).rounded()))%로"
        case .mute(let on): "\(target.rawValue) \(on ? "끄기" : "켜기")"
        case .fade(let a, let b):
            target.rawValue + " " + [a.map { String(format: "처음 %.1f초 서서히 크게", $0) }, b.map { String(format: "끝 %.1f초 서서히 작게", $0) }].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// "음악이 마지막에 서서히 작아지게". 길이를 말하지 않으면 3초.
    static func fade(_ c: String) -> EditSoundCommand? {
        guard let target = target(c), target != .effects, has(c, "서서히|점점|천천히|페이드|스르륵|자연스럽게(?:작|커|줄|사라|시작|끝)"), !has(c, "장면|구간|클립|얘기|때|부터|방법|어떻게") else { return nil }
        let down = has(c, "작아|작게|줄어|줄여|사라|페이드아웃|꺼지|끝나"), up = has(c, "커지|크게|커져|페이드인|키워|시작되|나오게")
        guard down || up else { return nil }
        let seconds = min(10, max(0.3, c.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)초/).flatMap { Double($0.1) } ?? 3))
        return .init(target, .fade(in: up ? seconds : nil, out: down ? seconds : nil))
    }

    private func applyFade(in a: Double?, out b: Double?, to project: inout VideoEditProject) -> EditChange {
        let before = project
        func set(_ track: inout AudioBGMTrack) {
            if let a { track.fadeInDuration = a }
            if let b { track.fadeOutDuration = b }
        }
        if target != .original {
            if var bgm = project.bgmTrack { set(&bgm); project.bgmTrack = bgm }
            for i in project.audioTracks.indices where project.audioTracks[i].linkedVideoID == nil && project.audioTracks[i].segment?.detachedID == nil
                && !project.audioTracks[i].displayName.hasPrefix("🔊") && !project.audioTracks[i].sourcePath.contains("/StockSFX/") { set(&project.audioTracks[i]) }
            if target == .music, project.mixTracks.isEmpty { return .no("타임라인에 배경음악이 없습니다.") }
        }
        if target != .music, !project.clips.isEmpty {
            if let a { project.clips[0].fadeInDuration = min(a, project.clips[0].effectiveDuration / 2) }
            let last = project.clips.count - 1
            if let b { project.clips[last].fadeOutDuration = min(b, project.clips[last].effectiveDuration / 2) }
        }
        return project == before ? .no("이미 그렇게 되어 있습니다.") : .ok("")
    }

    static func target(_ c: String) -> Target? {
        // "노래가 말소리를 덮어", "목소리를 음악보다 크게"는 먼저 말한 쪽 이야기입니다.
        let music = c.range(of: "배경음악|배경음|bgm|브금|음악|노래", options: .regularExpression), voice = c.range(of: "원본소리|원음|현장음|목소리|말소리|음성", options: .regularExpression)
        if let music, let voice, has(c, "덮|가려|보다") { return music.lowerBound < voice.lowerBound ? .music : .original }
        let found: [Target] = [has(c, "배경음악|배경음|bgm|브금|음악|노래") ? .music : nil, has(c, "효과음") ? .effects : nil,
                               has(c, "원본소리|원본음|원음|영상소리|현장음|목소리|말소리|음성") ? .original : nil].compactMap { $0 }
        if found.count > 1 { return nil }
        return found.first ?? (has(c, "소리|볼륨|음량|오디오|음소거") ? .all : nil)
    }

    /// "배경음악 볼륨을 반으로 줄여줘". 구간만 바꾸거나 음악을 넣는 말이면 nil.
    public static func parse(_ text: String) -> EditSoundCommand? {
        let c = squeezed(text)
        guard let target = target(c), !text.contains(where: { "‘’“”\"'".contains($0) }), !isPartial(c),
              !has(c, "넣|추가|깔아|잡음|노이즈|소음|울려|울림|잔향|에코|또렷|분리|박자|비트|자막|때문|찾아|그대로|스티커") else { return nil }
        let up = has(c, "크게|키워|키우|올려|올리|높여|높이"), down = has(c, "작게|줄여|줄이|낮춰|낮추|조용히")
        if let m = c.firstMatch(of: /([0-9]+(?:\.[0-9]+)?)(?:%|퍼센트|프로)(로|으로|까지)?/), let n = Double(m.1) {
            if m.2 != nil { return .init(target, .set(n / 100)) }
            guard up != down else { return nil }
            return .init(target, .scale(up ? 1 + n / 100 : max(0, 1 - n / 100)))
        }
        if has(c, "꺼|끄|음소거|없애|빼줘|지워|제거") { return .init(target, .mute(true)) }
        if has(c, "켜|다시들리") { return .init(target, .mute(false)) }
        if has(c, "반으로|절반") { return .init(target, .scale(0.5)) }
        if has(c, "두배|2배") { return .init(target, .scale(2)) }
        let much = has(c, "많이|훨씬|확"), little = has(c, "조금|살짝|약간")
        if up != down { return .init(target, .scale(up ? (much ? 2 : little ? 1.25 : 1.5) : (much ? 0.35 : little ? 0.75 : 0.6))) }
        if has(c, "너무(?:크|커|시끄)") { return .init(target, .scale(0.6)) }
        if has(c, "너무작") { return .init(target, .scale(1.5)) }
        if has(c, "덮어|덮는|덮여|가려|보다(?:더)?(?:커|크|시끄)") { return .init(target, .scale(0.6)) }
        return nil
    }

    static func isPartial(_ c: String) -> Bool { has(c, "부분|장면|구간|클립|얘기|이야기|할때|나올때|[0-9]초|여기|처음|마지막|앞에|뒤에") }

    private func next(_ volume: Double, _ muted: Bool, limit: Double) -> (Double, Bool) {
        switch change {
        case .scale(let x): (min(limit, max(0, volume * x)), muted)
        case .set(let x): (min(limit, max(0, x)), x > 0 ? false : muted)
        case .mute(let on): (volume, on)
        case .fade: (volume, muted)
        }
    }

    public func apply(to project: inout VideoEditProject) -> EditChange {
        if case .fade(let a, let b) = change { return applyFade(in: a, out: b, to: &project) }
        func isEffect(_ t: AudioBGMTrack) -> Bool { t.displayName.hasPrefix("🔊") || t.displayName.hasSuffix("효과음") || t.sourcePath.contains("/StockSFX/") }
        func isOriginal(_ t: AudioBGMTrack) -> Bool { t.linkedVideoID != nil || t.segment?.detachedID != nil }
        var old: [String] = [], new: [String] = [], count = 0
        func say(_ v: Double, _ m: Bool) -> String { m ? "꺼짐" : "\(Int((v * 100).rounded()))%" }
        func changed(_ volume: Double, _ muted: Bool, limit: Double) -> (Double, Bool) {
            let (v, m) = next(volume, muted, limit: limit)
            count += 1
            old.append(say(volume, muted)); new.append(say(v, m))
            return (v, m)
        }
        let before = project
        if target == .all || target == .music {
            if var bgm = project.bgmTrack { (bgm.volume, bgm.isMuted) = changed(bgm.volume, bgm.isMuted, limit: 1.5); project.bgmTrack = bgm }
        }
        for i in project.audioTracks.indices {
            let kind: Target = isEffect(project.audioTracks[i]) ? .effects : isOriginal(project.audioTracks[i]) ? .original : .music
            guard target == .all || target == kind else { continue }
            let item = project.audioTracks[i]
            (project.audioTracks[i].volume, project.audioTracks[i].isMuted) = changed(item.volume, item.isMuted, limit: 1.5)
        }
        if target == .all || target == .original {
            // 소리를 따로 떼어 낸 클립은 오디오 트랙 쪽에서 바꿉니다. 미리보기가 100%까지만 키우므로 그 위로는 올리지 않습니다.
            for i in project.clips.indices where project.clips[i].detachedAudioID == nil && project.clips[i].freezeFrame == nil {
                let item = project.clips[i]
                (project.clips[i].volume, project.clips[i].isMuted) = changed(item.volume, item.isMuted, limit: max(1, project.clips[i].volume))
            }
            for i in project.overlayClips.indices where !project.overlayClips[i].isImage && project.overlayClips[i].detachedAudioID == nil {
                let item = project.overlayClips[i]
                (project.overlayClips[i].volume, project.overlayClips[i].isMuted) = changed(item.volume, item.isMuted, limit: max(1, project.overlayClips[i].volume))
            }
        }
        guard count > 0 else { return .no(target == .music ? "타임라인에 배경음악이 없습니다." : target == .effects ? "타임라인에 효과음이 없습니다." : "타임라인에 소리가 없습니다.") }
        guard project != before else {
            if Set(old) == ["꺼짐"] { return .no("\(target.rawValue)가 꺼져 있습니다. ‘\(target.rawValue) 켜줘’라고 먼저 말해 주세요.") }
            if target != .music, target != .effects, Set(old) == ["100%"], case .scale = change { return .no("원본 소리는 이미 100%입니다. 배경음악을 줄이거나 음성 보정을 써 보세요.") }
            return .already("이미 그렇게 되어 있습니다.")
        }
        let same = Set(old).count == 1 && Set(new).count == 1
        return .ok((same ? "\(old[0]) → \(new[0])" : "소리 \(count)개를 함께 바꿨습니다") )
    }
}

/// 한 구간에만 거는 색. 그래픽의 '조정 레이어'로 저장해 화면 그래픽 목록에서 다시 고치거나 지울 수 있습니다.
public struct EditColorRange: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var brightness: Double?, contrast: Double?, saturation: Double?, warmth: Double?
    public init(start: Double, end: Double, brightness: Double? = nil, contrast: Double? = nil, saturation: Double? = nil, warmth: Double? = nil) {
        self.start = start
        self.end = end
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
        self.warmth = warmth
    }

    public var isEmpty: Bool { [brightness, contrast, saturation, warmth].allSatisfy { abs($0 ?? 0) < 0.005 } }

    public var summary: String {
        var parts: [String] = []
        if let s = saturation, s <= -0.95 { parts.append("흑백") } else if let s = saturation, s != 0 { parts.append(s > 0 ? "채도 높임" : "채도 낮춤") }
        if let b = brightness, b != 0 { parts.append(b > 0 ? "밝게" : "어둡게") }
        if let c = contrast, c != 0 { parts.append(c > 0 ? "대비 강하게" : "대비 약하게") }
        if let w = warmth, w != 0 { parts.append(w > 0 ? "따뜻하게" : "차갑게") }
        return String(format: "%.1f~%.1f초만 색 변경 (", start, end) + parts.joined(separator: " · ") + ")"
    }

    /// 색을 어떻게 바꾸라는 말인지. 구간은 따로 정합니다.
    static func tone(_ text: String) -> EditColorRange? {
        let c = squeezed(text)
        guard !has(c, "자막|글씨|글자|배경|인물|전환|시네마|파스텔|틸|필름|레트로|스티커|소리|음성") else { return nil }
        let step = has(c, "조금|살짝|약간") ? 0.6 : has(c, "많이|훨씬|아주|확") ? 1.7 : 1
        var out = EditColorRange(start: 0, end: 0)
        if has(c, "흑백|모노|색(?:감|상)?(?:을|만|은)?(?:빼|없애|제거)") { out.saturation = -1 }
        else if has(c, "채도") { out.saturation = has(c, "높|올|강") ? 0.3 * step : has(c, "낮|내|줄|빼") ? -0.3 * step : nil }
        else if has(c, "진하|진한") { out.saturation = 0.3 * step } else if has(c, "연하게|옅") { out.saturation = -0.3 * step }
        if has(c, "밝게|밝고|환하게|밝기(?:를)?(?:좀|조금|살짝|약간|더|많이)*(?:올|높)") { out.brightness = 0.1 * step } else if has(c, "어둡게|어둡고|밝기(?:를)?(?:좀|조금|살짝|약간|더|많이)*(?:내|낮|줄)") { out.brightness = -0.1 * step }
        if has(c, "선명|쨍|화사") { out.contrast = 0.1 * step; out.saturation = out.saturation ?? 0.2 * step }
        if has(c, "대비") { out.contrast = has(c, "대비[^,]*(?:낮|내려|내리|줄|약하|빼)") ? -0.15 * step : 0.15 * step }
        if has(c, "따뜻") { out.warmth = 0.35 * step } else if has(c, "시원|차갑|차가") { out.warmth = -0.35 * step }
        return out.isEmpty ? nil : out
    }

    public func apply(to project: inout VideoEditProject) -> EditChange {
        let a = max(0, start), b = min(project.totalDuration, end)
        guard b - a >= 0.1 else { return .no("색을 바꿀 구간이 남아 있지 않습니다.") }
        let same = project.graphicLayers.firstIndex { $0.kind == .adjust && !$0.locked && !$0.hidden && abs($0.start - a) < 0.05 && abs($0.end - b) < 0.05 }
        var layer: GraphicLayer
        if let same { layer = project.graphicLayers[same] } else {
            layer = GraphicLayer(.adjust, start: a, duration: b - a)
            layer.brightness = 0
            layer.saturation = 1
        }
        if let brightness { layer.brightness = min(0.4, max(-0.4, layer.brightness + brightness)) }
        if let contrast { layer.contrast = min(1.8, max(0.5, (layer.contrast ?? 1) + contrast)) }
        if let saturation { layer.saturation = min(2, max(0, layer.saturation + saturation)) }
        if let warmth { layer.warmth = min(1, max(-1, (layer.warmth ?? 0) + warmth)) }
        if let same {
            guard project.graphicLayers[same] != layer else { return .no("이미 더 바꿀 수 없는 값입니다.") }
            project.graphicLayers[same] = layer
        } else { project.graphicLayers.append(layer) }
        return .ok("그래픽 목록에 ‘조정 레이어’로 들어 있습니다")
    }
}

extension VideoEditProject {
    /// 구간별 색(조정 레이어) 중 화면에 보이는 것.
    public var colorLayers: [GraphicLayer] { graphicLayers.filter { $0.kind == .adjust && !$0.hidden && $0.opacity > 0 } }

    /// 영상은 두고 자막만 지웁니다. 구간이 없으면 보이는 자막 전부.
    public mutating func removeSubtitles(in range: ClosedRange<Double>?) -> Int {
        var count = 0
        for i in subtitleTracks.indices where subtitleTracks[i].isVisible {
            let old = subtitleTracks[i].cues.count
            subtitleTracks[i].cues.removeAll { cue in
                guard let range else { return true }
                if range.upperBound - range.lowerBound < 0.05 { return cue.startTime - 0.05 <= range.lowerBound && range.lowerBound < cue.endTime }
                return min(cue.endTime, range.upperBound) - max(cue.startTime, range.lowerBound) > cue.duration * 0.5
            }
            count += old - subtitleTracks[i].cues.count
        }
        return count
    }

    /// 그 시각에 멈춘 화면이 들어가 뒤가 밀릴 때, 자막·그래픽·스티커·따로 놓은 소리도 같이 밉니다.
    public mutating func shiftOverlays(after time: Double, by gap: Double) {
        for i in subtitleTracks.indices {
            for j in subtitleTracks[i].cues.indices {
                if subtitleTracks[i].cues[j].startTime >= time - 0.01 { subtitleTracks[i].cues[j].startTime += gap; subtitleTracks[i].cues[j].endTime += gap }
                else if subtitleTracks[i].cues[j].endTime > time + 0.05 { subtitleTracks[i].cues[j].endTime += gap; subtitleTracks[i].cues[j].wordStarts = nil }
            }
        }
        for i in graphicLayers.indices {
            if graphicLayers[i].start >= time - 0.01 { graphicLayers[i].start += gap } else if graphicLayers[i].end > time + 0.05 { graphicLayers[i].duration += gap }
        }
        for i in trackedAttachments.indices where trackedAttachments[i].startTime >= time - 0.01 {
            trackedAttachments[i].startTime += gap
            trackedAttachments[i].endTime += gap
        }
        for i in audioTracks.indices where !audioTracks[i].isLooping && audioTracks[i].linkedVideoID == nil && audioTracks[i].timelineStart > time + 0.01 {
            audioTracks[i].timelineStart += gap
        }
    }
}
