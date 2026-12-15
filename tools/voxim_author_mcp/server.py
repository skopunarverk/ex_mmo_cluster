"""Voxim 作者工具注册、stdio 协议与等价命令行。"""
import argparse
from http.client import HTTPException
import json
import math
from pathlib import Path
import re
import subprocess
import sys

if __package__:
    from . import client
else:
    import client

S = {"type": "string"}
TEXT = {**S, "minLength": 1}
I = {"type": "integer"}
N = {"type": "number"}
B = {"type": "boolean"}
UINT = {**I, "minimum": 0}
HEX_ID = {**S, "pattern": "^[0-9a-fA-F]{64}$"}
SCHEMAS = Path(__file__).resolve().parents[2] / "docs/30-reference/authoring/schemas"
CITY_DEFS = json.loads((SCHEMAS / "city-plan-v1.schema.json").read_text(encoding="utf-8"))["$defs"]
PREFAB_ID = CITY_DEFS["placement"]["properties"]["prefab_id"]
EDGE_MODE = {**S, **CITY_DEFS["earthwork"]["properties"]["edge_mode"]}
ZONE = {**S, **CITY_DEFS["district"]["properties"]["zone"]}
INITIALIZE_PARAMS = {
    "type": "object",
    "required": ["protocolVersion", "capabilities", "clientInfo"],
    "properties": {
        "protocolVersion": TEXT,
        "capabilities": {"type": "object"},
        "clientInfo": {"type": "object", "required": ["name", "version"],
                       "properties": {"name": TEXT, "version": TEXT}},
    },
}


def enum(words):
    return {**S, "enum": words.split()}


def vector(size, item=N):
    return {"type": "array", "items": item, "minItems": size, "maxItems": size}


XZ, XYZ, CELL = vector(2), vector(3), vector(3, I)


def obj(required="", **fields):
    return {"type": "object", "properties": fields, "required": required.split(), "additionalProperties": False}


def variants(key, cases):
    """同一份分支描述同时提供字段索引与每个动作的精确参数。"""
    choices = []
    fields = {}
    for name, schema in cases.items():
        fields.update(schema["properties"])
        choices.append(obj(" ".join([key, *schema["required"]]),
                           **{key: enum(name)}, **schema["properties"]))
    return {**obj(key, **{key: enum(" ".join(cases))}, **fields), "oneOf": choices}


building = dict(center_xz=XZ, size_m=XYZ, ground_y=N, ori=N, label_zh=S)
segment = dict(start_xz=XZ, end_xz=XZ)
nodes = dict(start_node=S, end_node=S)
corners = dict(corner_a_xz=XZ, corner_b_xz=XZ)
edit = variants("op", {
    "resize_massing": obj("delta", delta=CELL),
    "duplicate_massing": obj(),
    "update_terrace": obj("target_y edge_mode", target_y=I, edge_mode=EDGE_MODE),
    "update_channel": obj("width_m bed_y water_y bank_material", width_m=N, bed_y=I, water_y=I, bank_material=I),
    "update_road_width": obj("width_m", width_m=N),
    "add_massing": obj("center_xz size_m", **building),
    "move_massing": obj("id center_xz", id=TEXT, center_xz=XZ, ground_y=N),
    "rotate_massing": obj(),
    "add_road": obj("start_xz end_xz", **segment, **nodes, width_m=N),
    "add_wall": obj("start_xz end_xz", **segment, **nodes),
    "add_prefab": obj("center_xz size_m prefab_id", **building, prefab_id=PREFAB_ID),
    "add_terrace": obj("corner_a_xz corner_b_xz", **corners, target_y=N, edge_mode=EDGE_MODE),
    "add_channel": obj("start_xz end_xz", **segment, width_m=N, water_y=N),
    "add_district": obj("corner_a_xz corner_b_xz", **corners, zone=ZONE, name_zh=S),
    "set_option": obj(earthwork_submode=enum("channel terrace"), edge_mode=EDGE_MODE, target_y=N, road_width=N,
                      channel_width=N, district_zone=ZONE, prefab_index=I, shortcut_overlay=B),
    "delete": obj("kind id", kind=TEXT, id=TEXT),
    "undo": obj(), "redo": obj(), "save": obj(path=S),
    "ghost": obj(active=B, cursor_xz=XZ, anchor_xz=XZ, ground_y=N),
})

