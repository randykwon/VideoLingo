# VideoLingo

[English](README.md) | [한국어](README.ko.md)

VideoLingo is a Swift macOS app that plays MP4 videos while a separate XPC process performs local speech recognition (STT), multilingual translation, and translated-speech generation. Results are saved to SQLite chunk by chunk, so work can resume after you quit the app or a job fails.

> The app's interface is only partly translated into English. Where a menu or button still appears in Korean, this document gives its Korean name in parentheses.

## Features

- MP4 playback based on `AVPlayer`
- Asynchronous AI processing in an XPC service
- Audio extraction in 30-second chunks
- Local Whisper Large v3 STT with WhisperKit/Core ML and automatic model downloads
- Optional local STT with Cohere Transcribe 2 (8-bit, MLX): 14 languages, word timings, and speaker separation with SpeakerKit
- **Separate Speakers** (화자 나누기, optional, off by default): Listens to the whole video once on this Mac and marks who said each caption line. After transcribing, it compares the captions with the voices, listens again only to missed speech and lines that mix two people, and then translates (can be turned off). Finished videos can be refined from the speaker menu. Works for single and batch translation and for captions transcribed by a remote worker. You can rename speakers, correct individual lines, and leave the labels out of exported SRT files. Similar voices may be merged, and videos longer than 4 hours are skipped.
- **STT and translation on distributed workers** (optional, local by default): In translation mode, the **STT · Translation LLM** card lets you set STT and translation separately to **Remote** (원격) or **Local** (로컬). With Remote, connected workers share the video section by section, and another worker takes over if one fails. Workers use their own installed models instead of the one chosen on this Mac. If no worker is available, the app says why instead of silently using this Mac, and starting again resumes the job. Batch translation keeps using its own server selection. To label speakers in remotely transcribed captions, turn on **Separate Speakers**.
- **Match Speakers** (화자 맞추기 · 인물 등록…): One window for both translation and edit modes, in two steps: check who each speaker is, then choose their dubbing voice. **Rematch Every Line** listens to every line, groups the voices into the number of people you give (or finds the number itself), and uses lip movement to connect each voice to a face. Lines that stay unclear can be sent to the editing AI together with the surrounding conversation (can be turned off; if the editing AI is an outside service, those lines are sent there). Merge speakers who are the same person, undo step by step inside the window, and cancel to discard everything. Nothing changes until you press **Save** or **Save and Dub**. Named people can be added to the Face Bank with their face and voice. When a match is uncertain, it says so. If the face search splits one person into several faces, an image-reading model (Qwen3-VL 4B, installed on a worker from Manage Workers; Gemma 3 4B is used only if you choose it, because it often takes different people for the same person) checks only the doubtful pairs and merges them; faces seen in the same frame are never merged, and face pictures go only to workers you added. **Face & Voice Comparison > Compare the Models on This Video** measures both models on faces whose answer is already known. Voiceprints come from the model on this Mac. To use the worker's model instead, install **Voice Identification (ReDimNet2)** in Manage Workers and turn on **Tell voices apart with ReDimNet2 on a worker**; if it does not answer, the model on this Mac is used. **Show voiceprint error rates** compares both on lines whose speaker is known from lip movement. Matching goes from faces (AI merges duplicates) to voiceprints to the transcript's speakers. When you confirm a name and save, the voiceprint is kept in the People bank with the face, so later videos can recognize someone by voice even off screen.
- On-device translation based on macOS Foundation Models
- Translated speech based on TTSKit/Qwen3-TTS with automatic model downloads
- `dubbed-<language>.mp4` output that lowers the original audio and mixes in the translated speech
- SQLite WAL and chunk-level transactions
- SQLite busy timeout, lock retries, connection reuse, and protection against running the same job twice
- Reuse of finished STT when adding only a new language or TTS
- Translated caption overlay in the player
- Player captions that you can drag with the mouse, with a saved color
- Theater view that shows only the video in full screen
- SRT export

## Watch videos in a browser over Wi-Fi

1. In the Mac app, open **File → Share Videos to the Web…** (파일 → 웹으로 영상 공유…) or **Settings → LLM Server → Streaming Web Server**. In Settings, choose the scope and network, then use **Start Server** and **Stop Server** to control it directly. The Wi-Fi button in the video library shares the current list.
2. Choose what to share: the open video, the whole active library, or selected files. Check the network and the list, then click **Start Sharing** (공유 시작).
3. On a laptop on the same network, open the full link, or scan the QR code with an iPad camera. The Mac may need permission for incoming connections and local network access. The connection may fail on networks that block traffic between devices, such as guest Wi-Fi.
4. In **All Folders**, browse the root folders registered on the Mac and their subfolders. Click the path to move up. Turn off **Include Subfolders** (하위 폴더 포함) to show only the videos directly inside a folder. Search, translation filters, and resume work together within each folder.

