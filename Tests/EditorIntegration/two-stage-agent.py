"""Run the real chat composer against a local, deterministic two-stage server."""
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
PRODUCTS = Path(os.getenv("DEBUG_PRODUCTS", ROOT / ".build/DerivedData/Build/Products/Debug"))
APP = PRODUCTS / "VAutoLang.app/Contents/MacOS"


class Planner(BaseHTTPRequestHandler):
    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        name = req["response_format"]["json_schema"]["name"]
        system, user = (msg["content"] for msg in req["messages"])
        assert "기능 위키" in system and "전체를 1.5배속" in user
        if name == "edit_direction":
            out = dict(goal="방향확인번호42", lookup="list_clips", query="", tasks=["구간 확인", "속도 변경"])
        elif name == "edit_task_review":
            assert all(s in user for s in ["방향확인번호42", "list_clips:", "속도 변경"])
            out = dict(decisions=self.server.votes, question="" if self.server.votes == ["ok"] else "전체 구간인가요?")
        else:
            raise ValueError(name)
        self.server.calls.append(name)
        answer = dict(message=dict(role="assistant", content=json.dumps(out)), finish_reason="stop")
        body = json.dumps(dict(choices=[answer])).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def test():
    with tempfile.TemporaryDirectory() as directory, HTTPServer(("127.0.0.1", 0), Planner) as server:
        fixture = Path(directory) / "trip.mp4"
        binary = Path(directory) / "AgentRequests"
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=duration=60:size=320x180:rate=24",
                        "-c:v", "libx264", "-preset", "ultrafast", fixture], check=True)
        subprocess.run(["swiftc", "-parse-as-library", "-swift-version", "6", "-target",
                        os.uname().machine + "-apple-macos26.0", "-I", PRODUCTS, "-F", PRODUCTS,
                        "-Xlinker", "-rpath", "-Xlinker", PRODUCTS, "-Xlinker", "-rpath", "-Xlinker", APP,
                        "-framework", "VideoLingoCore", APP / "VAutoLang.debug.dylib", "AgentRequests.swift",
                        "AgentPhrases.swift", "-o", binary], cwd=Path(__file__).parent, check=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for votes in [["ok"], ["ask"], [], ["ok", "ok"]]:
                server.calls, server.votes = [], votes
                result = subprocess.run([binary, fixture, f"http://127.0.0.1:{server.server_port}/v1", "0", "1",
                                         "-editChat.speakReplies", "NO"], check=True, timeout=40, text=True,
                                        env=dict(os.environ, SET="practice", ONLY="전체를 1.5배속", TRACE_AGENT="1"),
                                        stdout=subprocess.PIPE)
                assert server.calls == ["edit_direction", "edit_task_review"], server.calls
                assert "feature_wiki → direction → list_clips → details" in result.stdout
                expected = "SCORE 1 0 0" if votes == ["ok"] else "SCORE 0 1 0"
                assert expected in result.stdout, result.stdout
                print("PASS", votes, expected)
        finally:
            server.shutdown()


if __name__ == "__main__":
    test()
