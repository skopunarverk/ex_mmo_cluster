# 多部件 Prefab 与质量耦合落地及后续清单

## 验证范围

以服务端 `4d7ec4d9` 工作树和上一份目录 `000dd48c…` 为基线。用手排 IR、旧目录反例和真实 Program、Cost 校验符号、参数与报价。通过临时 World 的合法取能和地面瞄准验证普通施法拒绝且不扣费。用冻结蓝图验证历史读回与当前发布的区别。共享目录涉及跨应用契约，沿用[机构联调记录](2026-12-13-world-mechanisms.md)的五应用回归和独立临时 PostgreSQL。此次 ExUnit 不覆盖 UE 运行与双端复制。

## 已正式实装（v1 生产目录基线）

当前魔法目录仍为 v6，挂点使用 IR v2。服务端 [Catalog](../../../apps/voxel_region/lib/voxel_region/magic/catalog.ex) 指向 [发布字节](../../../apps/voxel_region/priv/magic/8d1d4310478f8aa8af0d92412a90285a903ba7438e4fc8be545ca9016cd9a5be.json)，SHA-256 为 `8d1d4310478f8aa8af0d92412a90285a903ba7438e4fc8be545ca9016cd9a5be`。Voxim 同名副本在 `Content/Voxel/Magic/Published/`。部署时将同一文件作为 `VOXIM_MAGIC_CATALOG_PATH` 对应的 `magic-catalog.json`，客户端也须选中同一摘要。此处记录代码与资产基线，部署、打包与新版客户端联调另验。

沿用 `2398fd93` 的内容寻址发布方式。在 `000dd48c…` 后只追加两项，原 35 个符号、35 个预设和全部运行、施法者及配额参数不变。已发布 37 项，预留 13 项，封存 18 项，合计覆盖 0–67。保留 26 的 `cpl.mass` 预留身份与 65 的 `anchor.volley` 语义。早期试验目录的 65/66 字节不能按本目录解释。

| 编号 | 机械响应 | 精确编码 |
| --- | --- | --- |
| 66 | `cpl.mass_coupling`，按质量吸引或排斥 | 半径为整数厘米 1–65535。q（J/kg）等于 `q_floor_raw − 32768 + q_milli_raw / 1000`，千分位 0–999 |
| 67 | `cpl.radial_damping`，径向阻尼 | 同一半径范围。b（s⁻¹）等于 `b_centi_raw / 100`，原值 1–10000 |

每组每种响应至多一次。表面锚由目录签名约束，手锚被拒。下文服务端相对路径以 `apps/voxel_region/lib/voxel_region/` 为根。

- `magic/coupling_program.ex` 直接加载发布目录。挂点组合须共用半径，Program 解码、Signature 验签、Cost 报价、Structure 建构，实际建场与负载交由机构结算。普通地面施法缺少机构和载荷，`world/casting.ex` 在报价与施放前统一拒绝，日志记录 `:mechanism_required`，线上返回既有 `:invalid_program`，不扣费。
- `prefab_mechanism.ex`（PrefabMechanism）随材料密度和分件几何计算质量属性。`coupled_mechanism.ex`（CoupledMechanism）推进平移与转动，MechanismContact 处理碰撞，MechanismPower 结算供能，MechanismAutoTrim 对单活动件求解并验证稳定性。固定格进入世界体素，活动件按实例扣还材料。
- `prefab/mechanism_codec.ex` 与 `prefab/disk_codec.ex` 保存 VXPD v5 定义。并行工作树中的 v6 活动件发光面、v7 玩家面灯、v8 固定热板继续兼容。v7/v8 按蓝图冻结摘要读回 `7903d8e8…`、`000dd48c…` 或本次新版，发布绑定要求与当前 World 一致，过期返回 `:stale_magic_catalog`。旧定义保持原字节和身份。
- `world/mechanisms.ex`（World.Mechanisms）以 20 Hz 推进，每帧 20 个 2.5 ms 子步，供能拍 500 ms。Gate 上行控制 `0x88`，回执 `0x68`，权威帧通过 M1 `domain 3 kind 8` 下发。Hello 65 不变。[协议与历史证据](2026-12-13-world-mechanisms.md)中的旧摘要与试验编号只适用于对应记录。
- Voxim `Source/Voxim/VoxelRender/` 下，`VoxelPrefabEditorInteraction.cpp` 接入真实 `WBP_PrefabEditor`，默认自动配平（J），高级模式（T）允许调参。`VoxelMechanismPresentation.cpp` 依权威姿态插值，`VoxelSurfaceInstanceBackend.cpp` 用 18 槽实例数据保存静止采样坐标，覆盖 Opaque 和 `M_VoxelTransparent`。运动网格隔离 Lumen、DF 和 HWRT，柔和暖色点光源随挂点移动，亮度跟随权威功率。可通过 `Voxel.Mechanism.Status` 读回帧和部件状态。

