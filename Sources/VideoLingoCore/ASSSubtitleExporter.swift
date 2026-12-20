import Foundation

/// 편집 모드의 자막 트랙을 SRT, WebVTT, ASS(Advanced SubStation Alpha) 형식으로 내보냅니다.
public enum ASSSubtitleExporter {
    /// 표시 중인 모든 트랙을 병합해 표준 SRT 문자열을 생성합니다.
    public static func srt(tracks: [EditableSubtitleTrack]) -> String {
        let merged = visibleSortedCues(from: tracks)
        guard !merged.isEmpty else { return "" }
        return merged.enumerated().map { idx, cue in
            "\(idx + 1)\n\(srtTimestamp(cue.startTime, separator: ",")) --> \(srtTimestamp(cue.endTime, separator: ","))\n\(cue.text)"
        }.joined(separator: "\n\n") + "\n"
    }

    /// 표시 중인 모든 트랙을 병합해 WebVTT 문자열을 생성합니다.
    public static func webVTT(tracks: [EditableSubtitleTrack]) -> String {
        let merged = visibleSortedCues(from: tracks)
        guard !merged.isEmpty else { return "WEBVTT\n\n" }
        let body = merged.enumerated().map { idx, cue in
            "\(idx + 1)\n\(srtTimestamp(cue.startTime, separator: ".")) --> \(srtTimestamp(cue.endTime, separator: "."))\n\(cue.text)"
        }.joined(separator: "\n\n")
        return "WEBVTT\n\n\(body)\n"
    }

    /// 트랙별 스타일(폰트·크기·색상·배경·위치)을 유지한 ASS 스크립트를 생성합니다.
    public static func ass(
        tracks: [EditableSubtitleTrack],
        playResX: Int = 1920,
        playResY: Int = 1080
    ) -> String {
        let visibleTracks = tracks.filter { $0.isVisible && !$0.cues.isEmpty }
        let safeW = max(320, playResX)
        let safeH = max(240, playResY)
        let fontScale = Double(safeH) / 540.0

        var lines: [String] = [
            "[Script Info]",
            "ScriptType: v4.00+",
            "PlayResX: \(safeW)",
            "PlayResY: \(safeH)",
            "WrapStyle: 0",
            "ScaledBorderAndShadow: yes",
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding"
        ]

        var styleNamesByTrackID: [UUID: String] = [:]
        for (index, track) in visibleTracks.enumerated() {
            let styleName = "Track\(index + 1)"
            styleNamesByTrackID[track.id] = styleName
            let st = track.style
            let scaledFontSize = Int((st.fontSize * fontScale).rounded())
            let primary = assColor(hex: st.textColorHex, alpha: 1.0)
            let secondary = assColor(hex: st.accentColorHex, alpha: 1.0)
            let outlineHex = st.visualEffect == .neonGlow ? st.accentColorHex : st.outlineColorHex
            let outline = assColor(hex: outlineHex, alpha: 1.0)
            let back = assColor(hex: st.backgroundColorHex, alpha: st.backgroundOpacity)
            let bold = st.isBold ? -1 : 0
            let italic = st.isItalic ? -1 : 0
            let useOpaqueBox = st.backgroundOpacity > 0.05 && st.visualEffect != .youtubeOutline && st.visualEffect != .cinemaLetterbox && st.visualEffect != .neonGlow
            let borderStyle = useOpaqueBox ? 3 : 1
            let outlineWidth = String(format: "%.1f", useOpaqueBox ? max(4.0, st.outlineWidth * 3.0) : max(0.5, st.outlineWidth * 1.4))
            let shadowVal = String(format: "%.1f", st.shadowIntensity * 3.0)
            let spacingVal = String(format: "%.1f", st.letterSpacing * fontScale * 0.6)
            let marginV = max(12, Int((Double(safeH) * (1.0 - st.positionY)).rounded()))
            lines.append("Style: \(styleName),\(st.fontName),\(scaledFontSize),\(primary),\(secondary),\(outline),\(back),\(bold),\(italic),0,0,100,100,\(spacingVal),0,\(borderStyle),\(outlineWidth),\(shadowVal),2,48,48,\(marginV),1")
        }

        lines.append("")
        lines.append("[Events]")
        lines.append("Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text")

        struct EventRow {
            let layer: Int
            let trackOrder: Int
            let start: TimeInterval
            let end: TimeInterval
            let styleName: String
            let speaker: String
            let text: String
            let zone: SubtitleZone?
        }
        var events: [EventRow] = []
        for (layerIndex, track) in visibleTracks.enumerated() {
            let styleName = styleNamesByTrackID[track.id] ?? "Track1"
            let st = track.style
            for cue in track.cues {
                let escaped = escapeASSText(cue.text)
                guard !escaped.isEmpty else { continue }
                let styledText = formatEffectText(
                    escapedText: escaped,
                    cue: cue,
                    style: st,
                    playResX: safeW,
                    playResY: safeH
                )
                // 모든 대사 자막을 같은 레이어에 두어야 libass가 동시에 뜨는 자막(번역 + 원문)을 서로 비켜 쌓습니다.
                events.append(EventRow(
                    layer: 0,
                    trackOrder: layerIndex,
                    start: cue.startTime,
                    end: cue.endTime,
                    styleName: styleName,
                    speaker: (cue.speaker ?? "").replacingOccurrences(of: ",", with: " "),
                    text: styledText,
                    zone: cue.zone
                ))
            }
        }
        events.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.trackOrder < rhs.trackOrder
        }

