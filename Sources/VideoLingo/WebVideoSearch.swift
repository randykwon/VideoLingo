import Foundation
import VideoLingoCore

/// yt-dlp로 유튜브에서 영상을 찾습니다. 로그인이나 키 없이 공개된 검색 결과만 봅니다.
@MainActor
enum WebVideoSearch {
    struct Problem: LocalizedError { let errorDescription: String? }

    struct Found {
        /// 조건에 맞는 영상입니다. 좋은 순서입니다.
        var matches: [WebVideoCandidate]
        /// 조건에는 맞지 않지만 보여 줄 만한 영상입니다.
        var others: [WebVideoCandidate]
        var channel: WebChannel?
    }

    static func find(_ request: WebVideoRequest, onStatus: (String) -> Void) async throws -> Found {
        var channel: WebChannel?
        var videos: [WebVideoCandidate] = []
        let words = (request.people + [request.topic].compactMap(\.self)).joined(separator: " ")
        if let name = request.channel {
            onStatus("유튜브에서 ‘\(name)’ 채널 찾는 중…")
            // sp는 검색 결과를 채널만으로 거르는 유튜브의 값입니다.
            channel = WebVideoFinder.channel(name, in: WebVideoFinder.channels(try await list("https://www.youtube.com/results?search_query=\(encoded(name))&sp=EgIQAg%3D%3D", 6)))
            if let channel {
                onStatus("‘\(channel.name)’ 채널에서 영상 찾는 중…")
                let base = "https://www.youtube.com/channel/\(channel.id)/"
                videos = WebVideoFinder.videos(try await list(words.isEmpty ? base + "videos" : base + "search?query=\(encoded(words))", 30), channel: channel)
            }
        }
        var matches = WebVideoFinder.matches(request, channel: channel, in: videos)
        if matches.isEmpty {
            onStatus("유튜브에서 영상 찾는 중…")
            let query = ([request.channel].compactMap(\.self) + [words]).filter { !$0.isEmpty }.joined(separator: " ")
            videos += WebVideoFinder.videos(try await list("ytsearch20:\(query)", 20))
            matches = WebVideoFinder.matches(request, channel: channel, in: videos)
        }
        if matches.isEmpty, !request.people.isEmpty {
            // 목록에는 설명이 앞부분만 있습니다. 출연자는 설명 뒤쪽에 적히기도 해서 앞의 몇 편은 전부 읽어 봅니다.
            onStatus("영상 설명에서 \(request.people.joined(separator: "·")) 찾는 중…")
            let near = videos.filter { $0.isPlayable && (channel == nil || $0.channelID == channel?.id) }.prefix(8)
            matches = WebVideoFinder.matches(request, channel: channel, in: try await details(near.map(\.id)))
        } else if [.latest, .oldest].contains(request.order), matches.count > 1, !words.isEmpty {
            // 검색 결과에는 올린 날짜가 없습니다.
            matches = WebVideoFinder.matches(request, channel: channel, in: try await details(matches.prefix(10).map(\.id)))
        }
        return Found(matches: matches, others: Array(videos.filter { $0.isPlayable && ($0.duration ?? 0) > 61 }.prefix(3)), channel: channel)
    }

    static func details(_ ids: [String]) async throws -> [WebVideoCandidate] {
        guard !ids.isEmpty else { return [] }
        // 한 편을 못 읽어도 나머지는 씁니다.
        let data = try await run(["--ignore-errors", "--skip-download", "--no-playlist", "-j", "--"] + ids.map { "https://www.youtube.com/watch?v=\($0)" }, toleratesFailure: true)
        return WebVideoFinder.videos(data)
    }

    private static func list(_ target: String, _ count: Int) async throws -> Data {
        try await run(["--flat-playlist", "--playlist-items", "1:\(count)", "-J", "--", target])
    }

    private static func encoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    /// 제목을 한국어로 받습니다. 그냥 물으면 자동 번역된 영어 제목이 와서 사람 이름을 찾지 못합니다.
    private static func run(_ arguments: [String], toleratesFailure: Bool = false) async throws -> Data {
        let manager = YouTubeDownloadManager.shared
        manager.refreshTools()
        guard let tool = manager.ytdlpPath else {
            throw Problem(errorDescription: "영상을 찾고 받는 도구(yt-dlp)가 없습니다. 터미널에서 `brew install yt-dlp ffmpeg`을 실행한 뒤 다시 요청해 주세요.")
        }
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = tool
        process.arguments = ["--no-warnings", "--no-color", "--socket-timeout", "20", "--extractor-args", "youtube:lang=ko"] + arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" + (env["PATH"].map { ":\($0)" } ?? "")
        process.environment = env
        process.standardOutput = out
        process.standardError = err
        try Task.checkCancellation()
        try process.run()
        let limit = Task { try await Task.sleep(for: .seconds(120)); process.terminate() }
        defer { limit.cancel() }
        let (data, problem) = await withTaskCancellationHandler {
            async let output = Task.detached { out.fileHandleForReading.readDataToEndOfFile() }.value
            async let errors = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
            let read = await (output, errors)
            await Task.detached { process.waitUntilExit() }.value
            return read
        } onCancel: { process.terminate() }
        try Task.checkCancellation()
        if process.terminationStatus != 0, !(toleratesFailure && !data.isEmpty) {
            let line = String(decoding: problem, as: UTF8.self).split(separator: "\n").last { $0.contains("ERROR") }.map(String.init)
            throw Problem(errorDescription: "유튜브에서 영상을 찾지 못했습니다. " + (line.map(StreamingMediaURL.failureMessage) ?? "인터넷 연결을 확인해 주세요."))
        }
        return data
    }
}
