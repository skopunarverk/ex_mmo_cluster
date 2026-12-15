"""开发作者传输层。仅连接配置的端点，不跟随重定向。"""
from http.client import HTTPConnection, HTTPSConnection
import json
import os
from pathlib import Path
import re
import subprocess
import time
from urllib.parse import quote, urlencode, urlsplit


class AuthorError(Exception):
    """保留上游诊断，交给 MCP 和命令行共同呈现。"""

    def __init__(self, **detail):
        self.detail = detail
        super().__init__(str(detail))


def to_wsl_path(path):
    path = str(path).replace("\\", "/")
    if re.match(r"^[a-zA-Z]:/", path):
        return "/mnt/" + path[0].lower() + path[2:]
    return path


def _wsl_args(args):
    """按离线命令的参数位置转换路径，保留普通文本中的反斜杠。"""
    command, action, *values = args
    paths = {"--catalog", "--file", "--out", "--site-vxpl", "--prefab-dir", "--rules"}
    positional = 0
    if command == "city-plan":
        positional = 2 if action == "export-override" else 1
    elif command == "genesis" and action == "preflight":
        positional = 1
    result = [command, action]
    for i, value in enumerate(values):
        is_path = i < positional or (i > 0 and values[i - 1] in paths)
        result.append(to_wsl_path(value) if is_path else value)
    return result


def cli(*args):
    root = Path(os.environ.get("VOXIM_REPO_ROOT", Path(__file__).resolve().parents[2])).resolve()
    prefix = []
    if os.name == "nt":
        prefix = ["wsl.exe", "--exec", "env"]
        if "VOXIM_AUTHOR_NO_COMPILE" in os.environ:
            prefix.append("VOXIM_AUTHOR_NO_COMPILE=" + os.environ["VOXIM_AUTHOR_NO_COMPILE"])
        args = _wsl_args(args)
    cmd = [*prefix, "bash", "deploy/scripts/voxim-author-cli.sh", *args]
    result = subprocess.run(cmd, cwd=root, capture_output=True, timeout=300, stdin=subprocess.DEVNULL)
    diagnostics = dict(returncode=result.returncode, stderr=result.stderr.decode("utf-8", "replace")[-2048:])
    try:
        body = json.loads(result.stdout)
    except ValueError as exc:
        raise AuthorError(error="invalid_cli_json", **diagnostics) from exc
    if result.returncode or not isinstance(body, dict) or body.get("status") == "error":
        raise AuthorError(error="cli_failed", body=body, **diagnostics)
    return body


def _base(server):
    if server:
        url = os.getenv("VOXIM_SERVER_HTTP_URL", "http://127.0.0.1:4000")
    elif "VOXIM_PREFAB_API_URL" in os.environ:
        url = os.environ["VOXIM_PREFAB_API_URL"]
    else:
        port = int(os.getenv("VOXIM_PREFAB_API_PORT", "18090"))
        url = f"http://127.0.0.1:{port}"
    base = urlsplit(url)
    if (base.scheme not in ("https", "http") or not base.hostname or base.username is not None
            or base.port == 0 or base.path not in ("", "/")
            or not re.fullmatch(r"(?:\[[0-9a-fA-F:.]+\]|[\w.-]+)(?::[0-9]+)?", base.netloc)
            or any(c in url for c in "\\?#%") or any(ord(c) <= 32 for c in url)):
        raise ValueError("Expected HTTP(S) origin without credentials, path, query or fragment")
    return base


def request(path, body=None, *, query=None, method=None, server=False, timeout=120):
    base = _base(server)
    connection = HTTPSConnection if base.scheme == "https" else HTTPConnection
    conn = connection(base.hostname, base.port, timeout=timeout)
    if query:
        values = {k: ",".join(map(str, v)) if isinstance(v, list) else v for k, v in query.items()}
        path += "?" + urlencode(values, safe=",")
    data = None if body is None else json.dumps(body, allow_nan=False).encode()
    try:
        conn.request(method or ("GET" if data is None else "POST"), path, data,
                     {"Content-Type": "application/json", "Accept": "application/json"})
        with conn.getresponse() as response:
            raw = response.read()
            status = response.status
    finally:
        conn.close()
    try:
        reply = json.loads(raw)
    except ValueError as exc:
        raise AuthorError(error="invalid_http_json", http_status=status,
                          body=raw[:2048].decode("utf-8", "replace")) from exc
    if not 200 <= status < 300 or not isinstance(reply, dict):
        raise AuthorError(error="http_failed", http_status=status, body=reply)
    if reply.get("error") or reply.get("ok") is False or (
            path == "/prefab/ops" and reply.get("applied", 0) < len(reply.get("results", []))):
        raise AuthorError(error="author_rejected", http_status=status, body=reply)
    return reply


def sandbox(action, sandbox_id=None, body=None, **query):
    path = "/ingame/city_plan/sandbox/"
    if action == "open":
        payload = dict(body or {})
        if sandbox_id is not None:
            if payload.setdefault("sandbox_id", sandbox_id) != sandbox_id:
                raise ValueError("conflicting sandbox_id")
        return request(path + "open", payload, server=True)
    path += quote(sandbox_id, safe="")
    if action == "delete":
        return request(path, method="DELETE", server=True)
    if action == "status":
        return request(path, server=True)
    if action == "changes":
        return request(path + "/changes", query=query, server=True)
    return request(path + "/" + action, body or {}, server=True)


def intent(seq, await_done=False, timeout_s=120):
    deadline = time.monotonic() + timeout_s
    result = None
    while (remaining := deadline - time.monotonic()) > 0:
        result = request("/world/intent", query={"seq": seq}, timeout=remaining)
        if not await_done or (result["done"] and (result["code"] != 0 or result["applied_seq"] >= result["ref"])):
            return result
        time.sleep(max(0, min(0.25, deadline - time.monotonic())))
    raise AuthorError(error="intent_timeout", body=result)


def capture(wait_s=0, **body):
    if not wait_s:
        return request("/capture", body)
    path = Path(body["path"])
    if not path.is_absolute() or path.exists():
        raise ValueError("wait_s requires a new absolute path visible to the MCP process")
    result = request("/capture", body)
    deadline = time.monotonic() + wait_s
    while time.monotonic() < deadline:
        if path.is_file() and path.stat().st_size >= 12:
            with path.open("rb") as image:
                image.seek(-12, 2)
                if image.read() == b"\0\0\0\0IEND\xaeB\x60\x82":
                    return result
        time.sleep(0.1)
    raise AuthorError(error="capture_timeout", body=result)
