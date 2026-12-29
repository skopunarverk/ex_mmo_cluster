# 奥尔图托尔常驻并列世界

2026-12-28，跨应用功能，沿用 12 月 17 日多世界决策。默认无配置时只保留原有入口。配置后同一账号、同一监听、同一 Hello，青岚 main 在前，ortutol 默认 Scene 100。

## 所有权与开工自查

- WorldProfile 冻结持久共享 MMO、无限 TTL、模板与路径。WorldManager 复用已有 WorldRegistry、临时进程配对和监视器。就绪才发布，失效撤路由，配置错误启动失败。目录读实际路由和 Scene 人数。状态与包元数据可经 catalog_entries/0 查询。主世界及沙盒生命周期不依赖城市。
- CityBundleStore 按 FileStore 的版本、坐标和哈希接纳 VXR4。离线按完整 XYZ 含 halo 生成，父级只调用 Reducer。按现行 Payload 和 World.Log，VXR4 本身不含微格，初始微格由权威 overlay 恢复，实际下发含微格时使用现有扩展格式。可变日志与只读包分离。包缺失或损坏显式报错。
- 对照 Voxim 的 vxpd.py、fine32.py 和 Source/VoximTestOnly/VoxelRender/VoxelFine32.cpp，保留 VXF1 小端、Zstd 与六面 halo，8 m 子块按 XYZ 向下整除 2 聚合到 16 m。只用于呈现。静态部署期间文件不可替换。按 [RFC 9110 §13.1.2](https://www.rfc-editor.org/rfc/rfc9110#section-13.1.2) 校验条件 GET，兼收客户端裸版本。复用本仓 Plug.Conn.send_file 源码所定义的适配器文件发送，鉴权在比较版本之前。
- 独立测试库和端口，单 QUIC 监听，有限请求，退出回收。风险包括坐标错位、越权、旧日志复用、微格体积和客户端近远切换。端点成功不能证明 UE 画质或交互。

## 测试矩阵与进度

先测斜瓦手算样本、模板路径和隔离反例。再用新临时目录以真实 World/Scene 验证启动与目录、坏包拒绝。经 Phoenix 正式与开发路由测试鉴权、两个票据、200/304/404。跨应用回归覆盖 contracts、voxel、world、auth。WSL 根 mix compile --warnings-as-errors，mix test --no-start，离线全包校验与双世界 curl，证据在 .demo/observe/ortutol-fine32。视觉、实际玩家输入单独标注。

## 实跑修订

- Scene 初始碰撞在流送模式由现有 CollisionStream.box/2 推导出生 XYZ 窗口，编辑和存储仍用全包边界。整包 512 区首次构建曾触发观测超时。冷启动使用与现有入场期限同量级的 30 秒单调期限，准备就绪立刻返回。城市水体按静态基底部署，避免把整座港口激活为沙盒水槽。
- 角色投射物、锁定与爆发候选原先只读取静态拓扑。遵照 WorldManager.lookup_route_by_world/1 与 Movement.route/1 的公开身份契约，城市将世界 ID 与发射 World PID 作为查询域传给异步任务，路由失效按已有缺样处理。青岚沿用静态全拓扑。复测 ProjectileWiring 的摘除反例与真实 World/Scene。
- 旧 P0 回归对比首触与截止姿态的整张 map，连续两次同身份位置分别为 8.519 和 8.615。现行 Semblance.first_target/3 明确返回首触时间与位置，Projectile.sample 单独传当前候选。用同代身份、轨迹与接触时刻验证，不改变物理或碰撞算法。

## 产物与复跑

详见[脚本入口](../../../tools/ortutol_world/README.md)。本机分支 dyzdyz010/ortutol-fine32-world，未提交。所有日志都相对 .demo/observe/ortutol-fine32。离线产物 world_data 共 136167543 字节，基底 16e0e510681710eb。bundle.json 记录 512、144、40、18、8、8 个各级区域，共 730 个，全部由标准 Payload 解码核验。共 78531 个非空微格宏单元，其中 34695 个斜坡段。Fine32 为 VXF1 a0e3de3381c81910，122759118 字节，14618 个非空子块覆盖 2899 个 16 m 分组。FPack 实现现位于 Voxim/Source/Voxim/VoxelRender/VoxelFine32.cpp。体素小样检查见 roof-test.log，逐块完整性见 verify-fine.log。

- 编译用 `MIX_ENV=test mix compile --warnings-as-errors`，compile-final.log。第一次冷编译第三方依赖产生了 OTP 废弃提示，最终根编译无警告。
- 四个应用的回归须用独立 VM 和临时库。并置运行时先结束的应用会在 after_suite 关闭 Repo，其他应用仍持有 test_database_started 标记，产生后续级联失败。Auth 邮件还需要 Phoenix Endpoint 启动。已分别重跑。未显式启用 slow、oracle、load 等扩展标签。
- regression2.log 中 mmo_contracts 424 通过，voxel_region 默认集 2036/2037 通过，56 排除。并行 StorageS1CompactCodecTest 有一次 CharacterBridge 元数据不可用，独立文件重跑 5/5 通过。没有把这次并行失败计作全绿。projectile-model.log 为五个受影响的魔法集成文件与 CityBundleStore 共 141 通过。world5.log 中 world_server 132 通过、1 排除，含同一部署重复开关恢复与两节点。auth2.log 中 auth_server 69 通过。retest.log 的 Gate 票据单测 1 通过，证明确认态身份和防重放。只测试时使用独立挂载命名空间将隔离客户端副本只读映射至测试约定相邻路径，跨节点测试将同一构建输出映射至 tmpfs，避免 DrvFS 模块加载超过 peer RPC 时限。
- 同机复跑命令如下。check-app.sh 是本地测试辅助，只在 unshare 的私有挂载命名空间使用。需要先完成工具目录 README 中的工具链设置。

```bash
export MIX_ENV=test
d=.demo/observe/ortutol-fine32
t=tools/ortutol_world
for app in mmo_contracts voxel_region world_server; do
  bash "$t/with_pg.sh" unshare -Urm bash "$d/check-app.sh" "apps/$app/test"
done
bash "$t/with_pg.sh" mix test --no-start --no-compile apps/gate_server/test/gate_server/session/parallel_ticket_test.exs
MMO_TEST_DB_NAME=ortutol_auth_check bash "$t/with_pg.sh" bash -ec '
  PGPASSWORD="$MMO_DB_PASSWORD" createdb -h 127.0.0.1 -p "$MMO_DB_PORT" -U postgres "$MMO_TEST_DB_NAME"
  mix ecto.migrate -r DataService.Repo --no-compile
  cd apps/auth_server
  mix test --no-compile'
```

## 双世界联合验收

WSL 在工作树根执行 `bash .demo/observe/ortutol-fine32/start_dual_world_server.sh --verify`，退出码 0。证据为 smoke7.log、udp-smoke7.log、run-92RgEQp6/{catalog.json,request.bin,regions.bin,migrations.log}。使用 dev 的 umbrella 应用组合根，未打包生产 release。

- 同账号经正式登录获取 Bearer，两个目录一致，main 与 ortutol 均 online，两个场景分别签出票据。区域返回的广场地面 Y=10，L0 VXR5 中有 1049 个完整坡段，L1 VXR6 和外圈 VXR4 同版本。Fine32 实际下载并核对 SHA-256 和大小，条件请求 304。
- 单连接 QUIC 在 20083 以正式票据入场 Scene 100。SessionStart 的位置为 (364,10.91,200)，27 区 CanonicalBootstrap 与会话身份、碰撞版本和事务前缀一致。TimeProbe、Ready 后收到接地移动确认 X=364.017。lamp 请求 10 在序号 4 被接受。手持镐射线确认材质 47，5 次敲击在序号 16 挖除，使用所得库存于序号 17 放回 (364,9,201)。青岚保持序号 0。没有给账号预充材料。
- 初次开发运行曾遇到 44 种材料的测试表缺少城市材料，以及未配置生产材料白名单。脚本已改用部署版青岚属性及 deploy/.env.example 的白名单。前一轮探针漏发 TimeProbe 已修正。Windows 初始 127 个 UDP 端点，最后一轮采样结束时 110，最终复查 130，WSL 单监听由 MsQuic 创建 24 个同端口套接字。已检查测试服务、临时 PG 和对应监听释放。影像、阴影代理、UE 真实输入、跨客户端复制和完整青岚生产地图未验证。

## r13 分片上线

- 欢迎目录首项为「青岚」／「星泉大陆 · 正式主世界」／「主世界」。主场景初始化且 failure 为空才在线，人数求和只遍历静态 movement_routes，单场景无法观测时不计入。动态世界按自身场景观测。奥尔图托尔展示「精细风格测试」和「测试更精细体素风格（1/32m）· 王都海港」。
- 按 [OTP Supervisor 启动顺序](https://www.erlang.org/doc/system/sup_princ.html) 和本仓 Topology.init/1 的同步路由发布契约，先完成静态拓扑，再由 WorldManager 分配常驻实例，避免静态编号尚未发布就获配。浮空岛最后启动。VoxelRegion.Application 保留注册表与动态监督树，主世界由 Topology 启动。OverlayLog.Db 以内容版本和分片隔离，青岚 4ecf1f7864707144 用 zone_west 和 zone_east，城市 16e0e510681710eb 用 default。
- 沿用 ShardRouter.configured/0 与 WorldRegistry.default_world_id/0 契约，regions 省略、空值或显式 main 共享主世界分片，其他域按注册表及账号域授权。GET /ingame/worlds 保留运维字段并携带同源 worlds 目录。验证采用两片人数反例、正式账号二进制请求、独立 PG 和同构 release 预启动。
- 真实分片预检复现主世界两片就绪后城市启动报 definition_not_found。按 Prefab.Catalog.open_with_roots/2，青岚部署作者目录的子定义来自该世界自己的运行目录，不能将其单独挂给城市，更不能共享玩家发布记录。用 release eval 核验仓库 deploy/gameplay/qinglan/prefabs 的 32 个根可独立发布。Docker 多阶段构建复用编译时那份官方目录，VOXIM_CITY_PREFAB_CATALOG_PATH 只指定城市作者来源，城市运行目录仍由自己的内容版本决定。无此配置的本地空目录模式仅接纳本世界发布。回归以不可用的主世界目录和城市两次启动验证隔离。
