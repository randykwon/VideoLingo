import AVFoundation
import Observation
import Speech

/// Audio render callbacks must not inherit the main actor.
private final class SpeechFeed: @unchecked Sendable {
    let request = SFSpeechAudioBufferRecognitionRequest()
    func attach(_ node:AVAudioInputNode,format:AVAudioFormat) {
        node.installTap(onBus:0,bufferSize:1024,format:format){[weak self] buffer,_ in
            self?.request.append(buffer)
        }
    }
    func recognize(_ recognizer:SFSpeechRecognizer,
        completion:@escaping @MainActor @Sendable (String?,Bool,String?)->Void)->SFSpeechRecognitionTask {
        recognizer.recognitionTask(with:request){ result,error in
            let text=result?.bestTranscription.formattedString
            let final=result?.isFinal ?? false
            let failure=error?.localizedDescription
            Task { @MainActor in completion(text,final,failure) }
        }
    }
    static func authorized() async ->Bool {
        await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { status in c.resume(returning:status == .authorized) }
        }
    }
}

@MainActor @Observable final class EditDictation {
    enum State {case idle,authorizing,listening,finishing}
    private(set) var state=State.idle
    var error:String?
    private var engine:AVAudioEngine?
    private var feed:SpeechFeed?
    private var recognizer:SFSpeechRecognizer?
    private var task:SFSpeechRecognitionTask?
    private var timer:Task<Void,Never>?
    private var silenceTimer:Task<Void,Never>?
    private var onAutoFinishCallback:(@MainActor @Sendable ()->Void)?
    private var hasHeardSpeech=false
    private var token=UUID()
    func start(
        autoFinishOnSilence:Bool=false,
        onText:@escaping @MainActor @Sendable (String)->Void,
        onAutoFinish:(@MainActor @Sendable ()->Void)?=nil
    ) {
        guard state == .idle else{return}
        error=nil
        state = .authorizing
        hasHeardSpeech=false
        onAutoFinishCallback=autoFinishOnSilence ? onAutoFinish : nil
        let id=UUID()
        token=id
        Task { [weak self] in
            guard let self else{return}
            let microphone = await AVCaptureDevice.requestAccess(for:.audio)
            guard self.token==id else{return}
            guard microphone else { self.fail("시스템 설정 → 개인정보 보호 및 보안 → 마이크에서 접근을 허용하세요.");return }
            let authorized=await SpeechFeed.authorized()
            guard self.token==id else{return}
            guard authorized else {self.fail("시스템 설정 → 개인정보 보호 및 보안 → 음성 인식에서 접근을 허용하세요.");return}
            guard let recognizer=SFSpeechRecognizer(locale:Locale(identifier:"ko-KR")),
                  recognizer.supportsOnDeviceRecognition,recognizer.isAvailable else {
                self.fail("이 Mac에서 한국어 기기 내 음성 인식을 사용할 수 없습니다. 키보드로 입력하거나 macOS 한국어 받아쓰기 설정을 확인하세요.")
                return
            }
            guard AVCaptureDevice.default(for:.audio) != nil else {self.fail("입력 마이크를 연결하고 사운드 설정을 확인하세요.");return}
            let engine=AVAudioEngine()
            let input=engine.inputNode
            let format=input.outputFormat(forBus:0)
            guard format.sampleRate>0,format.channelCount>0 else {self.fail("마이크 입력 형식을 확인하세요.");return}
            let feed=SpeechFeed()
            feed.request.requiresOnDeviceRecognition=true
            feed.request.shouldReportPartialResults=true
            feed.request.contextualStrings=[
                "타임라인","배속","클립","자막 추가","무음 제거","분할","크로스 디졸브",
                "9대16","숏폼","시네마","틸앤오렌지","코닥 필름","흑백 느와르","비비드","파스텔",
                "동적 리프레임","인물 추적","잡음 제거","노이즈 제거","대사 복원","잔향 제거",
                "효과음","우쉬","팝 버블","딩동","셔터","글리치","라이저",
                "역재생","흔들림 보정","프리즈 프레임","속도 곡선","스피드 램프","히어로 슬로우","4K","60프레임","템플릿"
            ]
            self.engine=engine
            self.feed=feed
            self.recognizer=recognizer
            feed.attach(input,format:format)
            self.task=feed.recognize(recognizer){[weak self] text,final,failure in
                guard let self,self.token==id else{return}
                if let text,!text.isEmpty {
                    onText(text)
                    self.hasHeardSpeech=true
                    if autoFinishOnSilence && self.state == .listening {
                        self.silenceTimer?.cancel()
                        self.silenceTimer=Task { [weak self] in
                            try? await Task.sleep(for:.milliseconds(1600))
                            guard !Task.isCancelled,let self,self.token==id,self.state == .listening else{return}
                            let cb=self.onAutoFinishCallback
                            self.onAutoFinishCallback=nil
                            self.finish()
                            try? await Task.sleep(for:.milliseconds(250))
                            guard self.state == .idle || self.state == .finishing else{return}
                            if self.state != .idle { self.cancel() }
                            cb?()
                        }
                    }
                }
                if final {
                    let cb=self.hasHeardSpeech ? self.onAutoFinishCallback : nil
                    self.onAutoFinishCallback=nil
                    self.cancel()
                    cb?()
                }
                else if let failure {self.fail("음성 인식을 종료했습니다. "+failure)}
            }
            do {
                engine.prepare()
                try engine.start()
                self.state = .listening
                self.timer=Task {[weak self] in
                    try? await Task.sleep(for:.seconds(30))
                    guard !Task.isCancelled,self?.token==id else{return}
                    self?.finish()
                }
            } catch {self.fail(error.localizedDescription)}
        }
    }
    private func stopInput(){
        if let engine {engine.stop();engine.inputNode.removeTap(onBus:0)}
        engine=nil
        feed?.request.endAudio()
        feed=nil
    }
    func finish(){
        guard state == .listening else {cancel();return}
        state = .finishing
        silenceTimer?.cancel()
        silenceTimer=nil
        stopInput()
        timer?.cancel()
        timer=Task {[weak self] in
            try? await Task.sleep(for:.seconds(2))
            if !Task.isCancelled {self?.cancel()}
        }
    }
    private func fail(_ message:String){error=message;cancel()}
    func cancel(){
        token=UUID()
        timer?.cancel()
        timer=nil
        silenceTimer?.cancel()
        silenceTimer=nil
        onAutoFinishCallback=nil
        stopInput()
        task?.cancel()
        task=nil
        recognizer=nil
        state = .idle
    }
}