        for ev in events {
            // 2분할 자막은 해당 쪽 절반 안에서 가운데 정렬합니다.
            let half = safeW / 2 + 48
            let (marginL, marginR) = switch ev.zone {
            case .left: (48, half)
            case .right: (half, 48)
            case nil: (0, 0)
            }
            lines.append("Dialogue: \(ev.layer),\(assTimestamp(ev.start)),\(assTimestamp(ev.end)),\(ev.styleName),\(ev.speaker),\(marginL),\(marginR),0,,\(ev.text)")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// "#RRGGBB" + alpha(0~1, 1=불투명)을 ASS `&HAABBGGRR` 형식으로 변환합니다.
    /// ASS에서 AA는 00=불투명, FF=투명입니다.
    public static func assColor(hex: String, alpha: Double) -> String {
        let rgb = SubtitleRenderStyle.parseHexRGB(hex)
        let clampedAlpha = min(1, max(0, alpha.isFinite ? alpha : 1))
        let assAlpha = UInt8(((1.0 - clampedAlpha) * 255.0).rounded())
        return String(format: "&H%02X%02X%02X%02X", assAlpha, rgb.b, rgb.g, rgb.r)
    }

    public static func assTimestamp(_ value: TimeInterval) -> String {
        let centiseconds = max(0, Int((value * 100.0).rounded()))
        let hours = centiseconds / 360_000
        let minutes = (centiseconds / 6_000) % 60
        let seconds = (centiseconds / 100) % 60
        let cs = centiseconds % 100
        return String(format: "%d:%02d:%02d.%02d", hours, minutes, seconds, cs)
    }

    public static func escapeASSText(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "{", with: "\\{")
            .replacingOccurrences(of: "}", with: "\\}")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\\N")
    }

