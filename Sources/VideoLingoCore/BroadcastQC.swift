import Foundation

// MARK: - QC 보고서

public struct BroadcastQCIssue: Sendable, Equatable, Identifiable {
    public enum Severity: Int, Sendable, Comparable {
        case info = 0
        case warning = 1
        case error = 2

        public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
        public var title: String {
            switch self {
            case .info: "참고"
            case .warning: "주의"
            case .error: "불합격"
            }
        }
    }

    public enum Kind: String, Sendable {
        case loudness, truePeak, black, freeze, silence, legalLevel, flash, flashFrame, caption, safeArea, format, bRoll
        public var title: String {
            switch self {
            case .loudness: "음량"
            case .truePeak: "트루피크"
            case .black: "블랙 화면"
            case .freeze: "정지 화면"
            case .silence: "무음"
            case .legalLevel: "색 범위"
            case .flash: "광과민 섬광"
            case .flashFrame: "플래시 프레임"
            case .caption: "자막"
            case .safeArea: "안전 영역"
            case .format: "형식"
            case .bRoll: "B-Roll"
            }
        }
    }

    public let id = UUID()
    public var severity: Severity
    public var kind: Kind
    public var start: TimeInterval?
    public var end: TimeInterval?
    public var message: String

    public init(_ severity: Severity, _ kind: Kind, start: TimeInterval? = nil, end: TimeInterval? = nil, _ message: String) {
        self.severity = severity
        self.kind = kind
        self.start = start
        self.end = end
        self.message = message
    }

    public static func == (a: Self, b: Self) -> Bool {
        a.severity == b.severity && a.kind == b.kind && a.start == b.start && a.end == b.end && a.message == b.message
    }
}

public struct BroadcastQCReport: Sendable, Equatable {
    public var spec: BroadcastDeliverySpec
    public var integratedLoudness: Double?
    public var loudnessRange: Double?
    public var truePeak: Double?
    public var duration: TimeInterval
    public var issues: [BroadcastQCIssue]

    public init(spec: BroadcastDeliverySpec, integratedLoudness: Double? = nil, loudnessRange: Double? = nil, truePeak: Double? = nil, duration: TimeInterval = 0, issues: [BroadcastQCIssue] = []) {
        self.spec = spec
        self.integratedLoudness = integratedLoudness
        self.loudnessRange = loudnessRange
        self.truePeak = truePeak
        self.duration = duration
        self.issues = issues
    }

    public var passed: Bool { !issues.contains { $0.severity == .error } }
    public var errorCount: Int { issues.filter { $0.severity == .error }.count }
    public var warningCount: Int { issues.filter { $0.severity == .warning }.count }

    public var summary: String {
        let verdict = passed ? (warningCount == 0 ? "합격" : "조건부 합격") : "불합격"
        var parts = ["QC \(verdict)"]
        if let i = integratedLoudness { parts.append(String(format: "%.1f %@", i, spec.unit)) }
        if let tp = truePeak { parts.append(String(format: "TP %.1f dBTP", tp)) }
        parts.append("불합격 \(errorCount) · 주의 \(warningCount)")
        return parts.joined(separator: " · ")
    }

