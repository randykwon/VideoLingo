import Foundation

// MARK: - 4. 편집 판단 검토·승인 (RankCut 방식)

/// 단계별 AI 편집이 낸 "적용 전" 제안입니다. 사람이 샷마다 이유를 보고 끄거나 순서를 바꾸거나
/// 빠진 후보를 넣은 뒤 적용합니다.
public struct StoryProposal: Sendable, Equatable {
    public var index: FootageIndex
    public var picks: [StagedStoryEditor.Pick]
    public var steps: [StagedStoryEditor.Step]
    public var summary: String
    public var targetSeconds: TimeInterval?
    /// 길이를 맞추느라 자동으로 끈 샷.
    public var dropped: [Int]
    /// 결과 검토(비평) 기록 — 회차별 점수와 고친 내용.
    public var reviews: [StoryCritic.Review]
    /// 제안을 만든 시점의 타임라인. 그 사이 편집이 바뀌면 적용하지 않습니다.
    public var source: VideoEditProject

    public init(index: FootageIndex, picks: [StagedStoryEditor.Pick], steps: [StagedStoryEditor.Step], summary: String,
                targetSeconds: TimeInterval?, dropped: [Int] = [], reviews: [StoryCritic.Review] = [], source: VideoEditProject) {
        self.index = index
        self.picks = picks
        self.steps = steps
        self.summary = summary
        self.targetSeconds = targetSeconds
        self.dropped = dropped
        self.reviews = reviews
        self.source = source
    }

    public func length(of step: StagedStoryEditor.Step) -> TimeInterval {
        guard let card = index.card(step.shot) else { return 0 }
        return max(0, (step.keepTo ?? card.end) - (step.keepFrom ?? card.start))
    }

    public var enabledDuration: TimeInterval { steps.filter(\.isEnabled).reduce(0) { $0 + length(of: $1) } }
    public var enabledCount: Int { steps.filter(\.isEnabled).count }

    public func pick(_ shot: Int) -> StagedStoryEditor.Pick? { picks.first { $0.shot == shot } }

    /// 아직 넣지 않은 후보(점수순).
    public var alternates: [StagedStoryEditor.Pick] {
        let used = Set(steps.map(\.shot))
        return picks.filter { !used.contains($0.shot) }.sorted { $0.score > $1.score }
    }

    public mutating func toggle(_ shot: Int) {
        guard let i = steps.firstIndex(where: { $0.shot == shot }) else { return }
        steps[i].isEnabled.toggle()
    }

    public mutating func move(_ shot: Int, by offset: Int) {
        guard let i = steps.firstIndex(where: { $0.shot == shot }) else { return }
        let j = min(max(0, i + offset), steps.count - 1)
        guard i != j else { return }
        let step = steps.remove(at: i)
        steps.insert(step, at: j)
    }

    /// 후보를 끝(마무리 샷 앞)에 넣습니다.
    public mutating func add(_ shot: Int) {
        guard !steps.contains(where: { $0.shot == shot }), let pick = pick(shot) else { return }
        let step = StagedStoryEditor.Step(shot: shot, part: "body", reason: pick.reason)
        if let ending = steps.lastIndex(where: { $0.part == "ending" }) { steps.insert(step, at: ending) } else { steps.append(step) }
    }

    public func assemble() -> StagedStoryEditor.Result {
        StagedStoryEditor.assemble(project: source, index: index, steps: steps, picks: picks, summary: summary, dropped: dropped)
    }
}

// MARK: - 5. 결과 자기 검토 (편집자·비평가 루프)

/// 조립된 컷을 다시 보고(컷 지점 앞뒤 화면과 말) 문제를 찾아 고칩니다.
/// 규칙으로 잡을 수 있는 것(문장 중간 컷, 점프컷, 너무 짧은 샷, 화질 경고, 길이)은 먼저 잡아 LLM에 함께 넘깁니다.
public enum StoryCritic {
    public struct Note: Sendable, Equatable {
        public var shot: Int
        public var kind: String
        public var message: String
    }

