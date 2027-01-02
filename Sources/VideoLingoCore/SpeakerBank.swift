import Foundation

/// 받아쓰기의 화자 번호와, 그 화자가 말할 때 화면에서 입이 움직인 사람을 한 명씩 짝짓습니다.
/// 대사 한 줄만 보면 듣는 사람이 비칠 때가 많아 확인된 영상에서 열에 일고여덟만 맞았습니다.
/// 영상 곳곳의 대사를 화자마다 마흔 줄쯤 모으면 아홉 화자가 모두 맞아서, 줄마다가 아니라 화자마다 정합니다.
public enum SpeakerBank {
    /// 대사 한 줄에서 본 얼굴들입니다. `person`은 얼굴 묶음의 번호입니다.
    public struct Line: Sendable {
        public let speaker: String
        public let faces: [(person: Int, lips: Double?)]

        public init(speaker: String, faces: [(person: Int, lips: Double?)]) {
            self.speaker = speaker
            self.faces = faces
        }
    }

    /// 말하는 얼굴이 보인 대사가 이보다 적으면 정하지 않습니다.
    static let enough = 8

    /// 화자마다의 사람입니다. 뚜렷하지 않은 화자는 빠집니다.
    public static func pair(_ lines: [Line]) -> [String: Int] {
        var moved: [String: [Int: Double]] = [:], seen: [String: Int] = [:]
        for line in lines {
            let lips = line.faces.compactMap(\.lips), total = lips.reduce(0, +)
            // 하나라도 재지 못했으면 누구의 입이 더 움직였는지 알 수 없습니다.
            guard lips.count == line.faces.count, total >= SpeakerPeople.talking else { continue }
            seen[line.speaker, default: 0] += 1
            for (person, lips) in line.faces { moved[line.speaker, default: [:]][person, default: 0] += (lips ?? 0) / total }
        }
        // 이 화자가 말할 때 그 사람의 입이 차지한 몫입니다.
        let rates = moved.filter { seen[$0.key]! >= enough }.mapValues { $0 }.reduce(into: [String: [Int: Double]]()) { all, one in
            all[one.key] = one.value.mapValues { $0 / Double(seen[one.key]!) }
        }
        var result: [String: Int] = [:]
        for (speaker, people) in rates {
            let ranked = people.sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            guard let best = ranked.first, best.value >= 0.4, best.value >= (ranked.dropFirst().first?.value ?? 0) * 1.8 else { continue }
            // 다른 화자가 말할 때 더 많이 움직인 사람이면 그쪽 사람입니다. 둘 다 아주 뚜렷하면 한 사람이 두 번호로 나뉜 것입니다.
            let elsewhere = rates.filter { $0.key != speaker }.compactMap { $0.value[best.key] }.max() ?? 0
            guard best.value >= elsewhere || best.value >= 0.8 else { continue }
            result[speaker] = best.key
        }
        return result
    }

    /// “화자 3은 홍길동이야”처럼 이름을 알려 주는 말입니다.
    public static func naming(_ text: String) -> (speaker: String, name: String)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains("?"), let found = text.wholeMatch(of: /화자\s*(\d+)\s*(?:번)?\s*(은|는|이|가|:|=)?\s*(.+?)[.!]*/) else { return nil }
        let (_, number, particle, rest) = found.output
        var name = String(rest), isTold = false
        for ending in ["이라고 불러줘", "라고 불러줘", "이라고 해줘", "라고 해줘", "이에요", "예요", "입니다", "이야", "야", "이다"] where name.hasSuffix(ending) && name.count > ending.count + 1 {
            name = String(name.dropLast(ending.count)).trimmingCharacters(in: .whitespaces)
            isTold = true
            break
        }
        // “화자 3 목소리 바꿔줘” 같은 부탁은 이름이 아닙니다.
        guard isTold || (particle != nil && !name.contains(" ")), (1...20).contains(name.count), name.split(separator: " ").count <= 3,
              !["누구", "누군지", "어디", "뭐", "몰라", "모름"].contains(name) else { return nil }
        return ("화자 \(number)", name)
    }
}
