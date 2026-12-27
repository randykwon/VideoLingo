import SwiftUI
import VideoLingoCore
@testable import VAutoLang

/// 얼굴 뱅크: 영상 스캔 → 자동 저장 → 이름 붙이기 → 다른 영상에서 알아보기 → 다시 켜도 남기.
/// SFACE(SFace.mlmodelc)와 PHOTOS(같은 사람의 사진들을 ','로, 사람끼리는 ';'로 나눔: 두 사람, 각 7장 이상)가 있어야 합니다.
/// 스캔이 한 사람으로 묶을 만큼 또렷하고 비슷한 정면 사진을 주세요. 사진이 서로 너무 다르면 스캔 단계에서 여러 명으로 나뉩니다.
@main struct FaceBankCheck {
    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let model = env["SFACE"], let list = env["PHOTOS"] else { print("SKIP FaceBank: SFACE와 PHOTOS가 없습니다."); return }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        func check(_ value: Bool, _ text: String) {
            print(value ? "ok  " : "FAIL", text)
            if !value { exit(1) }
        }
        let people = list.split(separator: ";").map { $0.split(separator: ",").map { URL(filePath: String($0)) } }
        let support = URL.applicationSupportDirectory.appending(path: "VideoLingo")
        check(support.path.contains("bank-home"), "임시 홈")
        try FileManager.default.createDirectory(at: support.appending(path: "FaceModels"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: model), to: support.appending(path: "FaceModels/SFace.mlmodelc"))
        let folder = URL.temporaryDirectory.appending(path: "FaceBank-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        func video(_ name: String, _ photos: [URL]) throws -> String {
            let out = folder.appending(path: name).path
            var args = ["-v", "error", "-y"]
            for p in photos { args += ["-loop", "1", "-t", "2", "-r", "10", "-i", p.path] }
            let fit = photos.indices.map { "[\($0):v]scale=640:640,setsar=1[v\($0)]" }
            args += ["-filter_complex", (fit + [photos.indices.map { "[v\($0)]" }.joined() + "concat=n=\(photos.count):v=1:a=0,format=yuv420p[o]"]).joined(separator: ";"),
                     "-map", "[o]", "-c:v", "libx264", "-preset", "ultrafast", out]
            let process = Process()
            process.executableURL = FFmpegToolLocator.executable(named: "ffmpeg")
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            check(process.terminationStatus == 0, "영상 만들기 \(name)")
            return out
        }
        let first = try video("first.mp4", Array(people[0][0..<3] + people[1][0..<3]))
        let second = try video("second.mp4", Array(people[1][3..<6] + people[0][3..<6]))