    public struct Fix: Sendable, Equatable {
        public var action: String   // drop · move · trim · replace
        public var shot: Int
        public var position: Int?
        public var keepFrom: TimeInterval?
        public var keepTo: TimeInterval?
        public var replacement: Int?
        public var reason: String
    }

    public struct Review: Sendable, Equatable {
        public var round: Int
        public var score: Int
        public var verdict: String
        public var applied: [String]
        public var notes: [Note]

        public init(round: Int, score: Int, verdict: String, applied: [String], notes: [Note]) {
            self.round = round
            self.score = score
            self.verdict = verdict
            self.applied = applied
            self.notes = notes
        }
    }

    /// 규칙 검사.
    public static func lint(_ proposal: StoryProposal, sourceCues: [String: [FootageIndexer.SourceCue]]) -> [Note] {
        var notes: [Note] = []
        let steps = proposal.steps.filter(\.isEnabled)
        for (i, step) in steps.enumerated() {
            guard let card = proposal.index.card(step.shot) else { continue }
            let s = step.keepFrom ?? card.start, e = step.keepTo ?? card.end
            let cues = sourceCues[card.sourcePath] ?? []
            if let cue = cues.first(where: { $0.start < s - 0.3 && $0.end > s + 0.3 }) {
                notes.append(Note(shot: step.shot, kind: "midSentenceIn", message: "문장 중간에서 시작: \"…\(cue.text.suffix(18))\""))
            }
            if let cue = cues.first(where: { $0.start < e - 0.3 && $0.end > e + 0.3 }) {
                notes.append(Note(shot: step.shot, kind: "midSentenceOut", message: "문장 중간에서 끊김: \"\(cue.text.prefix(18))…\""))
            }
            if e - s < 1.5 { notes.append(Note(shot: step.shot, kind: "short", message: String(format: "%.1f초로 너무 짧음", e - s))) }
            if let q = ShotCard.qualityTitles[card.quality] { notes.append(Note(shot: step.shot, kind: "quality", message: "화질 경고: \(q)")) }
            if i > 0, let prev = proposal.index.card(steps[i - 1].shot), prev.sourcePath == card.sourcePath {
                let prevEnd = steps[i - 1].keepTo ?? prev.end
                if abs(prevEnd - s) > 0.5 { notes.append(Note(shot: step.shot, kind: "jumpCut", message: "앞 샷과 같은 화면이라 점프컷")) }
            }
        }
        if let first = steps.first, let card = proposal.index.card(first.shot), card.transcript.isEmpty && card.visual.isEmpty {
            notes.append(Note(shot: first.shot, kind: "weakOpening", message: "시작 샷에 말도 화면 설명도 없음"))
        }
        if let target = proposal.targetSeconds, target > 0 {
            let d = proposal.enabledDuration
            if d > target * 1.2 { notes.append(Note(shot: 0, kind: "long", message: String(format: "목표 %.0f초보다 %.0f초 김", target, d - target))) }
            if d < target * 0.6 { notes.append(Note(shot: 0, kind: "short", message: String(format: "목표 %.0f초보다 %.0f초 짧음", target, target - d))) }
        }
        return notes
    }

    public static let schema = LLMResponseSchema(name: "cut_review", schemaJSON: """
    {"type":"object","properties":{"score":{"type":"integer","minimum":0,"maximum":100},"verdict":{"type":"string"},
    "fixes":{"type":"array","items":{"type":"object","properties":{
    "action":{"type":"string","enum":["drop","move","trim","replace"]},"shot":{"type":"integer"},
    "position":{"type":"integer"},"keepFrom":{"type":"number"},"keepTo":{"type":"number"},"replacement":{"type":"integer"},
    "reason":{"type":"string"}},"required":["action","shot","reason"]}}},"required":["score","verdict","fixes"]}
    """)

