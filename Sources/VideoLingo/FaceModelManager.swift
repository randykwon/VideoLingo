import VideoLingoCore
import AppKit
import CoreML
import CryptoKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// CoreML 전용 얼굴 임베딩 모델(`AdaFace` · `InsightFace ArcFace` · `EdgeFace` · `MobileFaceNet`)의
/// 설치·가져오기·활성화·삭제를 관리하는 매니저입니다.
@MainActor
@Observable
final class FaceModelManager {
    static let shared = FaceModelManager()

    nonisolated static let activeModelNameKey = "VideoLingo.activeCoreMLFaceModelName"

    struct CatalogModel: Identifiable, Sendable {
        let id: String
        let displayName: String
        let subtitle: String
        let accuracyNote: String
        let sizeNote: String
        let fileStem: String
        let onnxDownloadURL: URL
        let inputSize: Int
    }

    static let catalog: [CatalogModel] = [
        CatalogModel(
            id: "SFace",
            displayName: "OpenCV SFace",
            subtitle: "인물 이름 검색 · 얼굴 전용 모델",
            accuracyNote: "OpenCV Zoo · Apache 2.0",
            sizeNote: "약 39 MB",
            fileStem: "SFace",
            onnxDownloadURL: URL(string: "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx")!,
            inputSize: 112
        ),
        CatalogModel(
            id: "w600k_mbf",
            displayName: "InsightFace MobileFaceNet (w600k_mbf)",
            subtitle: "초고속 경량 ArcFace 백본 · 실시간 대량 스캔 추천",
            accuracyNote: "LFW 99.5% · ANE ~4ms/얼굴",
            sizeNote: "약 13 MB",
            fileStem: "w600k_mbf",
            onnxDownloadURL: URL(string: "https://huggingface.co/public-data/insightface/resolve/main/models/buffalo_s/w600k_mbf.onnx")!,
            inputSize: 112
        ),
        CatalogModel(
            id: "w600k_r50",
            displayName: "InsightFace ArcFace ResNet-50 (w600k_r50)",
            subtitle: "업계 표준 고정밀 buffalo_l 인식 백본 · 측면/조명 변화에 강함",
            accuracyNote: "LFW 99.8% · ANE ~10ms/얼굴",
            sizeNote: "약 166 MB",
            fileStem: "w600k_r50",
            onnxDownloadURL: URL(string: "https://huggingface.co/public-data/insightface/resolve/main/models/buffalo_l/w600k_r50.onnx")!,
            inputSize: 112
        )
    ]

    struct InstalledFaceModel: Identifiable, Equatable {
        let id: String
        let name: String
        let url: URL
        let sizeBytes: Int64

        var formattedSize: String {
            ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        }
    }

    let modelsDirectory: URL
    private(set) var installedModels: [InstalledFaceModel] = []
    var activeModelName: String {
        didSet {
            UserDefaults.standard.set(activeModelName, forKey: Self.activeModelNameKey)
            Task { await PersonRecognitionService.shared.reloadCoreMLFaceModel() }
        }
    }

    private(set) var isInstalling = false
    private(set) var installingModelID: String?
    private(set) var installProgress: Double = 0
    private(set) var installStatus: String = ""
    var lastError: String?

    @ObservationIgnored private var installTask: Task<Void, Never>?

    var activeBackendSummary: String {
        if let active = installedModels.first(where: { $0.name == activeModelName }) ?? installedModels.first {
            return "CoreML 전용 얼굴 모델 (\(active.name))"
        }
        return "정렬 Vision + 랜드마크 (기본 폴백)"
    }

    var hasInstalledCoreMLModel: Bool {
        !installedModels.isEmpty
    }

