import Foundation

/// 페어링한 Mac·Linux에서 도는 관리 프로그램(`watchdog.py`)입니다. Python 3 표준 라이브러리만 씁니다.
/// 업데이트를 받고, Mac에서는 영상 분석 작업을 받아 배포된 앱을 창 없이 실행합니다.
/// 마스터가 요청하면 대량번역 서버(STTLMMServer)도 이 컴퓨터에 설치하고 끕니다.
public enum WorkerWatchdogScript {
    public static let source = #"""
#!/usr/bin/env python3
import hashlib, http.server, json, os, re, shutil, signal, subprocess, sys, threading, time, urllib.request, uuid, zipfile

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
PAIR_FILE = os.path.join(BASE_DIR, "pairing.json")
RELEASES_DIR = os.path.join(BASE_DIR, "releases")
CURRENT_LINK = os.path.join(BASE_DIR, "current")
PREV_LINK = os.path.join(BASE_DIR, "previous")
MEDIA_DIR = os.path.join(BASE_DIR, "analysis", "media")
JOBS_DIR = os.path.join(BASE_DIR, "analysis", "jobs")
APP_BINARY = os.path.join("VAutoLang.app", "Contents", "MacOS", "VAutoLang")
PORT = int(os.environ.get("VAUTOLANG_WORKER_PORT", "8891"))
BIND = os.environ.get("VAUTOLANG_WORKER_BIND", "0.0.0.0")
ORPHAN_SECONDS = float(os.environ.get("VAUTOLANG_WORKER_ORPHAN_SECONDS", "120"))
MEDIA_KEEP_SECONDS = 24 * 3600
FREE_RESERVE = int(os.environ.get("VAUTOLANG_WORKER_RESERVE_BYTES", 3 * 1024 ** 3))
NAME_RE = re.compile(r"^[0-9a-f]{16,64}\.[a-z0-9]{1,8}$")
STATE = {"version": "0.0.0", "build": 0, "updateState": "idle", "lastError": None, "activeJobs": 0}
ANALYSIS = {"protocol": 1, "ready": False, "checking": True, "ffmpeg": False, "faceBackend": "", "error": None}
STT_DIR = os.environ.get("VAUTOLANG_STT_DIR") or os.path.expanduser("~/.vautolang-stt-server")
TRANSLATION = {"state": "none", "message": ""}
SETUP = {"proc": None, "stopped": False}
STARTED = time.time()
LOG_FILES = {"server": os.path.join(STT_DIR, "logs", "server.log"), "qwen4": os.path.join(STT_DIR, "logs", "qwen4.log"),
             "gguf": os.path.join(STT_DIR, "logs", "gguf.log"), "vision": os.path.join(STT_DIR, "logs", "vision.log"), "agent": os.path.join(BASE_DIR, "logs", "watchdog.err.log")}
LOCK = threading.Lock()
RUN_SLOT = threading.Semaphore(1)
JOBS = {}

with open(PAIR_FILE, "r", encoding="utf-8") as f:
    PAIR = json.load(f)

MASTER = PAIR["masterBaseURL"].rstrip("/")
WORKER_ID = PAIR["workerID"]
TOKEN = PAIR["workerToken"]


def report_heartbeat():
    payload = json.dumps({
        "workerID": WORKER_ID,
        "installedVersion": STATE["version"],
        "buildNumber": STATE["build"],
        "activeJobs": STATE["activeJobs"],
        "gpuSummary": os.uname().machine,
        "ramGB": 0,
        "updateState": STATE["updateState"],
        "lastError": STATE["lastError"],
    }).encode("utf-8")
    req = urllib.request.Request(
        f"{MASTER}/v1/deploy/heartbeat",
        data=payload,
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {TOKEN}"},
        method="POST",
    )
    try:
        urllib.request.urlopen(req, timeout=8).read()
    except Exception:
        pass


# ---- 설치와 업데이트 ----

def load_installed():
    try:
        with open(os.path.join(CURRENT_LINK, "worker_version.json"), "r", encoding="utf-8") as f:
            meta = json.load(f)
        STATE["version"] = meta["version"]
        STATE["build"] = int(meta["buildNumber"])
        return True
    except Exception:
        return False


def probe(release_dir):
    """배포된 앱이 이 Mac에서 실제로 실행되는지 확인합니다."""
    binary = os.path.join(release_dir, APP_BINARY)
    if sys.platform != "darwin":
        return {"ready": False, "error": "macOS 전용 기능입니다"}
    if not os.path.exists(binary):
        return {"ready": False, "error": "분석 프로그램이 없는 배포본입니다"}
    try:
        out = subprocess.run([binary, "--analysis-worker", "probe"], stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, timeout=120)
    except Exception as e:
        return {"ready": False, "error": f"분석 프로그램 실행 실패: {e}"}
    for line in out.stdout.decode("utf-8", "replace").splitlines():
        if line.startswith("@@"):
            info = json.loads(line[2:])
            return {"ready": True, "ffmpeg": bool(info.get("ffmpeg")), "faceBackend": info.get("faceBackend", ""), "error": None}
    tail = out.stderr.decode("utf-8", "replace").strip()[-200:]
    return {"ready": False, "error": f"분석 프로그램 실행 실패({out.returncode}) {tail}"}


def set_link(link, target):
    tmp = link + ".new"
    if os.path.lexists(tmp):
        os.unlink(tmp)
    os.symlink(target, tmp)
    os.replace(tmp, link)


def extract(archive, target):
    # zipfile은 실행 권한과 심볼릭 링크를 되살리지 못해 앱이 실행되지 않습니다.
    if sys.platform == "darwin":
        subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, target], check=True)
    else:
        with zipfile.ZipFile(archive, "r") as zf:
            zf.extractall(target)


