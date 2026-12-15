"""作者接口契约测试，HTTP 替身只记录请求或返回诊断，不模拟世界裁决。

按 README 命令运行，协议与错误测试核对握手、发包前拒绝和 SDK 退出码。
真实离线导出使用自有临时目录，验证文件头和报告大小，退出时清理。
"""
from http.client import HTTPException
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch
from urllib.error import URLError
from urllib.parse import urlsplit, parse_qs

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parents[2] / "Voxim/Docs/Prefab/tools"))
import client
import cityplan_api
import server

NAMES = """materials_list materials_show magic_catalog magic_validate schema_get genesis_preflight
cityplan_cli prefab_state prefab_cells prefab_catalog prefab_ops cityplan_state cityplan_plan
cityplan_terrain_grid cityplan_load cityplan_clear cityplan_edit cityplan_camera cityplan_layers
cityplan_ui cityplan_time cityplan_prefab_backfill cityplan_cli_check cityplan_client_sandbox
cityplan_server_sandbox world_prefab world_terrain world_intent view capture""".split()
CONFLICT = {"error": "external_conflict", "dirty_regions": [[0, 1, 2, 3]],
            "conflicts": [{"placement_id": "桥", "conflict_cells": [[1, 2, 3]]}]}
INIT = {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}


def run(*args, data=b""):
    p = subprocess.run([sys.executable, str(HERE / "server.py"), *args],
                       input=data, capture_output=True, timeout=300)
    if p.returncode:
        raise AssertionError((p.stdout, p.stderr))
    return p.stdout


def invoke(tool, **args):
    return server.call_tool("voxim_" + tool, args)


class Echo(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"null")
        response = dict(path=url.path, query=parse_qs(url.query), body=body, method=self.command)
        if url.path == "/cityplan/state":
            self.send_response(500)
            self.end_headers()
            self.wfile.write("规划台异常".encode())
            return
        if url.path.endswith("/publish"):
            self.send_response(409)
            response = CONFLICT
        else:
            self.send_response(200)
        self.end_headers()
        self.wfile.write(json.dumps(response).encode())

    do_POST = do_DELETE = do_GET

    def log_message(self, *args):
        pass