After choosing a video, pick the original or a translated language and click a transcript line to jump to that time. For captions that are still being processed, use **Refresh Captions** (자막 새로 고침) to read them again. If a video does not play, choose **Playback and Caption Settings → Prepare Compatible MP4** (재생 및 자막 설정 → 호환 MP4 준비) to ask the Mac to convert it with FFmpeg. Temporary files are made one at a time and the original is kept. Resume positions are stored in the browser.

The **fixed address** is `http://vautolang.local:54917/` followed by a path unique to this Mac. Use **Copy Link** in the sharing window to bookmark the full URL. The same link is used the next time you share, even after you stop sharing or quit the app. The default network, **All Networks**, accepts connections on both wired and Wi-Fi addresses; you can also pick a specific network. For devices that cannot find the Bonjour name, copy the link with the IP address button in the sharing window or **IP Address** in Settings. The address in an IP link can change with your router's DHCP assignment. If the fixed port is in use, the app shows an error instead of switching to another port.

Sharing uses the file list as it was when sharing started. It continues after you close the window, and connections end when you quit the app or choose **Stop Sharing** (공유 중지). Anyone on the same subnet who knows the private link can also view and save the videos and transcripts you share later. To invalidate the old link, stop sharing and choose **Reissue Link** (링크 재발급). Content is served over HTTP, so use it only on private networks you trust.

## Multitrack editing on macOS

In **Timeline → Channel Manager** (타임라인 → 채널 관리), select several video and audio files or drag them onto each area. Video channels use empty PiP corners first so that they do not overlap. You can hide only the video or mute only the sound, and trim or split each track at the playhead. Audio solo applies only to added audio channels; the main voice and BGM are kept. Solo and hidden states are saved and applied to exports.

**Several clips on one track.** You can place several clips on a single added video or audio track.

- Choose **Add Clip to This Track…** (이 트랙에 클립 추가…) in the **…** menu next to the track name, or drop files onto the row. Several files are placed one after another. Added video clips follow the track's on-screen layout.
- Split pieces stay on the same track. Drag a clip to another row to move it to that track, or drag it past the top or bottom row to create a new track.
- Clips on the same track never overlap. A clip dropped on an occupied position snaps to the nearest gap; if there is no room, a new track is created.
- Hide, solo, reorder, and delete track apply to the whole track. Layout, volume, fades, and speed apply to each clip. The row's mute button mutes the whole track, and the clip's right-click menu mutes only that clip.

Add video, audio, and subtitles from the timeline's **Add Track** (트랙 추가) menu. You can also drag files from Finder, the media bin, and the video and BGM libraries.

### Video index and step-by-step AI editing

**Video Index · Step-by-Step AI Editing** (영상 색인 · 단계별 AI 편집) in the **AI** tab edits long footage with an LLM without cutting any of the source out of consideration.

