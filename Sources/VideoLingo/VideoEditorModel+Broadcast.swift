import AppKit
import Foundation
import UniformTypeIdentifiers
import VideoLingoCore

extension VideoEditorModel {
    /// 방송 프레임레이트: 지정값이 없으면 원본에 가장 가까운 표준값입니다.
    var broadcastFrameRate: BroadcastFrameRate {
        project.exportOptions.broadcast.resolvedFrameRate(sourceFPS: previewNominalFPS)
    }

    /// 방송 편집 마감: 프레임 정렬, J/L컷, 오디오 크로스페이드, 점프컷 확대를 한 번에 적용합니다.
    func applyBroadcastFinishing() {
        guard !project.clips.isEmpty else {
            broadcastStatus = "타임라인에 클립이 없습니다."
            return
        }
        let result = BroadcastFinishing.apply(to: project, rate: broadcastFrameRate)
        guard result.project.clips != project.clips else {
            broadcastStatus = "편집 마감: \(result.summary)"
            return
        }
        mutateProject(rebuildComposition: true) { $0.clips = result.project.clips }
        broadcastStatus = "편집 마감 적용: \(result.summary) (⌘Z로 되돌리기)"
        statusMessage = broadcastStatus
    }

    /// 보이는 자막 트랙을 방송 자막 규칙(줄 길이·두 줄·표시 시간·간격·안전 영역)에 맞춥니다.
    func conformCaptionsForBroadcast() {
        let rate = broadcastFrameRate
        var changed = 0
        var tracks = project.subtitleTracks
        for i in tracks.indices where tracks[i].isVisible && tracks[i].name != BroadcastLowerThirds.trackName {
            let result = BroadcastCaptionRules.conform(tracks[i], rate: rate)
            changed += result.changed
            tracks[i] = result.track
        }
        guard changed > 0 else {
            broadcastStatus = "자막이 이미 방송 규칙에 맞습니다."
            return
        }
        mutateProject { $0.subtitleTracks = tracks }
        broadcastStatus = "방송 자막 규칙 적용: \(changed)곳을 고쳤습니다 (⌘Z로 되돌리기)."
        statusMessage = broadcastStatus
    }

    /// 자막의 화자 이름으로 인물 하단 자막(로어서드) 트랙을 만들거나 바꿉니다.
    func generateLowerThirds() {
        guard let track = BroadcastLowerThirds.generate(from: project.subtitleTracks, rate: broadcastFrameRate) else {
            broadcastStatus = "자막에 화자 이름이 없어 인물 자막을 만들 수 없습니다. 자막의 화자 칸에 '이름 | 직함'을 넣어 주세요."
            return
        }
        mutateProject { proj in
            proj.subtitleTracks.removeAll { $0.name == BroadcastLowerThirds.trackName }
            proj.subtitleTracks.append(track)
        }
        broadcastStatus = "인물 하단 자막 \(track.cues.count)개를 만들었습니다."
        statusMessage = broadcastStatus
    }

    /// 편집·자막 QC를 바로 하고, 마지막 납품 파일이 있으면 파일 QC도 함께 합니다.
    func runBroadcastQC(includeFile: Bool) {
        guard !isRunningBroadcastQC else { return }
        let rate = broadcastFrameRate
        let options = project.exportOptions.broadcast
        let snapshot = project
        let file = includeFile ? lastExportedURL : nil
        isRunningBroadcastQC = true
        broadcastStatus = file == nil ? "편집·자막 QC 중…" : "납품 파일 QC 중 (\(file!.lastPathComponent))…"
        Task { [weak self] in
            var report: BroadcastQCReport
            do {
                if let file {
                    report = try await BroadcastMasterService.qc(file: file, project: snapshot, options: options, rate: rate)
                } else {
                    report = BroadcastQCReport(spec: options.spec, duration: snapshot.totalDuration,
                                               issues: BroadcastQC.reviewProject(snapshot, rate: rate))
                }
            } catch {
                report = BroadcastQCReport(spec: options.spec, issues: [BroadcastQCIssue(.error, .format, error.localizedDescription)])
            }
            guard let self else { return }
            self.isRunningBroadcastQC = false
            self.broadcastQCReport = report
            self.broadcastQCReportURL = nil
            self.showsBroadcastQC = true
            self.broadcastStatus = report.summary
        }
    }

    /// FCPXML·EDL로 편집 목록을 저장합니다(방송국 편집실에서 원본으로 이어 작업).
    func exportEditDecisionLists() {
        guard !project.clips.isEmpty else { return }
        let panel = NSSavePanel()
        panel.title = "FCPXML·EDL 내보내기"
        let baseName = project.title.isEmpty ? "edit" : project.title
        panel.nameFieldStringValue = "\(baseName).fcpxml"
        panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
        panel.message = "같은 이름의 .edl(CMX3600)과 .srt도 함께 저장합니다."
        if let dir = primarySourceURL?.deletingLastPathComponent() { panel.directoryURL = dir }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options = project.exportOptions.broadcast
        let rate = broadcastFrameRate
        let base = url.deletingPathExtension()
        do {
            try EditDecisionListExporter.fcpxml(project: project, rate: rate, width: options.width, height: options.height, startTimecode: options.startTimecode)
                .write(to: base.appendingPathExtension("fcpxml"), atomically: true, encoding: .utf8)
            try EditDecisionListExporter.cmx3600(project: project, rate: rate, startTimecode: options.startTimecode)
                .write(to: base.appendingPathExtension("edl"), atomically: true, encoding: .utf8)
            if project.subtitleTracks.contains(where: { $0.isVisible && !$0.cues.isEmpty }) {
                try ASSSubtitleExporter.srt(tracks: project.subtitleTracks)
                    .write(to: base.appendingPathExtension("srt"), atomically: true, encoding: .utf8)
            }
            broadcastStatus = "\(base.lastPathComponent).fcpxml · .edl 저장 (\(rate.title)fps\(rate.isDropFrame ? " DF" : ""))"
            statusMessage = broadcastStatus
        } catch {
            errorMessage = "편집 목록 저장 실패: \(error.localizedDescription)"
        }
    }

    func saveBroadcastQCReport() {
        guard let report = broadcastQCReport else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(project.title.isEmpty ? "edit" : project.title).qc.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options = project.exportOptions.broadcast
        try? report.text(title: lastExportedURL?.lastPathComponent ?? project.title, rate: broadcastFrameRate, startTimecode: options.startTimecode)
            .write(to: url, atomically: true, encoding: .utf8)
    }
}
