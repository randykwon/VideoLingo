import SwiftUI
import VideoLingoCore

enum CloudProvider: String, CaseIterable {
    case openai = "OpenAI"
    case anthropic = "Anthropic · Claude"
    case gemini = "Google Gemini"
    case router = "OpenRouter"
    case ollama = "Ollama"
    case studio = "LM Studio"
    case vllm = "vLLM"
    case other = "직접 입력"
    var endpoint: String {
        switch self {
        case .openai: "https://api.openai.com/v1"
        case .anthropic: "https://api.anthropic.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .router: "https://openrouter.ai/api/v1"
        case .ollama: "http://localhost:11434/v1"
        case .studio: "http://localhost:1234/v1"
        case .vllm: "http://localhost:8000/v1"
        case .other: ""
        }
    }
    var keys: String? {
        switch self {
        case .openai: "https://platform.openai.com/api-keys"
        case .anthropic: "https://console.anthropic.com/settings/keys"
        case .gemini: "https://aistudio.google.com/apikey"
        case .router: "https://openrouter.ai/settings/keys"
        default: nil
        }
    }
    func likelyChat(_ id: String) -> Bool {
        let s = id.lowercased()
        if [.openai, .gemini].contains(self) {
            return ![
                "embedding", "whisper", "tts", "realtime", "audio", "transcribe", "moderation", "image", "sora",
                "dall-e", "veo", "imagen", "deep-research",
            ].contains(where: s.contains)
                && (self == .gemini ? s.contains("gemini") : s.hasPrefix("gpt-") || s.hasPrefix("o"))
        }
        return true
    }
}