    /// 숏폼 다이내믹 자막용 키워드 강조 ASS 오버라이드 태그를 적용합니다.
    public static func applyKeywordHighlights(
        to escapedText: String,
        keywords: [String],
        accentHex: String = "#FFD60A"
    ) -> String {
        let cleanedKeywords = keywords
            .map { escapeASSText($0) }
            .filter { $0.count >= 2 }
            .sorted { $0.count > $1.count }
        guard !cleanedKeywords.isEmpty else { return escapedText }

        let rgb = SubtitleRenderStyle.parseHexRGB(accentHex)
        let colorTag = String(format: "&H00%02X%02X%02X&", rgb.b, rgb.g, rgb.r)
        var result = escapedText
        var applied = Set<String>()

        for kw in cleanedKeywords {
            let key = kw.lowercased()
            guard applied.insert(key).inserted else { continue }
            guard let range = result.range(of: kw, options: [.caseInsensitive]) else { continue }
            let matched = String(result[range])
            let replacement = "{\\b1\\c\(colorTag)\\fscx108\\fscy108}\(matched){\\r}"
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }

    /// 자막 애니메이션(페이드·팝·슬라이드·타자기·노래방) 및 비주얼 효과(네온 블러 등)의 ASS 오버라이드 태그를 조립합니다.
    public static func formatEffectText(
        escapedText: String,
        cue: EditableSubtitleCue,
        style: SubtitleRenderStyle,
        playResX: Int,
        playResY: Int
    ) -> String {
        var tags: [String] = []
        let durMs = max(100, Int((cue.duration * 1000).rounded()))
        let animMs = min(durMs / 2, max(80, Int((style.animationDuration * 1000).rounded())))

        if style.visualEffect == .neonGlow {
            tags.append("\\blur4")
        }

        switch style.animation {
        case .none:
            break
        case .fade:
            tags.append("\\fad(\(animMs),\(Int(Double(animMs) * 0.75)))")
        case .pop:
            let peakMs = max(50, Int(Double(animMs) * 0.65))
            tags.append("\\fscx72\\fscy72\\t(0,\(peakMs),\\fscx108\\fscy108)\\t(\(peakMs),\(animMs),\\fscx100\\fscy100)\\fad(80,100)")
        case .slideUp:
            let cx = playResX / 2
            let endY = Int((Double(playResY) * style.positionY).rounded())
            let startY = min(playResY - 10, endY + Int(Double(playResY) * 0.045))
            tags.append("\\move(\(cx),\(startY),\(cx),\(endY),0,\(animMs))\\fad(\(animMs),120)")
        case .slideDown:
            let cx = playResX / 2
            let endY = Int((Double(playResY) * style.positionY).rounded())
            let startY = max(10, endY - Int(Double(playResY) * 0.045))
            tags.append("\\move(\(cx),\(startY),\(cx),\(endY),0,\(animMs))\\fad(\(animMs),120)")
        case .typewriter:
            let chars = Array(escapedText)
            if !chars.isEmpty {
                let totalCS = max(10, Int((cue.duration * 78.0).rounded()))
                let perCharCS = max(1, totalCS / chars.count)
                let prefix = tags.isEmpty ? "" : "{\(tags.joined())}"
                var out = prefix
                var idx = 0
                while idx < chars.count {
                    // \N 개행 시퀀스는 하나의 단위로 유지
                    if chars[idx] == "\\" && idx + 1 < chars.count && (chars[idx + 1] == "N" || chars[idx + 1] == "{" || chars[idx + 1] == "}" || chars[idx + 1] == "\\") {
                        out += String(chars[idx]) + String(chars[idx + 1])
                        idx += 2
                    } else {
                        out += "{\\k\(perCharCS)}\(chars[idx])"
                        idx += 1
                    }
                }
                return out
            }
        case .karaokeWord:
            let words = escapedText.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
            if !words.isEmpty {
                let totalCS = max(10, Int((cue.duration * 100.0).rounded()))
                let perWordCS = max(5, totalCS / words.count)
                let prefix = tags.isEmpty ? "" : "{\(tags.joined())}"
                let joined = words.map { "{\\kf\(perWordCS)}\($0)" }.joined(separator: " ")
                return prefix + joined
            }
        }

        let highlighted = applyKeywordHighlights(to: escapedText, keywords: cue.highlightedKeywords, accentHex: style.accentColorHex)
        guard !tags.isEmpty else { return highlighted }
        return "{\(tags.joined())}\(highlighted)"
    }

    private static func visibleSortedCues(from tracks: [EditableSubtitleTrack]) -> [EditableSubtitleCue] {
        tracks
            .filter(\.isVisible)
            .flatMap(\.cues)
            .filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
                return lhs.endTime < rhs.endTime
            }
    }

    private static func srtTimestamp(_ value: TimeInterval, separator: Character) -> String {
        let milliseconds = max(0, Int((value * 1_000).rounded()))
        let hours = milliseconds / 3_600_000
        let minutes = milliseconds / 60_000 % 60
        let seconds = milliseconds / 1_000 % 60
        let remainder = milliseconds % 1_000
        return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, seconds, String(separator), remainder)
    }
}