sid = {**TEXT, "pattern": "^[a-zA-Z0-9_-]{1,64}$"}
plan = dict(plan={"type": "object"}, plan_json=TEXT)
guard = dict(expected_revision=UINT, expected_session_nonce=TEXT)


def plan_body(required="", **extra):
    sources = [{"required": [key]} for key in plan]
    if "bounds_macro_xyz" in extra:
        # 只有不带计划时才匹配此分支。单一计划可以同时附带工作盒。
        sources.append(obj("bounds_macro_xyz", **extra))
    return {**obj(required, **plan, **extra), "oneOf": sources}


sandbox = variants("action", {
    "open": obj("body", sandbox_id=sid, body=plan_body(sandbox_id=sid, bounds_macro_xyz=vector(2, CELL))),
    "status": obj("sandbox_id", sandbox_id=sid),
    "changes": obj("sandbox_id", sandbox_id=sid, since_seq=UINT,
                   probe_box={"anyOf": [vector(6, I), {**S, "pattern": r"^-?\d+(,-?\d+){5}$"}]}),
    "apply": obj("sandbox_id body", sandbox_id=sid, body=plan_body("expected_revision expected_session_nonce", **guard)),
    "validate": obj("sandbox_id body", sandbox_id=sid, body=plan_body()),
    "refresh": obj("sandbox_id", sandbox_id=sid),
    "publish": obj("sandbox_id body", sandbox_id=sid,
                   body=obj("key expected_revision expected_session_nonce", key=TEXT, **guard)),
    "delete": obj("sandbox_id", sandbox_id=sid),
})
# 多种动作有不同的 body 结构，具体约束只在各自分支定义。
sandbox["properties"]["body"] = {"type": "object"}

TOOLS = {}
HANDLERS = {}


def tool(name, description, schema, handler):
    name = "voxim_" + name
    TOOLS[name] = dict(name=name, description=description, inputSchema=schema)
    HANDLERS[name] = handler


def options(**values):
    args = []
    for key, value in values.items():
        flag = "--" + key.replace("_", "-")
        if value is True:
            args.append(flag)
        elif value is not False:
            args.extend([flag, value])
    return args


tool("materials_list", "筛选材料及可编辑粒度 / List materials and authoring permissions",
     obj(filter=S, authorable_only=B, catalog=TEXT),
     lambda **args: client.cli("materials", "list", *options(**args)))
tool("materials_show", "读取材料物性 / Inspect one material by ID", obj("material_id", material_id=UINT, catalog=TEXT),
     lambda material_id, **args: client.cli("materials", "show", str(material_id), *options(**args)))
tool("magic_catalog", "查询符号、预设及摘要 / List magic symbols, presets and digest", obj(catalog=TEXT),
     lambda **args: client.cli("magic", "catalog", *options(**args)))
tool("magic_validate", "三选一校验法术并估价 / Validate one preset, IR hex or JSON file and quote cost",
     {**obj(preset=TEXT, hex=TEXT, file=TEXT, catalog=TEXT),
      "oneOf": [{"required": [k]} for k in ("preset", "hex", "file")]},
     lambda **args: client.cli("magic", "validate", *options(**args)))
tool("schema_get", "获取作者 JSON Schema / Fetch authoring schema",
     obj("name", name=enum("city_plan genesis prefab_ops magic_program")), lambda name: client.cli("schema", name))
tool("genesis_preflight", "只读预检创世清单 / Preflight genesis without applying it",
     obj("path", path=TEXT), lambda path: client.cli("genesis", "preflight", path))
tool("cityplan_cli", "离线总规校验、填充、编译或导出，参数逐项传入 / Run offline planner with an argv array",
     obj("subcommand args", subcommand=enum("validate bulk-fill compile export-vxpl export-override"),
         args={"type": "array", "items": S, "minItems": 1}),
     lambda subcommand, args: client.cli("city-plan", subcommand, *args))


def route(name, path, description, schema=None, *, get=False):
    def send(**args):
        if get:
            return client.request(path, query=args)
        return client.request(path, args)
    tool(name, description, schema or obj(), send)


