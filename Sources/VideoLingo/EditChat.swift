import SwiftUI
import VideoLingoCore

@MainActor @Observable final class EditChat {
    struct Message:Identifiable {
        let id=UUID()
        let user:Bool
        let text:String
    }
    struct Proposal {
        let source:VideoEditProject
        let output:VideoEditProject
        let summary:String
        let clipID:UUID?
        let trackID:UUID?
        let cueID:UUID?
    }
    let voice=EditDictation()
    var draft=""
    var messages=[Message]()
    var local:Proposal?
    var review=false
    var busy=false
    var context=[String]()
    private var requestID=UUID()
    func reset(){
        voice.cancel()
        voice.error=nil
        draft=""
        messages=[]
        local=nil
        review=false
        busy=false
        context=[]
        requestID=UUID()
    }
    func say(_ text:String,user:Bool=false){
        messages.append(Message(user:user,text:text))
        if messages.count>60 {messages.removeFirst()}
    }
    func mic(_ editor:VideoEditorModel){
        if voice.state != .idle {voice.finish();return}
        editor.pause()
        let prefix=draft.trimmingCharacters(in:.whitespacesAndNewlines)
        voice.start{[weak self] text in self?.draft=prefix.isEmpty ? text : prefix+" "+text}
    }
    func cancel(_ editor:VideoEditorModel){
        guard busy else{return}
        requestID=UUID()
        editor.cancelAIEdit()
        busy=false
        say("계획 생성을 중지했습니다.")
    }
    func dismissProposal(_ editor:VideoEditorModel){
        local=nil
        editor.discardPendingAIPlan()
        context=[]
        say("제안을 버렸습니다. 타임라인은 그대로입니다.")
    }
    func apply(_ e:VideoEditorModel,app:AppModel){
        guard !e.isRunningAIEdit,!e.isExporting,!busy else{return}
        if let local {
            guard e.project==local.source else {say("편집 내용이 바뀌었습니다. 새 요청을 보내 주세요.");return}
            guard e.commitProject(local.output,rebuildComposition:local.clipID != nil) else {
                say(e.errorMessage ?? e.statusMessage);return
            }
            if let id=local.clipID { e.selectedClipID=id }
            if let id=local.trackID { e.selectedTrackID=id;e.selectedCueID=local.cueID }
            self.local=nil
        } else if let plan=e.pendingAIPlan,plan.enabledOperationCount>0 {
            e.applyPendingAIPlan(appModel:app)
            guard e.pendingAIPlan==nil else {say(e.aiEditErrorMessage ?? e.statusMessage);return}
        } else {say("적용할 제안이 없습니다.");return}
        context=[]
        say("타임라인에 적용했습니다. ⌘Z로 되돌릴 수 있습니다.")
    }
    func submit(_ e:VideoEditorModel,app:AppModel){
        let text=draft.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty,voice.state == .idle,!busy,!e.isRunningAIEdit,!e.isExporting else{return}
        draft=""
        voice.error=nil
        say(text,user:true)
        let selected=e.clipPlacements.filter{e.selectedClipIDs.contains($0.clip.id)}
        var span:Range<Double>?
        if let first=selected.first,let last=selected.last,last.clipIndex-first.clipIndex+1==selected.count {
            span=first.timelineStart..<last.timelineEnd
        }
        let p=e.project
        let t=e.currentTime
        let command=EditUtterance.parse(text,duration:p.totalDuration,playhead:t,selection:span)
        switch command {
        case .help:say("‘앞 3초 삭제해 줘’, ‘2초부터 5초까지 2배속’, ‘여기서 분할’, ‘자막 추가 오늘의 이야기’라고 해 보세요. 복잡한 요청은 설정한 편집 모델이 계획을 만듭니다.")
        case .status:say("현재 \(VideoEditorModel.formatTimestamp(t)) / 전체 \(VideoEditorModel.formatTimestamp(p.totalDuration)) · 영상 \(p.clips.count)개 · 선택 \(selected.count)개")
        case .play:e.play();say("재생합니다.")
        case .pause:e.pause();say("일시 정지했습니다.")
        case .seek(let time):e.pause();e.seek(to:time);say("\(VideoEditorModel.formatTimestamp(time))로 이동했습니다.")
        case .undo:
            guard e.canUndo else {say("실행 취소할 편집이 없습니다.");return}
            e.undo();say(e.statusMessage)
        case .review:
            if let local {
                if local.source==p {e.deskMedia.render(local.output);say("아래에서 렌더 결과를 재생할 수 있습니다.")}
                else {say("타임라인이 바뀌었습니다. 다시 요청해 주세요.")}
            } else if e.pendingAIPlan != nil && !e.aiPlanIsStale {review=true}
            else {say("검토할 편집안이 없습니다.")}
        case .apply:apply(e,app:app)
        case .discard:dismissProposal(e)
        case .invalid(let message):say(message)
        case .split(let time):
            let result=EditTimelineEngine.splitClip(in:p,at:time)
            guard let id=result.rightClipID else {say("클립 끝에서 0.2초 이상 떨어진 지점을 지정해 주세요.");return}
            propose(Proposal(source:p,output:result.project,summary:"\(VideoEditorModel.formatTimestamp(time))에서 V1 분할",clipID:id,trackID:nil,cueID:nil),editor:e)
        case .caption(let words):
            guard p.totalDuration-t>=EditTimelineEngine.minimumCueDuration else {say("영상 끝보다 앞에 재생 헤드를 놓아 주세요.");return}
            var next=p
            let track=e.selectedTrack ?? EditableSubtitleTrack(name:"편집 도우미")
            if e.selectedTrack==nil {next.subtitleTracks.append(track)}
            let result=EditTimelineEngine.addCue(in:next,trackID:track.id,startTime:t,text:words)
            guard let id=result.cueID else {say("자막 트랙을 확인하세요.");return}
            propose(Proposal(source:p,output:result.project,summary:"\(VideoEditorModel.formatTimestamp(t)) · \(track.name)에 ‘\(words)’ 추가",clipID:nil,trackID:track.id,cueID:id),editor:e)
        case .plan(let kind):
            let op=AIEditOperation(kind:kind,reason:text)
            let plan=AIEditPlan(summary:op.badgeTitle,operations:[op],engineLabel:"직접 명령")
            if let issue=AIEditConform(plan,project:p).issue {say(issue);return}
            local=nil
            e.stageAIPlan(plan,for:p)
            context=[text]
            say("새 제안을 준비했습니다. 구간을 확인한 뒤 적용하세요.")
        case .silence,.planner:
            if command == .silence {
                e.runAIEditRecipe(.removeSilences,appModel:app)
            } else {
                var prompt="현재 재생 위치 \(t)초. 전체 \(p.totalDuration)초."
                if let span {prompt+=" 선택 구간 \(span.lowerBound)~\(span.upperBound)초."}
                if !context.isEmpty && !e.aiPlanIsStale {
                    prompt+="\n이전 요청을 참고해 최신 지시로 완성된 편집안을 다시 작성하세요.\n"+context.suffix(3).map{String($0.prefix(200))}.joined(separator:"\n")
                }
                prompt+="\n최신 요청: "+text
                e.runCustomAIEditPrompt(prompt,appModel:app)
            }
            guard let job=e.aiEditTask else {say(e.aiEditErrorMessage ?? "계획을 시작하지 못했습니다.");return}
            let id=UUID()
            requestID=id
            busy=true
            Task { [weak self,weak e] in
                await job.value
                guard let self,let e,self.requestID==id else{return}
                self.busy=false
                if job.isCancelled { self.say("요청을 중지했습니다.");return }
                if let error=e.aiEditErrorMessage {self.say(error);return}
                if let plan=e.pendingAIPlan {
                    self.local=nil
                    self.context=Array((self.context+[text]).suffix(3))
                    self.say(plan.summary.isEmpty ? "검토할 편집안을 만들었습니다." : plan.summary)
                }
            }
        }
    }
    private func propose(_ change:Proposal,editor:VideoEditorModel){
        editor.discardPendingAIPlan()
        local=change
        context=[]
        say("새 제안을 준비했습니다. 적용 전까지 타임라인은 바뀌지 않습니다.")
    }
}