    public static func prompt(_ proposal: StoryProposal, notes: [Note], brief: String, sourceCues: [String: [FootageIndexer.SourceCue]], withImages: Bool) -> (system: String, user: String) {
        let system = """
        You are a strict broadcast supervising editor reviewing a rough cut. Step 3: REVIEW.
        Judge story clarity, opening hook, ending, flow between shots, and the rule-check findings.
        \(withImages ? "Each image shows one cut: last frame of the outgoing shot (left) and first frame of the incoming shot (right), in cut order." : "")
        Propose at most 4 concrete fixes: drop a shot, move a shot to a 1-based position, trim a shot (keepFrom/keepTo in its own source seconds, to start/end on a sentence boundary), or replace a shot with an unused candidate.
        If the cut is already good, return no fixes. score 0-100. Write verdict and reasons in Korean, short. Return JSON only.
        """
        var user = "BRIEF: \(brief.isEmpty ? "핵심이 잘 전달되는 완성도 높은 편집" : brief)\n"
        if let t = proposal.targetSeconds { user += String(format: "TARGET: %.0f s · CURRENT: %.1f s\n", t, proposal.enabledDuration) }
        user += "CUT (in order):\n"
        for (i, step) in proposal.steps.filter(\.isEnabled).enumerated() {
            guard let card = proposal.index.card(step.shot) else { continue }
            let s = step.keepFrom ?? card.start, e = step.keepTo ?? card.end
            let cues = (sourceCues[card.sourcePath] ?? []).filter { $0.end > s && $0.start < e }
            let words = cues.map(\.text).joined(separator: " ")
            user += String(format: "%d. #%d [%@] %@-%@ (%.1fs) %@ | 처음: \"%@\" | 끝: \"%@\"\n", i + 1, card.id, step.part,
                           FootageIndexer.clock(s), FootageIndexer.clock(e), e - s,
                           card.visual.isEmpty ? "" : "화면: " + card.visual,
                           String(words.prefix(40)), String(words.suffix(40)))
            if !cues.isEmpty {
                user += "   문장 경계(원본 초): " + cues.prefix(8).map { String(format: "%.1f-%.1f", $0.start, $0.end) }.joined(separator: ", ") + "\n"
            }
        }
        if !notes.isEmpty {
            user += "RULE CHECK:\n" + notes.map { $0.shot > 0 ? "#\($0.shot): \($0.message)" : $0.message }.joined(separator: "\n") + "\n"
        }
        let unused = proposal.alternates.prefix(12)
        if !unused.isEmpty {
            user += "UNUSED CANDIDATES:\n" + unused.compactMap { pick in
                proposal.index.card(pick.shot).map { FootageIndexer.line($0, transcriptLimit: 80) + " || \(pick.score)" }
            }.joined(separator: "\n")
        }
        return (system, user)
    }

    public static func parse(_ raw: String) -> (score: Int, verdict: String, fixes: [Fix])? {
        guard let data = AIEditPlanParser.extractJSONObject(from: raw).data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let fixes: [Fix] = ((object["fixes"] as? [[String: Any]]) ?? []).compactMap { item in
            guard let action = item["action"] as? String, ["drop", "move", "trim", "replace"].contains(action),
                  let shot = StagedStoryEditor.intValue(item["shot"]) else { return nil }
            return Fix(action: action, shot: shot, position: StagedStoryEditor.intValue(item["position"]),
                       keepFrom: StagedStoryEditor.doubleValue(item["keepFrom"]), keepTo: StagedStoryEditor.doubleValue(item["keepTo"]),
                       replacement: StagedStoryEditor.intValue(item["replacement"]), reason: (item["reason"] as? String) ?? "")
        }
        return (min(100, max(0, StagedStoryEditor.intValue(object["score"]) ?? 70)), (object["verdict"] as? String) ?? "", Array(fixes.prefix(4)))
    }