- **Video index** (영상 색인): Splits the source into 4–20 second shots in which the same person keeps talking (20 seconds or less where nobody speaks), and creates a "shot card" for each with dialogue, speaker, visual description, shot size, number of people, and picture quality (blurry, dark, black screen). Results are saved in the project and also passed to the existing AI editing instructions as visual descriptions (SHOT LOG).
- **Look at the picture (vision LLM)** (화면 보기): For each shot, sends an image that joins three frames (start, middle, end) to a model that reads images (Qwen2.5-VL, Gemma 3, GPT-4o, and so on) and gets a description in Korean. You can name a different model on the same server as the editing LLM. If the model cannot read images, Apple Vision (scene classification, face count, brightness) is used instead. Automatic B-roll placement also matches these descriptions with the dialogue.
- **Step-by-step AI editing** (단계별 AI 편집): ① Select: shot cards are sent in several batches that fit the model's input limit, and the LLM gives each usable shot a score (0–100), a role (hook, key point, context, closing, visuals), and a reason. ② Compose: the chosen shots are arranged into an opening, body, and ending, and long shots are narrowed to the part to use. ③ Refine: if the result is more than 10% over the target length, body shots with the lowest scores are removed first. The result is applied to the timeline (undo with ⌘Z) and also saved as a variation. Click the reason on a shot to jump to it. Captions move along with their source times; V2 overlays are removed because their positions no longer match.
- **Review and approve proposals** (제안 검토·승인): Step-by-step AI editing is shown as a proposal rather than applied immediately. Each shot lists its role, score, reason, and dialogue. You can switch shots off with a checkbox, reorder them with ▲▼, or add candidates that were left out. Click a shot to preview it. **Apply** (적용, ⌘Return) assembles only the enabled shots in this order.
- **Self-review** (결과 자기 검토): The LLM looks at the assembled cut again as a supervising editor and suggests up to four fixes: remove, move, trim (aligned to sentence boundaries), or replace. Rules first find cuts that start or end mid-sentence, jump cuts within the same picture, shots under 1.5 seconds, quality warnings, and results over or under the target length, and pass them along. Vision models also see the frames around each cut. You can choose the number of rounds (none, or 1–3); it stops at a score of 85 or higher or when there is nothing to fix. After adjusting a proposal, use **Review Again** (다시 검토) for another pass.
- **Chat with the editing assistant** (편집 조수와 대화): Give spoken-style instructions such as "cut the first 2 seconds", "make this caption shorter", or "1.5x speed from here". The playhead position, selected clip and caption, nearby dialogue, visual descriptions, and earlier conversation are sent together, and edits are applied along with the reply (undo with ⌘Z or **Undo This Edit**, 이 편집 되돌리기). Questions only get an answer.
- **Editing helper (edit by chat)** (편집 도우미): The chat agent in the editor. Its tools are defined in one place (`EditAgentCatalog`), which generates the prompt, the response JSON schema, and the examples together; if the server supports it, the format is enforced as a grammar. Dialogue (captions) is sent with its times, so you can refer to content, for example "keep only the anchor's greeting" or "add a clapping sticker when they mention AI". For long dialogue, only lines related to the request and playhead are sent, and the model can look up more with `search_transcript`, `find_shots`, and `list_clips` (up to twice) before choosing editing tools. What it looked up is shown in the chat as evidence. All cuts, keeps, and speed changes within one request are applied at once, based on timeline times at the moment of the request; later stickers and moves are shifted to the new times. You can also ask for caption fixes, captions at specific times, auto zoom, and moving stickers.
- **Proactive suggestions** (능동 제안): Each time the edit changes, the agent checks it on its own (`EditAgentAnalyst`) for slow openings, filler words, repeated lines (retakes), silent gaps, pictures that stay the same too long, reactions at laughs, captions that are hard to read, and vertical shorts that are too long, and shows suggestion cards. Each card has apply, show position, and hide actions, and "Apply All" (모두 적용) applies everything at once so that a single ⌘Z undoes it. Before running, it checks whether a cut falls mid-speech; afterward it compares before and after (`EditAgentVerifier`) and reports when the length did not shrink, almost everything was cut, tiny clips were left, captions were pushed past the end, or captions overlap. Cuts closer than 0.4 seconds are merged so that no flickering fragments remain. For requests like "just polish it", the LLM gets the check results through the `review_edit` lookup and picks edits. You can turn this off with "Proactive suggestions" (능동 제안) in the chat.
- **Find videos by face** (얼굴로 영상 찾기): In the **People** (인물) tab, click **Pick a Face on Screen** (화면에서 얼굴 지정) or drop a photo. The app checks every video in the timeline and media bin and lists the video number, clip number, and times where that person appears. Click a time to go there; scenes that are not on the timeline are added to the end of V1. You can also use **⋯ → Find Videos with This Face** (이 얼굴이 나오는 영상 찾기) in the people list. Videos that were already checked are not read again when you look for another face. Installing the dedicated face model (SFace) makes this much more accurate. You can measure accuracy with `Tests/FaceIndexScore`.
- **People bank** (인물 뱅크): Scanning a video in the **People** tab saves the faces found, and later scans of other videos recognize the same people and name them. In **Open…** (열기…), you can name people, merge duplicates, add faces from photos, and find videos with a person. Automatic saving works only when the dedicated face model is installed, and can be turned off with a checkbox. Confirming names with the **Register People** (인물 등록) button in edit mode (in the Subtitles and People tabs, under dubbing, and above the timeline in wide windows) also registers voices: dubbing then uses that voice for speakers with the same name, and the AI edit chat knows when that person speaks and appears. Faces and voice details are stored only on this Mac, in `~/Library/Application Support/VideoLingo/FaceBank`.
- **Enforced output format**: Requests for AI edit plans, shot selection and composition, visual descriptions, and B-roll matching include a JSON schema (`response_format: json_schema`), so llama.cpp, Ollama, LM Studio, vLLM, and OpenAI enforce the format as a grammar. Servers that reject schemas are remembered and receive requests without one.

### Auto zoom and moving stickers

**Auto Zoom · Moving Stickers** (자동 줌 · 움직이는 스티커) in the **AI** tab adds shorts and variety-show effects in one step. Both can be undone with ⌘Z.

