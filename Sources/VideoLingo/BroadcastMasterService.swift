import Foundation
import VideoLingoCore

/// 편집본을 방송 납품 마스터로 만듭니다: 2패스 음량 맞춤 → 규격 인코딩 → 파일 QC → 보고서·편집 목록 저장.
enum BroadcastMasterService {
    struct Output: Sendable {
        var masterURL: URL
        var report: BroadcastQCReport
        var reportURL: URL?
        var sideFiles: [URL]
    }

    /// ffmpeg·ffprobe를 실행하고 표준 출력과 오류 출력을 돌려줍니다. 작업이 취소되면 프로세스를 끝냅니다.
    static func run(_ executable: URL, _ arguments: [String]) async throws -> (status: Int32, stdout: String, stderr: String) {
        let dir = FileManager.default.temporaryDirectory
        let errURL = dir.appending(path: "vl-bc-\(UUID().uuidString).log")
        let outURL = dir.appending(path: "vl-bc-\(UUID().uuidString).out")
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: errURL)
            try? FileManager.default.removeItem(at: outURL)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let errHandle = try FileHandle(forWritingTo: errURL)
        let outHandle = try FileHandle(forWritingTo: outURL)
        process.standardError = errHandle
        process.standardOutput = outHandle
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        try? errHandle.close()
        try? outHandle.close()
        try Task.checkCancellation()
        let err = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
        let out = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
        return (status, out, err)
    }

    static func probe(_ ffprobe: URL, _ url: URL) async -> (fps: Double, hasAudio: Bool, duration: Double) {
        let video = try? await run(ffprobe, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=r_frame_rate", "-of", "csv=p=0", url.path])
        let audio = try? await run(ffprobe, ["-v", "error", "-select_streams", "a", "-show_entries", "stream=index", "-of", "csv=p=0", url.path])
        let length = try? await run(ffprobe, ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", url.path])
        var fps = 0.0
        if let rate = video?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/"), rate.count == 2,
           let n = Double(rate[0]), let d = Double(rate[1]), d > 0 {
            fps = n / d
        }
        let hasAudio = !(audio?.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let duration = Double(length?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        return (fps, hasAudio, duration)
    }

    /// 납품 파일을 QC합니다(파일 분석 + 편집·자막 규칙).
    static func qc(file: URL, project: VideoEditProject?, options: BroadcastDeliveryOptions, rate: BroadcastFrameRate) async throws -> BroadcastQCReport {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg"),
              let ffprobe = FFmpegToolLocator.executable(named: "ffprobe") else {
            throw VideoLingoError.modelUnavailable("QC에는 FFmpeg가 필요합니다 (`brew install ffmpeg`).")
        }
        let info = await probe(ffprobe, file)
        let analysis = try await run(ffmpeg, BroadcastQC.analysisArguments(input: file.path, hasAudio: info.hasAudio))
        guard analysis.status == 0 else {
            throw VideoLingoError.modelUnavailable("QC 분석 실패: \(analysis.stderr.suffix(400))")
        }
        var report = BroadcastQC.parse(log: analysis.stderr, duration: info.duration, spec: options.spec, hasAudio: info.hasAudio)
        if abs(info.fps - rate.fps) > 0.01 {
            report.issues.append(BroadcastQCIssue(.error, .format, String(format: "프레임레이트 %.3f — 규격 %@", info.fps, rate.title)))
        }
        if let project {
            report.issues += BroadcastQC.reviewProject(project, rate: rate)
        }
        return report
    }

    static func master(
        input: URL,
        output: URL,
        project: VideoEditProject,
        options: BroadcastDeliveryOptions,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> Output {
        guard let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg"),
              let ffprobe = FFmpegToolLocator.executable(named: "ffprobe") else {
            throw VideoLingoError.modelUnavailable("방송 납품 마스터에는 FFmpeg가 필요합니다 (`brew install ffmpeg`).")
        }
        let info = await probe(ffprobe, input)
        let rate = options.resolvedFrameRate(sourceFPS: info.fps)

        var measured: LoudnormMeasurement?
        if info.hasAudio {
            progress(0.05, "음량 측정 중 (\(options.spec.title))…")
            let pass1 = try await run(ffmpeg, ["-hide_banner", "-nostats", "-i", input.path, "-vn",
                                               "-af", BroadcastMasterCommand.measureFilter(spec: options.spec), "-f", "null", "-"])
            measured = LoudnormMeasurement.parse(pass1.stderr)
        }

        progress(0.2, "\(options.format.title) · \(rate.title)fps 마스터 인코딩 중…")
        let staged = SafeFile.staging(for: output)
        defer { try? FileManager.default.removeItem(at: staged) }
        let encode = try await run(ffmpeg, BroadcastMasterCommand.arguments(
            input: input.path, output: staged.path, options: options, rate: rate, measured: measured, hasAudio: info.hasAudio
        ))
        guard encode.status == 0, FileManager.default.fileExists(atPath: staged.path) else {
            throw VideoLingoError.modelUnavailable("마스터 인코딩 실패: \(encode.stderr.suffix(600))")
        }
        try Task.checkCancellation()
        try SafeFile.commit(staged, to: output)

        var sideFiles: [URL] = []
        let base = output.deletingPathExtension()
        let finished = project
        if !finished.subtitleTracks.filter({ $0.isVisible && !$0.cues.isEmpty }).isEmpty {
            let srt = base.appendingPathExtension("srt")
            try? ASSSubtitleExporter.srt(tracks: finished.subtitleTracks).write(to: srt, atomically: true, encoding: .utf8)
            sideFiles.append(srt)
        }
        if options.writeEditDecisionLists {
            let fcpxml = base.appendingPathExtension("fcpxml")
            let edl = base.appendingPathExtension("edl")
            try? EditDecisionListExporter.fcpxml(project: finished, rate: rate, width: options.width, height: options.height, startTimecode: options.startTimecode)
                .write(to: fcpxml, atomically: true, encoding: .utf8)
            try? EditDecisionListExporter.cmx3600(project: finished, rate: rate, startTimecode: options.startTimecode)
                .write(to: edl, atomically: true, encoding: .utf8)
            sideFiles += [fcpxml, edl]
        }

        var report = BroadcastQCReport(spec: options.spec)
        var reportURL: URL?
        if options.writeQCReport {
            progress(0.8, "납품 파일 QC 검사 중 (음량·블랙·정지·무음·색 범위·섬광)…")
            report = try await qc(file: output, project: finished, options: options, rate: rate)
            let url = URL(fileURLWithPath: base.path + ".qc.txt")
            try? report.text(title: output.lastPathComponent, rate: rate, startTimecode: options.startTimecode)
                .write(to: url, atomically: true, encoding: .utf8)
            reportURL = url
        }
        progress(1, options.writeQCReport ? report.summary : "방송 마스터 완료")
        return Output(masterURL: output, report: report, reportURL: reportURL, sideFiles: sideFiles)
    }
}