class Bridge(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        http = ThreadingHTTPServer(("127.0.0.1", 0), Echo)
        cls.port = http.server_port
        thread = threading.Thread(target=http.serve_forever)
        thread.start()
        cls.addClassCleanup(http.server_close)
        cls.addClassCleanup(thread.join)
        cls.addClassCleanup(http.shutdown)
        url = f"http://127.0.0.1:{cls.port}"
        env = patch.dict(os.environ, VOXIM_PREFAB_API_URL=url, VOXIM_SERVER_HTTP_URL=url)
        env.start()
        cls.addClassCleanup(env.stop)

    def test_stdio(self):
        for header in (False, True):
            with self.subTest(header=header):
                version = "2024-11-05" if header else "2025-03-26"
                data = b""
                for i, (method, params) in enumerate([
                    ("initialize", dict(INIT, protocolVersion=version)),
                    ("notifications/initialized", {}), ("ping", {}), ("tools/list", {}),
                    ("tools/call", {"name": "voxim_prefab_state"}),
                    ("tools/call", {"name": "bad"}),
                    ("tools/call", {"name": "voxim_materials_show", "arguments": {"material_id": True}}),
                ]):
                    msg = dict(jsonrpc="2.0", method=method, params=params)
                    if i != 1:
                        msg["id"] = i
                    raw = json.dumps(msg).encode()
                    data += (f"Content-Length: {len(raw)}\r\n\r\n".encode() + raw if header else raw + b"\n")
                stream = io.BytesIO(run(data=data))
                replies = []
                while line := stream.readline():
                    if header:
                        self.assertTrue(line.startswith(b"Content-Length: "))
                        self.assertEqual(stream.readline(), b"\r\n")
                        line = stream.read(int(line.split(b":")[1]))
                    replies.append(json.loads(line))
                self.assertEqual([r["id"] for r in replies], [0, 2, 3, 4, 5, 6])
                init = replies[0]["result"]
                self.assertEqual(init["capabilities"], {"tools": {}})
                self.assertEqual(init["protocolVersion"], version)
                self.assertEqual(replies[1]["result"], {})
                self.assertEqual(replies[2]["result"]["tools"], json.loads(run("--list-tools")))
                result = replies[3]["result"]
                self.assertEqual(json.loads(result["content"][0]["text"])["path"], "/prefab/state")
                for reply in replies[-2:]:
                    self.assertEqual(reply["error"]["code"], -32602)

    def test_initialize_required_fields(self):
        for key in INIT:
            with self.subTest(missing=key):
                params = INIT.copy()
                del params[key]
                reply = server.rpc(dict(jsonrpc="2.0", id=9, method="initialize", params=params))
                self.assertEqual(reply["error"]["code"], -32602)

    def test_tools(self):
        tools = json.loads(run("--list-tools"))
        self.assertCountEqual([t["name"] for t in tools], ["voxim_" + n for n in NAMES])
        for t in tools:
            schema = t["inputSchema"]
            self.assertEqual(schema["type"], "object")
            self.assertIsInstance(schema["properties"], dict)
            self.assertTrue(set(schema.get("required", [])) <= schema["properties"].keys())
            self.assertTrue(t["description"])

    def test_prefab(self):
        cells = invoke("prefab_cells", min=[-1, 0, 0], max=[3, 2, 1])
        self.assertEqual(cells["query"], {"min": ["-1,0,0"], "max": ["3,2,1"]})
        batch = dict(ops=[{"op": "open"}], merge=True)
        self.assertEqual(invoke("prefab_ops", **batch)["body"], batch)

    def test_prefab_batch_preflight(self):
        ops = [{"op": "open"}, {"op": "publish"}]
        self.assertEqual(invoke("prefab_ops", ops=ops)["body"]["ops"], ops)
        with patch.object(client, "request") as request:
            for names, merge, invalid in [
                (["undo", "open"], False, "open"),
                (["publish", "undo"], False, "publish"),
                *[(["open", op], True, op)
                  for op in ("undo", "redo", "load_draft", "save_draft", "publish")],
            ]:
                with self.subTest(names=names), self.assertRaisesRegex(ValueError, invalid):
                    invoke("prefab_ops", ops=[{"op": name} for name in names], merge=merge)
            request.assert_not_called()

    def test_close_alone(self):
        close = {"op": "close"}
        self.assertEqual(invoke("prefab_ops", ops=[close])["body"]["ops"], [close])
        for ops in ([close, {"op": "undo"}], [{"op": "open"}, close]):
            with self.assertRaisesRegex(ValueError, "close"):
                invoke("prefab_ops", ops=ops)

    def test_cityplan_validation(self):
        for tool, args in [
            ("cityplan_edit", dict(op="add_prefab", center_xz=[0, 0], size_m=[1, 2, 3], prefab_id="A"*64)),
            ("cityplan_prefab_backfill", dict(massing_id="m", prefab_id="A"*64)),
            ("cityplan_edit", dict(op="update_terrace", target_y=1, edge_mode="invalid")),
            ("cityplan_edit", dict(op="add_district", corner_a_xz=[0, 0], corner_b_xz=[2, 2], zone="invalid")),
            ("cityplan_edit", dict(op="set_option", district_zone="invalid")),
            ("cityplan_ui", dict(select_kind="Massing", select_id="m")),
        ]:
            with self.subTest(args=args), self.assertRaises(ValueError):
                invoke(tool, **args)
        selected = invoke("cityplan_ui", select_kind="earthwork", select_id="a")
        self.assertEqual(selected["body"]["select_id"], "a")

    def test_sdk_text_error(self):
        p = subprocess.run([sys.executable, cityplan_api.__file__, "state", "--port", str(self.port)],
                           capture_output=True, timeout=10)
        self.assertEqual(p.returncode, 1)
        self.assertFalse(p.stderr)
        result = json.loads(p.stdout)
        self.assertEqual(result["http_status"], 500)
        self.assertIn("规划台异常", result["body"])

    def test_sdk_transport_errors(self):
        for exc in (HTTPException("bad reply"), URLError("offline")):
            with self.subTest(exc=exc), patch.object(cityplan_api.HTTPConnection, "request", side_effect=exc):
                result = cityplan_api.state(port=self.port)
                self.assertIn(str(exc), result["detail"])
                self.assertTrue(result["error"])

    def test_cityplan(self):
        params = dict(min_xz=[-1.5, 0], max_xz=[4, 5], step=2, mode="bare", max_slope_deg=18.5)
        for result in [invoke("cityplan_terrain_grid", **params), cityplan_api.terrain_grid(**params, port=self.port)]:
            self.assertEqual(result["path"], "/cityplan/terrain_grid")
            self.assertEqual(result["query"], dict(min=["-1.5,0"], max=["4,5"], step=["2"],
                                                   mode=["bare"], max_slope_deg=["18.5"]))
        self.assertEqual(invoke("cityplan_plan")["path"], "/cityplan/plan")
        self.assertEqual(cityplan_api.plan(port=self.port), invoke("cityplan_plan"))
        op = dict(op="resize_massing", delta=[1, 2, -3])
        self.assertEqual(invoke("cityplan_edit", **op)["body"], op)
        self.assertEqual(cityplan_api.edit(**op, port=self.port)["body"], op)

    def test_sandbox(self):
        base = "/ingame/city_plan/sandbox/"
        for action, method, path in [("open", "POST", "open"), ("status", "GET", "abc"),
                                     ("changes", "GET", "abc/changes"), ("apply", "POST", "abc/apply"),
                                     ("validate", "POST", "abc/validate"), ("refresh", "POST", "abc/refresh"),
                                     ("delete", "DELETE", "abc")]:
            args = {"action": action, "sandbox_id": "abc"}
            if action in ("open", "validate", "apply"):
                args["body"] = {"plan": {}}
            if action == "apply":
                args["body"].update(expected_revision=0, expected_session_nonce="x")
            if action == "changes":
                args.update(since_seq=0, probe_box=[1, 2, 3, 4, 5, 6])
            r = invoke("cityplan_server_sandbox", **args)
            self.assertEqual((r["method"], r["path"]), (method, base + path))
            if action == "open":
                self.assertEqual(r["body"], {"sandbox_id": "abc", "plan": {}})
            if action == "changes":
                self.assertEqual(r["query"], {"since_seq": ["0"], "probe_box": ["1,2,3,4,5,6"]})

    def test_sandbox_plan_sources(self):
        bounds = [[0, 0, 0], [5, 5, 5]]
        for source in ({}, {"plan": {}}, {"plan_json": "{}"}):
            body = dict(source, bounds_macro_xyz=bounds)
            self.assertEqual(invoke("cityplan_server_sandbox", action="open", body=body)["body"], body)
        for action in ("open", "validate", "apply"):
            body = dict(plan={}, plan_json="{}")
            if action == "apply":
                body.update(expected_revision=1, expected_session_nonce="x")
            with self.subTest(action=action), self.assertRaises(ValueError):
                invoke("cityplan_server_sandbox", action=action, sandbox_id="abc", body=body)

    def test_conflict(self):
        params = dict(action="publish", sandbox_id="abc",
                      body=dict(key="k", expected_revision=3, expected_session_nonce="x"))
        msg = dict(jsonrpc="2.0", id=7, method="tools/call",
                   params=dict(name="voxim_cityplan_server_sandbox", arguments=params))
        result = json.loads(run(data=json.dumps(msg).encode() + b"\n"))["result"]
        self.assertTrue(result["isError"])
        error = json.loads(result["content"][0]["text"])
        self.assertEqual((error["http_status"], error["body"]), (409, CONFLICT))

    def test_invalid_arguments(self):
        for name, args in [("magic_validate", dict(hex="aa", preset="abc")),
                           ("cityplan_edit", dict(op="resize_massing", delta=[1, 2])),
                           ("cityplan_server_sandbox", dict(action="status", sandbox_id="../x")),
                           ("cityplan_server_sandbox", dict(action="status", sandbox_id="a" * 65)),
                           ("world_prefab", dict(op="place", id="a"*64, anchor=[0, 0, 0], orientation=24)),
                           ("world_prefab", dict(op="remove")),
                           ("cityplan_terrain_grid", dict(min_xz=[0, 0], max_xz=[2, 2], step=0))]:
            with self.assertRaises(ValueError):
                invoke(name, **args)

    def test_paths(self):
        self.assertEqual(client.to_wsl_path(r"D:\hemifuture\ex_mmo_cluster\x"), "/mnt/d/hemifuture/ex_mmo_cluster/x")
        self.assertEqual(client.to_wsl_path("C:/foo bar/baz.json"), "/mnt/c/foo bar/baz.json")
        self.assertEqual(client.to_wsl_path("/mnt/d/s"), "/mnt/d/s")
        self.assertEqual(client.to_wsl_path(r"plans\new.json"), "plans/new.json")

    def test_wsl_argv(self):
        success = subprocess.CompletedProcess([], 0, b"{}", b"")
        with patch.object(client, "os", environ={}) as platform, \
                patch.object(subprocess, "run", return_value=success) as launch:
            platform.name = "nt"
            invoke("cityplan_cli", subcommand="export-override",
                   args=[r"plans\old.json", r"plans\new.json", "--out", r"D:\out\a.json"])
            self.assertEqual(launch.call_args.args[0][-4:], ["plans/old.json", "plans/new.json", "--out", "/mnt/d/out/a.json"])
            for label in (r"普通\文字", r"D:\label"):
                invoke("materials_list", filter=label, catalog=r"defs\c.json")
                self.assertEqual(launch.call_args.args[0][-4:], ["--filter", label, "--catalog", "defs/c.json"])

    def test_world(self):
        self.assertEqual(invoke("world_intent", seq=5, await_done=False)["query"], {"seq": ["5"]})
        self.assertEqual(invoke("capture", path="D:/x.png", wait_s=0)["body"], {"path": "D:/x.png"})

    def test_deadline(self):
        with patch.object(client, "request", return_value={"done": False}) as send, \
                patch.object(client.time, "monotonic", side_effect=[0, 0, .05, .1, .2]), \
                patch.object(client.time, "sleep"):
            with self.assertRaises(client.AuthorError):
                invoke("world_intent", seq=5, await_done=True, timeout_s=.1)
            self.assertEqual(send.call_count, 1)

    def test_wait_for_application(self):
        accepted = dict(done=True, code=0, ref=7)
        with patch.object(client, "request", side_effect=[dict(accepted, applied_seq=6), dict(accepted, applied_seq=7)]):
            self.assertEqual(invoke("world_intent", seq=1, await_done=True)["applied_seq"], 7)

    def test_capture_wait(self):
        with patch.object(client, "request") as send, patch.object(Path, "exists", return_value=True):
            with self.assertRaises(ValueError):
                invoke("capture", path=str(HERE / "old.png"), wait_s=1)
            send.assert_not_called()
        with patch.object(client, "request", return_value={"ok": True}), \
                patch.object(Path, "exists", return_value=False), patch.object(Path, "is_file", return_value=True), \
                patch.object(Path, "stat") as stat, patch.object(Path, "open") as image:
            stat.return_value.st_size = 12
            image.return_value.__enter__.return_value = io.BytesIO(b"\0\0\0\0IEND\xaeB\x60\x82")
            self.assertTrue(invoke("capture", path=str(HERE / "new.png"), wait_s=1)["ok"])

    def test_bad_origin(self):
        for base in ("file:///etc", "http://host@localhost", "http://localhost/?a", "http://[::1]other"):
            with patch.dict(os.environ, VOXIM_PREFAB_API_URL=base), self.assertRaises(ValueError):
                invoke("prefab_state")

    def test_cli_error(self):
        failure = subprocess.CompletedProcess([], 1, b'{"status":"error","reason":"bad"}', b"compiler")
        with patch.object(subprocess, "run", return_value=failure), self.assertRaises(client.AuthorError) as error:
            invoke("magic_validate", preset="unknown")
        self.assertEqual(error.exception.detail["returncode"], 1)
        self.assertEqual(error.exception.detail["body"]["reason"], "bad")
        self.assertEqual(error.exception.detail["stderr"], "compiler")


@unittest.skipUnless(os.getenv("VOXIM_AUTHOR_INTEGRATION") == "1", "未启用 Linux 作者 CLI")
class Linux(unittest.TestCase):
    def test_export_vxpl(self):
        plan = dict(schema_version=1, plan_id="test", display_name="试验",
                    phases=[dict(id="p", label="一期", order=1)], bounds_macro_xyz=[[0, 0, 0], [5, 5, 5]],
                    geo_anchor=dict(source_window_m=[5, 5], target_world_key="test", target_frame="world",
                                    voxim_content_version_hex="4e3884197a1eb247", origin_macro=[0, 0, 0],
                                    basis_2x2=[[1, 0], [0, 1]], elevation_datum="fixed_y", elevation_offset_m=0))
        with tempfile.TemporaryDirectory(prefix="voxim vxpl ") as folder:
            path = Path(folder) / "plan.json"
            out = path.with_suffix(".vxpl")
            path.write_text(json.dumps(plan), encoding="utf-8")
            result = invoke("cityplan_cli", subcommand="export-vxpl",
                            args=[str(path), "--flat-y", "1", "--flat-mat", "10", "--prefab-dir", folder, "--out", str(out)])
            data = out.read_bytes()
            self.assertEqual(data[:4], b"VXPL")
            self.assertEqual(result["vxpl_bytes"], len(data))
        self.assertFalse(out.exists())

    def test_material(self):
        result = json.loads(run("--call", "voxim_materials_show", '{"material_id":11}'))
        self.assertEqual(result["material"]["id"], 11)

    def test_magic(self):
        self.assertTrue(invoke("magic_catalog")["symbols"])

    def test_schema(self):
        self.assertEqual(invoke("schema_get", name="city_plan")["title"], "city-plan-v1")

    def test_genesis(self):
        result = invoke("genesis_preflight", path="deploy/genesis/qinglan/genesis.json")
        self.assertEqual((result["status"], result["world_pack"]), ("ok", "qinglan_launch_v1"))


if __name__ == "__main__":
    unittest.main()