struct EditChatPane:View {
    @Environment(AppModel.self) private var app
    let editor:VideoEditorModel
    @State private var settings=false
    private var chat:EditChat {editor.editChat}
    private var disabled:Bool {chat.busy || editor.isRunningAIEdit || editor.isExporting || chat.voice.state != .idle}
    var body:some View {
        @Bindable var chat=chat
        VStack(spacing:8) {
            HStack{
                Label("편집 도우미",systemImage:"bubble.left.and.text.bubble.right").font(.headline)
                Spacer()
                Button("대화 지우기",systemImage:"trash"){chat.reset()}.disabled(disabled).help("대화와 분할·자막 초안을 지웁니다. AI 계획은 유지됩니다.")
                Button("모델 설정",systemImage:"gearshape"){settings=true}
                    .popover(isPresented:$settings){AIEditLLMSettingsPopover()}
            }.labelStyle(.iconOnly).buttonStyle(.borderless)
            Divider()
            ScrollViewReader {proxy in
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:9){
                        if chat.messages.isEmpty {welcome}
                        ForEach(chat.messages){ m in
                            HStack {
                                if m.user {Spacer(minLength:22)}
                                Text(m.text).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                                    .padding(9).background(m.user ? Color.accentColor.opacity(0.18):Color.secondary.opacity(0.1),in:RoundedRectangle(cornerRadius:11))
                                if !m.user {Spacer(minLength:14)}
                            }
                        }
                        if !editor.isRunningAIEdit && !chat.busy {proposal}
                        Color.clear.frame(height:1).id("end")
                    }.padding(.vertical,3)
                }.onChange(of:chat.messages.last?.id){proxy.scrollTo("end",anchor:.bottom)}
            }
            if chat.busy {
                HStack {ProgressView().controlSize(.small);Text(editor.aiEditStatusMessage).font(.caption);Spacer();Button("중지"){chat.cancel(editor)}}
            }
            if let error=chat.voice.error {Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)}
            HStack(alignment:.bottom,spacing:6){
                Button {chat.mic(editor)} label:{
                    Image(systemName:chat.voice.state == .idle ? "mic.fill":"stop.circle.fill").frame(width:20,height:24)
                }.foregroundStyle(chat.voice.state == .idle ? Color.primary:Color.red)
                .help(chat.voice.state == .idle ? "한국어로 말하기 · 최대 30초":"받아쓰기 중지")
                .accessibilityLabel(chat.voice.state == .idle ? "말하기":"중지")
                .disabled(editor.isRunningAIEdit || chat.busy || editor.isExporting)
                TextField("편집 요청 입력",text:$chat.draft,axis:.vertical).lineLimit(1...4)
                    .textFieldStyle(.roundedBorder).disabled(chat.voice.state != .idle)
                    .onSubmit { chat.submit(editor,app:app) }
                Button {chat.submit(editor,app:app)} label:{Image(systemName:"arrow.up").frame(height:24)}
                    .buttonStyle(.borderedProminent).accessibilityLabel("보내기").help("요청 보내기")
                    .disabled(disabled || chat.draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
            }
            Text(hint).font(.caption2).foregroundStyle(.secondary).frame(maxWidth:.infinity,alignment:.leading)
        }.padding(11)
        .onDisappear {chat.voice.cancel()}
        .sheet(isPresented:$chat.review){if let plan=editor.pendingAIPlan {AIEditReviewSheet(editor:editor,plan:plan)}}
    }
    private var hint:String {
        switch chat.voice.state {
        case .authorizing:"마이크와 음성 인식 권한을 확인하고 있습니다."
        case .listening:"듣고 있습니다. 중지 후 문장을 확인하고 보내세요."
        case .finishing:"받아쓰기를 마무리하고 있습니다."
        case .idle:editor.aiEditPreference.mode == .managedLocal ? "기기 내 한국어 받아쓰기 · 자체 편집 모델" : "기기 내 받아쓰기 · 외부 모델 사용 시 요청, 최근 대화와 대본 일부가 해당 서버로 전송됩니다."
        }
    }
    private var welcome:some View {
        VStack(alignment:.leading,spacing:8){
            Text("어떻게 편집할까요?").font(.title3.bold())
            Text("마이크를 누르거나 문장을 입력하세요. 아래 예시를 누르면 입력란에 복사됩니다.").foregroundStyle(.secondary)
            ForEach(["여기서 분할해 줘","앞 3초 삭제해 줘","자막 추가 오늘의 이야기","무음 구간 잘라 줘","핵심 대화만 남겨 30초로 요약해 줘"],id:\.self){text in
                Button(text){chat.draft=text}.disabled(disabled)
            }
        }.padding(.vertical,6)
    }
    @ViewBuilder private var proposal:some View {
        if let local=chat.local {
            GroupBox {
                VStack(alignment:.leading,spacing:8) {
                    Text(local.summary).font(.callout.bold())
                    if local.source==editor.project {RenderControls(editor:editor,project:local.output)}
                    else {Text("편집 내용이 변경됐습니다. 다시 요청하세요.").foregroundStyle(.orange)}
                    buttons(stale:local.source != editor.project)
                }
            }
        } else if let plan=editor.pendingAIPlan {
            let conform=AIEditConform(plan,project:editor.project)
            GroupBox {
                VStack(alignment:.leading,spacing:7){
                    Text("\(plan.engineLabel) · 작업 \(plan.enabledOperationCount)개").font(.caption).foregroundStyle(.secondary)
                    Text("\(VideoEditorModel.formatTimestamp(editor.project.totalDuration)) → \(VideoEditorModel.formatTimestamp(conform.duration))").monospacedDigit()
                    ForEach(plan.operations.prefix(5)){op in
                        Toggle(isOn:Binding(get:{op.isEnabled},set:{_ in editor.toggleAIOperation(id:op.id)})){
                            Text(label(op)).font(.caption)
                        }
                    }
                    if editor.aiPlanIsStale {Text("타임라인이 바뀌어 다시 생성해야 합니다.").foregroundStyle(.orange)}
                    else if let issue=conform.issue {Text(issue).foregroundStyle(.orange)}
                    else if !plan.operations.isEmpty {
                        Button("전체 검토 · 미리보기"){chat.review=true}
                    }
                    if !plan.highlights.isEmpty {Button("하이라이트 후보 보기"){editor.desk = .ai}}
                    buttons(stale:editor.aiPlanIsStale || conform.issue != nil || plan.enabledOperationCount==0)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }
    }
    private func label(_ op:AIEditOperation)->String{
        var title=op.badgeTitle
        if let range=op.reviewRange {title+=" "+VideoEditorModel.formatTimestamp(range.start)+" – "+VideoEditorModel.formatTimestamp(range.end)}
        if case .setSpeed(_,_,let rate)=op.kind {title+=" · \(rate)×"}
        return title
    }
    private func buttons(stale:Bool)->some View {
        HStack{
            Button("버리기"){chat.dismissProposal(editor)}
            Spacer()
            Button("타임라인 적용"){chat.apply(editor,app:app)}.buttonStyle(.borderedProminent).disabled(stale)
        }.disabled(disabled)
    }
}
