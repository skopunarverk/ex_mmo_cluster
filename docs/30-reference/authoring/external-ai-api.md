# Voxim 外部 AI 内容生产接口

供开发作者在本地制作、预演和导出内容。UE 作者路由只编入 Editor target，含 UnrealEditor -game，玩家分发包不含该监听器。MCP 使用 stdio，不另开网络端口。

```mermaid
flowchart LR
    AI[外部 AI] --> MCP[MCP stdio 或调试 CLI]
    AI --> SDK[Python SDK]
    MCP --> UE[UE 本机作者 HTTP]
    SDK --> UE
    MCP --> Auth[Auth 开发沙盒 HTTP]
    MCP --> CLI[Linux 离线作者 CLI]
    CLI --> Schema[四份 JSON Schema]
    MCP -->|Prefab 输入声明| Schema
    UE -->|规划台代理| Auth
    Auth --> Sandbox[隔离工作副本]
    Sandbox -->|显式 publish| World[权威 World]
    UE -->|正常施工意图| World
```

## 启动与信任范围

1. 使用 Python 3.10+。复制 [MCP 配置示例](../../../tools/voxim_author_mcp/mcp-config.example.json) 到宿主，按本机路径修改。无需安装 Python 包。也可在服务端仓库根直接运行下列命令，Windows PowerShell 旧版引号写法见 [README](../../../tools/voxim_author_mcp/README.md)。
2. 离线入口要求 Linux 或 Windows 上的 WSL 已按[工程指南](../engineering/project-engineering-guide.md)准备 Mix 依赖和同级 Voxim 资产。脚本默认 MIX_ENV=test，使用 --no-start。仅在对应构建已就绪时设 `VOXIM_AUTHOR_NO_COMPILE=1`。相对路径以 `VOXIM_REPO_ROOT`（默认 `ex_mmo_cluster` 仓库根）为起点，与宿主工作目录无关。Windows 桥接只转换创世 path、总规位置文件（export-override 取前两个）及 --out、--site-vxpl、--prefab-dir、--rules、--catalog、--file 的独立参数值。例如 `plans\new.json` 转为 `plans/new.json`，`D:\My Plans\a.json` 转为 `/mnt/d/My Plans/a.json`。文本筛选、预设名和 UE 路径原样传递。Linux 原生调用使用 POSIX 路径。
3. 客户端沿用现有开发启动命令，追加 `-PrefabApiPort=18090`。等待 `D3 api listening`，用 state 核对场景。规划台可在离线关卡工作。Prefab 与世界施工需要交互组件，在线施工还需已连接权威世界。UE 文件路径由客户端解释，建议使用 `D:/...` 绝对路径。独立脚本见 [CityPlan](../../../../Voxim/Docs/Prefab/tools/cityplan_api.py) 与 [Prefab](../../../../Voxim/Docs/Prefab/tools/prefab_api.py)，默认端口 18090，可传 port。
4. 直连沙盒需要已开启 dev_auto_login 的开发 Auth 和可路由的活世界。仅在隔离开发环境使用，不把作者接口暴露到公网。MCP 默认连接 `http://127.0.0.1:18090` 和 `http://127.0.0.1:4000`。仅信任进程环境指定的 `VOXIM_PREFAB_API_URL`（优先于 `VOXIM_PREFAB_API_PORT`）、`VOXIM_SERVER_HTTP_URL`，只填 HTTP(S) 源，不含账号、路径、查询或片段。不跟随跳转。工具参数不能选主机。
5. 仅向可信作者开放。保存、导出、截图能写文件，预设、加载和清空会改变草稿，发布和施工可持久改变世界。先确认目标和授权，默认使用新文件与自有沙盒。超时先查状态，禁止盲重发。仅关闭自己创建的沙盒。

```sh
python tools/voxim_author_mcp/server.py --list-tools
python tools/voxim_author_mcp/server.py --call voxim_materials_show '{"material_id":11}'
python tools/voxim_author_mcp/server.py --call voxim_cityplan_state '{}'
python tools/voxim_author_mcp/server.py --call voxim_cityplan_terrain_grid '{"min_xz":[0,0],"max_xz":[64,64],"step":4,"mode":"bare"}'
```

