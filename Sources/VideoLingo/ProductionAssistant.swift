import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import VideoLingoCore

@MainActor @Observable final class ProductionAssistant {
var brief:ProductionBrief {didSet{if brief != oldValue{invalidate()}}}
var music:AudioBGMTrack? {didSet{invalidate()}}
var extra:[VideoClipSegment]=[] {didSet{invalidate()}}
var lyrics:[EditableSubtitleCue]=[] {didSet{invalidate()}}
var includeMain=true {didSet{invalidate()}}
var useOverlay=false {didSet{invalidate()}}
var source:VideoEditProject?
var cut:ProductionCut?
var status=""
var busy=false
var query=""
var player:AVPlayer?
var previewing=false
@ObservationIgnored private var task:Task<Void,Never>?
init(_ theme:ProductionTheme,editor:VideoEditorModel){
brief = .init(theme)
music=editor.project.mixTracks.first{!$0.isMuted && $0.volume>0 && $0.linkedVideoID==nil}
useOverlay=theme.montage && editor.project.overlayClips.contains{!$0.isImage}
}
func stop(){
task?.cancel();task=nil;busy=false;player?.pause();player=nil;previewing=false
}
func invalidate(){stop();cut=nil;source=nil;status=""}
func change(_ theme:ProductionTheme){
let old=brief
var b=ProductionBrief(theme)
b.title=old.title;b.aspect=old.aspect
brief=b
}
func inputs(_ p:VideoEditProject)->VideoEditProject{
var work=includeMain ? p:VideoEditProject(id:p.id,title:p.title,mediaBin:p.mediaBin)
if brief.theme.montage && useOverlay{
for item in p.overlayClips where !item.isImage{
work.clips.append(.init(sourcePath:item.sourcePath,sourceDuration:item.sourceDuration,sourceStart:item.sourceStart,sourceEnd:item.sourceEnd))
}}
work.clips+=extra
return work
}
func prompt()->String{
let length=brief.length>0 ? brief.length:(music?.effectiveDuration ?? 0)
return brief.theme.prompt+(length>0 ? ". Target duration \(Int(length)) seconds.":"")+(brief.title.isEmpty ? "":" Theme: "+brief.title)
}
func copyPrompt(){
NSPasteboard.general.clearContents()
NSPasteboard.general.setString(prompt(),forType:.string)
status="음악 프롬프트를 복사했습니다. Suno에 붙여넣으세요."
}
func audition(){
guard let music else{return}
if previewing{player?.pause();previewing=false;return}
player=AVPlayer(url:URL(fileURLWithPath:music.sourcePath))
player?.seek(to:CMTime(seconds:music.sourceStart,preferredTimescale:600))
player?.currentItem?.forwardPlaybackEndTime=CMTime(seconds:music.sourceEnd,preferredTimescale:600)
player?.play();previewing=true
}
enum Media{case audio,video,lyrics}
func choose(_ kind:Media){
let panel=NSOpenPanel()
panel.allowsMultipleSelection=kind == .video
switch kind{
case .video:panel.allowedContentTypes=[.movie,.video]
case .audio:panel.allowedContentTypes=[.audio,.movie,.video]
case .lyrics:panel.allowedContentTypes=["srt","vtt"].compactMap{UTType(filenameExtension:$0)}
}
guard panel.runModal() == .OK else{return}
load(panel.urls,kind)
}
func load(_ urls:[URL],_ kind:Media){
guard !urls.isEmpty else{return}
stop();busy=true;status="파일 확인 중…"
task=Task{
do{
if kind == .lyrics{
let str=try String(contentsOf:urls[0],encoding:.utf8)
let cues=SubtitleParser.parse(str).map{EditableSubtitleCue(startTime:$0.startTime,endTime:$0.endTime,text:$0.text)}
guard !cues.isEmpty else{throw ProductionCut.Failure("자막 시간 정보를 읽지 못했습니다.")}
lyrics=cues
}else{
var videos=[VideoClipSegment]()
for url in urls{
let asset=AVURLAsset(url:url)
let length=try await asset.load(.duration).seconds
guard length.isFinite,length>=0.5,try await !asset.loadTracks(withMediaType:kind == .video ? .video:.audio).isEmpty else{throw ProductionCut.Failure("\(url.lastPathComponent) 파일의 트랙 또는 길이를 확인하세요.")}
try Task.checkCancellation()
if kind == .audio{music = .init(sourcePath:url.path,sourceDuration:length);return}
videos.append(.init(sourcePath:url.path,sourceDuration:length))
}
extra+=videos
}
}catch{if !Task.isCancelled{status=error.localizedDescription;busy=false}}
}
}
func build(_ e:VideoEditorModel){
let original=e.project,work=inputs(original)
let settings=brief,song=music,cues=lyrics
invalidate()
guard !work.clips.isEmpty else{status="먼저 영상 파일을 담아 주세요.";return}
if settings.theme == .music && song==nil{status="음악을 추가하면 곡 길이와 박자에 맞춰 편집합니다.";return}
busy=true;status="소스 확인 및 리듬 분석 중…"
task=Task{
do{
for path in Set(work.clips.map(\.sourcePath)) where !FileManager.default.fileExists(atPath:path){throw ProductionCut.Failure("원본 파일이 없습니다. "+URL(fileURLWithPath:path).lastPathComponent)}
var times=[Double]()
if let song{
guard song.effectiveDuration>=0.2,try await !AVURLAsset(url:URL(fileURLWithPath:song.sourcePath)).loadTracks(withMediaType:.audio).isEmpty else{throw ProductionCut.Failure("음악 트랙을 확인하세요.")}
if settings.theme.montage{
var analysis=work
analysis.bgmTrack=song;analysis.bgmTrack?.isMuted=false;analysis.bgmTrack?.volume=1
analysis.bgmTrack?.timelineStart=0;analysis.audioTracks=[]
let profile=await GraphicTools.profile(for:.init(.add,kind:.pulse),project:analysis,existing:nil,at:0)
let offsets=(profile?.audioBeats ?? []).filter{$0>=song.sourceStart && $0<song.sourceEnd}.map{($0-song.sourceStart)/song.playbackRate}
let target=settings.length>0 ? settings.length:(settings.theme == .music ? song.effectiveDuration:work.totalDuration)
if !offsets.isEmpty{
var base=0.0
while base<target{
try Task.checkCancellation()
times+=offsets.map{$0+base};base+=song.effectiveDuration
}
}
}}
try Task.checkCancellation()
let result=try ProductionCut.make(source:work,brief:settings,music:song,beats:times,lyrics:cues)
guard e.project==original else{throw ProductionCut.Failure("타임라인이 바뀌었습니다. 다시 구성하세요.")}
source=original;cut=result;busy=false;status=""
e.editChat.say("\(settings.theme.rawValue) 초안이 준비됐습니다. \(result.output.clips.count)컷, \(String(format:"%.1f",result.output.totalDuration))초입니다. 미리보기 후 적용하거나 별도 MP4로 저장할 수 있습니다.")
}catch{if !Task.isCancelled{busy=false;status=error.localizedDescription}}
}
}
func apply(_ editor:VideoEditorModel){
guard let cut,source==editor.project,!editor.isExporting else{status="현재 편집 상태에 맞춰 다시 구성하세요.";return}
guard editor.commitProject(cut.output,rebuildComposition:true,targetTime:0) else{status="잠긴 트랙과 연결된 음성을 확인하세요.";return}
editor.selectedClipID=cut.output.clips.first?.id
editor.selectedGraphicID=nil
editor.editChat.production=nil
editor.editChat.say("타임라인에 적용했습니다. 실행 취소 한 번으로 이전 편집을 복원할 수 있습니다.",canUndoAction:true)
}
func save(_ editor:VideoEditorModel){
guard let cut,source==editor.project,!editor.isExporting else{return}
let panel=NSSavePanel()
panel.allowedContentTypes=[.mpeg4Movie]
panel.nameFieldStringValue=cut.output.title.replacingOccurrences(of:"/",with:"-")+"-"+brief.theme.rawValue+".mp4"
guard panel.runModal() == .OK,let url=panel.url else{return}
let paths=editor.project.clips.map(\.sourcePath)+cut.output.clips.map(\.sourcePath)+cut.output.mixTracks.map(\.sourcePath)+editor.project.overlayClips.map(\.sourcePath)
guard !paths.contains(where:{URL(fileURLWithPath:$0).resolvingSymlinksInPath()==url.resolvingSymlinksInPath()}) else{status="원본과 다른 파일명을 사용하세요.";return}
editor.startExport(to:url,draft:cut.output)
}
}

