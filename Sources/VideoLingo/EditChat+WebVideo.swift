import SwiftUI
import VideoLingoCore

/// 채팅 한마디로 영상 찾기 → 내려받기 → 열기 → 받아쓰기·번역 → 더빙까지 이어서 합니다.
/// 단계마다 결과가 저장되므로, 멈추거나 실패한 뒤 같은 말을 다시 하면 끝난 단계는 건너뜁니다.
extension EditChat {
    /// 이 기능이 맡을 말이면 시작하고 참을 돌려줍니다.
    func startWebVideo(_ text: String, editor: VideoEditorModel, app: AppModel) -> Bool {
        let asked = text.components(separatedBy: " → ").first ?? text
        guard var request = WebVideoRequest.detect(asked) else { return false }
        if let pick = webOffers.first(where: { text.hasSuffix(" → " + $0.key) }) { request.url = pick.value }
        if request.dubbing == "" { request.dubbing = app.selectedLanguage }
        if let code = request.dubbing, !VideoEditorModel.dubbingLanguages.contains(String(code.prefix(2))) {
            say("그 언어로는 더빙할 수 없습니다. 한국어, 영어, 일본어, 중국어, 독일어, 프랑스어, 러시아어, 포르투갈어, 스페인어, 이탈리아어로 할 수 있습니다.")
            return true
        }
        guard !request.fetches || app.canMutateStorage, editor.dubbingItem == nil, editor.voiceMatching == nil else {
            say("지금 열린 영상의 번역이나 더빙이 진행 중입니다. 끝나거나 중지한 뒤 다시 요청해 주세요.")
            return true
        }
        guard request.fetches || !editor.project.clips.isEmpty else {
            say("더빙할 영상이 열려 있지 않습니다. 영상을 열거나 ‘유튜브 ○○ 채널 영상 받아서 영어로 더빙해줘’처럼 말씀해 주세요.")
            return true
        }
        let run = WebVideoRun(asked: asked, editor: editor, app: app)
        requestID = run.id
        busy = true
        webOffers = [:]
        statusText = "요청을 살펴보는 중…"
        agentTask?.cancel()
        agentTask = Task { await run.start(request) }
        return true
    }
}

/// 채팅에서 맡긴 일 하나입니다. 앱은 다른 영상을 열 때 편집기와 채팅을 새로 만들므로, 일은 채팅이 아니라 여기에 두고 지금 편집기를 따라갑니다.
@MainActor
private final class WebVideoRun {
    private struct Problem: LocalizedError { let errorDescription: String? }

    let id = UUID()
    private let text: String
    private let app: AppModel
    private var editor: VideoEditorModel
    /// 내려받은 영상입니다. 이어서 할 때 다시 찾지 않고 이 영상으로 합니다.
    private var picked: URL?
    private var chat: EditChat { editor.editChat }

    init(asked: String, editor: VideoEditorModel, app: AppModel) {
        text = asked
        self.editor = editor
        self.app = app
    }