    /// 사람이 읽는 QC 보고서(타임코드 포함)입니다.
    public func text(title: String, rate: BroadcastFrameRate, startTimecode: TimeInterval) -> String {
        func tc(_ t: TimeInterval?) -> String {
            guard let t else { return "—" }
            return SMPTETimecode.string(seconds: t, rate: rate, start: startTimecode)
        }
        var lines = [
            "VAutoLang 방송 QC 보고서",
            "파일: \(title)",
            "규격: \(spec.title) · \(rate.title)fps\(rate.isDropFrame ? " DF" : "")",
            "길이: \(tc(duration)) (시작 \(tc(0)))",
            "판정: \(summary)",
        ]
        if let i = integratedLoudness {
            lines.append(String(format: "통합 음량: %.1f %@ (목표 %.0f ±%.0f)", i, spec.unit, spec.integratedLoudness, spec.loudnessTolerance))
        }
        if let tp = truePeak { lines.append(String(format: "트루피크: %.1f dBTP (최대 %.0f)", tp, spec.maxTruePeak)) }
        if let lra = loudnessRange { lines.append(String(format: "음량 범위(LRA): %.1f LU", lra)) }
        lines.append("")
        if issues.isEmpty {
            lines.append("발견된 문제가 없습니다.")
        } else {
            for issue in issues.sorted(by: { ($0.severity, -($0.start ?? 0)) > ($1.severity, -($1.start ?? 0)) }) {
                let range = issue.start.map { s in issue.end.map { "\(tc(s)) – \(tc($0))" } ?? tc(s) } ?? "전체"
                lines.append("[\(issue.severity.title)] \(issue.kind.title) · \(range) · \(issue.message)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

// MARK: - 파일 QC (ffmpeg 로그 분석)

public enum BroadcastQC {
    /// 한 번의 디코딩으로 블랙·정지·무음·음량·밝기 통계를 모두 기록하는 ffmpeg 인수입니다.
    public static func analysisArguments(input: String, hasAudio: Bool) -> [String] {
        let video = "[0:v:0]scale=480:-2:flags=neighbor,format=yuv420p,signalstats,"
            + "metadata=mode=print:key=lavfi.signalstats.YAVG,"
            + "metadata=mode=print:key=lavfi.signalstats.YMAX,"
            + "metadata=mode=print:key=lavfi.signalstats.YMIN,"
            + "blackdetect=d=0.5:pix_th=0.10,freezedetect=n=-60dB:d=2[v]"
        var args = ["-hide_banner", "-nostats", "-v", "info", "-i", input]
        if hasAudio {
            args += ["-filter_complex", video + ";[0:a:0]ebur128=peak=true:framelog=quiet,silencedetect=n=-60dB:d=3[a]",
                     "-map", "[v]", "-map", "[a]"]
        } else {
            args += ["-filter_complex", video, "-map", "[v]"]
        }
        return args + ["-f", "null", "-"]
    }

    struct LumaSample {
        var time: Double
        var avg: Double = -1
        var max: Double = -1
        var min: Double = -1
    }

    /// ffmpeg 분석 로그를 QC 보고서로 바꿉니다.
    public static func parse(log: String, duration: TimeInterval, spec: BroadcastDeliverySpec, hasAudio: Bool) -> BroadcastQCReport {
        var report = BroadcastQCReport(spec: spec, duration: duration)
        var samples: [LumaSample] = []
        var currentTime: Double?
        var silenceStart: Double?
        var freezeStart: Double?
        var lastIntegrated: Double?
        var lastLRA: Double?
        var lastPeak: Double?
        var inSummary = false

        func number(after key: String, in line: Substring) -> Double? {
            guard let r = line.range(of: key) else { return nil }
            let rest = line[r.upperBound...].drop { $0 == " " }
            let token = rest.prefix { "0123456789.-+einf".contains($0) }
            return Double(token)
        }

        for raw in log.split(whereSeparator: \.isNewline) {
            let line = raw
            if let t = number(after: "pts_time:", in: line) {
                currentTime = t
                continue
            }
            if line.contains("lavfi.signalstats.") {
                guard let t = currentTime else { continue }
                if samples.last.map({ abs($0.time - t) > 1e-6 }) ?? true { samples.append(LumaSample(time: t)) }
                if let v = number(after: "lavfi.signalstats.YAVG=", in: line) { samples[samples.count - 1].avg = v }
                if let v = number(after: "lavfi.signalstats.YMAX=", in: line) { samples[samples.count - 1].max = v }
                if let v = number(after: "lavfi.signalstats.YMIN=", in: line) { samples[samples.count - 1].min = v }
                continue
            }
            if line.contains("black_start:"), let s = number(after: "black_start:", in: line),
               let e = number(after: "black_end:", in: line) {
                let edge = s < 2.5 || e > duration - 2.5
                report.issues.append(BroadcastQCIssue(edge ? .info : .warning, .black, start: s, end: e,
                    String(format: "%.1f초 동안 화면이 검습니다%@", e - s, edge ? " (시작·끝 블랙)" : "")))
                continue
            }
            if let s = number(after: "freeze_start:", in: line) { freezeStart = s; continue }
            if let e = number(after: "freeze_end:", in: line) {
                let s = freezeStart ?? e
                report.issues.append(BroadcastQCIssue(.warning, .freeze, start: s, end: e, String(format: "%.1f초 동안 화면이 멈춰 있습니다", e - s)))
                freezeStart = nil
                continue
            }
            if let s = number(after: "silence_start:", in: line) { silenceStart = s; continue }
            if let e = number(after: "silence_end:", in: line) {
                let s = max(0, silenceStart ?? e)
                let edge = s < 1 || e > duration - 1
                report.issues.append(BroadcastQCIssue(edge ? .info : .warning, .silence, start: s, end: e,
                    String(format: "%.1f초 동안 소리가 없습니다 (-60dB 이하)", e - s)))
                silenceStart = nil
                continue
            }
            if line.contains("Summary:") { inSummary = true; continue }
            if inSummary {
                if let v = number(after: "I:", in: line), line.contains("LUFS") { lastIntegrated = v }
                if let v = number(after: "LRA:", in: line), line.contains("LU") { lastLRA = v }
                if let v = number(after: "Peak:", in: line) { lastPeak = v }
            }
        }
        if let s = freezeStart, duration - s >= 2 {
            report.issues.append(BroadcastQCIssue(.warning, .freeze, start: s, end: duration, "끝까지 화면이 멈춰 있습니다"))
        }
        if let s = silenceStart, duration - s >= 3, s > 1 {
            report.issues.append(BroadcastQCIssue(.warning, .silence, start: s, end: duration, "끝까지 소리가 없습니다"))
        }

        if hasAudio {
            report.integratedLoudness = lastIntegrated
            report.loudnessRange = lastLRA
            report.truePeak = lastPeak
            if let i = lastIntegrated {
                let off = i - spec.integratedLoudness
                if abs(off) > spec.loudnessTolerance {
                    report.issues.append(BroadcastQCIssue(.error, .loudness, String(format: "통합 음량 %.1f %@ — 목표 %.0f ±%.0f를 %.1f LU 벗어났습니다", i, spec.unit, spec.integratedLoudness, spec.loudnessTolerance, abs(off) - spec.loudnessTolerance)))
                }
            } else {
                report.issues.append(BroadcastQCIssue(.warning, .loudness, "음량을 측정하지 못했습니다"))
            }
            if let tp = lastPeak, tp > spec.maxTruePeak + 0.05 {
                report.issues.append(BroadcastQCIssue(.error, .truePeak, String(format: "트루피크 %.1f dBTP — 최대 %.0f dBTP를 넘습니다", tp, spec.maxTruePeak)))
            }
        } else {
            report.issues.append(BroadcastQCIssue(.error, .format, "오디오 트랙이 없습니다"))
        }

        report.issues += legalLevelIssues(samples)
        report.issues += flashIssues(samples)
        return report
    }

    /// 8비트 밝기가 EBU R103 허용 범위(약 -1%~103%: 14~240)를 벗어난 구간입니다.
    static func legalLevelIssues(_ samples: [LumaSample]) -> [BroadcastQCIssue] {
        var issues: [BroadcastQCIssue] = []
        var runStart: Double?
        var last = 0.0
        var worst = (lo: 255.0, hi: 0.0)
        func close(at t: Double) {
            guard let s = runStart else { return }
            if t - s >= 0.2 {
                issues.append(BroadcastQCIssue(.warning, .legalLevel, start: s, end: t,
                    "밝기가 방송 허용 범위를 벗어납니다 (Y \(Int(worst.lo))~\(Int(worst.hi)), 허용 16~235)"))
            }
            runStart = nil
            worst = (255, 0)
        }
        for s in samples where s.max >= 0 && s.min >= 0 {
            let illegal = s.max > 240 || s.min < 14
            if illegal {
                if runStart == nil { runStart = s.time }
                worst = (min(worst.lo, s.min), max(worst.hi, s.max))
            } else {
                close(at: s.time)
            }
            last = s.time
        }
        close(at: last)
        return Array(issues.prefix(30))
    }

    /// 간이 광과민 섬광 검사(ITU-R BT.1702 근사): 1초 안에 밝기가 크게 반대로 바뀌는 섬광이 3번을 넘으면 불합격입니다.
    /// 화면 전체 평균만 보므로 화면 일부의 섬광은 놓칠 수 있습니다.
    static func flashIssues(_ samples: [LumaSample]) -> [BroadcastQCIssue] {
        let lumas = samples.filter { $0.avg >= 0 }
        guard lumas.count > 3 else { return [] }
        // 단조 증가·감소 구간의 양 끝 차이로 밝기 전환을 셉니다.
        var transitions: [Double] = []
        var anchor = lumas[0]
        var direction = 0
        var extreme = lumas[0]
        for s in lumas.dropFirst() {
            let d = s.avg - extreme.avg
            let dir = d > 0 ? 1 : (d < 0 ? -1 : 0)
            if dir == 0 { continue }
            if direction == 0 || dir == direction {
                direction = dir
                extreme = s
            } else {
                if abs(extreme.avg - anchor.avg) >= 22, min(extreme.avg, anchor.avg) < 190 { transitions.append(extreme.time) }
                anchor = extreme
                extreme = s
                direction = dir
            }
        }
        if abs(extreme.avg - anchor.avg) >= 22, min(extreme.avg, anchor.avg) < 190 { transitions.append(extreme.time) }

        var issues: [BroadcastQCIssue] = []
        var i = 0
        var flaggedUntil = -1.0
        for j in transitions.indices {
            while transitions[j] - transitions[i] > 1.0 { i += 1 }
            // 섬광 1회 = 반대 방향 전환 2번. 3회 초과 = 전환 7번 이상.
            if j - i + 1 >= 7, transitions[i] > flaggedUntil {
                issues.append(BroadcastQCIssue(.error, .flash, start: transitions[i], end: transitions[j],
                    "1초 안에 섬광이 3번 넘게 반복됩니다 (광과민성 발작 위험)"))
                flaggedUntil = transitions[j]
            }
        }
        return issues
    }

    // MARK: - 편집·자막 QC (프로젝트)

    /// 타임라인과 자막을 방송 규칙으로 검사합니다(파일 인코딩 전에도 쓸 수 있습니다).
    public static func reviewProject(_ project: VideoEditProject, rate: BroadcastFrameRate) -> [BroadcastQCIssue] {
        var issues: [BroadcastQCIssue] = []
        let frame = rate.seconds(ofFrame: 1)
        var t = 0.0
        for clip in project.clips {
            let d = clip.effectiveDuration
            if d < frame * 3 - 1e-6 {
                issues.append(BroadcastQCIssue(.error, .flashFrame, start: t, end: t + d,
                    "\(rate.frame(at: d))프레임짜리 클립 — 플래시 프레임으로 보입니다"))
            }
            t += d
        }
        for overlay in project.overlayClips where overlay.duration < frame * 3 - 1e-6 {
            issues.append(BroadcastQCIssue(.error, .flashFrame, start: overlay.timelineStart, end: overlay.timelineStart + overlay.duration,
                "아주 짧은 오버레이 — 플래시 프레임으로 보입니다"))
        }
        // B-Roll(전체 덮기) 길이와 반복.
        let cutaways = project.overlayClips.filter { $0.layout == .fullCutaway && $0.videoHidden != true }.sorted { $0.timelineStart < $1.timelineStart }
        for c in cutaways where c.duration < 1.5 && c.duration >= frame * 3 {
            issues.append(BroadcastQCIssue(.warning, .bRoll, start: c.timelineStart, end: c.timelineEnd,
                String(format: "B-Roll이 %.1f초로 짧아 무엇인지 알아보기 어렵습니다 (2초 이상 권장)", c.duration)))
        }
        for c in cutaways where c.duration > 8 {
            issues.append(BroadcastQCIssue(.info, .bRoll, start: c.timelineStart, end: c.timelineEnd,
                String(format: "B-Roll이 %.0f초 이어져 말하는 사람이 오래 안 보입니다", c.duration)))
        }
        for (a, b) in zip(cutaways, cutaways.dropFirst())
        where a.sourcePath == b.sourcePath && b.timelineStart - a.timelineEnd < 20
            && a.sourceStart < b.sourceEnd && b.sourceStart < a.sourceEnd {
            issues.append(BroadcastQCIssue(.warning, .bRoll, start: b.timelineStart, end: b.timelineEnd,
                "같은 B-Roll 장면이 \(Int(b.timelineStart - a.timelineEnd))초 만에 다시 나옵니다"))
        }
        for track in project.subtitleTracks where track.isVisible && !track.cues.isEmpty {
            issues += BroadcastCaptionRules.review(track, rate: rate)
        }
        return issues
    }
}