    /// 고칠 점을 제안에 적용합니다. 시작·끝 샷을 전부 빼거나 목록을 비우는 수정은 하지 않습니다.
    public static func apply(_ fixes: [Fix], to proposal: inout StoryProposal) -> [String] {
        var applied: [String] = []
        for fix in fixes {
            guard let i = proposal.steps.firstIndex(where: { $0.shot == fix.shot && $0.isEnabled }),
                  let card = proposal.index.card(fix.shot) else { continue }
            let label = fix.reason.isEmpty ? "" : " — " + fix.reason
            switch fix.action {
            case "drop":
                guard proposal.enabledCount > 1 else { continue }
                proposal.steps[i].isEnabled = false
                applied.append("#\(fix.shot) 뺌" + label)
            case "move":
                guard let position = fix.position else { continue }
                let enabledIndices = proposal.steps.indices.filter { proposal.steps[$0].isEnabled }
                let targetEnabled = min(max(1, position), enabledIndices.count) - 1
                let target = enabledIndices[targetEnabled]
                guard target != i else { continue }
                let step = proposal.steps.remove(at: i)
                proposal.steps.insert(step, at: min(target, proposal.steps.count))
                applied.append("#\(fix.shot) \(position)번째로" + label)
            case "trim":
                let from = min(max(fix.keepFrom ?? card.start, card.start), card.end)
                let to = min(max(fix.keepTo ?? card.end, card.start), card.end)
                guard to - from >= 1.0, abs(from - (proposal.steps[i].keepFrom ?? card.start)) > 0.1 || abs(to - (proposal.steps[i].keepTo ?? card.end)) > 0.1 else { continue }
                proposal.steps[i].keepFrom = from - card.start < 0.05 ? nil : from
                proposal.steps[i].keepTo = card.end - to < 0.05 ? nil : to
                applied.append(String(format: "#%d %@-%@만 사용", fix.shot, FootageIndexer.clock(from), FootageIndexer.clock(to)) + label)
            case "replace":
                guard let replacement = fix.replacement, replacement != fix.shot,
                      !proposal.steps.contains(where: { $0.shot == replacement && $0.isEnabled }),
                      proposal.index.card(replacement) != nil else { continue }
                proposal.steps.removeAll { $0.shot == replacement }
                guard let j = proposal.steps.firstIndex(where: { $0.shot == fix.shot }) else { continue }
                let part = proposal.steps[j].part
                proposal.steps[j] = StagedStoryEditor.Step(shot: replacement, part: part, reason: fix.reason)
                if proposal.pick(replacement) == nil {
                    proposal.picks.append(StagedStoryEditor.Pick(shot: replacement, score: 60, role: "key", reason: fix.reason))
                }
                applied.append("#\(fix.shot) → #\(replacement)" + label)
            default:
                continue
            }
        }
        return applied
    }
}

// MARK: - 6. 대화형 편집 조수

/// 채팅으로 받은 지시를 지금 재생 위치·선택 항목 맥락과 함께 LLM에 보내고,
/// 기존 AI 편집 계획 형식(summary=답장, operations=편집)으로 받습니다.
public enum EditChat {
    public struct Turn: Sendable, Equatable {
        public var user: String
        public var reply: String
        public init(user: String, reply: String) {
            self.user = user
            self.reply = reply
        }
    }

    public struct Context: Sendable {
        public var playhead: TimeInterval
        public var selectedClipIndex: Int?
        public var selectedCueID: UUID?
        public var window: TimeInterval
        public init(playhead: TimeInterval, selectedClipIndex: Int? = nil, selectedCueID: UUID? = nil, window: TimeInterval = 45) {
            self.playhead = playhead
            self.selectedClipIndex = selectedClipIndex
            self.selectedCueID = selectedCueID
            self.window = window
        }
    }