- **Auto zoom in and out** (자동 줌인·줌아웃): Finds exclamation marks, emphasis words (진짜, 대박, 핵심…), laughter (ㅋㅋ, 하하), questions, and numbers in visible captions, and adds zooms starting with the highest scores. Zooms are at least 3 seconds apart and you can set how many per minute. At cuts where the speaker changes, the zoom is released (zoom out). Zooms are stored as clip keyframes, so they look the same in preview and export and can be edited in the clip settings. Clips that already have keyframes change only if you turn on **Overwrite Existing Keyframes** (기존 키프레임 덮어쓰기).
  - **Punch zoom** (펀치 줌): moves in quickly to 1.18x and back out.
  - **Smooth zoom** (부드러운 줌): pushes in slowly to 1.1x.
  - **Variety zoom** (예능 줌): bounces in to 1.32x with a slight tilt.
- **Moving stickers** (움직이는 스티커): Places one of 12 emoji or 6 Korean text stickers (ㅋㅋㅋㅋ, 헉!, 대박, 꿀팁, 실화?, 구독) at the playhead. Choose pop, bounce, shake, float, slide in, or heartbeat motion, then set the position and length. Turn on **Sound Effects** (효과음) to add a matching built-in sound (pop, ding, boom, whoosh…) to an audio track at the same time. Stickers can be dragged in the preview and are drawn in exports.

### Broadcast editing and delivery

**Broadcast Delivery Master** (방송 납품 마스터) and **Broadcast Editing Tools** (방송 편집 도구) in the **Export** (내보내기) tab help you meet broadcasters' delivery requirements.

- **Broadcast delivery master**: Normalizes the edit in two passes to a standard loudness (Korean terrestrial and ATSC -24 LKFS ±2, EBU R128 -23 LUFS, OTT -16 LUFS) and limits true peak. It conforms to legal color range (16–235), standard frame rates (including 29.97 drop frame), and 1080/UHD sizes, and saves as **ProRes 422 HQ (.mov)**, **XDCAM HD422 50Mbps (.mxf)**, or **H.264 50Mbps (.mp4)**. The start timecode is 01:00:00:00. FFmpeg is required.
- **QC check** (QC 검사): Checks the delivery file for integrated loudness and true peak, black frames, frozen frames, silence, out-of-range brightness, and photosensitive flashes (more than 3 per second; a simplified check based on average screen brightness). It also checks flash frames on the timeline and caption rules. Results are saved with timecodes as `.qc.txt`; click a problem in the list to jump to it.
- **Finishing** (편집 마감): Aligns cuts to frame boundaries and adds a short audio crossfade to every cut. It uses a J-cut (next sound first) when the scene changes and an L-cut (previous sound continues) when dialogue crosses the cut, and hides jump cuts from the same source by alternating a 112% zoom. It applies to both preview and export and can be undone with ⌘Z.
- **Apply caption rules** (자막 규칙 적용): Conforms captions to characters per line (16 for Korean, 42 for English), two lines at most, a minimum duration (0.83 seconds), a 2-frame gap between captions, and positions inside title safe. Long captions are split where the meaning is not broken, based on Korean endings, dependent nouns, and conjunctions. If speech recognition provided word times, the split uses the actual spoken times; otherwise time is divided by character count.
- **Split long captions by meaning** (긴 자막 뜻에 맞게 나누기): The editing model only decides where to break (`|`); the app counts characters and time. Only pieces that do not fit on a line are asked about again, and answers that change the text are discarded. Without a model, the app's own rules are used. You can also ask in chat to split long captions by meaning.
- **Lower thirds** (인물 하단 자막): Uses `name | title` in the caption's speaker field to show a name caption at the lower left for 4 seconds when a person first appears, and again when they return after more than 5 minutes.
- **FCPXML and EDL**: Saves FCPXML 1.10 (J/L-cuts, speed, zoom, connected clips for split screen and PiP) and a CMX3600 EDL (video and audio events, dissolves) together with SRT, so you can continue from the original media in Final Cut Pro, DaVinci Resolve, Premiere, or Avid.
- **Safe areas** (안전 영역): Draws action safe (93%) and title safe (90%) borders on the preview.
- **Choose dubbing voices by comparing with the original** (원본과 비교해서 목소리 고르기, the second step of Match Speakers): For each speaker, shows the face seen while they talk (an estimate you can correct), plays their original lines, and plays the six dubbing voices alone or right after the original. Marks the voice closest in pitch and can make samples that read the same line. Works in translation and edit modes. Speakers without a chosen voice get a male or female voice from their original pitch, and speakers whose lines seem to mix men and women are marked. The original voice is not cloned. Lines a worker speaks too high or too low are spoken again and evened out, so each speaker keeps one voice.
- **Dub Some Speakers Again…** (일부 화자만 다시 더빙…): After dubbing, remake only the speakers you select, in translation or edit mode. Change a voice to use it, or keep it to get a different reading in the same voice. Other speakers keep the speech already made. Translation mode saves a new dubbed video next to the earlier one; edit mode keeps clip positions and volumes and can be undone with ⌘Z. You can also right-click a dubbing clip and choose **Remake All Dubbing for This Speaker**.
- **Find videos that do not play** (재생 안 되는 영상 찾기): Opens the start and the end of every library video and lists files that are empty, unreadable, show no picture or are cut off. Select the ones you do not need and move them to the Trash. Files on a disconnected drive are never offered for deletion. Open it from the File menu or the library folder menu.
- **Batch-translate only while the Mac is idle** (맥을 쓰지 않을 때만 번역): When turned on, batch translation runs after the mouse has not moved for 5 minutes. Keyboard input and video playback do not count as use. It stops as soon as the mouse moves again and continues from the saved results the next time the Mac is idle. The switch is in the batch translation window and in Settings › General.
- **Show numbers and places as graphics** (숫자·장소를 그림으로): When dialogue mentions numbers, comparisons, or places, shows a ratio chart, comparison bars, a rising number, or a map pin at that moment instead of text. The editing model chooses only the type of graphic and its labels; values come only from numbers in the captions. For places, matching B-roll in the media bin is used first. In chat, ask to show numbers and places as graphics instead of text.
- **Automatic B-roll** (B-Roll 자동 배치): Places material classified as B-roll in the media bin on V2 as a full cover. The original dialogue is still heard, and the B-roll's own sound sits at -18dB with short fades at both ends.
  - **Dialogue matching:** matches captions with scene tags and file names (for example, "공장" ↔ factory). If an editing LLM is set up, the LLM pairs dialogue with material. Untagged material is first analyzed with Apple Vision.
  - **Jump-cut covering:** cuts joined from the same source are covered with B-roll and their zoom is removed. If nothing matches, the zoom stays.
  - **Long-shot variety:** if one picture lasts more than 14 seconds, one B-roll clip is added in the middle.
  - **Placement rules:** clips last 2–6 seconds and are at least 2 seconds apart. The first 3 seconds, the 2 seconds after a new person appears, and lower thirds are never covered. The same scene is not reused within 45 seconds.
  - Running it again replaces the earlier automatic B-roll, and ⌘Z undoes it. The QC check also reports B-roll that is too short (under 1.5 seconds) or too long (over 8 seconds) and repeated scenes.