def drain(seconds):
    deadline = time.time() + seconds
    while STATE["activeJobs"] and time.time() < deadline:
        time.sleep(0.5)
    for job in list(JOBS.values()):
        cancel_job(job)


def apply_update(manifest_url=None, drain_seconds=60, only_if_new=False):
    with LOCK:
        if STATE["updateState"] in ("downloading", "draining", "restarting"):
            return
        if TRANSLATION["state"] == "installing":
            # 업데이트하면 이 프로그램이 다시 시작되어 진행 중인 설치가 끊깁니다.
            if not only_if_new:
                STATE["updateState"] = "failed"
                STATE["lastError"] = "번역 서버를 설치하는 중입니다. 끝난 뒤 다시 업데이트하세요."
            return
        before = STATE["updateState"]
        STATE["updateState"] = "downloading"
        STATE["lastError"] = None
    report_heartbeat()
    target_dir = None
    try:
        url = manifest_url or PAIR["manifestURL"]
        # 마스터가 이 컴퓨터에만 정해 둔 버전이 있으면 그 버전을 받습니다.
        with urllib.request.urlopen(urllib.request.Request(url, headers={"X-Worker-ID": WORKER_ID}), timeout=15) as r:
            manifest = json.loads(r.read().decode("utf-8"))
        platform_key = "macos-arm64" if sys.platform == "darwin" else "linux-x64"
        art = manifest.get("artifacts", {}).get(platform_key)
        if not art:
            raise RuntimeError(f"패키지 없음: {platform_key}")
        ver = manifest["releaseVersion"]
        bld = int(manifest.get("buildNumber", 1))
        if only_if_new and STATE["version"] == ver and STATE["build"] == bld:
            STATE["updateState"] = "updated"
            report_heartbeat()
            return
        final_dir = os.path.join(RELEASES_DIR, f"v{ver}-{bld}")
        target_dir = os.path.join(RELEASES_DIR, f"new-{uuid.uuid4().hex}")
        dl_url = art["url"] if art["url"].startswith("http") else f"{MASTER}{art['url']}"
        tmp_zip = os.path.join(BASE_DIR, "download.zip")
        urllib.request.urlretrieve(dl_url, tmp_zip)
        try:
            h = hashlib.sha256()
            with open(tmp_zip, "rb") as f:
                for chunk in iter(lambda: f.read(65536), b""):
                    h.update(chunk)
            if h.hexdigest().lower() != art["sha256"].lower():
                raise RuntimeError("SHA-256 무결성 검증 실패")
            os.makedirs(target_dir, exist_ok=True)
            extract(tmp_zip, target_dir)
        finally:
            os.remove(tmp_zip)

        # 바꾸기 전에 먼저 실행해 봅니다. 실패하면 지금 버전을 그대로 씁니다.
        checked = probe(target_dir)
        if os.path.exists(os.path.join(target_dir, APP_BINARY)) and not checked["ready"]:
            raise RuntimeError(checked["error"])

        STATE["updateState"] = "draining"
        report_heartbeat()
        drain(drain_seconds)
        STATE["updateState"] = "restarting"
        report_heartbeat()
        old = os.path.realpath(CURRENT_LINK) if os.path.islink(CURRENT_LINK) else None
        if os.path.exists(final_dir):
            shutil.rmtree(final_dir)
        os.rename(target_dir, final_dir)
        if old and os.path.isdir(old) and old != os.path.realpath(final_dir):
            set_link(PREV_LINK, old)
        set_link(CURRENT_LINK, final_dir)
        STATE["version"] = ver
        STATE["build"] = bld
        ANALYSIS.update(checked, checking=False)
        keep = {os.path.realpath(p) for p in (CURRENT_LINK, PREV_LINK) if os.path.islink(p)}
        for name in os.listdir(RELEASES_DIR):
            path = os.path.join(RELEASES_DIR, name)
            if os.path.realpath(path) not in keep:
                shutil.rmtree(path, ignore_errors=True)
        STATE["updateState"] = "updated"
        report_heartbeat()
        replace_self(os.path.join(final_dir, "watchdog.py"))
    except Exception as e:
        if target_dir:
            shutil.rmtree(target_dir, ignore_errors=True)
        if only_if_new and STATE["build"]:
            # 마스터가 꺼져 있을 뿐이면 설치된 버전으로 계속 일합니다.
            STATE["updateState"] = before
        else:
            STATE["lastError"] = str(e)
            STATE["updateState"] = "failed"
        report_heartbeat()