extension EditChat {
func productionRequest(_ text:String,editor e:VideoEditorModel)->Bool{
let s=text.lowercased().filter{$0.isLetter || $0.isNumber}
if let theme=ProductionTheme.detect(text){
let state=production ?? ProductionAssistant(theme,editor:e)
if state.brief.theme != theme{state.change(theme)}
production=state
_ = state.brief.configure(text)
say("\(theme.rawValue) 제작을 시작합니다. "+theme.guide+". 원본 타임라인을 유지한 채 별도 초안을 만듭니다.")
state.build(e)
return true
}
guard let state=production else{return false}
if ["제작취소","테마취소","제작닫기","초안버리기","취소"].contains(s){state.stop();production=nil;say("초안을 닫았습니다.");return true}
if state.busy{say("파일과 박자를 확인 중입니다. 중지는 제작 패널에서 선택하세요.");return true}
if ["음악추가","음악선택","음악가져와","노래선택"].contains(s){state.choose(.audio);return true}
if ["영상추가","영상선택"].contains(s){state.choose(.video);return true}
if ["가사추가","가사선택"].contains(s){state.choose(.lyrics);return true}
if s.contains("프롬프트"){say(state.prompt());return true}
if s.contains("미리보기") || s=="보여줘"{
if let cut=state.cut,state.source==e.project{e.pause();e.deskMedia.render(cut.output,ripple:e.rippleSubtitles)}else{say("먼저 초안을 구성하세요.")}
return true
}
if ["적용","적용해줘","타임라인에적용해줘","초안적용","타임라인적용"].contains(s){
say("현재 트랙을 초안으로 교체합니다. 아래 ‘타임라인 적용’에서 확인하세요.");return true
}
if s.contains("내보내") || s=="저장해줘"{state.save(e);return true}
if s.contains("다른버전"){state.brief.variant+=1}
else if !state.brief.configure(text) && !["만들어줘","시작","다시만들어줘","초안생성","초안만들어줘","진행해줘"].contains(s){
say("제작 중에는 ‘제목은 여름 여행’, ‘세로 30초’, ‘빠르게’, ‘다른 버전’, ‘미리보기’라고 말해 보세요. 일반 편집은 제작 패널을 닫으면 돌아옵니다.")
return true
}
state.build(e);return true
}
}