### Automatic multicam editing (Edit Director)

Click **Edit Director** (편집 감독) in the multicam monitor to create camera cuts automatically. After checking the result, click **Apply to V1 Timeline** (V1 타임라인 반영) to add the cuts and the split-screen, PiP, and four-way layouts to the timeline. You can undo with ⌘Z.

- **Dialogue direction**: Finds the speaker from each camera's sound level and decides cuts per caption line. The editing LLM turns requests such as "fast, like a talk show" into cut speed, speaker focus, reactions, and amount of split screen, and picks lines to emphasize. Cut positions are decided by editing rules rather than the LLM: show the speaker, avoid shots that are too short or too long, and avoid repeating the same camera. If no LLM is available, cuts follow the rules of the chosen style (interview, talk show, tension, documentary).
- **Reaction splits**: Analyzes listeners' facial movement at 1-second intervals and shows big laughs or nods as reaction cuts or a split screen with the speaker. The first run takes time to analyze.
- **Critic review**: Checks for sections where the speaker is hard to see, monotonous rhythm, too many splits, reliance on one camera, and rapid back-and-forth cuts, re-cuts up to twice, and uses the best result. The critic's comments appear in the panel.
- **Music montage**: Finds the tempo from the reference camera's sound and cuts on each bar. Quiet bars use a single view, louder ones a two-way split, and the climax grows to a four-way split.
- **Multilingual multi-view**: Moves the captions of applied side-by-side sections to the **speaker's side** (말하는 사람 쪽) or **by language** (언어별 좌우: original on the left, translation on the right). **Center (default)** (가운데 (원래대로)) restores the original position. This applies to preview, export, and ASS subtitles.

**Separating audio from video.** Right-click a main or overlay video clip and choose **Detach Audio** (음성 분리). The video is muted, and an audio track that keeps the trimmed range and playback position is added from A2 onward. If the video was already muted, the new track is muted too; turn it on with the speaker button.

