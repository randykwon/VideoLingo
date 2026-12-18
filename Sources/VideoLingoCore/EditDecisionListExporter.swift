import Foundation

/// 편집 결과를 방송국 편집실(Final Cut Pro · DaVinci Resolve · Premiere Pro · Avid)에서 이어 작업할 수 있게
/// FCPXML 1.10과 CMX3600 EDL로 내보냅니다.
public enum EditDecisionListExporter {
    // MARK: - 공통

    struct Event {
        var clip: VideoClipSegment
        var recordStart: Int // 프레임
        var frames: Int
        var sourceStart: Int
        var leadFrames: Int
        var tailFrames: Int
    }

    static func events(_ project: VideoEditProject, rate: BroadcastFrameRate) -> [Event] {
        var out: [Event] = []
        var record = 0
        for clip in project.clips {
            let frames = max(1, rate.frame(at: clip.effectiveDuration))
            out.append(Event(
                clip: clip,
                recordStart: record,
                frames: frames,
                sourceStart: rate.frame(at: clip.sourceStart),
                leadFrames: rate.frame(at: clip.audioLeadIn),
                tailFrames: rate.frame(at: clip.audioTailOut)
            ))
            record += frames
        }
        return out
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - FCPXML

    /// FCPXML 1.10 문서. 컷·J/L컷(audioStart/audioDuration)·배속·점프컷 확대·분할/PiP 오버레이(연결 클립)를 담습니다.
    public static func fcpxml(project: VideoEditProject, rate: BroadcastFrameRate, width: Int = 1920, height: Int = 1080, startTimecode: TimeInterval = 3600) -> String {
        let fd = rate.denominator, fn = rate.numerator
        func t(_ frames: Int) -> String { frames == 0 ? "0s" : "\(frames * fd)/\(fn)s" }
        func tSec(_ seconds: TimeInterval) -> String { t(rate.frame(at: seconds)) }

        // 원본 파일마다 asset 하나.
        var assetIDs: [String: String] = [:]
        var assets: [String] = []
        var nextID = 2
        func assetID(path: String, name: String, duration: TimeInterval, isImage: Bool) -> String {
            if let id = assetIDs[path] { return id }
            let id = "r\(nextID)"
            nextID += 1
            assetIDs[path] = id
            let url = URL(fileURLWithPath: path).absoluteString
            let audio = isImage ? "" : " hasAudio=\"1\" audioSources=\"1\" audioChannels=\"2\" audioRate=\"48000\""
            assets.append("""
                    <asset id="\(id)" name="\(xmlEscape(name))" start="0s" duration="\(isImage ? "0s" : tSec(duration))" hasVideo="1" format="r1"\(audio)>
                        <media-rep kind="original-media" src="\(xmlEscape(url))"/>
                    </asset>
            """)
            return id
        }

        let evs = events(project, rate: rate)
        let total = evs.last.map { $0.recordStart + $0.frames } ?? 0
        let overlays = project.overlayClips.filter { $0.videoHidden != true }.sorted { $0.layerOrder < $1.layerOrder }
        let lanes = Dictionary(uniqueKeysWithValues: Array(Set(overlays.map(\.layerOrder))).sorted().enumerated().map { ($1, $0 + 1) })

        var spine: [String] = []
        for ev in evs {
            let clip = ev.clip
            let id = assetID(path: clip.sourcePath, name: clip.displayName, duration: clip.sourceDuration, isImage: false)
            var attrs = "ref=\"\(id)\" offset=\"\(t(ev.recordStart))\" name=\"\(xmlEscape(clip.displayName))\" start=\"\(t(ev.sourceStart))\" duration=\"\(t(ev.frames))\" tcFormat=\"\(rate.isDropFrame ? "DF" : "NDF")\""
            if ev.leadFrames > 0 || ev.tailFrames > 0 {
                attrs += " audioStart=\"\(t(ev.sourceStart - ev.leadFrames))\" audioDuration=\"\(t(ev.frames + ev.leadFrames + ev.tailFrames))\""
            }
            var children: [String] = []
            if abs(clip.playbackRate - 1) > 0.005 {
                children.append("""
                                <timeMap>
                                    <timept time="0s" value="\(t(ev.sourceStart))" interp="linear"/>
                                    <timept time="\(t(ev.frames))" value="\(tSec(clip.sourceEnd))" interp="linear"/>
                                </timeMap>
                """)
            }
            if let scale = clip.punchInScale {
                children.append("                <adjust-transform scale=\"\(String(format: "%.3f %.3f", scale, scale))\"/>")
            }
            if clip.isMuted || clip.volume < 0.99 || clip.volume > 1.01 {
                let db = clip.isMuted ? -96 : 20 * log10(max(0.0001, clip.volume))
                children.append("                <adjust-volume amount=\"\(String(format: "%.1f", db))dB\"/>")
            }
            // 이 클립 구간에서 시작하는 오버레이를 연결 클립으로 붙입니다.
            for overlay in overlays {
                let start = rate.frame(at: overlay.timelineStart)
                guard start >= ev.recordStart, start < ev.recordStart + ev.frames || (ev.recordStart + ev.frames == total && start == total) else { continue }
                let oid = assetID(path: overlay.sourcePath, name: overlay.displayName, duration: overlay.sourceDuration, isImage: overlay.isImage)
                let frame = MultiVideoEngine.normalizedFrame(for: overlay)
                let aspect = Double(width) / Double(height)
                let px = ((frame.x + frame.width / 2) - 0.5) * aspect * 100
                let py = (0.5 - (frame.y + frame.height / 2)) * 100
                let local = ev.sourceStart + (start - ev.recordStart)
                var o = "                <asset-clip ref=\"\(oid)\" lane=\"\(lanes[overlay.layerOrder] ?? 1)\" offset=\"\(t(local))\" name=\"\(xmlEscape(overlay.displayName))\" start=\"\(tSec(overlay.sourceStart))\" duration=\"\(tSec(overlay.duration))\">\n"
                o += "                    <adjust-transform position=\"\(String(format: "%.3f %.3f", px, py))\" scale=\"\(String(format: "%.4f %.4f", frame.width, frame.height))\"/>\n"
                if overlay.isMuted || overlay.isImage { o += "                    <adjust-volume amount=\"-96dB\"/>\n" }
                o += "                </asset-clip>"
                children.append(o)
            }
            if children.isEmpty {
                spine.append("                        <asset-clip \(attrs)/>")
            } else {
                spine.append("                        <asset-clip \(attrs)>\n" + children.map { "        " + $0 }.joined(separator: "\n") + "\n                        </asset-clip>")
            }
        }

        let formatName = "FFVideoFormat\(height)p\(rate.title.replacingOccurrences(of: ".", with: ""))"
        let title = xmlEscape(project.title.isEmpty ? "VAutoLang 편집" : project.title)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.10">
            <resources>
                <format id="r1" name="\(formatName)" frameDuration="\(rate.frameDurationString)" width="\(width)" height="\(height)" colorSpace="1-1-1 (Rec. 709)"/>
        \(assets.joined(separator: "\n"))
            </resources>
            <library>
                <event name="VAutoLang">
                    <project name="\(title)">
                        <sequence format="r1" duration="\(t(total))" tcStart="\(tSec(startTimecode))" tcFormat="\(rate.isDropFrame ? "DF" : "NDF")" audioLayout="stereo" audioRate="48k">
                            <spine>
        \(spine.joined(separator: "\n"))
                            </spine>
                        </sequence>
                    </project>
                </event>
            </library>
        </fcpxml>

        """
    }

    // MARK: - CMX3600 EDL

    /// CMX3600 EDL. 영상(V)과 오디오(AA) 이벤트를 따로 적어 J/L컷을 표현하고, 디졸브는 D 이벤트로 적습니다.
    /// EDL은 영상 트랙이 하나뿐이라 오버레이는 주석으로만 남깁니다.
    public static func cmx3600(project: VideoEditProject, rate: BroadcastFrameRate, startTimecode: TimeInterval = 3600) -> String {
        let start = rate.frame(at: startTimecode)
        func tc(_ frame: Int) -> String { SMPTETimecode.string(frame: frame, rate: rate) }
        func reel(_ clip: VideoClipSegment) -> String {
            let base = URL(fileURLWithPath: clip.sourcePath).deletingPathExtension().lastPathComponent
                .uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
            return String((base.isEmpty ? "AX" : base).prefix(8)).padding(toLength: 8, withPad: " ", startingAt: 0)
        }
        let title = project.title.isEmpty ? "VAUTOLANG EDIT" : project.title
        var lines = ["TITLE: \(title)", rate.isDropFrame ? "FCM: DROP FRAME" : "FCM: NON-DROP FRAME", ""]
        var number = 1
        func event(_ reelName: String, _ track: String, _ transition: String, _ srcIn: Int, _ srcOut: Int, _ recIn: Int, _ recOut: Int) {
            let n = String(format: "%03d", number)
            lines.append("\(n)  \(reelName) \(track.padding(toLength: 5, withPad: " ", startingAt: 0)) \(transition.padding(toLength: 8, withPad: " ", startingAt: 0)) \(tc(srcIn)) \(tc(srcOut)) \(tc(recIn)) \(tc(recOut))")
        }
        let evs = events(project, rate: rate)
        for (i, ev) in evs.enumerated() {
            let clip = ev.clip
            let recIn = start + ev.recordStart, recOut = recIn + ev.frames
            let srcOut = ev.sourceStart + Int((Double(ev.frames) * clip.playbackRate).rounded())
            if clip.transitionIn.isActive, i > 0 {
                let prev = evs[i - 1]
                let prevOut = prev.sourceStart + Int((Double(prev.frames) * prev.clip.playbackRate).rounded())
                let d = rate.frame(at: clip.transitionIn.duration)
                event(reel(prev.clip), "V", "C", prevOut, prevOut, recIn, recIn)
                event(reel(clip), "V", String(format: "D %03d", d), ev.sourceStart, srcOut, recIn, recOut)
            } else {
                event(reel(clip), "V", "C", ev.sourceStart, srcOut, recIn, recOut)
            }
            if abs(clip.playbackRate - 1) > 0.005 {
                lines.append("M2   \(reel(clip))       \(String(format: "%05.1f", clip.playbackRate * rate.fps)) \(tc(ev.sourceStart))")
            }
            lines.append("* FROM CLIP NAME: \(clip.displayName)")
            lines.append("* SOURCE FILE: \(clip.sourcePath)")
            if let scale = clip.punchInScale { lines.append(String(format: "* PUNCH-IN: %.0f%% (점프컷 확대)", scale * 100)) }
            number += 1
            if !clip.isMuted, clip.detachedAudioID == nil {
                event(reel(clip), "AA", "C", ev.sourceStart - ev.leadFrames, srcOut + ev.tailFrames, recIn - ev.leadFrames, recOut + ev.tailFrames)
                if ev.leadFrames > 0 { lines.append("* J-CUT: \(ev.leadFrames) FRAMES") }
                if ev.tailFrames > 0 { lines.append("* L-CUT: \(ev.tailFrames) FRAMES") }
                number += 1
            }
            lines.append("")
        }
        for overlay in project.overlayClips.sorted(by: { $0.timelineStart < $1.timelineStart }) where overlay.videoHidden != true {
            let recIn = start + rate.frame(at: overlay.timelineStart)
            lines.append("* OVERLAY \(overlay.layout.rawValue.uppercased()): \(overlay.displayName) \(tc(recIn)) - \(tc(recIn + rate.frame(at: overlay.duration)))")
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}
