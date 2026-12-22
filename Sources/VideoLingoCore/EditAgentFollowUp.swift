import Foundation

/// "그거 지워줘", "하트 말고 불꽃으로", "시장 장면도 똑같이", "조금만 더 크게"처럼 바로 앞의 편집에 기대는 말.
/// 앱은 직전에 실제로 한 일을 알고 있으므로 모델에게 짐작시키지 않습니다.
public enum EditAgentFollowUp: Sendable, Equatable {
    /// 직전 편집을 없던 일로.
    case undoLast
    /// 직전 편집을 물리고 대신 이것을.
    case instead([EditAgentAction])
    /// 직전 편집은 두고 이것도.
    case also([EditAgentAction])

    private static let effects: [(words: String, id: String, title: String)] = [
        ("우쉬|후쉬", "sfx-whoosh", "시네마 우쉬 (Whoosh)"), ("뿅|버블", "sfx-pop", "팝 버블 (Pop)"), ("딩동|벨소리", "sfx-ding", "맑은 딩동 (Ding)"), ("붐", "sfx-boom", "임팩트 붐 (Cinema Boom)"),
        ("셔터|찰칵", "sfx-shutter", "카메라 셔터 (Shutter)"), ("글리치", "sfx-glitch", "디지털 글리치 (Glitch)"), ("비프|삐소리", "sfx-beep", "카운트다운 비프 (Beep)"), ("라이저", "sfx-riser", "서스펜스 라이저 (Riser)"),
    ]

    /// `last`는 직전에 실행한 작업들, `project`는 그 뒤의 지금 상태입니다.
    public static func read(_ text: String, last: [EditAgentAction], project: VideoEditProject) -> EditAgentFollowUp? {
        let last = last.filter { $0.isEnabled && $0.mutatesProject }
        let c = EditAgentIntent.compact(EditAgentIntent.unquoted(text)).replacingOccurrences(of: #"[.!~?]+$"#, with: "", options: .regularExpression)
        guard !last.isEmpty, c.count <= 40, EditAgentIntent.clauseCount(text) <= 2 else { return nil }
        func has(_ pattern: String) -> Bool { EditAgentIntent.has(c, pattern) }
        let that = "(?:아니(?:야|다)?|음|어)?(?:그냥|다시)?(?:그거|그건|그것|방금(?:꺼|거|것|그거|한거|한것|넣은거|넣은것|한편집)?|아까(?:그거|꺼|한거|넣은거))(?:을|를|은|는|만|도)?(?:다시|그냥|좀)*"
        if has("^\(that)(?:지워|빼(?!고)|없애|취소|되돌|삭제|원래대로)(?:줘|주세요|줄래|해줘|해주세요|려줘|려주세요|버려|해)?$")
            || has("^(?:아니(?:야|다)?|음)?(?:그냥|다시)*원래대로(?:다시)*(?:해줘|해주세요|돌려줘|되돌려줘|돌려놔줘|돌려놔|해)?$") { return .undoLast }
        guard last.count == 1 else { return nil }
        let kind = last[0].kind

        // "하트 말고 불꽃으로 바꿔줘"
        if !has("자막|클립|초에|초부터|때|장면"), let wanted = c.components(separatedBy: "말고").last, c.contains("말고") || has("^(?:그거|그걸|아니)?.{1,12}(?:으로|로)(?:바꿔|교체)") {
            if case .addSticker(let old, let time, let duration, let position) = kind,
               let new = StickerLibrary.catalog.first(where: { $0.id != old && wanted.contains(EditAgentIntent.compact($0.title)) }) {
                return .instead([.init(kind: .addSticker(id: new.id, time: time, duration: duration, position: position))])
            }
            if case .insertSFX(let old, _, let time) = kind, let new = effects.first(where: { $0.id != old && EditAgentIntent.has(wanted, $0.words) }) {
                return .instead([.init(kind: .insertSFX(sfxID: new.id, title: new.title, time: time))])
            }
        }
        // "시장 장면도 똑같이 해줘"
        if has(".도(?:똑같이|그렇게|이렇게|같게|마찬가지로|똑같은걸로|같은걸로|같은효과)"), let spot = EditAgentIntent.colorSpan(text, project: project, playhead: nil) {
            switch kind {
            case .colorRange(var range):
                range.start = spot.lowerBound
                range.end = spot.upperBound
                return .also([.init(kind: .colorRange(range))])
            case .setSpeedRange(_, _, let rate): return .also([.init(kind: .setSpeedRange(start: spot.lowerBound, end: spot.upperBound, rate: rate))])
            case .addSticker(let id, _, let duration, let position): return .also([.init(kind: .addSticker(id: id, time: spot.lowerBound, duration: duration, position: position))])
            case .insertSFX(let id, let title, _): return .also([.init(kind: .insertSFX(sfxID: id, title: title, time: spot.lowerBound))])
            case .insertFreezeFrame(let duration, _): return .also([.init(kind: .insertFreezeFrame(duration: duration, time: spot.lowerBound))])
            default: return nil
            }
        }
        // "조금만 더 크게", "아니다 흰색으로": 무엇을 말하는지 빠졌으면 직전에 바꾼 것입니다.
        guard c.count <= 20, !text.contains(where: { $0.isNumber || "‘“\"'?".contains($0) }), !has("자막|글씨|글자|소리|음악|노래|브금|볼륨|화면|영상|색감|배경|장면|클립|스티커|전체|말고|하지마|때|제목") else { return nil }
        let bare = text.replacingOccurrences(of: #"^\s*(?:아니(?:야|다|요)?|음+|어+)[\s,.]+"#, with: "", options: .regularExpression)
        switch kind {
        case .styleSubtitles: return EditSubtitleStyle.parse("자막 " + bare).map { .also([.init(kind: .styleSubtitles($0))]) }
        case .setVolume(let command): return EditSoundCommand.parse((command.target == .all ? "소리" : command.target.rawValue) + " " + bare).map { .also([.init(kind: .setVolume($0))]) }
        case .colorRange(let range):
            guard var tone = EditColorRange.tone(bare) else { return nil }
            tone.start = range.start
            tone.end = range.end
            return .also([.init(kind: .colorRange(tone))])
        default: return nil
        }
    }
}

extension VideoEditProject {
    /// 스티커를 지웁니다. id나 time이 nil이면 가리지 않습니다. 함께 넣은 효과음도 지웁니다.
    public mutating func removeStickers(id: String?, time: Double?) -> Int {
        let preset = id.flatMap { id in StickerLibrary.catalog.first { $0.id == id } }
        let gone = trackedAttachments.filter { item in
            let known = StickerLibrary.catalog.contains { $0.isText ? $0.text == item.text : $0.emoji == item.stickerEmoji }
            guard known, time.map({ item.startTime - 0.5 <= $0 && $0 <= item.endTime + 0.5 }) ?? true else { return false }
            return preset.map { $0.isText ? $0.text == item.text : $0.emoji == item.stickerEmoji } ?? true
        }
        trackedAttachments.removeAll { item in gone.contains { $0.id == item.id } }
        let titles = Set(StickerLibrary.catalog.map { $0.title + " 효과음" })
        audioTracks.removeAll { track in titles.contains(track.displayName) && gone.contains { abs($0.startTime - track.timelineStart) < 0.06 } }
        return gone.count
    }
}