route("prefab_state", "/prefab/state", "读取草稿、机构与发布状态 / Inspect draft, mechanism and publication", get=True)
route("prefab_cells", "/prefab/cells", "局部宏格闭区间或全稿 / Read an inclusive local macro box or all cells",
      {**obj(min=CELL, max=CELL), "dependentRequired": {"min": ["max"], "max": ["min"]}}, get=True)
route("prefab_catalog", "/prefab/catalog", "读取客户端预制件目录 / List client prefabs", get=True)
prefab_schema = SCHEMAS / "prefab-ops-v1.schema.json"
route("prefab_ops", "/prefab/ops", "open 仅首项，close 独占，publish 仅普通批末项，merge 仅内存草稿",
      json.loads(prefab_schema.read_text(encoding="utf-8")))
route("cityplan_state", "/cityplan/state", "查看选中项、图层与异步任务 / Inspect selection, layers and jobs", get=True)
route("cityplan_plan", "/cityplan/plan", "读取完整总规、偏移和版本 / Fetch plan, offset and revision", get=True)
tool("cityplan_terrain_grid", "采样规划局部 XZ 坡度，最多 16384 格 / Sample plan-local slopes, max 16384 points",
     obj("min_xz max_xz", min_xz=XZ, max_xz=XZ, step={**I, "minimum": 1, "maximum": 64},
         mode=enum("bare effective"), max_slope_deg={**N, "minimum": 0, "maximum": 90}),
     lambda min_xz, max_xz, **args: client.request("/cityplan/terrain_grid", query=dict(min=min_xz, max=max_xz, **args)))
route("cityplan_load", "/cityplan/load", "加载客户端总规文件 / Load client plan with optional offset in metres",
      obj("path", path=TEXT, offset=XYZ))
route("cityplan_clear", "/cityplan/clear", "清空沙盘 / Clear current plan")
route("cityplan_edit", "/cityplan/edit", "编辑或保存总规，使用规划局部坐标 / Edit or save in plan-local coordinates", edit)
route("cityplan_camera", "/cityplan/camera", "设置规划相机 / Set planning camera",
      obj("mode", mode=enum("birdseye ortho ortho_top pedestrian off"), eye=XYZ, look=XYZ, ortho_width_m=N, fov=N))
route("cityplan_layers", "/cityplan/layers", "开关沙盘图层 / Toggle planning layers",
      obj(massings=B, earthworks=B, roads=B, walls=B, districts=B, nodes=B, slope_heatmap=B))
route("cityplan_ui", "/cityplan/ui", "设置工具、选择与提示 / Set tool, selection and banner",
      {**obj(visible=B, tool=enum("select terrace road wall district prefab bulldoze"),
             select_kind=enum("massing earthwork terrace channel district road wall node"), select_id=S,
             banner=S, built=B), "dependentRequired": {"select_kind": ["select_id"], "select_id": ["select_kind"], "built": ["banner"]}})
route("cityplan_time", "/cityplan/time", "调整预览光照时间 / Set preview time",
      obj(preset=enum("live morning noon day sunset night cycle"), time_of_day=N, delta_hours=N))
route("cityplan_prefab_backfill", "/cityplan/prefab_backfill", "打开编辑器或绑定体块 / Open editor or bind prefab to massing",
      {**obj(action=enum("bind open_editor"), massing_id=TEXT, prefab_id=PREFAB_ID),
       "oneOf": [obj("action", action=enum("open_editor")), obj("massing_id prefab_id", action=enum("bind"), massing_id=TEXT, prefab_id=PREFAB_ID)]})
route("cityplan_cli_check", "/cityplan/cli_check", "异步触发校验或编译 / Start client validation or compilation",
      obj(compile=B))
route("cityplan_client_sandbox", "/cityplan/sandbox", "由客户端操作活沙盒，发布会改世界 / Drive client sandbox, publish writes live",
      obj("op", op=enum("open apply sync refresh publish close")))
tool("cityplan_server_sandbox", "直连开发沙盒，发布会改世界 / Access dev sandbox directly, publish writes live",
     sandbox, client.sandbox)
tool("world_intent", "查询回执，可等到拒绝或应用 / Read receipt or await rejection or application",
     obj("seq", seq=UINT, await_done=B, timeout_s={**N, "exclusiveMinimum": 0}), client.intent)