- Drag an audio block to move it. Right-click it or use the track's **…** menu to adjust speed, volume, and fades. With repeat off and the playhead inside the block, you can split it or trim either end.
- **Save Audio Only…** (음성만 저장…) saves the selected range once as M4A. It leaves out the timeline start delay, mute, and repeat. In video exports, audio plays only until V1 ends.
- **Restore Original Audio** (원본 음성 복원) deletes every audio piece detached from that video and restores the video's previous mute setting. **Delete Clip** (클립 삭제) deletes only the selected audio and leaves the video muted. Both can be undone with ⌘Z.

| Drop on | What happens |
| --- | --- |
| V1 · A1 | Inserts the video at the nearest clip boundary. Dragging an existing clip changes the order. |
| Preview or a video overlay row | Adds a video or image. On an overlay row it joins that track; on the preview it becomes a new PiP track at the playhead. |
| Audio or BGM row | On an added audio row, files are appended to that track. On the BGM row, each file gets a new track. Video files contribute only their sound. |
| Ruler or caption row | Adds SRT or VTT files as a new caption track at their original times. |

Drag a video layer left or right to change its start time, or up and down to move it to another track. Higher tracks appear in front. In the preview, you can drag a PiP to any of the four corners. Drag added audio left or right to set its start time, and adjust mute, volume, and repeat at the left of the row. Edits can be undone with ⌘Z.

V1 determines the total length. Added tracks are combined into one video and one mixed audio track on export. Combining several videos requires FFmpeg. MP4 export supports H.264, HEVC, AV1, and VP9. AV1 and VP9 need FFmpeg's `libsvtav1` and `libvpx-vp9` encoders respectively.

### Audio transitions between clips

Choose the effect and length in **Edit → right-click the later clip on V1 → Audio Transition** (편집 → 음향 전환), or at a boundary in the **FX · Transitions** (FX · 전환) row. For boundaries with a video transition, right-click the transition block. A teal mark shows a boundary with an audio transition.

- **Dip and rise** (줄였다 키우기) lowers the sound at the boundary to silence or 30% of the original volume, then raises the next sound. A 1-second transition uses 0.5 seconds on each side by default.
- **Crossfade** (크로스페이드) overlaps both sounds. A **J-cut** (J컷) plays the next sound before its picture, and an **L-cut** (L컷) continues the previous sound past the picture change. These use the spare media beyond the trim points, so sound you trimmed off may be heard. If there is no spare media or the speed was changed, a fade through silence is used instead.
- **Fade out previous only** (앞 소리만 줄이기) and **Fade in next only** (다음 소리만 키우기) fade one side. Detached audio tracks and BGM are not affected.
- Select the later clip and use **Clip → Audio Transition** (클립 → 음향 전환) to adjust the length and preview volume. Short clips limit the length automatically. The mpv preview does not support overlapping the two sounds.
- **Apply to All** (전체 적용), or right-click the **FX · Transitions** header → **All Audio Transitions** (전체 음향 전환), replaces the existing fades and J/L-cut settings at every internal boundary. A single ⌘Z restores them.

### Main video editing and multi-view compilations

- Choose several files in **Channel Manager → Add Main Video…** (채널 관리 → 메인 영상 추가…) or drop them on V1 to join them in order. Existing added videos can be **moved to the end of V1** (V1 끝으로 이동) in the order you check them. They stay muted unless you choose to turn on the original sound. Detached audio stays where it is.
- In **Switch View from Here** (여기부터 화면 전환), choose V2 or higher to show one of the overlapping videos in full screen. Choose V1 to return to the main video. The switch applies from the playhead to the end of each clip; audio and images are kept.

In **Edit → Multi-View → AI Auto Edit** (편집 → 멀티 보기 → AI 자동 편집), select 2–8 videos. With an 8-minute and a 12-minute video, the lengths are:

| Length | Result | Recommended for |
| --- | --- | --- |
| Full source (원본 전체) | 20 minutes | Uses every part of each video once and keeps each video's own order. |
| Simultaneous (동시 촬영) | 12 minutes | Alternates between videos shot at the same time. If they started at different times, align each video's IN point and turn on **Use IN–OUT Range Only** (IN–OUT 구간만 사용). |
| Highlights (하이라이트) | Up to a target of 5–600 seconds | Picks only the main scenes within the chosen IN–OUT ranges. |

**Full source** and **Simultaneous** use the whole files by default. Turning on the IN–OUT option recalculates the length from the selected ranges. In Simultaneous mode, keeping the longest video's audio means only the picture changes. To keep the sound in sync, reordering and deleting are locked on the review screen.

