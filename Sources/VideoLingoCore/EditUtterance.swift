import Foundation

/// Only complete, unambiguous phrases become local actions. Other requests go
/// through the same reviewable planner as the AI editing sidebar.
public enum EditUtterance: Equatable, Sendable {
    case seek(Double), play, pause, help, status, review, discard, apply, undo
    case split(Double), caption(String)
    case plan(AIEditOperation.Kind), silence
    case invalid(String), planner

    public static func parse(_ text:String, duration:Double, playhead:Double, selection:Range<Double>?=nil) -> Self {
        let trimmed=text.trimmingCharacters(in:.whitespacesAndNewlines)
        let line=trimmed.components(separatedBy:.whitespacesAndNewlines).joined().lowercased()
            .trimmingCharacters(in:CharacterSet(charactersIn:".?!。"))
        let current=min(duration,max(0,playhead))
        switch line {
        case "", "도움말","뭘할수있어","사용법":return .help
        case "영상길이","몇초야","지금어디야","현재상태","영상길이알려줘":return .status
        case "재생","재생해줘","재생해":return .play
        case "멈춰","일시정지","정지","멈춰줘":return .pause
        case "처음으로","맨앞으로":return .seek(0)
        case "여기서잘라","여기서잘라줘","여기서분할","여기서분할해줘","분할":return .split(current)
        case "미리보기","미리보여줘","검토":return .review
        case "계획취소","계획버려줘","제안취소","취소":return .discard
        case "적용","적용해","적용해줘","계획적용","타임라인에적용해줘":return .apply
        case "되돌려","되돌려줘","실행취소","방금편집취소":return .undo
        case "무음제거","무음제거해줘","무음구간잘라줘","무음잘라줘","침묵제거해줘":return .silence
        default:break
        }
        if let prefix=trimmed.range(of:#"^(?:여기에\s*)?자막\s*(?:추가|넣어\s*줘)\s*[:：]?\s*"#,options:.regularExpression) {
            let content=String(trimmed[prefix.upperBound...]).trimmingCharacters(in:.whitespaces)
            return content.isEmpty ? .invalid("‘자막 추가 오늘의 이야기’처럼 내용을 함께 말해 주세요.") : .caption(content)
        }
        func match(_ pattern:String)->[String]? {
            guard let regex=try? NSRegularExpression(pattern:"^"+pattern+"$"),
                  let m=regex.firstMatch(in:line,range:NSRange(line.startIndex...,in:line)) else{return nil}
            return (1..<m.numberOfRanges).map { i in Range(m.range(at:i),in:line).map{String(line[$0])} ?? "" }
        }
        let time=#"((?:\d{1,3}:)?\d{1,2}:\d{2}(?:\.\d+)?|(?:\d+분)?\d+(?:\.\d+)?초|\d+분)"#
        func seconds(_ raw:String)->Double {
            if raw.contains(":"){
                let parts=raw.split(separator:":").compactMap{Double($0)}
                guard parts.dropFirst().allSatisfy({$0<60}) else{return .infinity}
                return parts.reduce(0){$0*60+$1}
            }
            let a=raw.replacingOccurrences(of:"초",with:"").components(separatedBy:"분")
            return a.count==2 ? (Double(a[0]) ?? 0)*60+(Double(a[1]) ?? 0) : Double(a[0]) ?? 0
        }
        let rangeError=Self.invalid("영상 길이 안에서 시작과 끝을 지정해 주세요. 예를 들어 ‘2초부터 5초까지 삭제해 줘’라고 입력하세요.")
        if let m=match(time+"(?:로|으로|에)?(?:이동|가|이동해|찾아)(?:줘|주세요)?") {
            let t=seconds(m[0]);return t<=duration ? .seek(t):rangeError
        }
        if let m=match(time+"(?:에서|에)(?:잘라|분할|분할해)(?:줘|주세요)?") {
            let t=seconds(m[0]);return t<duration ? .split(t):rangeError
        }
        func edit(_ a:Double,_ b:Double,_ action:String)->Self {
            guard a>=0,b<=duration,b-a>=0.2 else{return rangeError}
            if action.contains("배") {
                guard let rate=Double(action.prefix(while:{$0.isNumber || $0=="."})),(0.25...3).contains(rate) else{return .invalid("배속은 0.25배부터 3배까지 지정해 주세요.")}
                return .plan(.setSpeed(start:a,end:b,rate:rate))
            }
            if action.hasPrefix("남") {return .plan(.keepRanges([.init(start:a,end:b)]))}
            guard duration-(b-a)>=0.2 else{return .invalid("전체 영상이 삭제되는 요청입니다. 남길 구간을 알려 주세요.")}
            return .plan(.cutRange(start:a,end:b))
        }
        let action=#"(삭제|삭제해|제거|제거해|잘라|잘라내|빼|남겨|\d+(?:\.\d+)?배(?:속)?(?:으로|로)?(?:변경|해|바꿔|변경해)?)(?:줘|주세요)?"#
        if let m=match(time+"(?:부터|에서|~|-)"+time+"(?:까지)?(?:만|를|구간을|구간)?"+action) {
            return edit(seconds(m[0]),seconds(m[1]),m[2])
        }
        if let m=match("(앞|처음|시작|뒤|끝|마지막|여기서|지금부터)"+time+"(?:만|를|동안)?"+action) {
            let t=seconds(m[1])
            if ["뒤","끝","마지막"].contains(m[0]) {return edit(duration-t,duration,m[2])}
            let a=["여기서","지금부터"].contains(m[0]) ? current:0
            return edit(a,a+t,m[2])
        }
        if let m=match("선택(?:한|된)?(?:영상|클립|구간)(?:을|만)?"+action) {
            guard let selection else{return .invalid("V1에서 연속된 클립을 먼저 선택해 주세요.")}
            return edit(selection.lowerBound,selection.upperBound,m[0])
        }
        return .planner
    }
}
