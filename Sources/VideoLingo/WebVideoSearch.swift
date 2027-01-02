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
        if request.days != nil || request.order == .popular, let found = try await ranked(request, onStatus: onStatus) { return found }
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
                if words.isEmpty {
                    let tabs = try await uploads(channel, 30)
                    videos = tabs.flatMap(\.self)
                    if request.order == .latest {
                        // 목록에는 날짜가 없고 생방송은 따로 모여 있어, 목록마다 앞의 몇 편씩 날짜를 확인합니다.
                        let own = Set(WebVideoFinder.program(name, in: videos.filter { ($0.duration ?? 600) > 61 }).map(\.id))
                        onStatus("‘\(channel.name)’의 최신 영상을 확인하는 중…")
                        videos = try await details(tabs.flatMap { $0.filter { own.contains($0.id) }.prefix(4) }.map(\.id))
                    }
                } else { videos = WebVideoFinder.videos(try await list(base + "search?query=\(encoded(words))", 30), channel: channel) }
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

    /// 기간이나 조회수로 고릅니다. 목록에서 추린 뒤 앞의 몇 편은 정확한 날짜와 조회수를 확인합니다. 맞는 것이 없으면 nil입니다.
    private static func ranked(_ request: WebVideoRequest, onStatus: (String) -> Void) async throws -> Found? {
        var request = request, channel: WebChannel?
        let name = request.channel ?? request.topic?.split(separator: " ").first.map(String.init)
        if let name {
            onStatus("유튜브에서 ‘\(name)’ 채널 찾는 중…")
            let found = WebVideoFinder.channels(try await list("https://www.youtube.com/results?search_query=\(encoded(name))&sp=EgIQAg%3D%3D", 6))
            if request.channel != nil { channel = WebVideoFinder.channel(name, in: found) }
            else if let match = WebVideoFinder.named(name, in: found) {
                channel = match
                request.channel = name
                request.topic = request.topic.map { String($0.dropFirst(name.count)).trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
            }
        }
        let words = (request.people + [request.topic].compactMap(\.self)).joined(separator: " ")
        // 조회수와 날짜는 영어 목록에만 숫자로 들어 있습니다.
        let numbers = ["--extractor-args", "youtube:lang=en", "--extractor-args", "youtubetab:approximate_date"]
        var target = "ytsearch60:" + ([request.channel].compactMap(\.self) + [words]).filter { !$0.isEmpty }.joined(separator: " ")
        if let channel {
            let base = "https://www.youtube.com/channel/\(channel.id)/"
            target = words.isEmpty ? base + "videos" : base + "search?query=\(encoded(words))"
            if let topic = request.topic, request.people.isEmpty {
                onStatus("‘\(channel.name)’ 채널에서 ‘\(topic)’ 모음 찾는 중…")
                let lists = (try? await list(base + "playlists", 100)) ?? Data()
                try Task.checkCancellation()
                if let id = WebVideoFinder.playlist(topic, in: lists) { target = "https://www.youtube.com/playlist?list=\(id)" }
            }
        }
        onStatus(request.order == .popular ? "조회수가 높은 영상을 추리는 중…" : "기간에 맞는 영상을 추리는 중…")
        // 1년이 넘는 기간이나 전체에서 고를 때는 목록을 더 봅니다.
        let count = (request.days ?? 9999) > 200 ? 400 : 150
        var listed: [WebVideoCandidate]
        if let channel, words.isEmpty { listed = try await uploads(channel, count, options: numbers).flatMap(\.self) }
        else { listed = WebVideoFinder.videos(try await list(target, count, options: numbers), channel: channel) }
        let near = WebVideoFinder.shortlist(request, in: listed)
        guard !near.isEmpty else { return nil }
        onStatus("올린 날짜와 조회수를 확인하는 중…")
        var checked: [WebVideoCandidate] = [], start = 0
        // 어림한 날짜 때문에 앞의 몇 편이 모두 기간 밖이면 다음 몇 편을 봅니다.
        while start < min(near.count, 32) {
            checked += try await details(near[start..<min(start + 8, near.count)].map(\.id))
            start += 8
            var conditions = request
            if target.contains("playlist?list=") { conditions.topic = nil }
            let matches = WebVideoFinder.matches(conditions, channel: channel, in: checked)
            if !matches.isEmpty { return Found(matches: matches, others: [], channel: channel) }
        }
        return nil
    }

    /// 채널이 올린 영상과 지난 생방송입니다. 둘 중 하나만 있는 채널도 많습니다.
    private static func uploads(_ channel: WebChannel, _ count: Int, options: [String] = []) async throws -> [[WebVideoCandidate]] {
        let base = "https://www.youtube.com/channel/\(channel.id)/"
        async let videos = list(base + "videos", count, options: options)
        async let streams = list(base + "streams", count, options: options)
        var found: [[WebVideoCandidate]] = [], problem: Error?
        do { found.append(WebVideoFinder.videos(try await videos, channel: channel)) } catch { problem = error }
        do { found.append(WebVideoFinder.videos(try await streams, channel: channel)) } catch { problem = problem ?? error }
        try Task.checkCancellation()
        if found.allSatisfy(\.isEmpty), let problem { throw problem }
        return found
    }

    /// 유튜브에 있는 자막의 대사입니다. 사람이 단 것이 없으면 자동 자막을 읽습니다. 없으면 빈 목록입니다.
    static func captions(_ video: String, language: String) async -> [HighlightReel.Line] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "captions-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try? await run(["--skip-download", "--no-playlist", "--write-subs", "--write-auto-subs", "--sub-langs", "\(language),\(language)-orig", "--sub-format", "json3",
                            "-o", folder.appending(path: "%(id)s").path, "--", "https://www.youtube.com/watch?v=\(video)"], toleratesFailure: true)
        for name in ["\(video).\(language).json3", "\(video).\(language)-orig.json3"] {
            if let data = try? Data(contentsOf: folder.appending(path: name)) {
                let lines = HighlightReel.captions(data)
                if lines.count > 10 { return lines }
            }
        }
        return []
    }

    /// 영상이나 재생목록·채널의 주소, 또는 찾을 말로 영상을 찾습니다.
    static func browse(_ text: String, count: Int = 12) async throws -> [WebVideoCandidate] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = text.matches(of: /(?:v=|youtu\.be\/|shorts\/|live\/)([A-Za-z0-9_\-]{11})/).map { String($0.1) }
        if !ids.isEmpty { return try await details(ids) }
        if let url = URL(string: text), let host = url.host()?.lowercased(), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { throw Problem(errorDescription: "유튜브 주소만 쓸 수 있습니다.") }
            return WebVideoFinder.videos(try await list(text, count)).filter(\.isPlayable)
        }
        return WebVideoFinder.videos(try await list("ytsearch\(count):\(text)", count)).filter { $0.isPlayable && ($0.duration ?? 0) > 20 }
    }

    /// 사람을 살펴볼 720p 파일을 받습니다. 얼굴을 알아보기에 충분하고, 살펴본 뒤에는 지울 파일입니다.
    static func fetchForPeople(_ id: String, into folder: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try await run(["--no-playlist", "-f", "bv*[height<=720][vcodec^=avc1]+ba[ext=m4a]/b[height<=720][ext=mp4]/bv*[height<=720]+ba", "--merge-output-format", "mp4", "--retries", "5",
                           "-o", folder.appending(path: "%(id)s.%(ext)s").path, "--", "https://www.youtube.com/watch?v=\(id)"], toleratesFailure: true, seconds: 3600)
        let file = folder.appending(path: "\(id).mp4")
        guard FileManager.default.fileExists(atPath: file.path) else { throw Problem(errorDescription: "영상을 내려받지 못했습니다.") }
        return file
    }

    static func details(_ ids: [String]) async throws -> [WebVideoCandidate] {
        guard !ids.isEmpty else { return [] }
        // 한 편을 못 읽어도 나머지는 씁니다.
        let data = try await run(["--ignore-errors", "--skip-download", "--no-playlist", "-j", "--"] + ids.map { "https://www.youtube.com/watch?v=\($0)" }, toleratesFailure: true)
        return WebVideoFinder.videos(data)
    }

    private static func list(_ target: String, _ count: Int, options: [String] = []) async throws -> Data {
        try await run(options + ["--flat-playlist", "--playlist-items", "1:\(count)", "-J", "--", target])
    }

    private static func encoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    /// 제목을 한국어로 받습니다. 그냥 물으면 자동 번역된 영어 제목이 와서 사람 이름을 찾지 못합니다.
    private static func run(_ arguments: [String], toleratesFailure: Bool = false, seconds: Double = 120) async throws -> Data {
        let manager = YouTubeDownloadManager.shared
        manager.refreshTools()
        guard let tool = manager.ytdlpPath else {
            throw Problem(errorDescription: "영상을 찾고 받는 도구(yt-dlp)가 없습니다. 터미널에서 `brew install yt-dlp ffmpeg`을 실행한 뒤 다시 요청해 주세요.")
        }
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = tool
        process.arguments = ["--no-warnings", "--no-color", "--socket-timeout", "20"] + (arguments.contains("youtube:lang=en") ? [] : ["--extractor-args", "youtube:lang=ko"]) + arguments
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin" + (env["PATH"].map { ":\($0)" } ?? "")
        process.environment = env
        process.standardOutput = out
        process.standardError = err
        try Task.checkCancellation()
        try process.run()
        let limit = Task { try await Task.sleep(for: .seconds(seconds)); process.terminate() }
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