- **Even alternation** (균등 교차) mixes evenly according to each source's progress. **Rhythmic alternation** (리듬 교차) alternates short and long cuts. **Dialogue-focused** (대화 중심) moves cut points to the end of the nearest existing caption.
- The switching interval can be 1–60 seconds. It is adjusted to the length and number of videos, with up to 480 cuts for Full source.
- With an LLM, representative frames from up to four sections per video are analyzed on the Mac. File names, scene descriptions, part of the existing captions, and your instructions are sent to the editing LLM to rank scenes. Full source and Simultaneous can also run on rules alone with the LLM turned off.
- After **Create Edit Plan** (편집안 생성), check the cuts in the preview. **Save Compilation as MP4…** (합본만 MP4로 저장…) saves video and audio separately from the current project. **Append to End of V1** (V1 끝에 이어 붙이기) lets you keep refining in the editor.

### Choosing the editing LLM

In **Settings (⌘,) → Editing LLM** (편집용 LLM), choose the app's own server, the shared app settings, or an external API without opening a video. This shares its settings with **AI Auto Edit → gear icon** in edit mode, and changes apply automatically to every editing window.

In **AI Auto Edit → gear icon → Local Models · Server Manager → Editing LLM** (자체 모델 · 서버 관리 → 편집용 LLM), download a GGUF model or add a local file, then click **Apply to Editing** (편집에 적용). The translation server (18883) and editing server (18884) manage their model choice and running state separately. They share model files, so deleting a model removes it from both.

Click **Add Open-Weight Model…** (오픈웨이트 모델 추가…) to search public GGUF models on Hugging Face by downloads or most recent update. Enter a model name, `author/repository`, or a repository URL. With an empty search, up to 40 models are listed in the chosen order.

1. Select a repository and check the model description and license. For editing, we recommend Instruct models that support chat.
2. Choose a quantized file and click the download button, which shows its size. You can follow progress or cancel in the Editing LLM tab.
3. After the file size, GGUF header, and SHA-256 checks finish, click **Apply to Editing**. Items whose download you cancelled can be downloaded again or removed from the list.

In-app search installs public single-file GGUF models that have SHA-256 information. For models that require access approval, get permission first and then import the file with **Add Local GGUF…** (로컬 GGUF 추가…). Some models may not run in the built-in llama.cpp, depending on their architecture and available memory.

Downloads are written directly to the model folder, so if you moved that folder to an external drive you do not need free space on the internal disk. If the connection drops, the received part is kept and downloading again continues from there. Cancelling deletes the partial file.

#### Muse Glimmer 1.5