    func start(_ request: WebVideoRequest) async {
        // 오래 걸리는 일이라 끝날 때까지 Mac이 잠들지 않게 합니다.
        let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .suddenTerminationDisabled], reason: "채팅에서 맡긴 영상 더빙")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        var rest: String?
        do {
            try await work(request)
            rest = WebVideoRequest.followUp(text)
        } catch is CancellationError {
            // 중지 버튼이 스스로 알립니다.
        } catch {
            if chat.requestID == id {
                chat.askedRequest = text
                if let picked { chat.webOffers = ["이어서 하기": picked] }
                chat.say(error.localizedDescription + "\n끝난 단계는 저장되어 있어 다시 하면 이어서 합니다.", options: chat.webOffers.isEmpty ? ["이어서 하기"] : chat.webOffers.keys.sorted())
            }
        }
        guard chat.requestID == id else { return }
        chat.busy = false
        chat.statusText = ""
        if let rest {
            chat.draft = rest
            chat.submit(editor, app: app)
        }
    }

    /// 멈추라고 했거나 편집기가 다른 일로 바뀌었으면 여기서 끝납니다.
    private func step(_ status: String? = nil) throws {
        try Task.checkCancellation()
        guard chat.requestID == id else { throw CancellationError() }
        if let status, chat.statusText != status { chat.statusText = status }
    }

    private func work(_ start: WebVideoRequest) async throws {
        var request = start, spoken: String?
        if request.fetches {
            let got = try await fetchWebVideo(&request)
            spoken = got.language
            try step("내려받은 영상을 여는 중…")
            try await openVideo(got.file, note: got.note)
        }
        var original: URL?
        if let length = request.highlight {
            let reel = try await makeHighlight(length, language: request.language, spoken: spoken)
            try await openVideo(reel.file, note: reel.note)
            original = reel.file
            if request.language == nil { return chat.say("하이라이트를 편집 화면에 열었습니다.\n저장한 곳: \(reel.file.path)") }
        }
        guard let language = request.language else {
            return chat.say("영상을 내려받아 편집 화면에 열었습니다.")
        }
        try await translate(into: language, spoken: spoken, isNew: request.fetches || request.highlight != nil)
        var track = try await captions(language)
        if original != nil { track = try await refine(track, language: language) }
        guard request.dubbing != nil else {
            return chat.say("\(name(language)) 번역 자막 \(track.cues.count)개를 넣었습니다.", steps: [.init(summary: "번역 자막 \(track.cues.count)개", succeeded: true)])
        }
        let unknown = try await recognizeSpeakers(for: track)
        if request.exports { try await deliver(track, language: language, partLength: request.partLength, original: original) } else { try await dub(track.id, language: name(language)) }
        // 더빙하는 동안 이름을 바꾸면 목소리가 어긋나므로 다 끝난 뒤에 묻습니다.
        guard !unknown.isEmpty, chat.requestID == id else { return }
        chat.unknownSpeakers = unknown
        chat.say("얼굴 뱅크에 없는 사람이 \(unknown.count)명 있습니다. 아래 얼굴을 보고 이름을 적거나 ‘\(unknown[0].id)번은 홍길동이야’처럼 알려 주시면, 저장해 두고 다음 영상부터 같은 목소리로 더빙합니다.")
    }

    /// 얼굴 뱅크에 등록한 사람이 말하는 화자를 그 사람의 이름으로 바꿉니다. 이름이 붙으면 등록해 둔 목소리로 더빙합니다.
    /// 알아보지 못해도 더빙은 그대로 이어 갑니다.
    private func recognizeSpeakers(for track: EditableSubtitleTrack) async throws -> [UnknownSpeaker] {
        let speakers = EditorDubbing.speakers(in: track.cues).map(\.name)
        let lines = EditorDubbing.lines(track.cues, range: nil, voices: [:]).map(\.cueID), dubbed = Set(editor.dubClips.compactMap { $0.dub?.cueID })
        guard speakers.contains(where: SpeakerLines.isGeneric), !lines.allSatisfy(dubbed.contains) else { return [] }
        editor.setDubbingReading(.translation)
        editor.setDubbingTrack(track.id)
        guard let match = editor.speakerMatch() else { return [] }
        try step("얼굴 뱅크에서 출연자를 찾는 중…")
        let found = await SpeakerBankMatch.run(match.cast) { done in
            guard self.chat.requestID == self.id else { return }
            self.chat.statusText = "얼굴 뱅크에서 출연자를 찾는 중 \(Int(done * 100))%"
        }
        try step()
        guard !found.names.isEmpty else { return found.unknown }
        let next = EditorSpeakers(editor.project, preferring: track).applying(names: found.names, to: editor.project)
        guard next == editor.project || editor.commitProject(next, rebuildComposition: false) else { return found.unknown }
        let bank = FaceBankManager.shared.bank
        let told = found.names.sorted { $0.key < $1.key }.map { speaker, name in
            "\(speaker) → \(name)" + (bank.person(named: name)?.voice?.dubbing.map { " (\($0.title))" } ?? "")
        }
        chat.say("얼굴 뱅크에서 \(Set(found.names.values).count)명을 알아봤습니다. 등록해 둔 목소리로 더빙합니다.", steps: told.map { .init(summary: $0, succeeded: true) })
        return found.unknown
    }

    // MARK: 찾기와 내려받기

    private func fetchWebVideo(_ request: inout WebVideoRequest) async throws -> (file: URL, language: String?, note: String) {
        var picks: [(url: URL, title: String, language: String?)] = [], note = ""
        if let url = request.url {
            picks = [(url, url.absoluteString, nil)]
        } else {
            do {
                let raw = try await EditAgentService.complete(instructions: WebVideoRequest.instructions, prompt: text, maximumTokens: 200, schema: WebVideoRequest.schema, editor: editor, app: app)
                request = request.merging(raw, from: text)
            } catch is CancellationError { throw CancellationError() } catch {
                // 모델을 못 써도 규칙으로 읽은 낱말이 있으면 찾을 수 있습니다.
            }
            try step("유튜브에서 찾는 중…")
            guard request.canSearch else { throw Problem(errorDescription: "어떤 영상을 찾을지 알 수 없습니다. 채널 이름이나 나오는 사람, 제목을 함께 말씀해 주세요.") }
            let found = try await WebVideoSearch.find(request) { self.chat.statusText = $0 }
            try step()
            guard let best = found.matches.first else {
                chat.webOffers = Dictionary(found.others.map { (String($0.title.prefix(70)), $0.url) }) { first, _ in first }
                let wanted = [request.channel.map { "‘\($0)’ 채널" }, request.people.isEmpty ? nil : request.people.joined(separator: "·") + " 출연", request.topic, request.days.map { "최근 \($0)일" }].compactMap(\.self).joined(separator: ", ")
                throw Problem(errorDescription: "조건(\(wanted.isEmpty ? request.topic ?? "" : wanted))에 맞는 영상을 찾지 못했습니다." + (chat.webOffers.isEmpty ? " 다른 말로 다시 요청해 주세요." : " 비슷한 영상 가운데 고르실 수 있습니다."))
            }
            picks = found.matches.prefix(3).map { ($0.url, $0.title, $0.language) }
            note = "찾은 영상: \(best.title) · \(best.channel)" + (best.duration.map { " · \(Int($0 / 60))분" } ?? "")
            if request.days != nil || request.order == .popular {
                let date = best.date.map { "\($0.prefix(4)).\($0.dropFirst(4).prefix(2)).\($0.suffix(2)) 올림" }
                note += [date, best.views.map { "조회수 \($0.formatted())회" }].compactMap(\.self).map { " · " + $0 }.joined()
            }
            if found.matches.count > 1 { note += "\n맞는 영상이 \(found.matches.count)편이라 첫 번째를 골랐습니다. 다른 후보: " + found.matches.dropFirst().prefix(3).map(\.title).joined(separator: " / ") }
            chat.say(note)
        }
        var last: Error = Problem(errorDescription: "영상을 내려받지 못했습니다.")
        var swaps: [String] = []
        for (index, pick) in picks.enumerated() {
            do {
                let file = try await download(pick.url)
                picked = pick.url
                try step("영상의 말을 확인하는 중…")
                // 영상의 언어를 알면 앱에 정해 둔 언어가 달라도 바르게 받아씁니다.
                var language = pick.language
                if language == nil, let video = YouTubeURLValidator.extractVideoID(pick.url.absoluteString) {
                    language = try? await WebVideoSearch.details([video]).first?.language
                }
                try step()
                let title = file.deletingPathExtension().lastPathComponent
                return (file, language.map { String($0.prefix(2)).lowercased() }, index == 0 ? (note.isEmpty ? "내려받은 영상: \(title)" : note) : "내려받은 영상: \(pick.title)\n" + swaps.joined(separator: "\n"))
            } catch is CancellationError { throw CancellationError() } catch {
                last = error
                guard index + 1 < picks.count else { break }
                // 가장 인기 있는 영상처럼 하나를 콕 집은 요청은, 잠깐 막힌 것이면 다른 영상으로 바꾸지 않습니다.
                if request.order != .relevance, !StreamingMediaURL.isLasting(error.localizedDescription) {
                    throw Problem(errorDescription: "‘\(pick.title)’을(를) 내려받지 못했습니다. \(error.localizedDescription) 같은 요청을 다시 보내면 받던 곳부터 이어서 합니다.")
                }
                // 새 영상의 채팅에도 적어, 왜 다른 영상인지 나중에 봐도 알 수 있게 합니다.
                swaps.append("‘\(pick.title)’을(를) 내려받지 못해 다음 후보로 바꿨습니다. 까닭: \(error.localizedDescription)")
                chat.say(swaps[swaps.count - 1])
            }
        }
        throw Problem(errorDescription: "영상을 내려받지 못했습니다. \(last.localizedDescription)")
    }

    /// 유튜브가 도중에 끊거나 잠깐 거부하면 주소를 새로 받아 이어서 내려받습니다.
    private func download(_ url: URL) async throws -> URL {
        var tries = 0
        while true {
            tries += 1
            do {
                return try await YouTubeDownloadManager.shared.fetch(url) { item in
                    guard self.chat.requestID == self.id else { return }
                    let again = tries > 1 ? " (다시 시도 \(tries - 1))" : ""
                    self.chat.statusText = switch item.status {
                    case .merging: "내려받은 영상을 합치는 중…"
                    // yt-dlp가 합치기 시작을 알리지 않을 때가 있어, 다 받은 뒤는 합치는 중으로 봅니다.
                    case .downloading where item.progress >= 0.999: "내려받은 영상을 합치는 중…"
                    case .downloading: "내려받는 중 \(Int(item.progress * 100))%" + (item.etaText.isEmpty ? "" : " · \(item.etaText) 남음") + again
                    default: "내려받기 준비 중…" + again
                    }
                }
            } catch is CancellationError { throw CancellationError() } catch {
                guard tries < 4, !StreamingMediaURL.isLasting(error.localizedDescription) else { throw error }
                try step("내려받기가 끊겨 잠시 뒤 이어서 받습니다…")
                try await Task.sleep(for: .seconds(tries * 3))
            }
        }
    }

    /// 내려받은 영상으로 편집 화면을 바꾸고, 하던 이야기를 그 영상의 채팅으로 옮겨 옵니다.
    private func openVideo(_ file: URL, note: String) async throws {
        // 내려받는 동안 시작한 다른 편집 작업을 끊지 않습니다.
        while let job = editor.runningJobs.first(where: { $0 != .chat }) {
            try step("‘\(job.rawValue)’이(가) 끝나면 영상을 엽니다…")
            try await Task.sleep(for: .milliseconds(500))
        }
        while !app.canMutateStorage { try step("지금 영상의 번역이 끝나면 영상을 엽니다…"); try await Task.sleep(for: .milliseconds(500)) }
        try step("내려받은 영상을 여는 중…")
        let old = chat, secret = old.isPrivate, before = editor.project.id, task = old.agentTask, status = old.statusText
        let path = file.diskFreeFileURL.standardizedFileURL
        // 이 일 때문에 바꾸는 것이므로 ‘작업을 멈출까요?’를 묻지 않게 하고, 채팅을 비워도 일은 멈추지 않게 합니다.
        old.keepsWebTask = true
        old.busy = false
        app.openDownloadedVideo(file, switchToEditing: true)
        app.syncEditor()
        old.keepsWebTask = false
        editor = app.editor
        if chat !== old {
            old.agentTask = nil
            old.requestID = UUID()
            old.statusText = ""
        }
        chat.agentTask = task
        chat.requestID = id
        chat.busy = true
        chat.statusText = status
        guard app.mediaURL?.standardizedFileURL == path, editor.primarySourceURL?.standardizedFileURL == path else {
            throw Problem(errorDescription: "내려받은 영상을 편집 화면에 열지 못했습니다: \(file.lastPathComponent)" + (app.projectProblem.map { "\n\($0.message)" } ?? ""))
        }
        if editor.project.id != before {
            chat.isPrivate = secret
            chat.attach(editor)
            chat.say(text, user: true)
            chat.say(note + "\n이 영상으로 편집 화면을 바꿨습니다. 전에 하던 편집은 저장되어 있습니다.")
        }
        await app.finishLoadingVideo()
        for _ in 0..<300 where editor.isMeasuring { try step("영상 길이를 확인하는 중…"); try await Task.sleep(for: .milliseconds(100)) }
        try step("받아쓰기 준비 중…")
    }

    // MARK: 하이라이트

    /// 대사를 읽고 좋은 대목을 골라 이어 붙인 영상을 파일로 만듭니다. 번역과 더빙은 이 짧은 영상으로 합니다.
    private func makeHighlight(_ target: Double, language: String?, spoken: String?) async throws -> (file: URL, note: String) {
        guard let source = editor.primarySourceURL else { throw Problem(errorDescription: "하이라이트를 만들 영상이 없습니다.") }
        let duration = editor.project.totalDuration, minutes = target >= 60 && target.truncatingRemainder(dividingBy: 60) == 0
        let length = minutes ? "\(Int(target / 60))분" : "\(Int(target))초"
        guard duration > target * 1.2 else { throw Problem(errorDescription: "영상이 \(Int(duration / 60))분 \(Int(duration) % 60)초라 \(length)짜리 하이라이트로 줄일 것이 없습니다. 더 짧은 길이를 말씀해 주세요.") }
        let title = DubbingParts.fileName(source.deletingPathExtension().lastPathComponent), folder = YouTubeDownloadManager.shared.outputDirectory
        let file = folder.appending(path: "\(title) 하이라이트 \(length).mp4")
        if FileManager.default.fileExists(atPath: file.path) {
            return (file, "전에 만든 \(length) 하이라이트를 씁니다. 새로 고르려면 이 파일을 지우고 다시 말씀해 주세요.\n\(file.path)")
        }

        try step("영상의 대사를 읽는 중…")
        func transcript() -> [HighlightReel.Line] {
            let tracks = editor.project.subtitleTracks.filter { !$0.cues.isEmpty }
            return HighlightReel.lines((tracks.first { EditorDubbing.language(of: $0) == app.sourceLanguage.prefix(2) } ?? tracks.first)?.cues ?? [])
        }
        var lines = transcript()
        // 긴 방송을 다 받아쓰지 않아도 되도록 유튜브에 있는 자막부터 봅니다.
        if lines.isEmpty, editor.project.clips.count == 1, let id = picked.flatMap({ YouTubeURLValidator.extractVideoID($0.absoluteString) }) ?? source.lastPathComponent.firstMatch(of: /\[([A-Za-z0-9_\-]{11})\]\.\w+$/).map({ String($0.1) }) {
            lines = await WebVideoSearch.captions(id, language: spoken ?? (app.sourceLanguage.isEmpty ? "ko" : String(app.sourceLanguage.prefix(2)))).filter { $0.end <= duration + 1 }
            try step()
        }
        if lines.isEmpty {
            let language = language ?? app.selectedLanguage
            chat.say("유튜브에 자막이 없어 영상 전체를 받아쓴 뒤에 고릅니다. 영상이 길면 오래 걸립니다.")
            try await translate(into: language, spoken: spoken, isNew: true)
            _ = try await captions(language)
            lines = transcript()
        }
        let want = HighlightReel.pieceLength(target), pieces = HighlightReel.pieces(lines, want: want)
        guard !pieces.isEmpty else { throw Problem(errorDescription: "영상에 말이 거의 없어 하이라이트를 고르지 못했습니다.") }
        let (ranked, problem) = try await choose(pieces, of: lines, count: Int((target / want).rounded(.up)) + 2, title: title)
        let chosen = HighlightReel.fill(ranked, of: lines, target: target)
        guard !chosen.isEmpty else { throw Problem(errorDescription: "하이라이트로 쓸 대목을 고르지 못했습니다.") }
        try step("말이 쉬는 곳에 맞춰 자르는 중…")
        var ranges: [Range<Double>] = []
        for piece in chosen {
            let range = HighlightReel.range(piece, of: lines, duration: duration)
            let start = max(0, range.lowerBound + (await pause(near: range.lowerBound, isEnd: false)))
            let end = min(duration, range.upperBound + (await pause(near: range.upperBound, isEnd: true)))
            ranges.append(start < end - 1 ? start..<end : range)
        }
        try step()
        try await export(HighlightReel.project(ranges, of: editor.project), to: file, part: "하이라이트를 ")
        let total = Int(ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound })
        func clock(_ time: Double) -> String { let t = Int(time); return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60) }
        let list = zip(chosen, ranges).enumerated().map { i, item in
            "\(i + 1). \(clock(item.1.lowerBound)) · \(Int(item.1.upperBound - item.1.lowerBound))초 · " + (item.0.why.flatMap { HighlightReel.isGrounded($0, in: item.0, of: lines) ? $0 : nil } ?? "‘\(lines[item.0.lines].map(\.text).joined(separator: " ").prefix(40))…’")
        }
        return (file, "\(total / 60)분 \(total % 60)초 하이라이트를 만들었습니다. 원본에서 고른 대목입니다.\n" + list.joined(separator: "\n")
                + (problem.map { "\n편집 모델을 쓰지 못해 웃음·감탄·질문 같은 신호로 골랐습니다. 까닭: \($0)" } ?? "") + "\n저장한 곳: \(file.path)")
    }

    /// 타임라인의 그 시각 앞뒤 1초 남짓에서 말이 쉬는 곳까지의 거리입니다.
    private func pause(near time: Double, isEnd: Bool) async -> Double {
        guard let place = EditTimelineEngine.clipPlacements(in: editor.project.clips).first(where: { $0.timelineStart <= time && time <= $0.timelineEnd }) else { return 0 }
        let rate = (place.clip.sourceEnd - place.clip.sourceStart) / max(0.01, place.timelineEnd - place.timelineStart)
        let at = place.clip.sourceStart + (time - place.timelineStart) * rate, reach = 1.2
        guard at - reach > 0, abs(rate - 1) < 0.01,
              let samples = await SpeakerAudioSeparationService.shared.samples(of: place.clip.sourceURL, from: at - reach, to: at + reach) else { return 0 }
        let size = Int(16_000 * HighlightReel.levelStep)
        let levels = stride(from: 0, to: samples.count - size + 1, by: size).map { first -> Double in
            let power = samples[first..<(first + size)].reduce(0.0) { $0 + Double($1) * Double($1) } / Double(size)
            return 10 * log10(max(1, power) / (32_768 * 32_768))
        }
        return HighlightReel.snap(levels, isEnd: isEnd)
    }

    /// 짧은 영상이므로 더빙할 말을 편집 모델로 한 번 더 옮깁니다. 못 하면 번역 엔진의 번역을 그대로 씁니다.
    private func refine(_ track: EditableSubtitleTrack, language: String) async throws -> EditableSubtitleTrack {
        let dubbed = Set(editor.dubClips.compactMap { $0.dub?.cueID })
        guard track.cues.count <= 400, !track.cues.contains(where: { dubbed.contains($0.id) }),
              let source = editor.project.subtitleTracks.first(where: { $0.id != track.id && EditorDubbing.language(of: $0) != language.prefix(2) && !$0.cues.isEmpty }) else { return track }
        let labels = EditorDubbing.labels(in: source.cues), own = EditorDubbing.labels(in: track.cues)
        func body(_ cue: EditableSubtitleCue, _ labels: Set<String>) -> String { SpeakerLines.removing(labels, from: cue.text).replacingOccurrences(of: "\n", with: " ") }
        // 같은 때에 나오는 원문과 짝지은 줄만 봅니다.
        let pairs = track.cues.indices.compactMap { index in
            source.cues.first { abs($0.startTime - track.cues[index].startTime) < 0.05 }.map { (index, body($0, labels)) }
        }.filter { !$0.1.isEmpty }
        guard !pairs.isEmpty else { return track }
        let lines = pairs.map { $0.1 }
        var texts = pairs.map { body(track.cues[$0.0], own) }, changed = Set<Int>(), failures = 0
        func rewrite(_ range: Range<Int>) async throws {
            let (system, user) = DubScript.prompt(lines, range, language: name(language))
            do {
                let reply = try await EditAgentService.complete(instructions: system, prompt: user, maximumTokens: 1400, schema: DubScript.schema(range.count), editor: editor, app: app)
                let found = DubScript.read(reply, range, of: lines, isKorean: language.hasPrefix("ko"))
                if found.isEmpty { failures += 1 }
                for (index, text) in found { texts[index] = text; changed.insert(index) }
            } catch is CancellationError { throw CancellationError() } catch { failures += 1 }
        }
        for start in stride(from: 0, to: lines.count, by: DubScript.batch) where failures < 2 {
            try step("더빙할 말을 다듬는 중 \(start * 100 / lines.count)%")
            try await rewrite(start..<min(start + DubScript.batch, lines.count))
        }
        // 줄이 어긋나 버린 것과 다른 줄과 똑같은 번역은 한 줄씩 다시 옮깁니다.
        for index in DubScript.repeated(texts, of: lines).union(Set(lines.indices).subtracting(changed)).sorted().prefix(20) where failures < 2 { try await rewrite(index..<(index + 1)) }
        try step()
        guard !changed.isEmpty, var next = Optional(editor.project), let place = next.subtitleTracks.firstIndex(where: { $0.id == track.id }) else { return track }
        for index in changed {
            let cue = pairs[index].0, old = track.cues[cue].text, plain = SpeakerLines.removing(own, from: old)
            // 앞에 적힌 `[화자 1]` 표시는 남깁니다.
            next.subtitleTracks[place].cues[cue].text = (old.hasSuffix(plain) ? String(old.dropLast(plain.count)) : "") + texts[index]
        }
        guard editor.commitProject(next, rebuildComposition: false) else { return track }
        return editor.project.subtitleTracks.first { $0.id == track.id } ?? track
    }

    /// 대목을 여남은 개씩 모델에게 보여 고르고, 고른 것끼리 한 번 더 견준 뒤 앞뒤를 다듬습니다.
    private func choose(_ pieces: [HighlightReel.Piece], of lines: [HighlightReel.Line], count: Int, title: String) async throws -> ([HighlightReel.Piece], String?) {
        var problem = "답을 읽을 수 없습니다."
        func ask(_ pieces: [HighlightReel.Piece], _ count: Int, characters: Int = 420) async throws -> [HighlightReel.Piece]? {
            let (system, user) = HighlightReel.prompt(pieces, of: lines, count: count, title: title, characters: characters)
            do {
                let reply = try await EditAgentService.complete(instructions: system, prompt: user, maximumTokens: 120 + count * 90, schema: HighlightReel.schema(pieces.count, count: count), editor: editor, app: app)
                return HighlightReel.picked(pieces, reply: reply, count: count)
            } catch is CancellationError { throw CancellationError() } catch { try step(); problem = error.localizedDescription; return nil }
        }
        let byScore = pieces.sorted { $0.score > $1.score }
        var found: [HighlightReel.Piece] = [], failures = 0
        let size = 10
        for start in stride(from: 0, to: pieces.count, by: size) {
            try step("하이라이트 고르는 중 \(start * 100 / pieces.count)%")
            let group = Array(pieces[start..<min(start + size, pieces.count)])
            if let picks = try await ask(group, pieces.count <= size ? count : 2) { found += picks } else {
                failures += 1
                // 모델이 아예 없으면 오래 기다리지 않습니다.
                if found.isEmpty, failures == 2 { return (byScore, problem) }
            }
        }
        guard !found.isEmpty else { return (byScore, problem) }
        if found.count > count {
            try step("고른 대목을 견주는 중…")
            if let best = try await ask(found, count, characters: 200) { found = best + found.filter { item in !best.contains { $0.lines == item.lines } } }
        }
        for index in found.indices.prefix(count) {
            try step("이야기의 앞뒤를 다듬는 중 \(index + 1)/\(min(count, found.count))")
            let (system, user, near) = HighlightReel.trimPrompt(found[index], of: lines)
            do {
                let reply = try await EditAgentService.complete(instructions: system, prompt: user, maximumTokens: 60, schema: HighlightReel.trimSchema(near.count), editor: editor, app: app)
                found[index] = HighlightReel.trimmed(found[index], reply: reply, near: near, of: lines)
            } catch is CancellationError { throw CancellationError() } catch { break }
        }
        try step()
        return (found + byScore.filter { item in !found.contains { $0.lines.overlaps(item.lines) } }, nil)
    }

    // MARK: 받아쓰기와 번역

    private func translate(into language: String, spoken: String?, isNew: Bool) async throws {
        guard let media = editor.primarySourceURL?.standardizedFileURL, app.mediaURL?.standardizedFileURL == media else {
            throw Problem(errorDescription: "플레이어에 열린 영상이 이 편집의 영상이 아니어서 번역하지 않았습니다.")
        }
        // 이 프로젝트에 그 언어의 자막이 이미 있으면 다시 번역하지 않습니다.
        if editor.translatedTrack(language) != nil { return }
        await app.finishLoadingVideo()
        if let spoken, app.sourceLanguages.contains(where: { $0 == spoken }), app.transcript.isEmpty { app.sourceLanguage = spoken }
        guard app.sourceLanguage.isEmpty || app.sourceLanguage.prefix(2) != language.prefix(2) else {
            throw Problem(errorDescription: "이 영상의 말이 이미 \(name(language))라서 번역할 것이 없습니다.")
        }
        if isNew, app.transcript.isEmpty { app.targetLanguages = [language] } else if !app.targetLanguages.contains(language) { app.targetLanguages.append(language) }
        app.selectedLanguage = language
        app.refreshResults()
        if app.hasFullTranslation { return }

        func watch() async throws {
            // 시작을 맡긴 직후에는 아직 전 상태가 보입니다.
            var quiet = 0, isRefining = false
            while true {
                guard app.mediaURL?.standardizedFileURL == media else { throw Problem(errorDescription: "다른 영상을 열어 번역을 기다리지 않습니다.") }
                if app.isWorking {
                    quiet = 0
                    if let now = app.snapshot {
                        let stt = Int(now.sttProgress * 100), translated = Int(now.translationProgress * 100)
                        // 다듬기(완료 후 자동 품질 개선)는 구간마다 받아쓰기·번역 상태를 오갑니다. 처음부터 다시 하는 것으로 보이지 않게 적습니다.
                        if now.status == .refining { isRefining = true }
                        let part = now.totalChunks > 0 ? " \(min(now.currentChunk + 1, now.totalChunks))/\(now.totalChunks)" : ""
                        let detail = isRefining ? "번역을 마치고 자막 다듬는 중\(part)…" : "받아쓰기 \(stt)% · 번역 \(translated)%"
                        try step(now.message.isEmpty || isRefining ? detail : "\(detail) · \(now.message)")
                    }
                } else {
                    quiet += 1
                    if quiet >= 8 || app.errorMessage != nil { return }
                }
                try await Task.sleep(for: .milliseconds(500))
                try step()
            }
        }
        do {
            var attempt = 0
            while true {
                app.startOrResume()
                try await watch()
                app.refreshResults()
                if app.snapshot?.status == .completed, app.hasTranslation { break }
                attempt += 1
                let why = app.snapshot?.status == .failed ? app.snapshot?.error ?? app.errorMessage : app.errorMessage ?? app.snapshot?.error
                if app.snapshot?.status == .cancelled, app.errorMessage == nil { throw Problem(errorDescription: "받아쓰기·번역이 중지되었습니다.") }
                if attempt < 3 {
                    // 워커가 다시 켜지거나 새 키로 다시 등록되는 일이 있어, 연결을 새로 확인하고 저장된 곳부터 이어 합니다.
                    try step("번역이 멈춰 연결을 확인하고 이어서 합니다(\(attempt)/2)…")
                    try await Task.sleep(for: .seconds(10 * attempt))
                    await RemoteWorkerPool.shared.refreshAll()
                } else if let moved = app.moveWorkToThisMac() {
                    chat.say("분산 워커가 \(moved)을(를) 계속하지 못해, 이 영상만 이 Mac에서 이어서 합니다.\n까닭: \(why ?? "응답 없음")")
                } else {
                    throw Problem(errorDescription: "받아쓰기·번역을 끝내지 못했습니다. \(why ?? "AI 서비스가 답하지 않습니다.")")
                }
            }
        } catch is CancellationError {
            if app.mediaURL?.standardizedFileURL == media, app.isWorking { app.cancel() }
            throw CancellationError()
        }
    }

    private func name(_ language: String) -> String {
        Locale(identifier: "ko").localizedString(forLanguageCode: String(language.prefix(2))) ?? app.sourceLanguageName(language)
    }

    /// 번역을 편집 자막으로 가져옵니다.
    private func captions(_ language: String) async throws -> EditableSubtitleTrack {
        try step("번역 자막을 타임라인에 넣는 중…")
        for _ in 0..<50 where editor.translatedTrack(language) == nil {
            if app.alignedSentences.contains(where: { $0.translatedText?.isEmpty == false }) {
                editor.importSubtitlesFromAppModel(app)
                editor.dropEmptySubtitleTracks()
            }
            if editor.translatedTrack(language) == nil { try await Task.sleep(for: .milliseconds(200)) }
            try step()
        }
        guard let track = editor.translatedTrack(language) else { throw Problem(errorDescription: "번역 자막을 편집 화면으로 가져오지 못했습니다.") }
        return track
    }

    // MARK: 더빙

    private func dub(_ trackID: UUID, language: String) async throws {
        let (made, wanted, problem) = try await makeDubbing(trackID, range: nil, part: "")
        guard made > 0 else { throw Problem(errorDescription: "더빙을 만들지 못했습니다. \(problem ?? "")") }
        var steps = [EditAgentExecutionStep(summary: "\(language) 더빙 \(made)줄", succeeded: true)]
        if made < wanted { steps.append(missing(wanted - made, problem)) }
        chat.say("\(language) 더빙을 마쳤습니다. \(made)줄을 화자별 오디오 트랙에 넣었고, 더빙이 나오는 동안 원본 소리는 작아집니다.\n재생해서 들어 보시고, 파일로 만들려면 ‘내보내기’를 누르세요.", steps: steps)
    }

    private func missing(_ count: Int, _ problem: String?) -> EditAgentExecutionStep {
        .init(summary: "더빙하지 못한 \(count)줄", succeeded: false, detail: problem ?? "앞줄이 길어 들어갈 자리가 없거나 읽을 말이 없습니다.")
    }

    /// 구간의 줄을 더빙하고 만든 줄 수와 만들어야 할 줄 수를 돌려줍니다.
    private func makeDubbing(_ trackID: UUID, range: Range<Double>?, part: String) async throws -> (made: Int, wanted: Int, problem: String?) {
        let project = editor.project.id
        func count() -> Int {
            let cues = Set(EditorDubbing.lines(editor.project.subtitleTracks.first { $0.id == trackID }?.cues ?? [], range: range, voices: [:]).map(\.cueID))
            return editor.dubClips.count { $0.dub?.cueID.map(cues.contains) == true }
        }
        editor.setDubbingReading(.translation)
        editor.setDubbingTrack(trackID)
        editor.errorMessage = nil
        let wanted = EditorDubbing.lines(editor.project.subtitleTracks.first { $0.id == trackID }?.cues ?? [], range: range, voices: [:]).count
        var made = count(), problem: String?
        do {
            for attempt in 0..<3 where made < wanted {
                if attempt > 0 {
                    // 줄마다 만든 음성은 남아 있어 빠진 줄만 다시 만듭니다.
                    try step("\(part)더빙하지 못한 줄을 다시 하는 중(\(attempt)/2)…")
                    try await Task.sleep(for: .seconds(problem == nil ? 1 : 10 * attempt))
                    if problem != nil { await RemoteWorkerPool.shared.refreshAll() }
                }
                editor.makeDubbing(range: range)
                while editor.voiceMatching != nil || editor.dubbingItem != nil {
                    guard editor.project.id == project else { throw CancellationError() }
                    if let progress = editor.voiceMatching { try step("화자에 맞는 목소리 고르는 중 \(Int(progress * 100))%") }
                    else if let item = editor.dubbingItem { try step("\(part)더빙 \(Int(item.progress * 100))% · \(item.message)") }
                    try await Task.sleep(for: .milliseconds(500))
                }
                try step()
                let item = DubbingCenter.shared.item(project)
                problem = item?.phase == .failed ? item?.message : editor.errorMessage
                let now = count()
                // 자리가 없어 빠진 줄은 다시 해도 같으므로 나아지지 않으면 그만합니다.
                if problem == nil, attempt > 0, now == made { break }
                made = now
            }
        } catch is CancellationError {
            editor.stopMatchingVoices()
            if let item = editor.dubbingItem { DubbingCenter.shared.stop(item.id) }
            throw CancellationError()
        }
        return (made, wanted, problem)
    }

    // MARK: 파일로 만들기

    /// 정한 길이로 나눠 한 편씩 더빙하고 바로 파일로 만듭니다. 오래 걸려도 앞 편부터 볼 수 있고, 다시 하면 끝난 편은 건너뜁니다.
    private func deliver(_ track: EditableSubtitleTrack, language: String, partLength: Double?, original: URL?) async throws {
        let duration = editor.project.totalDuration, title = DubbingParts.fileName(editor.primarySourceURL?.deletingPathExtension().lastPathComponent ?? editor.project.title, limit: 190)
        let parts = partLength.map { DubbingParts.ranges(duration: duration, length: $0, cues: track.cues) } ?? [0..<duration]
        var folder = YouTubeDownloadManager.shared.outputDirectory
        if parts.count > 1 { folder.append(path: "\(title) - \(name(language)) 더빙", directoryHint: .isDirectory) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var files: [URL] = [], steps: [EditAgentExecutionStep] = [], silent = 0
        for (index, range) in parts.enumerated() {
            let part = parts.count > 1 ? "\(index + 1)/\(parts.count)편 " : ""
            let clock = { (time: Double) in String(format: "%02d.%02d", Int(time) / 60, Int(time) % 60) }
            let file = folder.appending(path: parts.count > 1 ? String(format: "%02d", index + 1) + " (\(clock(range.lowerBound))-\(clock(range.upperBound))) \(name(language)) 더빙.mp4" : "\(title) - \(name(language)) 더빙.mp4")
            let before = editor.dubClips
            let lines = EditorDubbing.lines(editor.project.subtitleTracks.first { $0.id == track.id }?.cues ?? [], range: range, voices: [:]).count
            let result = lines > 0 ? try await makeDubbing(track.id, range: range, part: part) : (made: 0, wanted: 0, problem: nil)
            if lines > 0, result.made == 0 { throw Problem(errorDescription: "\(part)더빙을 만들지 못했습니다. \(result.problem ?? "")") }
            if lines == 0 { silent += 1 }
            // 더빙이 그대로이고 파일도 있으면 다시 만들지 않습니다.
            if before != editor.dubClips || !FileManager.default.fileExists(atPath: file.path) {
                try await export(DubbingParts.excerpt(range, of: editor.project, language: language), to: file, part: part)
            }
            files.append(file)
            steps.append(.init(summary: "\(part)\(file.lastPathComponent) · 더빙 \(result.made)줄", succeeded: true))
            if result.made < result.wanted { steps.append(missing(result.wanted - result.made, result.problem)) }
            if index == 0, parts.count > 1 { chat.say("첫 편을 만들었습니다. 나머지 \(parts.count - 1)편도 이어서 만듭니다.\n\(file.path)") }
        }
        if let original {
            return chat.say("하이라이트 두 편을 만들었습니다.\n원본 소리: \(original.path)\n\(name(language)) 더빙: \(files[0].path)", steps: steps)
        }
        chat.say("\(name(language)) 더빙 영상 \(files.count)편을 만들었습니다." + (silent > 0 ? " 말이 없는 \(silent)편은 원본 소리 그대로입니다." : "") + "\n저장한 곳: \(parts.count > 1 ? folder.path : files[0].path)", steps: steps)
    }

    private func export(_ project: VideoEditProject, to file: URL, part: String) async throws {
        while editor.isExporting { try step("\(part)먼저 하던 내보내기가 끝나기를 기다리는 중…"); try await Task.sleep(for: .milliseconds(500)) }
        editor.startExport(to: file, draft: project)
        do {
            while editor.isExporting {
                try step("\(part)파일로 만드는 중 \(Int(editor.exportProgress * 100))%")
                try await Task.sleep(for: .milliseconds(300))
            }
            try step()
        } catch is CancellationError {
            editor.cancelExport()
            throw CancellationError()
        }
        guard editor.lastExportedURL == file else { throw Problem(errorDescription: "\(part)영상을 파일로 만들지 못했습니다. \(editor.errorMessage ?? editor.exportStatusMessage)") }
    }
}

extension VideoEditorModel {
    /// 그 언어로 번역한, 비어 있지 않은 자막입니다.
    func translatedTrack(_ language: String) -> EditableSubtitleTrack? {
        EditorDubbing.tracks(.translation, in: project).first { EditorDubbing.language(of: $0) == language.prefix(2) }
    }

    /// 새 프로젝트를 만들 때 넣어 둔 빈 자막 트랙을 치웁니다.
    func dropEmptySubtitleTracks() {
        guard project.subtitleTracks.contains(where: \.cues.isEmpty), project.subtitleTracks.contains(where: { !$0.cues.isEmpty }) else { return }
        mutateProject { $0.subtitleTracks.removeAll(where: \.cues.isEmpty) }
    }
}