    private init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Library/Application Support", directoryHint: .isDirectory)
        self.modelsDirectory = support.appending(path: "VideoLingo/FaceModels", directoryHint: .isDirectory)
        self.activeModelName = UserDefaults.standard.string(forKey: Self.activeModelNameKey) ?? ""
        refreshInstalledModels()
    }

    func refreshInstalledModels() {
        let fm = FileManager.default
        try? fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: modelsDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            installedModels = []
            return
        }

        let validExts: Set<String> = ["mlmodelc", "mlpackage", "mlmodel"]
        var found: [InstalledFaceModel] = []
        for url in entries where validExts.contains(url.pathExtension.lowercased()) {
            let stem = url.deletingPathExtension().lastPathComponent
            let size = Self.directoryOrFileSize(url, fm: fm)
            found.append(InstalledFaceModel(id: url.path, name: stem, url: url, sizeBytes: size))
        }
        installedModels = found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if !installedModels.contains(where: { $0.name == activeModelName }),
           let first = installedModels.first {
            activeModelName = first.name
        }
    }

    func openModelsFolderInFinder() {
        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(modelsDirectory)
    }

    /// 사용자가 로컬에 보유한 AdaFace / ArcFace / EdgeFace CoreML 모델(`.mlpackage`, `.mlmodelc`, `.mlmodel`)을 직접 가져와 컴파일 설치합니다.
    func importCoreMLModelWithPanel() {
        let panel = NSOpenPanel()
        panel.title = "CoreML 얼굴 인식 모델 가져오기 (.mlpackage / .mlmodelc / .mlmodel)"
        panel.prompt = "모델 설치"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "mlpackage") ?? .package,
            UTType(filenameExtension: "mlmodelc") ?? .package,
            UTType(filenameExtension: "mlmodel") ?? .data
        ]
        guard panel.runModal() == .OK, let picked = panel.url else { return }
        installLocalModel(from: picked)
    }

    func installLocalModel(from sourceURL: URL) {
        lastError = nil
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            let ext = sourceURL.pathExtension.lowercased()
            guard ["mlpackage", "mlmodelc", "mlmodel"].contains(ext) else {
                lastError = "지원 형식은 .mlpackage, .mlmodelc, .mlmodel 입니다."
                return
            }

            let targetCompiled = modelsDirectory.appending(path: "\(stem).mlmodelc", directoryHint: .isDirectory)
            if fm.fileExists(atPath: targetCompiled.path) {
                try fm.removeItem(at: targetCompiled)
            }

            if ext == "mlmodelc" {
                try fm.copyItem(at: sourceURL, to: targetCompiled)
            } else {
                let compiledTemp = try MLModel.compileModel(at: sourceURL)
                try fm.copyItem(at: compiledTemp, to: targetCompiled)
                try? fm.removeItem(at: compiledTemp)
            }

            // 유효성 검증
            let config = MLModelConfiguration()
            config.computeUnits = .all
            _ = try MLModel(contentsOf: targetCompiled, configuration: config)

            refreshInstalledModels()
            activeModelName = stem
            installStatus = "'\(stem)' CoreML 모델이 설치되고 활성화되었습니다."
        } catch {
            lastError = "모델 설치 실패: \(error.localizedDescription)"
        }
    }

    func deleteInstalledModel(_ model: InstalledFaceModel) {
        try? FileManager.default.removeItem(at: model.url)
        refreshInstalledModels()
        Task { await PersonRecognitionService.shared.reloadCoreMLFaceModel() }
    }

    func cancelInstall() {
        installTask?.cancel()
        installTask = nil
        isInstalling = false
        installingModelID = nil
        installStatus = "설치가 취소되었습니다."
    }

    /// 카탈로그의 InsightFace ONNX 모델을 다운로드한 뒤 `uv` + `coremltools`로 CoreML(`.mlmodelc`)을 자동 변환·설치합니다.
    func downloadAndInstallCatalogModel(_ model: CatalogModel) {
        guard !isInstalling else { return }
        lastError = nil
        isInstalling = true
        installingModelID = model.id
        installProgress = 0.05
        installStatus = "\(model.displayName) 다운로드 준비 중…"

        installTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isInstalling = false
                self.installingModelID = nil
            }
            let fm = FileManager.default
            let workDir = fm.temporaryDirectory.appending(path: "vautolang-facemodel-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? fm.removeItem(at: workDir) }

            do {
                try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
                try fm.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)

                let onnxFile = workDir.appending(path: "\(model.fileStem).onnx")
                self.installStatus = "ONNX 가중치 다운로드 중… (\(model.sizeNote))"
                self.installProgress = 0.15

                let (tempURL, response) = try await URLSession.shared.download(from: model.onnxDownloadURL)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw NSError(domain: "FaceModelManager", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: "모델 다운로드 실패 (HTTP 상태 오류). 네트워크 상태를 확인하거나 직접 CoreML 파일을 가져오세요."
                    ])
                }
                try fm.moveItem(at: tempURL, to: onnxFile)
                if model.id == "SFace" {
                    let data = try Data(contentsOf: onnxFile, options: .mappedIfSafe)
                    guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79" else {
                        throw VideoLingoError.modelUnavailable("SFace 모델 파일 검증에 실패했습니다.")
                    }
                }
                self.installProgress = 0.55

                guard let uvPath = Self.locateExecutable(named: "uv") else {
                    throw NSError(domain: "FaceModelManager", code: -2, userInfo: [
                        NSLocalizedDescriptionKey: "자동 CoreML 변환을 위해 `uv`가 필요합니다 (`brew install uv`). 또는 변환된 .mlpackage/.mlmodelc 파일을 '직접 가져오기'로 설치할 수 있습니다."
                    ])
                }

                let mlpackageURL = workDir.appending(path: "\(model.fileStem).mlpackage")
                self.installStatus = "Apple Silicon CoreML로 자동 변환 중… (최초 1회 약 30~60초)"
                self.installProgress = 0.65

                let convertScript = """
                import sys, coremltools as ct, onnx
                from onnx2torch import convert
                import torch

                onnx_path, out_path = sys.argv[1], sys.argv[2]
                # SFace already normalizes pixels in the ONNX graph.
                scale, bias = (1.0, [0.0]*3) if onnx_path.endswith("/SFace.onnx") else (1/127.5, [-1.0]*3)
                torch_model = convert(onnx_path)
                torch_model.eval()
                example = torch.randn(1, 3, 112, 112)
                traced = torch.jit.trace(torch_model, example)
                mlmodel = ct.convert(
                    traced,
                    inputs=[ct.ImageType(name="image", shape=example.shape, scale=scale, bias=bias, color_layout=ct.colorlayout.RGB)],
                    minimum_deployment_target=ct.target.macOS14,
                    compute_precision=ct.precision.FLOAT16,
                )
                mlmodel.save(out_path)
                """
                let scriptURL = workDir.appending(path: "convert_face.py")
                try convertScript.write(to: scriptURL, atomically: true, encoding: .utf8)

                let (code, stderrText) = try await Task.detached(priority: .userInitiated) {
                    let proc = Process()
                    proc.executableURL = uvPath
                    proc.arguments = [
                        "run", "--python", "3.11",
                        "--with", "torch==2.7.0", "--with", "torchvision==0.22.0",
                        "--with", "onnx==1.17.0", "--with", "numpy<2",
                        "--with", "onnx2torch",
                        "--with", "coremltools==8.3.0",
                        scriptURL.path,
                        onnxFile.path,
                        mlpackageURL.path
                    ]
                    var env = ProcessInfo.processInfo.environment
                    env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
                    proc.environment = env
                    let pipe = Pipe()
                    proc.standardOutput = pipe
                    proc.standardError = pipe
                    try proc.run()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
                }.value

                try Task.checkCancellation()
                guard code == 0, fm.fileExists(atPath: mlpackageURL.path) else {
                    let tail = stderrText.split(separator: "\n").suffix(4).joined(separator: " ")
                    throw NSError(domain: "FaceModelManager", code: Int(code), userInfo: [
                        NSLocalizedDescriptionKey: "CoreML 변환 실패: \(tail.isEmpty ? "종료 코드 \(code)" : tail)"
                    ])
                }

                self.installStatus = "CoreML 모델 컴파일 및 검증 중…"
                self.installProgress = 0.90

                let compiledTemp = try await MLModel.compileModel(at: mlpackageURL)
                let targetCompiled = self.modelsDirectory.appending(path: "\(model.fileStem).mlmodelc", directoryHint: .isDirectory)
                if fm.fileExists(atPath: targetCompiled.path) {
                    try fm.removeItem(at: targetCompiled)
                }
                try fm.copyItem(at: compiledTemp, to: targetCompiled)
                try? fm.removeItem(at: compiledTemp)

                self.refreshInstalledModels()
                self.activeModelName = model.fileStem
                self.installProgress = 1.0
                self.installStatus = "\(model.displayName) 설치 및 활성화 완료!"
            } catch is CancellationError {
                self.installStatus = "설치가 취소되었습니다."
            } catch {
                self.lastError = error.localizedDescription
                self.installStatus = ""
            }
        }
    }

    private static func directoryOrFileSize(_ url: URL, fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                if let size = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    private static func locateExecutable(named name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for path in ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)", "\(home)/.local/bin/\(name)", "/usr/bin/\(name)"] {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }
}
