import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct PictureDirectionTests {
    static func project(_ lines: [String], gap: Double = 4) -> VideoEditProject {
        var p = VideoEditProject(clips: [.init(sourcePath: "/clip", sourceDuration: Double(lines.count) * (4 + gap) + 2)])
        p.subtitleTracks = [.init(cues: lines.enumerated().map { i, s in
            let t = Double(i) * (4 + gap)
            return .init(startTime: t, endTime: t + 4, text: s)
        })]
        return p
    }
    static func kinds(_ line: String) -> (GraphicKind?, [String], String) {
        let ask = PictureDirector.asks(project([line])).first
        guard let ask else { return (nil, [], "") }
        let pick = PictureDirector.rule(ask)
        return (pick.kind, pick.figures.map { $0.label.isEmpty ? $0.shown() : "\($0.label) \($0.shown())" }, pick.text)
    }

    @Test(arguments: [
        ("매출이 30% 늘었습니다", ["30%"]), ("삼십오 퍼센트가 찬성했습니다", ["35%"]), ("3만 5천 명이 모였습니다", ["3.5만명"]),
        ("1억 2천만 원을 벌었습니다", ["1.2억원"]), ("속도가 두 배 빨라졌어요", ["2배"]), ("절반이 떠났습니다", ["50%"]), ("10만에서 20만 명으로", ["10만명", "20만명"]),
        ("1,200명", ["1,200명"]), ("3.5%", ["3.5%"]), ("이천 명이", ["2,000명"]), ("만 오천 원", ["1.5만원"]), ("15,900원", ["15,900원"]), ("1억 2345만 명", ["12,345만명"]),
        ("2024년 3월 5일 오후 3시 20분", []), ("두 번째 이야기", []), ("이 배송은 3개월 걸려요", []), ("사람이 많아요", []), ("이 프로그램", []), ("30 프로젝트", []),
        ("일 원칙은 하나", []), ("오 대표가 말했다", []), ("서울대학교", []),
    ])
    func readsSpokenNumbers(_ text: String, _ want: [String]) {
        #expect(FigureReader.read(text).map { $0.figure.shown() } == want, "\(text)")
    }

    @Test func picksByRule() {
        #expect(Self.kinds("작년에는 30%였는데 올해는 50%입니다") == (.bars, ["작년 30%", "올해 50%"], ""))
        #expect(Self.kinds("작년에는 가입자가 30만 명이었는데 올해는 50만 명이 됐습니다").1 == ["작년 30만명", "올해 50만명"])
        #expect(Self.kinds("관객이 10만에서 20만 명으로 늘었습니다") == (.bars, ["이전 10만명", "이후 20만명"], ""))
        #expect(Self.kinds("응답자 중 찬성이 70%입니다") == (.gauge, ["70%"], "찬성"))
        #expect(Self.kinds("전체 예산의 절반을 광고에 썼습니다") == (.gauge, ["50%"], ""))
        // 늘어난 양을 전체의 몫으로 그리면 틀린 그림입니다.
        #expect(Self.kinds("매출이 30% 늘었습니다") == (.count, ["30%"], "매출"))
        #expect(Self.kinds("30%에서 20% 늘었습니다").0 != .bars)
        // 단위가 다르면 견주지 않습니다.
        #expect(Self.kinds("작년보다 직원은 50명, 매출은 30% 늘었다").0 != .bars)
        #expect(Self.kinds("저는 지난주에 부산에서 친구를 만났어요") == (.place, [], "부산"))
        #expect(Self.kinds("학생 열 명 중 세 명은 아침을 먹지 않습니다").0 == nil)
        #expect(Self.kinds("두 명이 왔어요").0 == nil)
    }

    @Test func modelCannotInventNumbersOrNames() throws {
        let asks = PictureDirector.asks(Self.project(["작년에는 30%였는데 올해는 50%입니다", "관객 3만 명이 부산에 모였습니다"]))
        func read(_ s: String) -> [PictureDirector.Pick] { PictureDirector.read(#"{"lines":[\#(s)]}"#, for: asks) }
        let good = read(#"{"line":1,"kind":"비교","numbers":[1,2],"labels":["작년","올해"],"place":""}"#)
        #expect(good.first?.kind == .bars && good.first?.figures.map(\.value) == [30, 50] && good.first?.figures.map(\.label) == ["작년", "올해"])
        // 없는 이름은 버리고 대사에서 읽은 이름을 씁니다. 없는 번호면 규칙으로 정합니다.
        #expect(read(#"{"line":1,"kind":"비교","numbers":[1,2],"labels":["2023","미국"],"place":""}"#).first?.figures.map(\.label) == ["작년", "올해"])
        #expect(read(#"{"line":1,"kind":"비율","numbers":[9],"labels":[],"place":""}"#).first?.kind == .bars)
        #expect(read(#"{"line":2,"kind":"장소","numbers":[],"labels":[],"place":"서울"}"#).first?.kind == .count)
        #expect(read(#"{"line":2,"kind":"장소","numbers":[],"labels":[],"place":"부산"}"#).first?.text == "부산")
        #expect(read(#"{"line":2,"kind":"없음","numbers":[],"labels":[],"place":""}"#).first?.kind == nil)
        // 전체 가운데 몫이면 숫자라고 답해도 비율로, 대사에 있는 이름을 다 붙였으면 견주는 말이 없어도 막대로 그립니다.
        let more = PictureDirector.asks(Self.project(["답한 사람 가운데 72퍼센트가 원했습니다", "한국이 367잔, 세계 평균이 161잔입니다"]))
        let read2 = PictureDirector.read(#"{"lines":[{"line":1,"kind":"숫자","numbers":[1],"labels":[]},{"line":2,"kind":"비교","numbers":[1,2],"labels":["한국","세계 평균"]}]}"#, for: more)
        #expect(read2.map(\.kind) == [.gauge, .bars])
        #expect(read(#"{"line":7,"kind":"숫자","numbers":[1]}"#).isEmpty)
        #expect(PictureDirector.read("모르겠습니다", for: asks).isEmpty)
    }

    @Test func placesPicturesWhenSpokenAndOnlyOnce() throws {
        var p = Self.project(["찬성은 모두 합쳐서 70%입니다", "그냥 하는 말입니다", "우리는 부산에서 만났습니다"])
        let text = p.subtitleTracks[0].cues[0].text
        let words = text.split(separator: " ").enumerated().map { SpokenWord(String($1), Double($0) * 0.9, Double($0) * 0.9 + 0.8) }
        p.subtitleTracks[0].cues[0] = p.subtitleTracks[0].cues[0].speaking(words)
        let items = PictureDirector.plan(p)
        #expect(items.count == 2)
        #expect(abs((items.first?.start ?? 0) - 2.7) < 0.01)
        #expect(items.allSatisfy { $0.end <= p.totalDuration + 0.001 })
        var id: UUID?
        #expect(GraphicCommand(.picture).apply(to: &p, at: 0, selected: &id, profile: nil) == nil)
        #expect(p.graphicLayers.map(\.kind) == [.gauge, .place])
        #expect(GraphicCommand(.picture).apply(to: &p, at: 0, selected: &id, profile: nil) != nil)
        #expect(try JSONDecoder().decode(VideoEditProject.self, from: JSONEncoder().encode(p)) == p)
    }

    @Test func prefersMatchingFootageForPlaces() {
        var p = Self.project(["우리는 부산에서 만났습니다"])
        p.mediaBin = [.init(sourcePath: "/부산 바다.mp4", role: .bRoll, duration: 20)]
        guard case .bRoll(let clip)? = PictureDirector.plan(p).first?.content else { Issue.record("B-Roll이 아닙니다"); return }
        #expect(clip.sourcePath == "/부산 바다.mp4" && clip.timelineStart == 0 && clip.laneID == BRollPlanner.laneID)
    }

    @Test func recommendsPictureInsteadOfWords() {
        var p = Self.project(["찬성은 70%입니다", "정말 중요한 이야기"])
        p.subtitleTracks[0].cues[0].highlightedKeywords = ["찬성"]
        p.subtitleTracks[0].cues[1].highlightedKeywords = ["중요한"]
        let kinds = p.recommendations(profile: nil).map(\.kind)
        #expect(kinds.contains(.gauge) && kinds.filter { $0 == .bubble }.count == 1)
    }

    @Test func chatWords() throws {
        for s in ["숫자가 나오는 대사에 그래프를 넣어줘", "숫자나 장소를 말할 때 글자 대신 그림으로 보여줘", "대사에 맞는 그림을 넣어줘"] {
            #expect(EditAgentIntent.asksForPictures(s), "\(s)")
        }
        for s in ["찬성 70% 비율 그래프 넣어줘", "그림 지워줘", "장면별로 효과를 넣어 줘", "배경 음악 넣어줘", "숫자를 그래프로 보여주고 밝게 해줘"] {
            #expect(!EditAgentIntent.asksForPictures(s), "\(s)")
        }
        var p = Self.project(["그냥 하는 말입니다", "또 하는 말입니다"]), id: UUID?
        func run(_ s: String) throws -> String? {
            guard case .graphic(let c)? = GraphicCommand.parse(s, playhead: 1) else { Issue.record("\(s)"); return "x" }
            return c.apply(to: &p, at: 1, selected: &id, profile: nil)
        }
        #expect(try run("찬성 70% 비율 그래프 넣어줘") == nil)
        #expect(p.graphicLayers.last?.kind == .gauge && p.graphicLayers.last?.text == "찬성" && p.graphicLayers.last?.figures?.first?.value == 70)
        #expect(try run("비율 그래프를 80%로 바꿔줘") == nil)
        #expect(p.graphicLayers.count == 1 && p.graphicLayers.last?.text == "찬성" && p.graphicLayers.last?.figures?.first?.value == 80)
        #expect(try run("작년 30% 올해 50% 비교 그래프 넣어줘") == nil)
        #expect(p.graphicLayers.last?.kind == .bars && p.graphicLayers.last?.figures?.map(\.label) == ["작년", "올해"])
        #expect(try run("비율 그래프 넣어줘") != nil)
    }
}