instance = vector(2, UINT)
route("world_prefab", "/world/prefab", "向世界提交预制件意图，锚点为微格 / Submit prefab intent with micro anchor",
      variants("op", {"place": obj("id anchor", id=HEX_ID, anchor=CELL, orientation={**UINT, "maximum": 23}),
                      "replace": obj("id instance", id=HEX_ID, instance=instance),
                      "remove": obj("instance", instance=instance)}))
route("world_terrain", "/world/terrain", "采掘、建造或倾倒及查进度 / Dig, build, pour or read progress",
      variants("op", {"dig": obj("micro", micro=CELL, aim=XYZ), "build": obj("macro material", macro=CELL, material=UINT),
                      "pour": obj("macro", macro=CELL, count={**I, "minimum": 1}), "pour_status": obj()}))
route("view", "/view", "世界米独立取景或复位 / Frame in canonical metres or reset",
      {**obj(reset=B, eye=XYZ, look=XYZ, fov=N, blend_seconds=N),
       "oneOf": [{"required": ["reset"], "properties": {"reset": {"const": True}}},
                 {"required": ["eye", "look"], "properties": {"reset": {"const": False}}}]})
tool("capture", "截图至客户端绝对路径，可等待新 PNG / Capture to absolute client path, optionally wait for new PNG",
     obj("path", path=TEXT, show_ui=B, wait_s={**N, "minimum": 0}), client.capture)


def check(value, schema, field="arguments"):
    """只检查桥接参数形状。草稿操作、总规和法术的业务规则由各自入口执行。"""
    kind = schema.get("type")
    types = {"string": (str,), "integer": (int,), "boolean": (bool,), "array": (list,),
             "object": (dict,), "number": (int, float)}
    if kind and type(value) not in types[kind]:
        raise ValueError(f"{field}: expected {kind}")
    if "enum" in schema and value not in schema["enum"]:
        raise ValueError(f"{field}: expected {schema['enum']}")
    if "const" in schema and value != schema["const"]:
        raise ValueError(f"{field}: expected {schema['const']}")
    if kind == "string":
        if len(value) < schema.get("minLength", 0) or not re.fullmatch(schema.get("pattern", r"(?s).*"), value):
            raise ValueError(f"{field}: invalid string")
    if kind in ("integer", "number"):
        if (isinstance(value, float) and not math.isfinite(value)
                or not schema.get("minimum", -math.inf) <= value <= schema.get("maximum", math.inf)
                or value <= schema.get("exclusiveMinimum", -math.inf)):
            raise ValueError(f"{field}: out of range")
    if kind == "array":
        if not schema.get("minItems", 0) <= len(value) <= schema.get("maxItems", math.inf):
            raise ValueError(f"{field}: invalid array length")
        for i, item in enumerate(value):
            check(item, schema["items"], f"{field}[{i}]")
    if isinstance(value, dict):
        props = schema.get("properties", {})
        needed = set(schema.get("required", []))
        for key in value:
            needed.update(schema.get("dependentRequired", {}).get(key, []))
            if key in props:
                check(value[key], props[key], f"{field}.{key}")
            elif schema.get("additionalProperties") is False:
                raise ValueError(f"{field}: unknown field {key}")
        if missing := needed - value.keys():
            raise ValueError(f"{field}: missing {sorted(missing)}")
    for mode in ("oneOf", "anyOf"):
        if mode not in schema:
            continue
        matches = 0
        for case in schema[mode]:
            try:
                check(value, case, field)
            except ValueError:
                continue
            matches += 1
        if not matches or (mode == "oneOf" and matches != 1):
            raise ValueError(f"{field}: expected {mode} the documented parameter sets")


def check_prefab_batch(ops, merge):
    """先检查整批顺序与副作用，拒绝时不发 HTTP 请求。"""
    forbidden = TOOLS["voxim_prefab_ops"]["inputSchema"]["$defs"]["nonMergeOp"]["enum"]
    for index, row in enumerate(ops):
        op = row["op"]
        if op == "close" and len(ops) != 1:
            raise ValueError("close must be submitted alone")
        if op == "open" and index != 0:
            raise ValueError("open must be first")
        if op == "publish" and index != len(ops) - 1:
            raise ValueError("publish must be last")
        if merge and op in forbidden:
            raise ValueError(f"{op} is not allowed with merge")


