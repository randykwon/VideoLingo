import Foundation
import VideoLingoCore

/// 다른 노트북에서 브라우저로 접속해 대량번역 서버와 영상 분석 워커를 설치하고 앱을 내려받는 페이지입니다.
enum WorkerDeployWebPage {

    static func html(
        masterBaseURL: String,
        bootstrapToken: String?,
        expiresAt: Date,
        sttPackage: WorkerDeployServer.STTPackage? = nil,
        manifest: WorkerReleaseManifest?,
        releases: [WorkerReleaseManifest] = []
    ) -> String {
        let base = masterBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let time = DateFormatter()
        time.dateFormat = "HH:mm"
        let badge = bootstrapToken == nil
            ? "<span class='badge warn'>설치 주소가 만료되었습니다</span>"
            : "<span class='badge ok'>\(time.string(from: expiresAt))까지 설치 시작 가능</span>"

        var installCards = """
        <section class="card">
          <h2>설치하려면 새 주소가 필요합니다</h2>
          <p>VAutoLang의 배포 센터에서 ‘주소 복사’를 누르거나 QR을 다시 스캔해 이 페이지를 열어 주세요.</p>
        </section>
        """
        if let token = bootstrapToken {
            let sttBody = sttPackage == nil ? "<p>서버 파일이 아직 없습니다. VAutoLang의 배포 센터에서 ‘서버 파일 받기’를 누른 뒤 새로 고침하세요.</p>" : """
            <div class="tabs">
              <button class="tab" id="tabMac" onclick="pick('mac')">Mac · Linux</button>
              <button class="tab" id="tabWin" onclick="pick('win')">Windows</button>
            </div>
            <div class="os mac">
              <ol>
                <li><b>터미널</b>을 엽니다.</li>
                <li>아래 명령을 붙여넣고 Return을 누릅니다. 모델(몇 GB)까지 내려받아 시간이 걸립니다.</li>
              </ol>
              \(command("curl -fsSL \"\(base)/stt/install.sh?token=\(token)\" | bash"))
              <p class="muted">Homebrew가 있는 Mac은 ffmpeg와 Python을 자동으로 준비합니다. Linux는 먼저 <code>sudo apt install python3 python3-venv ffmpeg build-essential cmake</code>를 실행하세요.</p>
            </div>
            <div class="os win">
              <ol>
                <li>처음이면 <b>PowerShell</b>에서 준비물을 설치하고 창을 새로 엽니다.
                  \(command("winget install Python.Python.3.12 Gyan.FFmpeg"))</li>
                <li>아래 명령을 붙여넣고 Enter를 누릅니다. 모델(몇 GB)까지 내려받아 시간이 걸립니다.
                  \(command("irm \"\(base)/stt/install.ps1?token=\(token)\" | iex"))</li>
                <li>방화벽 안내가 나오면 그대로 실행한 뒤, 설치 명령을 한 번 더 실행합니다.</li>
              </ol>
            </div>
            <p>설치가 끝나면 서버가 켜지고 VAutoLang에 자동으로 등록됩니다. 컴퓨터에 로그인할 때마다 저절로 켜집니다.</p>
            <details><summary>파일로 받아 직접 설치하기</summary>
              <p>압축을 풀고 안의 README.md를 따라 설치하세요. 이 방법은 서버 주소와 API 키를 VAutoLang의 설정 → 서버에 직접 넣어야 합니다.</p>
              <a class="btn" href="/stt/VAutoLang-STT-Server.zip?token=\(token)">설치 파일 다운로드</a>
            </details>
            """
            let worker = manifest?.artifact(for: .macosArm64)
            let workerBody = worker == nil || manifest?.app == nil
                ? "<p>영상 분석용 앱이 아직 배포되지 않았습니다. VAutoLang의 배포 센터에서 ‘새 버전 배포’를 누른 뒤 새로 고침하세요.</p>" : """
                <ol>
                  <li><b>터미널</b>을 엽니다.</li>
                  <li>아래 명령을 붙여넣고 Return을 누릅니다. 명령줄 도구를 설치하라는 창이 뜨면 설치한 뒤 다시 실행합니다.
                    \(command("curl -fsSL \"\(base)/install.sh?token=\(token)\" | bash"))</li>
                  <li>VAutoLang 배포 센터에서 이 Mac이 ‘영상 분석 가능’으로 바뀌면 끝입니다.</li>
                  <li>편집의 장면 분석·자동 컷·인물 화면에서 ‘분석: 이 Mac만’을 눌러 이 Mac을 고릅니다.</li>
                </ol>
                <details><summary>파일로 받아 직접 설치하기</summary>
                  <p>내려받은 뒤 터미널에서 <code>bash ~/Downloads/VAutoLang-Analysis-Install.sh</code>를 실행하세요. 파일은 \(time.string(from: expiresAt))까지 쓸 수 있습니다.</p>
                  <a class="btn" href="/install.sh?token=\(token)" download="VAutoLang-Analysis-Install.sh">설치 파일 다운로드</a>
                </details>
                """
            installCards = """
            <section class="card">
              <h2>대량번역 나누기</h2>
              <p>이 컴퓨터가 받아쓰기와 번역을 맡습니다. Mac · Windows · Linux</p>
              \(sttBody)
            </section>
            <section class="card">
              <h2>영상 분석 나누기</h2>
              <p>이 컴퓨터가 장면·컷·얼굴 분석을 맡습니다. Apple Silicon Mac</p>
              \(workerBody)
            </section>
            """
        }

        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd HH:mm"
        let appRows = releases.compactMap { release -> String? in
            guard let app = release.app else { return nil }
            let mb = String(format: "%.0f MB", Double(app.sizeBytes) / 1_048_576.0)
            let current = release.id == manifest?.id ? " <span class='badge ok'>배포 중</span>" : ""
            let notes = release.releaseNotes.isEmpty ? "" : "<p class='notes'>\(htmlEscape(release.releaseNotes))</p>"
            return """
            <div class="art-row">
              <div>
                <strong>v\(release.releaseVersion)</strong>\(current)
                <small>Build \(release.buildNumber) · \(day.string(from: release.publishedAt)) · \(mb)</small>
                \(notes)
              </div>
              <a class="btn" href="\(app.url)">앱 다운로드</a>
            </div>
            """
        }.joined()
        let appCard = appRows.isEmpty ? "" : """
        <section class="card">
          <h2>VAutoLang 앱 · 버전별 다운로드 (Apple Silicon Mac)</h2>
          \(appRows)
          <p class="muted">압축을 풀어 응용 프로그램 폴더로 옮기세요. 처음 열 때 막히면 시스템 설정 → 개인정보 보호 및 보안에서 ‘그래도 열기’를 누르세요.</p>
        </section>
        """

        return """
        <!doctype html>
        <html lang="ko">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>VAutoLang 배포 센터</title>
        <style>
          :root{color-scheme:dark;--bg:#0d0f14;--card:#171a22;--line:#2a2f3d;--text:#f4f6fb;--dim:#9aa2b5;--accent:#3b82f6;--ok:#34d399}
          *{box-sizing:border-box}
          body{margin:0;background:var(--bg);color:var(--text);font:15px/1.55 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;padding:28px 18px}
          .wrap{max-width:780px;margin:0 auto;display:flex;flex-direction:column;gap:18px}
          .hero{background:linear-gradient(145deg,#1b2130,#141720);border:1px solid var(--line);border-radius:16px;padding:22px}
          h1{margin:0 0 6px;font-size:24px;letter-spacing:-.5px}
          h2{margin:0 0 10px;font-size:17px}
          p{margin:0;color:var(--dim)}
          .badges{display:flex;gap:8px;flex-wrap:wrap;margin-top:12px}
          .badge{font-size:12px;padding:4px 10px;border-radius:999px;background:rgba(59,130,246,.16);color:#93c5fd;border:1px solid rgba(59,130,246,.32)}
          .badge.ok{background:rgba(52,211,153,.14);color:#6ee7b7;border-color:rgba(52,211,153,.32)}
          .card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:18px}
          .tabs{display:flex;gap:8px;margin-bottom:12px}
          .tab{background:#11141b;border:1px solid var(--line);color:var(--text);padding:7px 14px;border-radius:9px;cursor:pointer;font-weight:600}
          .tab.active{background:var(--accent);border-color:var(--accent);color:#fff}
          pre{margin:0;padding:13px 14px;background:#0b0d12;border:1px solid var(--line);border-radius:10px;overflow-x:auto;font:13px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;color:#dbeafe}
          .row{display:flex;gap:10px;align-items:center;justify-content:space-between;margin-top:10px;flex-wrap:wrap}
          .btn{display:inline-flex;align-items:center;gap:6px;background:var(--accent);color:#fff;border:0;border-radius:9px;padding:8px 14px;font-weight:600;text-decoration:none;cursor:pointer;font-size:13.5px}
          .btn:hover{filter:brightness(1.1)}
          .art-row{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 0;border-top:1px solid var(--line)}
          .art-row:first-of-type{border-top:0;padding-top:0}
          .art-row small{display:block;color:var(--dim);font-size:12.5px}
          .notes{white-space:pre-line;font-size:13.5px;margin-top:4px}
          .badge.warn{background:rgba(251,191,36,.14);color:#fcd34d;border-color:rgba(251,191,36,.32)}
          ol{margin:12px 0;padding-left:22px} li{margin:8px 0}
          .cmd{margin:8px 0 12px;display:flex;flex-direction:column;gap:8px;align-items:flex-start} .cmd pre{width:100%;white-space:pre-wrap;word-break:break-all}
          details{margin-top:14px;border-top:1px solid var(--line);padding-top:12px} summary{cursor:pointer;font-weight:600} details p{margin:8px 0}
          .muted{color:var(--dim);font-size:13.5px}
          code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
        </style>
        </head>
        <body>
        <div class="wrap">
          <section class="hero">
            <h1>VAutoLang 배포 센터</h1>
            <p>이 컴퓨터에 맡길 일을 골라 설치하세요. 둘 다 설치해도 됩니다. 원본 영상이나 소리를 이 네트워크로 주고받으니 믿을 수 있는 네트워크에서만 쓰세요.</p>
            <div class="badges">\(badge)</div>
          </section>

          \(installCards)

          \(appCard)
        </div>
        <script>
          function pick(k){
            for (const [id, os] of [['tabMac','mac'],['tabWin','win']]) document.getElementById(id)?.classList.toggle('active', k===os);
            document.querySelectorAll('.os').forEach(e => e.hidden = !e.classList.contains(k));
          }
          function copyCmd(b){
            const pre = b.parentElement.querySelector('pre');
            // http 주소에서는 클립보드 기능이 막혀 있어 선택 후 복사합니다.
            const range = document.createRange(); range.selectNodeContents(pre);
            const sel = getSelection(); sel.removeAllRanges(); sel.addRange(range);
            b.textContent = document.execCommand('copy') ? '복사했습니다' : '선택됨 · 직접 복사하세요';
            setTimeout(() => b.textContent = '명령 복사', 1800);
          }
          pick(navigator.userAgent.includes('Windows') ? 'win' : 'mac');
        </script>
        </body>
        </html>
        """
    }

    private static func htmlEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func command(_ text: String) -> String {
        "<div class='cmd'><pre>\(htmlEscape(text))</pre><button class='btn' onclick='copyCmd(this)'>명령 복사</button></div>"
    }
}