按 [MCP 2025-03-26 初始化契约](https://github.com/modelcontextprotocol/modelcontextprotocol/blob/main/schema/2025-03-26/schema.ts) 发送 initialize，params 至少包含 `{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"author","version":"1"}}`。缺必需参数返回 JSON-RPC -32602。成功后发送 notifications/initialized。

## 坐标、预算和守恒

- 全程 Y 向上，X/Z 水平，三维坐标顺序 XYZ。UE 轴交换和厘米换算由渲染端完成。
- Prefab 使用**定义局部**坐标。宏格 1 m，微格 1/8 m，盒为闭区间。move.delta、insert.anchor_micro 与 world_prefab.anchor 用微格，后者是世界锚点。含宏格的定义或子件须三轴 8 对齐。实例旋转后再平移，不能直接把局部格当世界格。
- CityPlan 编辑与采样使用 **plan_xz** 局部米。世界位置为规划 XYZ 加 state.offset，返回的 heights_y 已扣除 offset 的 Y。核对 loaded_file_path、revision 和 selection。相机 eye/look、dig.aim 使用 canonical 世界米。独立取景不移动角色，也不增加施工射程。
- 已加载的 state、plan 和 terrain_grid 都包含 `schema_version`（格式版本）、`revision`（当前规划的真实内容版本）及 `dirty`（是否有未保存修改）。向服务端提交时，expected_revision 取自同一沙盒的服务端响应，不能代入本地内容版本。
- **需要原始裸地时，先在活沙盒激活前采样 `mode=bare`。** 网格 `terrain_source` 取 `live_world` 或 `live_sandbox`。活沙盒激活后请求 bare 会显式返回 `bare_unavailable_in_live_sandbox`。默认 `effective` 采当前有效地形。
- 网格每轴点数为 `1 + floor((max-min)/step)`，步长 1–64 整米，默认 4，乘积最多 16384。坡度阈值 0–90 度，默认 20.5。以 `z * nx + x` 读取 heights_y、slopes_deg、buildable，分类 0 无有效判定、1 可建、2 陡坡。缺测 null 不作零高。超限按 requested_cells 分区或加大步长。
- 按[服务端 Prefab.limits](../../../apps/voxel_region/lib/voxel_region/prefab.ex)核算展开结果，每定义最多 1,048,576 宏格、32,768 微格、8,192 附件槽、128 节点、深度 8。附件依赖实体支撑。按物料体积与确认库存安排施工，1 宏格体积等于 512 微格。挖掘、建造、液体和机构能量都受服务端裁决，不能用预览或修改余额补差。创世资金遵循零和账本，静态预检不证明运行时账本已审计。
- Prefab 普通批次遇拒即停，保留已生效项。`merge: true` 仅用于纯内存草稿原子批，成功合为一步撤销，首错自动回滚草稿与选区并保留 redo 栈。禁止混入 `undo`、`redo`、`load_draft`、`save_draft`、`publish`。核对 results、applied、revision、state.publish 和目录。世界写入返回 client_seq 后查询回执，done 且 code 为 0 且 applied_seq ≥ ref 才说明接受并已应用。倾倒另查 pour_status。观察结果与视觉验收分开记录。

## 30 个工具速查

精确输入见 `--list-tools` 的 inputSchema。下表问号表示可省。

| 工具 | 调用与用途 |
|---|---|
| voxim_materials_list | filter?、authorable_only?、catalog?。按名称查材料，分辨 prefab_macro、prefab_micro、prefab_attachment。 |
| voxim_materials_show | material_id、catalog?。取 properties 与 digest_hex。 |
| voxim_magic_catalog | catalog?。列符号、预设、ir_hex 和目录摘要。 |
| voxim_magic_validate | preset、hex、file 三选一，catalog?。文件只含 ir_hex，报价按原地和全局环境估算。 |
| voxim_schema_get | name 取 city_plan、genesis、prefab_ops、magic_program。 |
| voxim_genesis_preflight | path 指向创世 JSON，只读。 |
| voxim_cityplan_cli | subcommand 和字符串数组 args，见下方导出流程。 |
| voxim_prefab_state | GET /prefab/state，检查 editing、selection、mechanism、publish。 |
| voxim_prefab_cells | GET /prefab/cells，min、max 同传或同省。 |
| voxim_prefab_catalog | GET /prefab/catalog，读 prefabs 的 id、published、system。 |
| voxim_prefab_ops | POST /prefab/ops，ops、merge?。close 独占，open 仅首项，publish 仅普通批次末项。草稿 v1 保存机构或外观绑定会被拒绝，失败立即停止替换。详见[客户端手册 §17](../../../../Voxim/Docs/Prefab/Agent-API.md)。 |
| voxim_cityplan_state | GET /cityplan/state，查加载、选中、统计、图层、时间、CLI 与沙盒状态。 |
| voxim_cityplan_plan | GET /cityplan/plan，返回 plan、revision、offset、loaded_file_path。 |
| voxim_cityplan_terrain_grid | GET /cityplan/terrain_grid，min_xz、max_xz 映射为 min、max，step?、mode?、max_slope_deg?。 |
| voxim_cityplan_load | POST /cityplan/load，path、offset?。 |
| voxim_cityplan_clear | POST /cityplan/clear，先保存。 |
| voxim_cityplan_edit | POST /cityplan/edit，op 与参数平铺。先选中再 resize_massing、duplicate_massing、update_terrace、update_channel 或 update_road_width。另有 add_*、move_massing、rotate_massing、set_option、ghost、delete、undo、redo、save。 |
| voxim_cityplan_camera | POST /cityplan/camera，mode 为 birdseye、ortho、ortho_top、pedestrian 或 off，eye?、look?、ortho_width_m?、fov?。 |
| voxim_cityplan_layers | POST /cityplan/layers，按需传 massings、earthworks、roads、walls、districts、nodes、slope_heatmap 布尔值。 |
| voxim_cityplan_ui | POST /cityplan/ui，visible?、tool?、select_kind 与 select_id 成对，空 id 清选。built 随 banner 传。 |
| voxim_cityplan_time | POST /cityplan/time，依序处理 preset?、time_of_day?、delta_hours?。 |
| voxim_cityplan_prefab_backfill | POST /cityplan/prefab_backfill，action=open_editor 打开选中体块，默认 bind 需 massing_id、prefab_id。 |
| voxim_cityplan_cli_check | POST /cityplan/cli_check，compile 默认 true，查 cli_running、last_cli_summary。 |
| voxim_cityplan_client_sandbox | POST /cityplan/sandbox，op 取 open、apply、sync、refresh、publish、close。查 sandbox_busy、sandbox_last_error、sandbox_plan_rev。 |
| voxim_cityplan_server_sandbox | 直连 Auth，action、sandbox_id?、since_seq?、probe_box?、body?，见下表。 |
| voxim_world_prefab | POST /world/prefab，place 用 id、anchor、orientation?，replace 用 instance 和 id，remove 用 instance。instance 为 [birth,occ]。 |
| voxim_world_terrain | POST /world/terrain，dig 用 micro、aim?，build 用 macro、material，pour 用 macro、count?，pour_status 查进度。 |
| voxim_world_intent | GET /world/intent?seq=N，桥接可设 await_done=true、timeout_s 默认 120。拒绝查看 code、reason。 |
| voxim_view | POST /view，eye、look、fov?、blend_seconds?，或 reset=true。 |
| voxim_capture | POST /capture，path 为绝对 PNG 路径，show_ui?。默认异步，wait_s>0 要求 MCP 能看到全新同路径文件，等到 PNG 结束块。 |

编辑和回填的 prefab_id 必须是 64 位小写十六进制。edge_mode 取 retaining_wall、natural_slope 或 buttress。zone 和 district_zone 使用 [CityPlan Schema](schemas/city-plan-v1.schema.json) 的 district.zone 枚举。

select_kind 区分大小写，仅接受 `massing`、`earthwork`、`terrace`、`channel`、`district`、`road`、`wall`、`node`。非法种类或缺配对字段时 MCP 在发包前拒绝。直连 UE 时这两种情况会清选并返回 invalid_args。合法种类的非空 ID 找不到实体时，UE 返回 `entity_not_found` 并清除旧选择。重新选择并核对 state.selection 后才可执行依赖选中项的操作。

## 活沙盒

统一前缀 `/ingame/city_plan/sandbox`。客户端代理和直连是两种控制方式，同一沙盒只安排一个写入方。直连的 sandbox_id 放顶层，POST 参数放 body 中。

| action | 方法和后缀 | 输入 |
|---|---|---|
| open | POST /open | body 可以只给 bounds_macro_xyz 两个 XYZ 整数角点，也可以给 plan 对象或 plan_json 字符串（二者互斥），并可附带 bounds_macro_xyz。可另指定 sandbox_id。 |
| status | GET /:id | 记录 session_nonce、revision、source_seq。 |
| changes | GET /:id/changes | 顶层 since_seq?、probe_box?，后者用六整数数组或逗号串 x0,y0,z0,x1,y1,z1，各轴递增。 |
| validate | POST /:id/validate | plan 和 plan_json 必须二选一，按真实基面只读编译。 |
| apply | POST /:id/apply | plan 和 plan_json 二选一，加 expected_revision、expected_session_nonce，核对 dirty_regions。 |
| refresh | POST /:id/refresh | 合并外部变化并重演。 |
| publish | POST /:id/publish | 新 key、expected_revision、expected_session_nonce，会写入活世界，检查 live_receipt。 |
| delete | DELETE /:id | 释放自有工作副本。 |

MCP 从 content[0].text 读取 JSON，先检查 isError。HTTP 失败保留 http_status 与原始 JSON body。409 应核对 error、actual、conflicts、dirty_regions 和当前状态，人工或按任务授权处理冲突后再提交。会话代际变化时停止旧写入。离线失败返回 returncode、body（若可解析）与 stderr 摘要。命令行失败退出码为 1。

## 导出和静态预检

使用 [CityPlan](schemas/city-plan-v1.schema.json)、[Prefab Ops](schemas/prefab-ops-v1.schema.json)、[Magic Program](schemas/magic-program-v2.schema.json)、[Genesis](schemas/genesis-v1.schema.json) 确认形状。跨对象引用、编译和运行时裁决由原入口负责。先用 edit 的 save 保存计划，按 [CityPlan CLI](../../../apps/voxel_region/lib/voxel_region/city_plan/cli.ex) 传独立参数。例如以下各行为一次 voxim_cityplan_cli 输入。

```jsonl
{"subcommand":"validate","args":["plan.json"]}
{"subcommand":"bulk-fill","args":["plan.json","--prefab-dir","prefabs","--rules","rules.json","--out","filled.json"]}
{"subcommand":"compile","args":["filled.json","--site-vxpl","site.vxpl","--prefab-dir","prefabs"]}
{"subcommand":"export-vxpl","args":["filled.json","--site-vxpl","site.vxpl","--prefab-dir","prefabs","--out","city.vxpl"]}
```

单独导出 Sekai 局部覆盖时，使用 `{"subcommand":"export-override","args":["original.json","renamed.json","--out","override.json"]}`。编辑版 geo_anchor 必须保留 sekai_world_fingerprint_hex、sekai_settlement_id、sekai_generator_version，缺少溯源会返回 missing_sekai_provenance。此命令只支持城名、城门调整和坊区改名，不含 bulk-fill 新增的 placements。建筑落地使用 export-vxpl。

子命令只接受各自声明的选项，未知、重复和缺值均在写文件前拒绝。compile 和 export-vxpl 的 --site-vxpl 与 --flat-y、--flat-mat 互斥。隔离 World 用场址 XYZ 盒限定液体，按 [OTP 进程监视语义](https://www.erlang.org/doc/system/ref_man_processes.html#monitors) 由独立进程在调用者退出时也能停服并清理临时目录。

离线回归在 WSL 用 `mix test --no-start apps/voxel_region/test/author_cli_test.exs` 运行。每例独立临时目录，以 ParcelCodec 冷读渠心水材质和正水量，错误选项须返回具体原因且不生成文件。按 [MCP 测试说明](../../../tools/voxim_author_mcp/README.md) 验证非法批次不发 HTTP 请求。[Draft 2020-12 的 prefixItems 和 items](https://json-schema.org/draft/2020-12/json-schema-core#section-10.3.1) 按固定前缀与剩余项校验，任意长度数组的 publish 末项规则由 MCP 显式检查。

按需填充和导出差异。没有真实基面时可用 --flat-y 做明确标记的平面试验。检查 skipped_optional、土方与实例数量。将产物 key、path 和可选 delta_m 纳入目标清单副本的 world_features.parcels，调用 voxim_genesis_preflight，核对 status 和 world_pack。示例 `{"path":"deploy/genesis/qinglan/genesis.json"}` 只检查仓内样本。静态预检不安装地块，也不证明实际施工或视觉效果。