def call_tool(tool, args):
    if not isinstance(tool, str) or tool not in TOOLS:
        raise ValueError(f"Unknown tool: {tool}")
    schema = TOOLS[tool]["inputSchema"]
    if tool == "voxim_prefab_ops":
        # 完整 Schema 提供给宿主，桥接检查信封与操作名，再检查批次约束。
        schema = obj("ops", ops={"type": "array", "items": {"type": "object", "required": ["op"],
                                                             "properties": {"op": TEXT}}}, merge=B)
    check(args, schema)
    if tool == "voxim_prefab_ops":
        check_prefab_batch(args["ops"], args.get("merge", False))
    try:
        return HANDLERS[tool](**args)
    except (OSError, HTTPException, subprocess.SubprocessError, KeyError) as exc:
        raise client.AuthorError(error=type(exc).__name__, detail=str(exc)) from exc


def encode(value):
    return json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")


def error(code, message, ident=None):
    return {"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": message}}


def rpc(msg):
    if isinstance(msg, list) and msg:
        return [r for item in msg if (r := rpc(item)) is not None] or None
    if (not isinstance(msg, dict) or msg.get("jsonrpc") != "2.0" or not isinstance(msg.get("method"), str)
            or ("id" in msg and type(msg["id"]) not in (int, str))):
        return error(-32600, "Invalid Request")
    if "id" not in msg:
        return None
    ident, method, params = msg["id"], msg["method"], msg.get("params", {})
    if not isinstance(params, dict):
        return error(-32602, "Expected object params", ident)
    if method == "initialize":
        try:
            check(params, INITIALIZE_PARAMS, "params")
        except ValueError as exc:
            return error(-32602, str(exc), ident)
        version = params["protocolVersion"]
        result = dict(protocolVersion=version if version in ("2024-11-05", "2025-03-26") else "2025-03-26",
                      capabilities={"tools": {}}, serverInfo=dict(name="voxim-author", version="1.0.0"))
    elif method == "ping":
        result = {}
    elif method == "tools/list":
        result = {"tools": list(TOOLS.values())}
    elif method == "tools/call":
        try:
            data = call_tool(params.get("name"), params.get("arguments", {}))
            failed = False
        except ValueError as exc:
            return error(-32602, str(exc), ident)
        except client.AuthorError as exc:
            data, failed = exc.detail, True
        result = {"content": [{"type": "text", "text": encode(data).decode()}], "isError": failed}
    else:
        return error(-32601, "Method not found", ident)
    return {"jsonrpc": "2.0", "id": ident, "result": result}


def read_body(stream, line):
    length = None
    while line.strip():
        key, sep, value = line.partition(b":")
        if not sep:
            raise ValueError("Invalid header")
        if key.lower() == b"content-length":
            length = int(value)
        line = stream.readline()
    if length is None or not 0 < length <= 64 * 1024 * 1024:
        raise ValueError("Invalid Content-Length")
    return stream.read(length)


def serve(stream, output):
    while line := stream.readline():
        if not line.strip():
            continue
        header = line.lower().startswith((b"content-length:", b"content-type:"))
        try:
            msg = json.loads(read_body(stream, line) if header else line)
        except ValueError:
            reply = error(-32700, "Parse error")
        else:
            try:
                reply = rpc(msg)
            except Exception as exc:
                print(repr(exc), file=sys.stderr)
                reply = error(-32603, "Internal error", msg.get("id") if isinstance(msg, dict) else None)
        if reply is not None:
            raw = encode(reply)
            output.write(f"Content-Length: {len(raw)}\r\n\r\n".encode() + raw if header else raw + b"\n")
            output.flush()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--list-tools", action="store_true")
    group.add_argument("--call", nargs=2, metavar=("TOOL", "JSON"))
    args = parser.parse_args()
    if not args.list_tools and not args.call:
        serve(sys.stdin.buffer, sys.stdout.buffer)
        return 0
    try:
        result = list(TOOLS.values()) if args.list_tools else call_tool(args.call[0], json.loads(args.call[1]))
    except (ValueError, client.AuthorError) as exc:
        result = exc.detail if isinstance(exc, client.AuthorError) else {"error": str(exc)}
        sys.stdout.buffer.write(encode(result) + b"\n")
        return 1
    sys.stdout.buffer.write(encode(result) + b"\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