## 后续专项

### B1 · 运行态持久化与冷重启恢复

**现状与入口**　VXPD v5 发布定义已落盘。动态姿态、线速度与角速度、挂点余能、总线余额、额外载荷及断供模式留在 World 内存。沿 `world/mechanisms.ex` 的 `stage`、`tick`、`snapshot` 追到 `world/prefabs.ex` 和 `overlay_log.ex`。

**验收**　在检查点或 Overlay 记录恢复所需最小状态，按实例、定义摘要与提交序号重建。对加载、偏转、断供的装置做真实冷重启，核对恢复首帧、后续运动与能量账，确认建构费只扣一次。拆除后重启不复活，缺定义或版本不兼容时明确报错。

### B2 · 多人双端复制验收与大世界 AOI 裁剪

**现状与入口**　已有单端实服验证。放拆和每 50 ms 向订阅者发全量机构表。查看 `world/mechanisms.ex` 的 `broadcast`、`send_snapshot`，以及 `apps/mmo_contracts/lib/mmo_contracts/voxel/mechanism_snapshot.ex` 和 `apps/gate_server/lib/gate_server/session/quic_connection.ex`。

**验收**　两个真实客户端同服在线，A 放置、扰动、改载、断电和拆除，B 按实例、定义、部件和权威帧核对同一事件。按玩家视距与完整 XYZ Chunk 窗口裁剪 kind 8，覆盖垂直跨窗、离开、重入和重连。窗外无残影，重入收到当前全态，记录每帧条目与字节数。

### B3 · 真实能源经济与供能网络对接

**现状与入口**　在线活动机构从独立 5 MJ 本地总线支付建构与运行，尚未扣角色灵炁或接入聚灵石和区域网络。固定热板另走热术安装结算。查看 `mechanism_power.ex`、`world/mechanisms.ex` 的 `start` 与 `power`、`world/casting.ex`、`world/supply.ex`。

**验收**　从合法余额执行安装，成功只扣一次，失败不扣。接入聚灵石或供能链，核对输入、损耗、做功和余能。切断源头、耗尽储能和恢复供能时，下游按拍失托或重建，断链不凭空补能。

### B4 · 活动件互撞、角色双向反作用与结构强度

**现状与入口**　`mechanism_contact.ex`、`coupled_mechanism.ex` 和 `world/mechanisms.ex` 的 `floor_boxes` 覆盖低速粗糙固定承座和世界地面 OBB 接触，地面采样限初始格所在柱下 16 m。角色侧从 `apps/scene_server/lib/scene_server/movement/intent.ex` 追踪。

**验收**　两活动件相撞不穿透，记录双方冲量和耗散。角色站立、跳离、推撞时，承载与反作用在两侧一致。运行中局部体素编辑同步更新材料账、质量、惯量和碰撞形状。按接头材料验证极限内承载、超限断裂和拆分后的复制结果。

### B5 · 既有特例与载具对齐（可选）

**现状与入口**　传送信标浮动和自转使用客户端作者动画，见 Voxim `Docs/Gameplay/Beacon/motion.md`。飞空艇见 `vehicle/simulator.ex`、`vehicle/world_bridge.ex`，配平见 `mechanism_auto_trim.ex` 与 Voxim `Source/Voxim/Voxel/Prefab/VoxelMechanismAutoTrim.cpp`。

**验收**　按需迁移选定部件，逐项对照传送落点、交互、载具操控与能耗，保证同一部件只有一个姿态来源。多活动件、多耦合组须用非对称载荷和扰动验证稳定性，服务端复核有效解，不可解时给出失败原因。现有信标和 Galaxia 固定路线维持原行为。

## 本轮验证与复跑

