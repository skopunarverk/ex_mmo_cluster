# world_server

2026-09-19 测试边界整改：`test/world_server/movement` 验证当前 Voxim 的 World 路由、
跨 Scene 移交与双节点邻区编排；这些测试调用 World API，故从 Scene app 迁入。
`test/support/movement_fixture.exs` 每个用例复制参数到独立临时目录，使用当前 kernel 创建
新世界，不修改发布 manifest、不共享日志、不手工拼 BEAM 路径。
单 app 运行用 `elixir --sname world_tests -S mix test --no-start`；需要命名节点的用例明确检查此条件。
普通路由及纯值测试不启动数据库，持久化测试才调用共享 `MmoTest.Database.start!`。

正式文档已迁移到 `docs/` 目录。

- [2026-04-10-应用说明](docs/2026-04-10-应用说明.md)

## 运行时边界

`WorldServer.Session` 是玩家和 NPC 共用的角色会话占用 owner，由本应用常驻监督。
控制器通过 `claim/4`、`prepare_transfer/4`、`commit_transfer/4` 协作，原调用进程是被监视的 owner；Gate 停止不撤销 NPC 会话。
Gate使用 `prepare_transfer_request/4`、`commit_transfer_request/4` 的OTP异步请求形式，仍由原Gate发出，caller身份与同步入口裁决相同。
`cancel_transfer/3`与prepare来自同一发送者：超时或关闭即使早于prepare回执，也能撤销随后产生的目标预留；旧/其他owner不能取消新会话。
该控制面不拥有第二套输入槽或时间锚点，网络到达时间仍在Gate冻结，由Player唯一接纳。

`WorldServer.CityProject` 是城市规划出口 B（线上协同建城）的权威批准修订与分期单元 owner，由 `WorldServer.Application` 常驻监督。玩家与 NPC（经 `NpcServer.Skills.CityBuild`）共用 `execute_unit/4` 提交施工键 `{project_id, plan_rev, unit_id}`，由本服务核验批准修订与分期解锁资格后交 `VoxelRegion.World.city_unit_intent/4` 按角色权限与真实材料扣款原子提交并落盘持久完工回执；项目进度纯粹从 `World.city_unit_receipts/3` 派生，零影子状态。

`WorldServer.Movement` 按 `:movement_routes` 把 scene_id 解析到 Scene 与 canonical `VoxelRegion.World`，并在控制面连接相邻 Scene。
配置了拓扑文件（`VOXIM_TOPOLOGY` → `:world_server, :topology`）时，`WorldServer.Application` 启动 `WorldServer.Topology`：
按文件在本节点起本地 Scene（可经本地 Replica）、用 `:peer` 在本机起 Scene 节点（同步透传 `:mmo_contracts` 世界钟配置，并按 `:voxel_region, :weather` 显式配置决定天气开关），写路由、连接相邻 Scene，全部就绪后应用才启动完毕，
Auth / Gate / NPC 因运行时依赖排在其后。拓扑格式与部署见仓库根 `deploy/README.md`；测试 `test/world_server/topology_test.exs`。
旧的区域租约、跨 chunk 事务协调与 world pack 链路（MapLedger、TransactionCoordinator 等）已于 2026-09-30 随旧客户端删除。

## 并列城市

可选的 `:parallel_worlds` 由 WorldManager 在启动时拉起并通过原动态表发布。共享服以 `catalog_entries/0` 观察目录。投射物、追踪和冲击波只查询同一物理域。城市使用 PG 日志，青岚保留原静态分区。参见[部署与验证](../../tools/ortutol_world/README.md)。

分片部署先由 Topology 同步发布静态路由，再由 WorldManager 分配常驻城市，最后启动浮空岛。青岚人数汇总静态路由，城市只读自己的 Scene。城市系统蓝图由镜像内的 `VOXIM_CITY_PREFAB_CATALOG_PATH` 指定，不继承青岚的作者目录或玩家发布记录。
