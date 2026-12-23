import Foundation
import VideoLingoCore

/// 다른 노트북에서 브라우저로 접속해 1클릭/1줄 명령으로 분산 워커를 설치하는 마스터 내장 배포 웹 포털입니다.
enum WorkerDeployWebPage {

    static func html(
        masterBaseURL: String,
        bootstrapToken: String,
        expiresAt: Date,
        manifest: WorkerReleaseManifest?,
        releases: [WorkerReleaseManifest] = []
    ) -> String {
        let base = masterBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let unixCmd = "curl -fsSL \"\(base)/install.sh?token=\(bootstrapToken)\" | bash"
        let winCmd = "irm \"\(base)/install.ps1?token=\(bootstrapToken)\" | iex"
        let verText = manifest.map { "v\($0.releaseVersion) (Build \($0.buildNumber))" } ?? "패키지 미생성 (마스터에서 먼저 생성하세요)"
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let expiryText = formatter.string(from: expiresAt)

        var artifactRows = ""
        if let manifest {
            for platform in WorkerDeployPlatform.allCases {
                if let art = manifest.artifact(for: platform) {
                    let mb = String(format: "%.2f MB", Double(art.sizeBytes) / 1_048_576.0)
                    let shortHash = String(art.sha256.prefix(16)) + "…"
                    artifactRows += """
                    <div class="art-row">
                      <div>
                        <strong>\(platform.displayName)</strong>
                        <small>\(mb) · SHA-256: <code>\(shortHash)</code></small>
                      </div>
                      <a class="btn" href="\(art.url)">직접 다운로드</a>
                    </div>
                    """
                }
            }
        }
        if artifactRows.isEmpty {
            artifactRows = "<p class='muted'>아직 패키징된 워커 아카이브가 없습니다. 마스터 노트북의 [분산 워커 &amp; 배포 센터]에서 ‘새 버전 배포’를 눌러주세요.</p>"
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
        <title>VAutoLang · 분산 워커 설치 포털</title>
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
          .muted{color:var(--dim);font-size:13.5px}
          code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
        </style>
        </head>
        <body>
        <div class="wrap">
          <section class="hero">
            <h1>VAutoLang 분산 워커 설치 포털</h1>
            <p>이 노트북을 마스터(\(base))의 GPU · CPU · LLM 분산 클러스터에 자동 연결합니다. 설치 후 모든 업데이트는 마스터 노트북에서 중앙 제어합니다.</p>
            <div class="badges">
              <span class="badge ok">릴리즈: \(verText)</span>
              <span class="badge">설치 토큰 만료: \(expiryText)</span>
              <span class="badge" id="osBadge">OS 감지 중…</span>
            </div>
          </section>

          <section class="card">
            <h2>1단계 · 원클릭 자동 설치 &amp; 페어링</h2>
            <div class="tabs">
              <button class="tab" id="tabMac" onclick="pick('mac')">macOS / Linux</button>
              <button class="tab" id="tabWin" onclick="pick('win')">Windows (PowerShell)</button>
            </div>
            <pre id="cmdBox"></pre>
            <div class="row">
              <span class="muted" id="cmdHint">터미널에 붙여넣어 실행하면 백그라운드 워커 + 자동 업데이터가 즉시 설치됩니다.</span>
              <button class="btn" onclick="copyCmd()" id="copyBtn">명령 복사</button>
            </div>
          </section>

          <section class="card">
            <h2>2단계 · 수동 패키지 다운로드 (오프라인/직접 확인)</h2>
            \(artifactRows)
          </section>

          \(appCard)
        </div>
        <script>
          const CMDS = {
            mac: \(jsonEscape(unixCmd)),
            win: \(jsonEscape(winCmd))
          };
          let current = navigator.userAgent.includes('Windows') ? 'win' : 'mac';
          function pick(k){
            current = k;
            document.getElementById('tabMac').classList.toggle('active', k==='mac');
            document.getElementById('tabWin').classList.toggle('active', k==='win');
            document.getElementById('cmdBox').textContent = CMDS[k];
            document.getElementById('cmdHint').textContent = k==='win'
              ? 'PowerShell을 열고 붙여넣으면 자동 페어링 및 워커 설치가 진행됩니다.'
              : 'macOS/Linux 터미널에 붙여넣으면 LaunchAgent 등록·자동 페어링·Watchdog 업데이터까지 완료됩니다.';
          }
          function copyCmd(){
            navigator.clipboard.writeText(CMDS[current]).then(()=>{
              const b = document.getElementById('copyBtn');
              b.textContent = '복사 완료 ✓';
              setTimeout(()=>b.textContent='명령 복사', 1800);
            });
          }
          document.getElementById('osBadge').textContent = current==='win' ? '감지된 OS: Windows' : (navigator.userAgent.includes('Mac') ? '감지된 OS: macOS' : '감지된 OS: Linux');
          pick(current);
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

    private static func jsonEscape(_ string: String) -> String {
        guard let data = try? JSONEncoder().encode(string),
              let encoded = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        return encoded
    }
}
