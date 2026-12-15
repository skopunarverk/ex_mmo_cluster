# world_genesis

声明式公测世界创世（World Genesis）与上线运维控制面。

本应用作为独立 Umbrella App 存在，与业务域应用保持**单向依赖**与**系统正交**：
- `auth_server` / `world_server` / `voxel_region` / `data_service` / `npc_server` 均**不反向依赖** `world_genesis`；
- 在 `voxim_server` Release 启动序列中，`world_genesis` 排在底层存储与物理世界（`data_service` / `voxel_region`）就绪之后、`world_server` / `gate_server` / `npc_server` 启动之前，确保 `WorldServer.Sovereignty`、`WorldServer.Party`、`WorldServer.Market.Maintainer` 与 `WorldServer.FloatingIsland.Boot` 启动时即可直接读取已落库的完备世界状态：

```mermaid
flowchart LR
  DS[data_service] --> VR[voxel_region]
  VR --> SS[scene_server]
  SS --> AS[auth_server]
  AS --> WG[world_genesis]
  WG --> WS[world_server]
  WS --> GS[gate_server]
  GS --> NS[npc_server]
```

## 正交域划分

| 模块 | 职责 |
| :--- | :--- |
| `WorldGenesis` | 创世编排根与全局零和账本守恒校验（`preflight/2`、`apply/2`、`audit/1`） |
| `WorldGenesis.Manifest` | 声明式清单 JSON/Map 信任边界解析门面 |
| `WorldGenesis.Preflight` | 零写入离线静态预检编排 |
| `WorldGenesis.Boot` | Release 启动门禁（`VOXIM_GENESIS_PATH` 触发，失败阻断开服） |
| `WorldGenesis.Release` | 运维 Release CLI（`preflight!/2`、`apply!/2`、`audit/1`） |
| `WorldGenesis.Domains.Auth` | 公测注册策略、一次性初始邀请批次、管理员邮箱引导 |
| `WorldGenesis.Domains.Society` | 国家 / 公会 / 公共行会（`order`）、税率、外交立场、32 m 行政主权分区与层级地理分区合并 |
| `WorldGenesis.Domains.Economy` | 官方执事 NPC、多枢纽市集配置、防套利分层种子挂单、周期执事委托合约与零和审计 |
| `WorldGenesis.Domains.Residents` | 常驻 NPC 居民、组织/行会归属、启动资金/创世物资、创世队伍与 NPC 服务绑定 |
| `WorldGenesis.Domains.WorldFeatures` | 静态地块、体素保护区、传送灯塔与服务锚点 |

## 上线运维命令（Release CLI）

```bash
# 1. 上线前离线静态预检（零写入，无需启动业务进程）
bin/voxim_server eval 'WorldGenesis.Release.preflight!("/etc/voxim/genesis.json")'

# 2. 手工 / 热补跑幂等创世收敛（增量追加新区、新合约或新居民）
bin/voxim_server eval 'WorldGenesis.Release.apply!("/etc/voxim/genesis.json")'

# 3. 线上只读就绪度与零和账本审计（支持远程 rpc）
bin/voxim_server rpc 'WorldGenesis.Release.audit()'
```

## 验证入口

```bash
# 仅跑 world_genesis 单元测试与公测启动集成测试
cd apps/world_genesis && mix test --no-start

# 空库 PG16 端到端干净演练（含重启幂等与零和账本验证）
./deploy/scripts/genesis-drill.sh
```