WSL Ubuntu-22.04，Elixir 1.20.5，OTP 29.1.2。两仓文件逐字节一致，去掉末两项后按原格式序列化可逐字节还原上一版。Catalog 实载核对摘要、37 个符号、26 预留位以及全部 35 个预设解码。只测试的 `bench/island_workshop.exs` 启动日志以 `published_magic` 记录正式摘要。

| 应用 | 通过 | 覆盖 |
| --- | ---: | --- |
| voxel_region | 520 | 魔法、挂点、装配、预制件、工作台、浮空岛、访问与闭包 |
| mmo_contracts | 168 | wire、魔法、机构、Prefab、M1 |
| world_server | 7 | 浮空岛路由 |
| scene_server | 19 | 工作台承载、运动结构、Prefab 碰撞、玩家线协议及魔法动量 |
| gate_server | 4 | 发布、机构分发与会话编码 |

合计 718 项通过。另有 3 项 `:load` 合成压测按默认配置排除。首轮 VoxelRegion 有一项火雨测试超时。出生广播早于下一发定时器注册，测试改为同步读取 World 序号后再拨虚拟时钟，复跑通过。生产连施逻辑和超时阈值保持原样。工作台与雷击测试另跑 13 项通过，未重复计数。

以下在 WSL Bash 从仓库根运行，依赖本机 PostgreSQL 14 安装包缓存、空闲本地端口和同级 Voxim 夹具。每次创建新证据目录，记录用例清单与日志，临时数据库退出时停服。

```bash
export PATH=$HOME/voxim-toolchains/elixir-1.20.5/bin:$HOME/voxim-toolchains/otp-29.1.2/bin:$HOME/.cargo/bin:$HOME/.local/bin:$PATH
export ERL_FLAGS='+S 4:4' MIX_ENV=test HEX_OFFLINE=1 CARGO_NET_OFFLINE=true
mkdir -p .demo/observe
export O=$(mktemp -d "$PWD/.demo/observe/mass-landing.XXXXXX")
set -e
run_suite() {
  printf '%s\n' "$@" | sort -u > "$O/${PWD##*/}.list"
  mix test --no-start $(cat "$O/${PWD##*/}.list") --seed 0 --trace --include benchmark
}
(
  pg=$(mktemp -d /tmp/mass-db52-pg.XXXXXX)
  dpkg-deb -x /var/cache/apt/archives/postgresql-14_*.deb "$pg"
  export PATH="$pg/usr/lib/postgresql/14/bin:$PATH"
  openssl rand -hex 22 > "$pg/pw"
  initdb -D "$pg/data" -U postgres --auth-local=trust --auth-host=scram-sha-256 --pwfile="$pg/pw" --no-locale -E UTF8
  export MMO_DB_HOST=127.0.0.1 MMO_DB_PORT=55491 MMO_DB_USER=postgres MMO_DB_PASSWORD=$(cat "$pg/pw")
  unset MMO_TEST_DB_NAME
  pg_ctl -D "$pg/data" -l "$pg/postgres.log" -o "-h 127.0.0.1 -p 55491 -k $pg -c jit=off -c max_connections=20" -w start
  trap 'pg_ctl -D "$pg/data" -m fast -w stop' EXIT
  cd apps/voxel_region
  run_suite test/{*magic*,prefab*,workshop*,*mechanism*,*assembly,vertical_motion,rigid_motion,floating_island*,*access*,*closure*,storage_s1_compact_codec,residency_required,activity_residency_dependencies,world_thermal_mount}_test.exs test/voxel_region/{prefab_draft,body_admission_world}_test.exs
) > "$O/voxel_region.log" 2>&1
(cd apps/mmo_contracts && run_suite test/mmo_contracts/*wire_test.exs test/mmo_contracts/{codec_ownership,voxim_m1_contract,r7_prefab,floating_island}_test.exs test/projectile_wire_test.exs) > "$O/mmo_contracts.log" 2>&1
(cd apps/world_server && run_suite test/world_server/floating_island*_test.exs) > "$O/world_server.log" 2>&1
(cd apps/scene_server && run_suite test/movement/{workshop_support,kinematic_structure}_test.exs test/scene_server/movement/{prefab_collision,player_wire,momentum_magic_slice2}_test.exs) > "$O/scene_server.log" 2>&1
(cd apps/gate_server && run_suite test/gate_server/{voxim_prefab_publish_dispatch,session_codec_owner}_test.exs) > "$O/gate_server.log" 2>&1
grep -H '^Result:' "$O"/*.log
```
