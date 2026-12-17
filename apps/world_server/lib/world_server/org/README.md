# 组织在线治理

`Wire.query_snapshot/2` 与 `Wire.execute_action/4` 从会话 cid 加载当前角色、公会、职位和宗主。客户端用 63 主动查询，65 提交动作。成功时 Gate 给发起者依次下发 66、64。查询错误以动作码 0 返回。主权地图按需用原有 57 查询。

```mermaid
sequenceDiagram
  participant G as Gate
  participant W as WorldServer.Org.Wire
  participant D as DataService
  participant P as Scene Player
  G->>W: cid、动作与目标
  W->>D: 同一事务读取身份、裁决并写入
  D-->>W: 提交成功
  W->>G: 其他受影响的连接按自身身份异步排队查询 64
  W->>P: WorldServer.Orgs 刷新受影响角色
  W-->>G: 目标与公会余额
  G->>W: 请求提交后快照
```

Session 的连接 pid 和场景 player 分开使用。组织同步通过 `Session.lookup_players/2` 读取同一归属快照，服务不可达或超时计入 failed，记录 `org_player_lookup_failed`。有效连接按自身 cid 和 identity 重读组织视图，后台刷新 request_id 为 0。发起人沿用操作回执之后的视图。Player 档案随正常复制拍进入 AOI，观察者或目标的名牌、关系、来源改变才重发可靠 Enter。

公会主动退盟、切换上级时在归属事务内维护执政公会。最后一个公会退出后清空执政引用，首个加入空盟的公会接任。离会和被踢解除玩家联盟归属，保留系统国家国籍。在线招募上限为 64 人，满员返回 `guild_member_limit_reached`。成员列表具备分页入口后再放开。主权摘要按完整 UTF-8 码点裁剪，含省略号最多 128 字节。税率越界仍由业务层回执 `invalid_bps`。

新部署先应用 `20261215000002_allow_allied_standing`。组织视图保留四种立场，原有战斗关系与经济关系将盟友映射为友好。立场无来源字段，每目标只列一项，锁定优先，其次公会优先。成员、职位、立场、目录分别展示前 64、16、64、64 项。权限裁决和会长统计使用完整数据库记录。

排查时查看 `org_action_committed`、`org_action_rejected`、`org_query_failed`、`org_refresh_failed` 与 `world_org_profile_synced`。刷新失败不回滚已提交的事务。可通过 `WorldServer.Org.Wire.query_snapshot(cid)` 只读核对当前结果。
