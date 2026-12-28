import Foundation
import Testing
@testable import VideoLingoCore

@Suite struct CentralModelTests {
    private func entry(_ id: String, backend: String, available: Bool, installed: Bool = false, repo: String = "") -> STTServerModelEntry {
        .init(id: id, kind: "llm", displayName: id, sizeGb: 1, minRamGb: 1, installed: installed, fitsMemory: true, backendAvailable: available, backend: backend, repo: repo)
    }
    private func model(_ name: String, _ format: CentralModel.Format, gb: Double = 2, repository: String = "") -> CentralModel {
        .init(name: name, format: format, files: [.init(name: "a", url: URL(filePath: "/a"), size: Int64(gb * 1_073_741_824))], repository: repository)
    }

    @Test(arguments: [("Qwen3-4B-Q4_K_M", "qwen3-4b-q4_k_m"), ("내 모델 7B", "7b"), ("../위험", "model"), ("a/b c", "a_b_c")])
    func registeredNamesAreSafe(name: String, id: String) { #expect(model(name, .gguf).remoteID == id) }

    @Test func fitsOnlyWhereTheFormatRuns() {
        let mac = [entry("m", backend: "mlx_lm", available: true), entry("g", backend: "llama_cpp", available: false)]
        let linux = [entry("m", backend: "mlx_lm", available: false), entry("g", backend: "llama_cpp", available: true)]
        func fit(_ m: CentralModel, _ list: [STTServerModelEntry], _ platform: WorkerDeployPlatform?, _ ram: Int = 32) -> CentralModelFit { .of(m, models: list, platform: platform, ramGB: ram) }
        #expect(fit(model("a", .mlx), mac, .macosArm64) == .ready)
        #expect(fit(model("a", .gguf), mac, .macosArm64) == .needsServerUpdate)
        #expect(fit(model("a", .gguf), linux, .linuxX64) == .ready)
        for (m, list, platform) in [(model("a", .mlx), linux, WorkerDeployPlatform.linuxX64 as WorkerDeployPlatform?), (model("a", .gguf), mac, nil), (model("a", .gguf, gb: 30), linux, .linuxX64)] {
            guard case .unavailable = fit(m, list, platform) else { Issue.record("보낼 수 없어야 합니다: \(m.format)"); continue }
        }
        // 워커가 인터넷에서 이미 받은 같은 모델은 다시 보내지 않습니다. 형식이 다르면 다른 모델입니다.
        let owned = mac + [entry("qwen3-8b-mlx-4bit", backend: "mlx_lm", available: true, installed: true, repo: "mlx-community/Qwen3-8B-4bit")]
        #expect(fit(model("Qwen3-8B-4bit", .mlx, repository: "mlx-community/Qwen3-8B-4bit"), owned, .macosArm64) == .installed("qwen3-8b-mlx-4bit"))
        #expect(fit(model("other", .gguf, repository: "mlx-community/Qwen3-8B-4bit"), owned, .macosArm64) == .needsServerUpdate)
    }

    @Test func findsOnlyFinishedTranslationModels() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, _ files: [String: String]) throws {
            let folder = root.appending(path: "mlx-community/\(name)")
            try FileManager.default.createDirectory(at: folder.appending(path: ".cache"), withIntermediateDirectories: true)
            for (file, text) in files { try Data(text.utf8).write(to: folder.appending(path: file)) }
        }
        let text = #"{"architectures":["Qwen3ForCausalLM"]}"#, index = #"{"weight_map":{"a":"m-1.safetensors","b":"m-2.safetensors"}}"#
        try make("Good", ["config.json": text, "tokenizer.json": "{}", "model.safetensors": "w", "._model.safetensors": "x", "README.md": "r", "empty.txt": ""])
        try make("Partial", ["config.json": text, "tokenizer.json": "{}", "m-1.safetensors": "w", "model.safetensors.index.json": index])
        try make("Speech", ["config.json": #"{"architectures":["WhisperForConditionalGeneration"]}"#, "tokenizer.json": "{}", "model.safetensors": "w"])
        let found = CentralModel.mlxModels(in: root)
        #expect(found.map(\.repository) == ["mlx-community/Good"])
        #expect(found.first?.files.map(\.name) == ["config.json", "model.safetensors", "tokenizer.json"])
        #expect(CentralModel.mlxModels(in: root.appending(path: "none")).isEmpty)
        #expect(CentralModel.gguf(name: "x", at: root.appending(path: "mlx-community/Good/model.safetensors")) == nil)
    }

    @Test func resumesOnlyTheSameFiles() {
        let mine = model("a", .gguf)
        var upload = CentralModelUpload(uploadId: "u", modelId: "a", files: [.init(name: "a", size: mine.bytes, received: 5)])
        #expect(upload.matches(mine, id: "a") && !upload.matches(mine, id: "b"))
        upload.files[0].size -= 1
        #expect(!upload.matches(mine, id: "a"))
    }

    @Test func givesUpOnlyWhenRetryingCannotHelp() {
        func final(_ status: Int, _ code: String = "", _ resuming: Bool = true, _ failures: Int = 0) -> Bool {
            CentralModelSender.Problem(status: status, code: code, message: "").isFinal(resuming: resuming, failures: failures)
        }
        #expect(final(507) && final(401) && final(400, "invalid_model") && final(400, "chunk_rejected", true, 3))
        #expect(!final(400, "chunk_rejected") && !final(500) && !final(503))
    }
}