extension AppModel {
    static func translationAccount(_ endpoint: String) -> String {
        "translation." + endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func translationKey(_ endpoint: String) -> String {
        guard !endpoint.isEmpty else { return "" }
        let account = translationAccount(endpoint)
        let key = APIKeyStore.read(rawAccount: account)
        if !key.isEmpty { return key }
        let d = UserDefaults.standard
        guard d.string(forKey: "translation.legacyEndpoint") == endpoint else { return "" }
        let old = APIKeyStore.read(.externalOpenAI)
        let legacy = old.isEmpty ? d.string(forKey: "externalServerAPIKey") ?? "" : old
        if !legacy.isEmpty { try? storeTranslationKey(legacy, endpoint: endpoint) }
        return legacy
    }
    static func storeTranslationKey(_ key: String, endpoint: String) throws {
        try APIKeyStore.write(key, rawAccount: translationAccount(endpoint))
        let d = UserDefaults.standard
        if d.string(forKey: "translation.legacyEndpoint") == endpoint {
            try APIKeyStore.write("", account: .externalOpenAI)
            d.removeObject(forKey: "externalServerAPIKey")
            d.set("", forKey: "translation.legacyEndpoint")
        }
    }
}

struct CloudModelButton: View {
    var translation = false
    @State private var open = false
    var body: some View {
        Button("외부 LLM 연결", systemImage: "cloud") { open = true }
            .sheet(isPresented: $open) { CloudModelSheet(translation: translation) }
            .help("OpenAI · Claude · Gemini · OpenRouter 및 호환 서버 설정")
    }
}

struct CloudModelSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let translation: Bool
    @State private var provider = CloudProvider.openai
    @State private var address = ""
    @State private var key = ""
    @State private var name = ""
    @State private var search = ""
    @State private var notice = ""
    @State private var ids: [String] = []
    @State private var working = false
    @State private var task: Task<Void, Never>?
    @State private var confirm = false
    @State private var both = false
    @State private var advanced = false
    private var endpoint: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var secret: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        guard let url = URL(string: endpoint), url.host != nil, ["http", "https"].contains(url.scheme), url.user == nil,
            url.password == nil, url.query == nil, url.fragment == nil
        else { return false }
        return (provider.keys == nil || !secret.isEmpty) && !secret.contains(where: { $0.isWhitespace })
    }
    private var ready: Bool { valid && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var current: String {
        translation ? app.externalServerEndpoint : app.editor.aiEditPreference.customEndpoint
    }
    func select(_ value: CloudProvider) {
        provider = value
        address =
            value == .other
            ? (CloudProvider.allCases.contains { $0.endpoint == current } ? "" : current) : value.endpoint
        restore()
    }
    func restore() {
        ids = []
        search = ""
        notice = ""
        advanced = false
        let pref = app.editor.aiEditPreference
        if translation {
            name =
                current == endpoint
                ? app.externalServerModel : UserDefaults.standard.string(forKey: "translation.model." + endpoint) ?? ""
            key = AppModel.translationKey(endpoint)
        } else {
            name =
                current == endpoint
                ? pref.customModel : UserDefaults.standard.string(forKey: "aiEdit.model." + endpoint) ?? ""
            key =
                current == endpoint
                ? pref.customAPIKey : APIKeyStore.read(rawAccount: AIEditLLMPreference.account(endpoint))
        }
    }
    func run(_ test: Bool) {
        let endpoint = self.endpoint
        let secret = self.secret
        let name = self.name
        working = true
        notice = test ? "선택한 모델에 OK 응답 요청 중…" : "계정의 모델 목록을 확인 중…"
        task = Task {
            defer { working = false }
            do {
                if test {
                    guard let config = ExternalLLMClient.Configuration(endpoint: endpoint, model: name, apiKey: secret)
                    else { throw VideoLingoError.invalidPayload }
                    _ = try await ExternalLLMClient(configuration: config, timeout: 35, maxAttempts: 1).probe()
                    try Task.checkCancellation()
                    notice = "연결 성공 · " + name
                } else {
                    let fetched = try await ExternalLLMClient.fetchAvailableModels(endpoint: endpoint, apiKey: secret)
                    try Task.checkCancellation()
                    ids = fetched
                    search = ""
                    let candidates = fetched.filter(provider.likelyChat)
                    advanced = candidates.isEmpty
                    if !fetched.contains(name) { self.name = candidates.first ?? "" }
                    notice =
                        fetched.isEmpty
                        ? "목록이 비어 있습니다. 모델 ID를 직접 입력하세요." : "\(fetched.count)개 조회 · 채팅 지원 여부는 연결 테스트로 확인하세요."
                }
            } catch { if !Task.isCancelled { notice = error.localizedDescription } }
        }
    }
    func save(remove: Bool = false) {
        let value = remove ? "" : secret
        let modelName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !translation || both {
                var next = app.editor.aiEditPreference
                try APIKeyStore.write(value, rawAccount: AIEditLLMPreference.account(endpoint))
                if !remove || next.customEndpoint == endpoint {
                    next.customEndpoint = endpoint
                    next.customAPIKey = value
                    if !remove {
                        next.mode = .customEndpoint
                        next.customModel = modelName
                    }
                    app.editor.aiEditPreference = next
                    if let failure = EditingLLMSettings.shared.saveError {
                        notice = failure
                        return
                    }
                }
            }
            if translation || both {
                try AppModel.storeTranslationKey(value, endpoint: endpoint)
                if !remove {
                    UserDefaults.standard.set(modelName, forKey: "translation.model." + endpoint)
                    app.externalServerEndpoint = endpoint
                    app.externalServerModel = modelName
                    app.translationEngine = .externalOpenAI
                    app.syncTranslationModelForEngine()
                }
                AppModel.notifyAPIKeysUpdated()
            }
            if remove {
                key = ""
                ids = []
                notice = "선택한 연결의 키를 삭제했습니다."
            } else {
                dismiss()
            }
        } catch { notice = error.localizedDescription }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(translation ? "번역 · 외부 LLM" : "편집·생성 · 외부 LLM", systemImage: "cloud").font(.title2.bold())
            Text("제공사별 키는 macOS 키체인에 저장됩니다. 외부 모델 실행 시 요청 내용과 필요한 자막·이미지가 해당 서비스로 전송될 수 있습니다.").foregroundStyle(
                .secondary
            ).fixedSize(horizontal: false, vertical: true)
            Group {
                Picker("제공사", selection: Binding(get: { provider }, set: select)) {
                    ForEach(CloudProvider.allCases, id: \.self) { Text($0.rawValue) }
                }
                if provider == .other {
                    HStack {
                        TextField(
                            "OpenAI 호환 API 주소",
                            text: Binding(
                                get: { address },
                                set: {
                                    address = $0
                                    key = ""
                                    name = ""
                                    ids = []
                                    notice = ""
                                }))
                        Button("저장값 불러오기") { restore() }.disabled(endpoint.isEmpty)
                    }
                } else {
                    Text(endpoint).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                HStack {
                    SecureField(provider.keys == nil ? "API 키 · 인증이 없으면 비워 두세요" : "API 키 붙여넣기", text: $key)
                        .onChange(of: key) {
                            ids = []
                            notice = ""
                        }
                    if let page = provider.keys, let url = URL(string: page) { Link("키 발급 ↗", destination: url) }
                    Button("키 삭제", role: .destructive) { confirm = true }.disabled(endpoint.isEmpty)
                }
                if endpoint.hasPrefix("http://") && !secret.isEmpty {
                    Text("HTTP 연결에서는 키와 요청이 암호화되지 않습니다. HTTPS 주소를 권장합니다.").foregroundStyle(.orange)
                }
                HStack {
                    TextField("모델 ID 직접 입력 또는 목록에서 선택", text: $name).onChange(of: name) {
                        if notice.hasPrefix("연결 성공") { notice = "" }
                    }
                    Button("모델 불러오기") { run(false) }.disabled(!valid)
                }
                if !ids.isEmpty {
                    HStack {
                        TextField("모델 검색", text: $search)
                        Toggle("전체 표시", isOn: $advanced)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(
                                ids.filter {
                                    (advanced || provider.likelyChat($0))
                                        && (search.isEmpty || $0.localizedCaseInsensitiveContains(search))
                                }, id: \.self
                            ) { id in
                                Button {
                                    name = id
                                } label: {
                                    HStack {
                                        Image(systemName: name == id ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(name == id ? Color.accentColor : .secondary)
                                        Text(id)
                                        Spacer()
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                            }
                        }
                    }.frame(height: 114)
                }
                Toggle(translation ? "편집·생성에도 같은 연결 사용" : "번역에도 같은 연결 사용", isOn: $both)
            }.disabled(working)
            HStack {
                if working { ProgressView().controlSize(.small) }
                Text(notice.isEmpty ? "연결 테스트는 짧은 요청을 전송하며 API 요금이 발생할 수 있습니다." : notice).font(.callout).fixedSize(
                    horizontal: false, vertical: true
                ).textSelection(.enabled)
            }
            Divider()
            HStack {
                Button("연결 테스트") { run(true) }.disabled(!ready || working)
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장하고 사용") { save() }.keyboardShortcut(.defaultAction).disabled(
                    !ready || working || ((!translation || both) && AppModel.isEditingLLMBusy))
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width: 530)
            .onAppear {
                select(
                    CloudProvider.allCases.first { $0.endpoint == current && !current.isEmpty }
                        ?? (current.isEmpty ? .openai : .other))
            }
            .onDisappear { task?.cancel() }
            .confirmationDialog("이 서버에 저장된 API 키를 삭제할까요?", isPresented: $confirm) {
                Button("키 삭제", role: .destructive) { save(remove: true) }
            }
    }
}

struct CreationMenu: View {
    let editor: VideoEditorModel
    @Environment(AppModel.self) private var app
    var body: some View {
        Menu {
            ForEach(ProductionTheme.allCases, id: \.self) { theme in
                Button(theme.rawValue) {
                    editor.pause()
                    editor.timelineOnly = false
                    editor.showInspector = true
                    editor.canvasMode = .off
                    editor.desk = .chat
                    if editor.previewLayoutMode != .single { editor.setPreviewLayoutMode(.single) }
                    editor.editChat.draft = theme.rawValue + " 만들어줘"
                    editor.editChat.submit(editor, app: app)
                }
            }
        } label: {
            Label("생성", systemImage: "wand.and.stars")
        }
        .fixedSize()
        .disabled(
            editor.isRunningAIEdit || editor.isExporting || editor.editChat.busy || editor.editChat.voice.state != .idle
        )
        .help("테마별 AI 기획·영상 생성")
    }
}

struct CreativeOutline: Codable {
    let title: String
    let subtitle: String
    let ending: String
    let shots: [String]
    let music: String
}

extension ProductionAssistant {
    func generateIdea(_ app: AppModel) {
        let theme = brief.theme
        let concept = idea.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !concept.isEmpty else { return }
        stop()
        busy = true
        status = "기획안과 촬영 목록을 생성 중입니다…"
        let preference = app.editor.aiEditPreference
        task = Task {
            do {
                let llm = try await AIEditPlannerService.resolveLLM(preference: preference, appModel: app)
                let schema = LLMResponseSchema(
                    name: "production_outline",
                    schemaJSON:
                        #"{"type":"object","properties":{"title":{"type":"string"},"subtitle":{"type":"string"},"ending":{"type":"string"},"shots":{"type":"array","items":{"type":"string"}},"music":{"type":"string"}},"required":["title","subtitle","ending","shots","music"],"additionalProperties":false}"#
                )
                let system = """
                    한국어 영상 기획자입니다. JSON 객체 하나만 반환하세요. title(제목), subtitle(짧은 핵심 문구), ending(마지막 문구), shots(장면별 촬영 방법과 필요한 소품을 담은 한국어 문자열 4~8개), music(영문 작곡 프롬프트) 필드를 작성하세요. 요청에 없는 상품 효능이나 수치를 단정하지 마세요.
                    """
                let raw = try await ExternalLLMClient(configuration: llm.configuration, timeout: 100, maxAttempts: 1)
                    .complete(
                        instructions: system,
                        prompt:
                            "\(theme.rawValue) · \(theme.guide) · \(brief.length>0 ? String(brief.length)+"초":"전체 길이") · \(brief.aspect.title)\n\(concept)",
                        maximumTokens: min(1800, llm.maxOutputTokens), schema: schema)
                try Task.checkCancellation()
                guard let start = raw.firstIndex(of: "{"), let end = raw.lastIndex(of: "}"), start < end,
                    let result = try? JSONDecoder().decode(CreativeOutline.self, from: Data(raw[start...end].utf8)),
                    !result.shots.isEmpty
                else { throw ProductionCut.Failure("기획안 형식을 읽지 못했습니다. 다른 모델을 선택하거나 다시 시도하세요.") }
                outline = result
                status = llm.displayLabel + " · 기획안 생성 완료"
                busy = false
            } catch {
                if !Task.isCancelled {
                    busy = false
                    status = error.localizedDescription
                }
            }
        }
    }
}

struct IdeaControls: View {
    @Environment(AppModel.self) private var app
    @Bindable var state: ProductionAssistant
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            TextField("어떤 영상을 만들까요? 예) 제주 바다에서 찍는 여름 음료 광고", text: $state.idea, axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder).disabled(state.busy)
            HStack {
                Button("AI 기획안 생성") { state.generateIdea(app) }.disabled(
                    state.busy || state.idea.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                CloudModelButton().disabled(state.busy)
            }
            Text("선택한 LLM에 기획 문장과 테마·길이·화면 비율을 보냅니다. 완성 영상에는 촬영본이 필요합니다.").font(.caption).foregroundStyle(.secondary)
            if let plan = state.outline {
                Text(plan.title).bold()
                Text(plan.subtitle)
                ForEach(Array(plan.shots.enumerated()), id: \.offset) { i, line in
                    Text("\(i+1). " + line).textSelection(.enabled)
                }
                Text(plan.ending)
                Text(plan.music).textSelection(.enabled).foregroundStyle(.secondary)
                Button("문구와 음악 프롬프트 적용") {
                    var b = state.brief
                    b.title = plan.title
                    b.subtitle = plan.subtitle
                    b.ending = plan.ending
                    state.brief = b
                    state.soundIdea = plan.music
                    state.links = true
                    state.status = "문구와 Suno 프롬프트를 반영했습니다. 영상을 담고 초안을 만드세요."
                }
            }
        }
    }
}
