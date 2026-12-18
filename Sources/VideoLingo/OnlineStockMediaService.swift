import Foundation
import VideoLingoCore

/// 내장 프로 효과음(FFmpeg 신디사이저 즉시 생성) 및 온라인 스톡 영상(Pexels API) 검색·다운로드 서비스입니다.
enum OnlineStockMediaService {

    static let builtInSFXCatalog: [StockMediaItem] = [
        StockMediaItem(
            id: "sfx-whoosh",
            kind: .soundEffect,
            title: "시네마 우쉬 (Whoosh)",
            category: "전환",
            duration: 0.7,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "anoisesrc=color=pink:duration=0.7,bandpass=f=900:width_type=q:w=1.2,afade=t=in:d=0.22,afade=t=out:st=0.35:d=0.35,volume=1.6"
        ),
        StockMediaItem(
            id: "sfx-pop",
            kind: .soundEffect,
            title: "팝 버블 (Pop)",
            category: "자막·UI",
            duration: 0.22,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "sine=frequency=520:duration=0.22,asetrate=48000*1.4,aresample=48000,afade=t=out:st=0.04:d=0.16,volume=0.9"
        ),
        StockMediaItem(
            id: "sfx-ding",
            kind: .soundEffect,
            title: "맑은 딩동 (Ding)",
            category: "강조",
            duration: 0.9,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "sine=frequency=1046.5:duration=0.9,afade=t=out:st=0.05:d=0.85,volume=0.8"
        ),
        StockMediaItem(
            id: "sfx-boom",
            kind: .soundEffect,
            title: "임팩트 붐 (Cinema Boom)",
            category: "임팩트",
            duration: 1.4,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "sine=frequency=62:duration=1.4,afade=t=in:d=0.02,afade=t=out:st=0.15:d=1.25,volume=1.8"
        ),
        StockMediaItem(
            id: "sfx-shutter",
            kind: .soundEffect,
            title: "카메라 셔터 (Shutter)",
            category: "프리즈·캡처",
            duration: 0.18,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "anoisesrc=color=white:duration=0.18,highpass=f=1800,afade=t=out:st=0.02:d=0.14,volume=1.3"
        ),
        StockMediaItem(
            id: "sfx-glitch",
            kind: .soundEffect,
            title: "디지털 글리치 (Glitch)",
            category: "전환",
            duration: 0.35,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "anoisesrc=color=white:duration=0.35,bandpass=f=2600:w=800,tremolo=f=32:d=0.9,afade=t=out:st=0.18:d=0.17,volume=1.2"
        ),
        StockMediaItem(
            id: "sfx-beep",
            kind: .soundEffect,
            title: "카운트다운 비프 (Beep)",
            category: "예능",
            duration: 0.25,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "sine=frequency=880:duration=0.25,afade=t=out:st=0.15:d=0.10,volume=0.75"
        ),
        StockMediaItem(
            id: "sfx-riser",
            kind: .soundEffect,
            title: "서스펜스 라이저 (Riser)",
            category: "긴장감",
            duration: 2.0,
            provider: "내장 프로 SFX",
            synthesizedSFXFilter: "anoisesrc=color=pink:duration=2.0,lowpass=f=1800,afade=t=in:d=1.85,afade=t=out:st=1.9:d=0.1,volume=1.4"
        )
    ]

    /// 내장 프로 효과음을 48kHz 스테레오 WAV 파일로 로컬 캐시 폴더에 즉시 생성합니다.
    static func materializeSFX(_ item: StockMediaItem) async throws -> URL {
        guard let filter = item.synthesizedSFXFilter,
              let ffmpeg = FFmpegToolLocator.executable(named: "ffmpeg") else {
            throw VideoLingoError.modelUnavailable("FFmpeg가 없어 효과음을 생성할 수 없습니다.")
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = support.appending(path: "VideoLingo/StockSFX", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outURL = dir.appending(path: "\(item.id).wav")
        if FileManager.default.fileExists(atPath: outURL.path) {
            return outURL
        }

        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = ffmpeg
            proc.arguments = [
                "-y", "-v", "error",
                "-f", "lavfi", "-i", filter,
                "-ar", "48000", "-ac", "2",
                "-t", String(format: "%.2f", item.duration),
                outURL.path
            ]
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else {
                throw VideoLingoError.modelUnavailable("효과음 생성에 실패했습니다.")
            }
        }.value

        return outURL
    }

    /// Pexels 무료 Video API로 온라인 스톡 영상을 검색합니다 (API 키 필요).
    static func searchPexelsVideos(query: String, apiKey: String, perPage: Int = 12) async throws -> [StockMediaItem] {
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanKey.isEmpty else {
            throw VideoLingoError.modelUnavailable("온라인 스톡 영상 검색을 위해 무료 Pexels API 키를 입력해 주세요.")
        }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        guard let url = URL(string: "https://api.pexels.com/videos/search?query=\(encoded)&per_page=\(perPage)") else {
            throw VideoLingoError.invalidPayload
        }
        var req = URLRequest(url: url)
        req.setValue(cleanKey, forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 20

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw VideoLingoError.modelUnavailable("Pexels API 응답 오류입니다. API 키를 확인해 주세요.")
        }

        struct PexelsResp: Decodable {
            struct Video: Decodable {
                struct File: Decodable {
                    let link: String
                    let width: Int?
                    let quality: String?
                }
                let id: Int
                let duration: Double
                let url: String
                let image: String
                let video_files: [File]
            }
            let videos: [Video]
        }

        let decoded = try JSONDecoder().decode(PexelsResp.self, from: data)
        return decoded.videos.compactMap { v -> StockMediaItem? in
            let bestFile = v.video_files.first(where: { ($0.width ?? 0) >= 1280 && ($0.width ?? 0) <= 1920 })
                ?? v.video_files.first
            guard let link = bestFile?.link, let dlURL = URL(string: link) else { return nil }
            let slug = URL(string: v.url)?.lastPathComponent.replacingOccurrences(of: "-", with: " ") ?? "Stock #\(v.id)"
            return StockMediaItem(
                id: "pexels-\(v.id)",
                kind: .stockVideo,
                title: slug.capitalized,
                category: query,
                duration: v.duration,
                provider: "Pexels",
                previewURL: URL(string: v.image),
                downloadURL: dlURL
            )
        }
    }

    /// 온라인 스톡 영상을 로컬 `StockVideos` 폴더로 다운로드합니다.
    static func downloadStockVideo(_ item: StockMediaItem) async throws -> URL {
        guard let dlURL = item.downloadURL else { throw VideoLingoError.invalidPayload }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = support.appending(path: "VideoLingo/StockVideos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outURL = dir.appending(path: "\(item.id).mp4")
        if FileManager.default.fileExists(atPath: outURL.path) {
            return outURL
        }
        let (temp, resp) = try await URLSession.shared.download(from: dlURL)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw VideoLingoError.modelUnavailable("스톡 영상 다운로드에 실패했습니다.")
        }
        try FileManager.default.moveItem(at: temp, to: outURL)
        return outURL
    }
}