    public static func prompt(project: VideoEditProject, context: Context, history: [Turn], message: String) -> (system: String, user: String) {
        let total = project.totalDuration
        let system = """
        You are the VAutoLang editing assistant chatting with a video editor in Korean.
        Reply to the user's message and, when they ask for a change, include edit operations. Output ONLY JSON:
        {"summary":"한국어 답장 (무엇을 했는지 또는 답)","operations":[...]}
        Operation types (timeline seconds in [0, \(String(format: "%.2f", total))], on the CURRENT timeline):
        cutRange{start,end} · keepRanges{ranges:[{start,end}]} · setSpeed{start,end,rate 0.25-3} ·
        refineSubtitle{cueIndex,newText} · highlightKeywords{cueIndex,keywords} · splitLongSubtitles{maxCharsPerLine} ·
        setAspectAndCrop{preset: original|landscape16x9|shortForm9x16|square1x1} · setColorEffect{preset: original|vivid|warm|cinema|monochrome} ·
        configureAudio{normalizeLoudness,ducking,volume,duckingFactor}. Every operation needs a Korean "reason".
        "here/여기/지금" means the playhead; "this/이거/선택한" means the selected item. Use cueIndex numbers exactly as listed.
        Cut on sentence boundaries. If the request is a question or unclear, answer or ask back with operations: [].
        Never use cutRange and keepRanges together.
        """
        var lines: [String] = []
        lines.append(String(format: "TIMELINE: %.1f s · %d clips · aspect %@ · playhead %.1f s", total, project.clips.count, project.aspectPreset.rawValue, context.playhead))
        var t = 0.0
        var clipLines: [String] = []
        for (i, clip) in project.clips.enumerated() {
            let end = t + clip.effectiveDuration
            if end > context.playhead - context.window * 2 && t < context.playhead + context.window * 2 || clipLines.count < 3 {
                var line = String(format: "clip %d: %.1f-%.1f %@", i + 1, t, end, clip.displayName)
                if abs(clip.playbackRate - 1) > 0.01 { line += String(format: " ×%.2g", clip.playbackRate) }
                if i == context.selectedClipIndex { line += "  ← SELECTED" }
                if context.playhead >= t && context.playhead < end { line += "  ← PLAYHEAD" }
                clipLines.append(line)
            }
            t = end
        }
        lines.append("CLIPS NEAR PLAYHEAD:\n" + clipLines.prefix(16).joined(separator: "\n"))
        let track = project.subtitleTracks.first(where: \.isVisible) ?? project.subtitleTracks.first
        let cues = track?.cues ?? []
        let near = cues.enumerated().filter { $0.element.endTime > context.playhead - context.window && $0.element.startTime < context.playhead + context.window }
        if !near.isEmpty {
            lines.append("TRANSCRIPT NEAR PLAYHEAD (cueIndex [start-end] text):")
            for (i, cue) in near.prefix(40) {
                var line = String(format: "%d [%.1f-%.1f] ", i + 1, cue.startTime, cue.endTime)
                if let speaker = cue.speaker { line += "[\(speaker)] " }
                line += cue.text.replacingOccurrences(of: "\n", with: " ")
                if cue.id == context.selectedCueID { line += "  ← SELECTED" }
                if context.playhead >= cue.startTime && context.playhead < cue.endTime { line += "  ← PLAYHEAD" }
                lines.append(line)
            }
        } else if cues.isEmpty {
            lines.append("(자막 없음)")
        }
        if let index = project.footageIndex, index.covers(project) {
            let shots = index.timelineCards(for: project).filter { $0.end > context.playhead - context.window && $0.start < context.playhead + context.window }
            if !shots.isEmpty {
                lines.append("ON SCREEN NEAR PLAYHEAD:")
                for item in shots.prefix(10) where !item.card.visual.isEmpty {
                    lines.append(String(format: "[%.1f-%.1f] %@", item.start, item.end, item.card.visual))
                }
            }
        }
        if !history.isEmpty {
            lines.append("EARLIER IN THIS CHAT:")
            for turn in history.suffix(6) {
                lines.append("user: \(turn.user.prefix(200))\nassistant: \(turn.reply.prefix(200))")
            }
        }
        lines.append("USER MESSAGE: \(message)")
        return (system, lines.joined(separator: "\n"))
    }
}