def replace_self(candidate):
    me = os.path.abspath(__file__)
    if not os.path.exists(candidate):
        return
    with open(candidate, "rb") as f:
        fresh = f.read()
    with open(me, "rb") as f:
        if f.read() == fresh:
            return
    compile(fresh, candidate, "exec")
    with open(me + ".new", "wb") as f:
        f.write(fresh)
    os.chmod(me + ".new", 0o755)
    os.replace(me + ".new", me)
    os.execv(sys.executable, [sys.executable, me])


# ---- 대량번역 서버 ----

def setup_translation(url):
    """배포 센터의 설치 스크립트를 실행합니다. 등록은 스크립트가 마스터에 직접 알립니다."""
    script = os.path.join(BASE_DIR, "stt-install.sh")
    tail = ""
    failure = None
    try:
        with urllib.request.urlopen(url, timeout=30) as r:
            data = r.read()
        with open(os.open(script, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb") as f:
            f.write(data)
        args = ["/bin/bash", script]
        if sys.platform == "darwin":
            args = ["/usr/bin/caffeinate", "-i"] + args
        proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                start_new_session=True, env={**os.environ, "VAUTOLANG_STT_DIR": STT_DIR})
        SETUP["proc"] = proc
        if SETUP["stopped"]:
            kill_setup()
        for raw in proc.stdout:
            line = raw.decode("utf-8", "replace").strip()
            if line.startswith("==> "):
                TRANSLATION["message"] = line[4:]
            elif line.startswith(("✗", "⚠️")):
                failure = failure or line.lstrip("✗⚠️ ")
            tail = line or tail
        code = proc.wait()
        if code != 0 or failure:
            raise RuntimeError(failure or tail[-300:] or f"설치 프로그램이 중단되었습니다 ({code})")
        TRANSLATION.update(state="ready", message="")
    except Exception as e:
        TRANSLATION.update(state="none" if SETUP["stopped"] else "failed", message="" if SETUP["stopped"] else str(e))
    finally:
        SETUP["proc"] = None
        if os.path.exists(script):
            os.remove(script)


def kill_setup():
    proc = SETUP["proc"]
    if proc and proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def stop_translation():
    SETUP["stopped"] = True
    kill_setup()
    service = os.path.join(STT_DIR, "service.sh")
    if os.path.exists(service):
        done = subprocess.run(["/bin/bash", service, "stop"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
        if done.returncode != 0:
            raise RuntimeError(done.stdout.decode("utf-8", "replace").strip()[-200:])
    TRANSLATION.update(state="none", message="")


def translation_busy():
    return TRANSLATION["state"] == "installing" or STATE["updateState"] in ("downloading", "draining", "restarting")


def restart_translation():
    """설치된 서버를 껐다 켭니다. 모델과 설정은 그대로입니다."""
    try:
        done = subprocess.run(["/bin/bash", os.path.join(STT_DIR, "service.sh"), "start"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240)
        if done.returncode != 0:
            raise RuntimeError(done.stdout.decode("utf-8", "replace").strip()[-300:] or "서버가 다시 켜지지 않았습니다")
        TRANSLATION.update(state="ready", message="")
    except Exception as e:
        TRANSLATION.update(state="failed", message=str(e))


def server_env(key):
    try:
        with open(os.path.join(STT_DIR, ".env"), "r", encoding="utf-8") as f:
            values = [line.strip().split("=", 1)[1] for line in f if line.startswith(key + "=")]
        return values[-1] if values else ""
    except OSError:
        return ""


# ---- 상태 보고 ----

def folder_bytes(path):
    total = 0
    for root, _, names in os.walk(path):
        for name in names:
            try:
                total += os.lstat(os.path.join(root, name)).st_size
            except OSError:
                pass
    return total


def output_of(*args):
    try:
        return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=5).stdout.decode("utf-8", "replace")
    except Exception:
        return ""


def memory():
    """(전체, 사용 중) 바이트입니다. 파일 캐시처럼 바로 비울 수 있는 부분은 빼고 셉니다."""
    if sys.platform == "darwin":
        text = output_of("/usr/bin/vm_stat")
        page = re.search(r"page size of (\d+)", text)
        pages = {k.strip(): int(v) for k, v in re.findall(r"^(.+?):\s+(\d+)\.$", text, re.M)}
        used = sum(pages.get(k, 0) for k in ("Anonymous pages", "Pages wired down", "Pages occupied by compressor")) - pages.get("Pages purgeable", 0)
        return int(output_of("/usr/sbin/sysctl", "-n", "hw.memsize").strip() or 0), max(0, used) * int(page.group(1) if page else 16384)
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as f:
            info = {line.split(":")[0]: int(line.split()[1]) * 1024 for line in f}
        return info["MemTotal"], info["MemTotal"] - info["MemAvailable"]
    except Exception:
        return 0, 0


def boot_seconds():
    if sys.platform == "darwin":
        found = re.search(r"sec = (\d+)", output_of("/usr/sbin/sysctl", "-n", "kern.boottime"))
        return max(0, time.time() - int(found.group(1))) if found else 0
    try:
        with open("/proc/uptime", "r", encoding="utf-8") as f:
            return float(f.read().split()[0])
    except Exception:
        return 0


def machine_report():
    total, used = memory()
    disk = shutil.disk_usage(BASE_DIR)
    revision = ""
    try:
        with open(os.path.join(STT_DIR, "package-revision"), "r", encoding="utf-8") as f:
            revision = f.read().strip()
    except OSError:
        pass
    return {
        "cpuLoad": round(os.getloadavg()[0] / max(1, os.cpu_count() or 1), 3), "cores": os.cpu_count() or 0,
        "memoryTotal": total, "memoryUsed": used, "diskTotal": disk.total, "diskFree": disk.free,
        "bootSeconds": boot_seconds(), "agentSeconds": time.time() - STARTED,
        "serverInstalled": os.path.exists(os.path.join(STT_DIR, "service.sh")), "serverRevision": revision,
        "serverUsesQwen4": server_env("VAUTOLANG_LLM") == "qwen4", "qwen4Bytes": folder_bytes(os.path.join(STT_DIR, "qwen4")),
    }


def read_log(name):
    try:
        with open(LOG_FILES[name], "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 60000))
            return "\n".join(f.read().decode("utf-8", "replace").splitlines()[-300:])
    except OSError:
        return ""


def restart_agent():
    time.sleep(0.5)  # 답을 보낸 뒤에 다시 시작합니다.
    for job in list(JOBS.values()):
        cancel_job(job)
    me = os.path.abspath(__file__)
    os.execv(sys.executable, [sys.executable, me])


# ---- 영상 분석 작업 ----

def media_room(size):
    """받은 영상은 하루 뒤 지우고, 자리가 모자라면 오래된 것부터 지웁니다."""
    os.makedirs(MEDIA_DIR, exist_ok=True)
    with LOCK:
        busy = {j["media"] for j in JOBS.values() if j["state"] in ("queued", "running")}
        files = []
        for name in os.listdir(MEDIA_DIR):
            path = os.path.join(MEDIA_DIR, name)
            if name in busy or not os.path.isfile(path):
                continue
            files.append((os.path.getatime(path), path))
        files.sort()
        for stamp, path in files:
            idle = time.time() - stamp
            short = shutil.disk_usage(MEDIA_DIR).free < size + FREE_RESERVE
            # 받는 중인 조각은 최근 것이면 건드리지 않습니다.
            if idle > MEDIA_KEEP_SECONDS or (short and (not path.endswith(".part") or idle > 600)):
                os.remove(path)
    return shutil.disk_usage(MEDIA_DIR).free >= size + FREE_RESERVE


def refresh_active():
    STATE["activeJobs"] = sum(1 for j in JOBS.values() if j["state"] in ("queued", "running"))


def cancel_job(job):
    job["cancelled"] = True
    proc = job.get("proc")
    if proc and proc.poll() is None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass


def run_job(job):
    folder = os.path.join(JOBS_DIR, job["id"])
    result = os.path.join(folder, "result.json")
    try:
        with RUN_SLOT:
            if job["cancelled"]:
                raise RuntimeError("취소됨")
            job["state"] = "running"
            # 작업 중에는 워커 Mac이 잠들지 않게 합니다.
            args = ["/usr/bin/caffeinate", "-i", os.path.join(os.path.realpath(CURRENT_LINK), APP_BINARY),
                    "--analysis-worker", "run", os.path.join(MEDIA_DIR, job["media"]), os.path.join(folder, "job.json"), result]
            with open(os.path.join(folder, "stderr.log"), "wb") as err:
                proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=err, start_new_session=True)
                job["proc"] = proc
                if job["cancelled"]:
                    cancel_job(job)
                failure = None
                for raw in proc.stdout:
                    line = raw.decode("utf-8", "replace")
                    if line.startswith("@@"):
                        info = json.loads(line[2:])
                        failure = info.get("error", failure)
                        job["progress"] = info.get("progress", job["progress"])
                        job["message"] = info.get("message", job["message"])
                code = proc.wait()
            if job["cancelled"]:
                raise RuntimeError("취소됨")
            if code != 0 or not os.path.exists(result):
                raise RuntimeError(failure or f"분석 프로그램이 중단되었습니다 ({code})")
            job["state"] = "done"
    except Exception as e:
        job["error"] = str(e)
        job["state"] = "failed"
    refresh_active()


def forget_job(job):
    cancel_job(job)
    JOBS.pop(job["id"], None)
    refresh_active()
    shutil.rmtree(os.path.join(JOBS_DIR, job["id"]), ignore_errors=True)


def job_janitor():
    """마스터가 사라진 작업은 멈추고 지웁니다."""
    while True:
        time.sleep(min(5, ORPHAN_SECONDS / 2))
        for job in list(JOBS.values()):
            if time.time() - job["seen"] > ORPHAN_SECONDS:
                forget_job(job)


class AdminHandler(http.server.BaseHTTPRequestHandler):
    timeout = 120

    def log_message(self, fmt, *args): pass

    def reply(self, code, body):
        data = json.dumps(body).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        if self.headers.get("Authorization") == f"Bearer {TOKEN}":
            return True
        self.reply(401, {"error": "unauthorized"})
        return False

    def body(self):
        length = int(self.headers.get("Content-Length", "0"))
        if length > 8 * 1024 * 1024:
            raise ValueError("too large")
        return json.loads(self.rfile.read(length).decode("utf-8") or "{}") if length else {}

    def job(self):
        parts = self.path.split("/")
        job = JOBS.get(parts[4]) if len(parts) > 4 and self.path.startswith("/v1/analysis/jobs/") else None
        if job:
            job["seen"] = time.time()
        return job, (parts[5] if len(parts) > 5 else "")

    def do_GET(self):
        if self.path == "/health":
            self.reply(200, {"ok": True, **STATE, "analysis": ANALYSIS, "manage": 1, "translation": TRANSLATION})
            return
        if not self.authorized():
            return
        if self.path == "/v1/admin/machine":
            self.reply(200, machine_report())
            return
        if self.path.startswith("/v1/admin/logs/"):
            name = self.path.rsplit("/", 1)[-1]
            if name in LOG_FILES:
                self.reply(200, {"text": read_log(name)})
            else:
                self.reply(404, {"error": "not_found"})
            return
        job, part = self.job()
        if not job:
            self.reply(404, {"error": "not_found"})
        elif part == "result":
            if job["state"] != "done":
                self.reply(409, {"error": "not_done"})
                return
            path = os.path.join(JOBS_DIR, job["id"], "result.json")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(os.path.getsize(path)))
            self.end_headers()
            with open(path, "rb") as f:
                shutil.copyfileobj(f, self.wfile, 1 << 20)
        else:
            self.reply(200, {k: job[k] for k in ("id", "state", "progress", "message", "error")})

    def do_DELETE(self):
        if not self.authorized():
            return
        job, _ = self.job()
        if job:
            forget_job(job)
        self.reply(200, {"ok": True})

    def do_PUT(self):
        if not self.authorized():
            return
        name = self.path.rsplit("/", 1)[-1]
        length = int(self.headers.get("Content-Length", "0"))
        if not self.path.startswith("/v1/analysis/media/") or not NAME_RE.match(name) or length <= 0:
            self.reply(400, {"error": "bad_request"})
            return
        if not media_room(length):
            self.reply(507, {"error": "no_space"})
            return
        part = os.path.join(MEDIA_DIR, f"{name}.{uuid.uuid4().hex}.part")
        left = length
        try:
            with open(part, "wb") as f:
                while left:
                    chunk = self.rfile.read(min(1 << 20, left))
                    if not chunk:
                        raise ConnectionError("upload interrupted")
                    f.write(chunk)
                    left -= len(chunk)
            os.replace(part, os.path.join(MEDIA_DIR, name))
        except Exception:
            if os.path.exists(part):
                os.remove(part)
            self.close_connection = True
            return
        self.reply(200, {"ok": True})

    def do_POST(self):
        if not self.authorized():
            return
        try:
            body = self.body()
        except Exception:
            self.reply(400, {"error": "bad_request"})
            return
        if self.path == "/v1/admin/update":
            threading.Thread(target=apply_update, args=(body.get("manifestURL"), int(body.get("drainTimeoutSeconds", 60))), daemon=True).start()
            self.reply(202, {"accepted": True})
        elif self.path == "/v1/translation/setup":
            url = str(body.get("url", ""))
            if not url.startswith(("http://", "https://")):
                self.reply(400, {"error": "bad_request"})
                return
            with LOCK:
                busy = translation_busy()
                if not busy:
                    TRANSLATION.update(state="installing", message="설치 준비 중")
                    SETUP["stopped"] = False
            if busy:
                self.reply(409, {"error": "busy"})
                return
            threading.Thread(target=setup_translation, args=(url,), daemon=True).start()
            self.reply(202, {"accepted": True})
        elif self.path == "/v1/translation/restart":
            if not os.path.exists(os.path.join(STT_DIR, "service.sh")):
                self.reply(404, {"error": "서버가 설치되어 있지 않습니다"})
                return
            with LOCK:
                busy = translation_busy()
                if not busy:
                    TRANSLATION.update(state="installing", message="서버를 다시 시작하는 중")
            if busy:
                self.reply(409, {"error": "busy"})
                return
            threading.Thread(target=restart_translation, daemon=True).start()
            self.reply(202, {"accepted": True})
        elif self.path == "/v1/translation/remove-qwen4":
            with LOCK:
                busy = translation_busy()
                used = server_env("VAUTOLANG_LLM") == "qwen4"
                if not busy and not used:
                    shutil.rmtree(os.path.join(STT_DIR, "qwen4"), ignore_errors=True)
            if busy or used:
                self.reply(409, {"error": "busy" if busy else "in_use"})
            else:
                self.reply(200, {"ok": True})
        elif self.path == "/v1/admin/restart":
            with LOCK:
                busy = translation_busy()
            if busy or (STATE["activeJobs"] and not body.get("force")):
                self.reply(409, {"error": "busy"})
                return
            self.reply(202, {"accepted": True})
            threading.Thread(target=restart_agent, daemon=True).start()
        elif self.path == "/v1/translation/stop":
            try:
                stop_translation()
                self.reply(200, {"ok": True})
            except Exception as e:
                self.reply(500, {"error": str(e)})
        elif self.path == "/v1/analysis/check":
            name = str(body.get("name", ""))
            if not NAME_RE.match(name):
                self.reply(400, {"error": "bad_request"})
                return
            path = os.path.join(MEDIA_DIR, name)
            size = int(body.get("size", 0))
            have = os.path.isfile(path) and os.path.getsize(path) == size
            if have:
                # 수정 시각은 분석 캐시의 기준이라 그대로 둡니다.
                os.utime(path, (time.time(), os.path.getmtime(path)))
            self.reply(200, {"have": have, "room": have or media_room(size)})
        elif self.path == "/v1/analysis/jobs":
            if not ANALYSIS["ready"] or STATE["updateState"] in ("draining", "restarting"):
                self.reply(503, {"error": "not_ready"})
                return
            name = str(body.get("media", ""))
            if not NAME_RE.match(name) or not os.path.isfile(os.path.join(MEDIA_DIR, name)):
                self.reply(404, {"error": "no_media"})
                return
            job = {"id": uuid.uuid4().hex, "media": name, "state": "queued", "progress": 0.0, "message": "",
                   "error": None, "seen": time.time(), "cancelled": False}
            folder = os.path.join(JOBS_DIR, job["id"])
            os.makedirs(folder)
            with open(os.path.join(folder, "job.json"), "w", encoding="utf-8") as f:
                json.dump(body.get("job", {}), f)
            JOBS[job["id"]] = job
            refresh_active()
            threading.Thread(target=run_job, args=(job,), daemon=True).start()
            self.reply(202, {"id": job["id"]})
        else:
            self.reply(404, {"error": "not_found"})


def heartbeat_loop():
    if load_installed():
        ANALYSIS.update(probe(os.path.realpath(CURRENT_LINK)), checking=False)
    apply_update(only_if_new=True)
    ANALYSIS["checking"] = False
    while True:
        report_heartbeat()
        time.sleep(15)


if __name__ == "__main__":
    os.makedirs(RELEASES_DIR, exist_ok=True)
    shutil.rmtree(JOBS_DIR, ignore_errors=True)
    os.makedirs(JOBS_DIR, exist_ok=True)
    os.makedirs(MEDIA_DIR, exist_ok=True)
    os.chmod(os.path.join(BASE_DIR, "analysis"), 0o700)
    threading.Thread(target=heartbeat_loop, daemon=True).start()
    threading.Thread(target=job_janitor, daemon=True).start()
    server = http.server.ThreadingHTTPServer((BIND, PORT), AdminHandler)
    server.serve_forever()
"""#
}