        let bank = FaceBankManager.shared
        check(bank.autoSaves && FaceModelManager.shared.hasInstalledCoreMLModel, "자동 저장이 켜져 있음")
        let app = AppModel(autoloadLastVideo: false)
        let editor = app.editor
        defer { editor.teardown() }
        func scan(_ path: String) async throws {
            editor.project = VideoEditProject(clips: [VideoClipSegment(sourcePath: path, sourceDuration: 12)])
            editor.recognizedPeople = []
            editor.scanPeopleInProject(faceOnly: true)
            for _ in 0..<1200 where editor.isScanningPeople { try await Task.sleep(for: .milliseconds(50)) }
            check(!editor.isScanningPeople && editor.personScanError == nil, "스캔 끝남 \(editor.personScanStatus)")
            print("     ", editor.recognizedPeople.map { "\($0.name) \($0.bankID?.uuidString.prefix(4) ?? "-") \($0.appearances.map(\.startTime))" }, "·", bank.status)
        }
        try await scan(first)
        check(bank.bank.people.count == 2 && bank.bank.people.allSatisfy { !$0.isNamed && $0.faces.count >= 2 && $0.videos == [first] }, "두 사람을 자동 저장")
        check(editor.recognizedPeople.allSatisfy { $0.bankID != nil }, "인물과 뱅크가 이어짐")
        await bank.waitForWrites()
        func photos() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: bank.folder.path).count { $0.hasSuffix(".jpg") } }
        let saved = bank.bank.people.reduce(0) { $0 + $1.faces.count }
        check(try photos() == saved && bank.bank.people.allSatisfy { bank.image($0.cover) != nil }, "얼굴마다 사진 한 장(\(saved))")

        // 먼저 나온 사람이 people[0]입니다.
        let start = { (p: RecognizedPerson) in p.appearances.map(\.startTime).min() ?? 99 }
        let one = editor.recognizedPeople.min { start($0) < start($1) }!
        editor.renamePerson(one.id, to: "첫째")
        for _ in 0..<40 where bank.bank[one.bankID!]?.isNamed != true { try await Task.sleep(for: .milliseconds(25)) }
        check(bank.bank[one.bankID!]?.name == "첫째", "인물 목록에서 붙인 이름이 뱅크에도 붙음")
        let two = bank.bank.people.first { $0.id != one.bankID }!.id
        bank.rename(two, to: "둘째")
        editor.applyBankName("둘째", was: "", bankID: two)
        check(Set(editor.recognizedPeople.map(\.name)) == ["첫째", "둘째"], "뱅크에서 붙인 이름이 인물 목록에도 붙음")

        try await scan(second)
        let order = editor.recognizedPeople.sorted { start($0) < start($1) }.map(\.name)
        check(order.first == "둘째" && order.last == "첫째", "다른 사진으로 만든 새 영상에서 알아봄 \(order)")
        check(bank.bank.people.count == 2 && bank.bank.people.allSatisfy { Set($0.videos) == [first, second] }, "새 사람을 만들지 않고 영상만 더함")

        let someone = editor.recognizedPeople[0]
        editor.renamePerson(someone.id, to: "딴사람")
        for _ in 0..<40 where editor.recognizedPeople[0].bankID != nil { try await Task.sleep(for: .milliseconds(25)) }
        check(editor.recognizedPeople[0].bankID == nil && Set(bank.bank.people.map(\.name)) == ["첫째", "둘째"], "잘못 알아본 사람을 고쳐도 뱅크 이름은 그대로")

        await bank.addPhotos([people[0][6], people[1][6]])
        check(bank.bank.people.count == 2, "사진 속 아는 사람에게 더함 · \(bank.status)")
        await bank.addPhotos([URL(filePath: "/no/such.jpg")])
        check(bank.error?.contains("such.jpg") == true, "읽지 못한 사진을 알려 줌")

        editor.faceFinder.pick(await bank.references(one.bankID!), name: "첫째", image: nil, editor)
        for _ in 0..<600 where editor.faceFinder.running { try await Task.sleep(for: .milliseconds(50)) }
        check(editor.faceFinder.videos.count == 1 && editor.faceFinder.videos[0].segments[0].best > 5.5, "뱅크 얼굴로 영상 찾기")

        await bank.waitForWrites()
        let again = FaceBankManager(folder: bank.folder)
        await again.load()
        check(again.bank == bank.bank && again.error == nil, "다시 켜도 그대로")

        if let path = env["SNAPSHOT"] {
            func shoot(_ view: some View, _ size: NSSize?, _ name: String) async throws {
                let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
                host.frame = NSRect(origin: .zero, size: size ?? host.fittingSize)
                let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.contentView = host
                try await Task.sleep(for: .milliseconds(700))
                let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: path).appending(path: name))
            }
            try await shoot(FaceBankSection(editor: editor).frame(width: 296).padding(12), nil, "bank-section.png")
            try await shoot(FaceBankSheet(editor: editor, selection: [two]), .init(width: 760, height: 560), "bank-sheet.png")
            try await shoot(FaceBankSheet(editor: editor, selection: Set(bank.bank.people.map(\.id))), .init(width: 760, height: 560), "bank-merge.png")
        }

        // 모델이 바뀐 뱅크는 저장한 사진으로 특징값을 다시 만듭니다.
        var old = bank.bank
        for p in old.people.indices { for f in old.people[p].faces.indices { old.people[p].faces[f].backend = "CoreML (옛 모델)" } }
        try JSONEncoder().encode(old).write(to: bank.folder.appending(path: "bank.json"))
        let moved = FaceBankManager(folder: bank.folder)
        let refs = await moved.references(two)
        check(refs.count >= 2, "모델이 바뀌면 사진으로 다시 만듦 (\(refs.count)/\(old[two]!.faces.count))")
        var probe = editor.recognizedPeople.filter { $0.name != "딴사람" }
        for i in probe.indices { probe[i].name = "인물 \(i + 1)"; probe[i].bankID = nil }
        let known = await moved.identify(probe)
        check(!known.isEmpty && known.allSatisfy { ["첫째", "둘째"].contains($0.name) }, "다시 만든 특징값으로도 알아봄")

        moved.remove(Set(moved.bank.people.map(\.id)))
        await moved.waitForWrites()
        check(try photos() == 0, "사람을 지우면 사진도 지움")

        let file = bank.folder.appending(path: "bank.json")
        try Data("{깨짐".utf8).write(to: file)
        let broken = FaceBankManager(folder: bank.folder)
        await broken.load()
        let files = try FileManager.default.contentsOfDirectory(atPath: bank.folder.path)
        check(broken.error != nil && broken.bank.people.isEmpty && files.contains { $0.hasPrefix("bank-damaged") }, "손상된 파일은 남겨 두고 알림")
        try Data(#"{"version":99,"people":[]}"#.utf8).write(to: file)
        let newer = FaceBankManager(folder: bank.folder)
        _ = await newer.save(editor.recognizedPeople, samples: editor.lastFaceSamples)
        await newer.waitForWrites()
        let kept = try String(contentsOf: file, encoding: .utf8)
        check(newer.error != nil && kept.contains("99"), "더 새로운 뱅크는 덮어쓰지 않음")
        print("PASS FaceBank")
    }
}