**Muse Glimmer 1.5 30B · Q4** in the built-in list is a text generation model published by Meta ([`meta-models/Muse-Glimmer-1.5-30B-GGUF`](https://huggingface.co/meta-models/Muse-Glimmer-1.5-30B-GGUF), 15.7GB, Apache-2.0). Download it like any other model, then apply it to translation (**적용**) or to editing (**편집에 적용**).

- It needs an Apple Silicon Mac with at least 24GB of memory; 32GB or more is recommended. On a 24GB Mac, close other apps that use a lot of memory.
- The model can also read images, but the app uses text only. The image file (mmproj) is not downloaded.
- Its "thinking" before answering cannot be turned off, so the app runs it with thinking kept as short as possible. The same applies to other Muse Glimmer GGUF files added through Hugging Face search or from a local file.
- It needs engine (`llama-server`) b13681 or later. It does not open in v1.0.0, and the app tells you why. Update the engine with `scripts/build_managed_runtimes.sh` (requires cmake).
- To use it on distributed workers, see **Sending this Mac's models** (이 Mac의 모델 보내기) in the [worker guide](docs/REMOTE_WORKER.md) (Korean).

The editing server's default context is 8,192 tokens. For long scripts, you can choose 16,384 or 32,768 tokens if the model and memory allow. A running editing server restarts automatically when its settings change. For scripts over the input limit, some sentences are selected and sent while keeping their order in time and your editing instructions.

In **AI Auto Edit → gear icon**, choose an installed local model, the shared app settings, or an external server. In **External · Custom LLM** (외부 · 직접 지정 LLM), choose OpenRouter, OpenAI, or a compatible server and enter an API key if needed. Click **Refresh Web Model List** (웹 모델 목록 새로고침) to load the model list from the server. Models with a registration date are listed newest first. Search and select a model that supports chat, or type a model ID.

Loading the list does not download model files. Editing with an external model sends captions, instructions, and related content to that server. Editing API keys are stored in the macOS Keychain per server address.

## Requirements

- Apple Silicon Mac
- macOS 26 or later
- Xcode 26 or later
- XcodeGen
- For translation, Apple Intelligence must be turned on and the system language model must be available.

WhisperKit and TTSKit models are downloaded the first time you use those features. The accuracy-focused `large-v3-v20240930_626MB` STT model is the default; on less powerful Macs you can switch to `small`, `base`, or `tiny`. Choosing TTS downloads an additional default model of about 1GB. After the models are downloaded, the app can run offline.

You can also choose `Cohere Transcribe 2 · Built-in` (Cohere Transcribe 2 · 내장) as the STT engine. Download its model (about 2.6GB, Apache 2.0) in Settings or the model manager first. For processing on distributed workers, that Mac needs the model too. For unsupported languages such as Russian, use WhisperKit. If the model is on a slow external drive, opening it takes 1–2 minutes. If you have never chosen an engine, Macs that have the model default to Cohere and others to WhisperKit. In batch translation, transcription assigned to a remote server uses that server's Whisper. The inference code comes from mlx-audio-swift (MIT).

Whisper is not a general text LLM, but an encoder-decoder Transformer that takes speech as input and generates text tokens. For video STT, it suits timestamps and multilingual recognition better than feeding audio directly into a text LLM.

## Build

```bash
./scripts/build_app.sh
open .build/DerivedData/Build/Products/Release/VideoLingo.app
```

After changing a feature, the single command below runs the core tests, builds, backs up the current app, replaces it, and starts it again. If the app is translating, playing, or streaming, it is not replaced and the script tells you why. If something goes wrong, `./scripts/update_app.sh rollback` restores the previous app. See `--help` for other commands.

```bash
./scripts/update_app.sh
```

You can also open `VideoLingo.xcodeproj` in Xcode and run the `VideoLingo` scheme. If you changed `project.yml`, run `xcodegen generate` first.

### iPhone and iPad

In Xcode, select the `VideoLingoMobile` scheme and an iPhone/iPad simulator or a connected device, then run. The mobile app imports videos from the Files app, stores them on the device, and plays them. It switches between a portrait iPhone layout and a split iPad layout based on screen size and rotation.

After processing a video in the Mac app, choose **Share to iPhone · iPad** (iPhone·iPad로 공유) to save the MP4, the original STT, and translated captions in every generated language as one `.videolingo` package. Send it to the mobile device with AirDrop, iCloud Drive, or the Files app and open it to use the video with its caption tracks.

STT, translation, speech synthesis, and mosaic processing run in the macOS XPC service. The mobile app receives, stores, and plays the packages made on the Mac and switches between captions.

### Create a DMG

```bash
./scripts/build_dmg.sh
```

The DMG is created at `dist/VAutoLang-<version>.dmg`. The version is managed in one place, `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in `project.yml`, and can be updated with `./scripts/bump_version.sh <version>`. The script currently uses ad-hoc signing for running locally. To distribute it, sign with a Developer ID Application certificate and add Apple notarization.

## How to use

1. Select a video with **Open MP4 Video…**.
2. Choose the STT model and target languages.
3. If you need a video with translated speech, turn on **Generate dubbed MP4**.
4. Click **Start / Resume STT · Translation**.
5. You can keep watching the video during processing.
6. Drag the playback captions with the mouse to move them, and change their color in **Settings → General → On-screen Captions**.
7. Get captions with **Export SRT** and translated videos with **Open Job Results Folder** (작업 결과 폴더 열기).

## Storage locations

```text
~/Library/Application Support/VideoLingo/
├── videolingo.sqlite
└── Jobs/<job-id>/
    ├── AudioChunks/
    ├── TranslatedSpeech/
    └── dubbed-<language>.mp4
```

Jobs with the same video path, STT model, and source language use the same checkpoint. If you change the target language, the saved STT is reused.

## Tests

```bash
xcodebuild -project VideoLingo.xcodeproj \
  -scheme VideoLingo \
  -destination 'platform=macOS' \
  -derivedDataPath .build/TestDerivedData \
  CODE_SIGNING_ALLOWED=NO \
  test
```

The current automated tests verify SRT timecodes and translation selection, and atomic saving and resume indexing of SQLite chunks.

## Project structure

- `Sources/VideoLingo`: SwiftUI app, player, and job UI
- `Sources/VideoLingoMobile`: adaptive iPhone/iPad player and file import
- `Sources/VideoLingoAIService`: XPC service and media/STT/translation/TTS pipeline
- `Sources/VideoLingoCore`: shared models, SQLite store, XPC protocol, and subtitle output
- `Tests/VideoLingoCoreTests`: checkpoint and subtitle tests

On Macs where the translation model is unavailable, the job is recorded as failed and the STT chunks already saved are kept. Turn on Apple Intelligence and start the same job again to reuse the STT and continue from translation.
