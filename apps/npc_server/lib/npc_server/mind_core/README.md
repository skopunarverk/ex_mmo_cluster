# `NpcServer.MindCore`（原生 Elixir 四层心智子系统）

本目录是 NPC 四层 / 三循环心智的原生 Elixir 实现（决策稿 [`docs/10-active/cross-cutting/2026-12-01-npc-productization-and-capability-ssot-decision.md`](../../../../docs/10-active/cross-cutting/2026-12-01-npc-productization-and-capability-ssot-decision.md)），直接消费唯一能力表 `NpcServer.Abilities`，经 `NpcServer.Brain.MindCore` 接入 `NpcServer.Runtime`、`NpcServer.Body` 与 `NpcServer.Registry`（`"mind_core"`）。

## 架构与数据流

```mermaid
flowchart LR
  AB["NpcServer.Abilities<br/>唯一能力表 + 白名单"] --> FM["Formats<br/>DeepSeek /beta strict 工具表"]
  AB --> AC["Accept<br/>原子信任边界校验"]
  AB --> EX["Executor<br/>可恢复树执行器"]

  ST[("Store<br/>单写者不可变状态 + PG 持久化")]
  QV["QueueView<br/>F-7 14 态 · F-8 卡住 · window.to 定时"]
  CD["Candidates<br/>edible / 保护区 / 动态句柄列举"]
  RD["Render<br/>完整生存/受击/对话心智渲染"]
  DC["Decide<br/>L2 调度 · P0-1/漏洞 1 闭环"]
  DS["DeepSeek<br/>Finch 双车道 · SpendBudget · ModelUsage"]
  BR["Brain.MindCore<br/>OTP 异步驱动 · Runtime 集成"]

  ST <--> AC
  ST <--> DC
  ST --> QV --> DC
  ST --> RD --> DS --> AC
  CD --> DC
  DC --> EX --> BR
  BR <--> DS
  BR <--> ST
```

## 模块职责

| 模块 | 职责 |
|---|---|
| `Store` | 全部单写者栏位、事实写者约束、`consume_slot_answer/3`（根治 B-7 区域死循环）、间接环检测与无损 `to_map/1` / `from_map/1` PG 持久化 |
| `QueueView` | F-7 14 态现算、F-O-7 打断归属、F-8 卡住去重、M-3f D-4 `plan_empty?` 与含 `window.to` 的 `next_timer/2` |
| `G0` | 16 条通用启动经验（全部工具参数走动态 `:tool` 语义类型，无硬编码 `[1]`） |
| `Formats` | 直接从 `Abilities.atom_specs(profile)` 派生表/里思考工具表、`for_api/1` 与 `strict_problems/1`、统一槽位分组 `way_slots/3` |
| `Accept` | 10 表思考 + 3 里思考工具的纯函数原子接纳边界（规则派生 U-13、`forbidden_binding_sems` U-25、`fill_slot`、`add_plan_item`、`add_command`） |
| `Candidates` | 全语义类型列举器（`eat` 过滤 `edible`、`site` 过滤保护区与 `EditBounds`、`target_handle`/`instance`/`prefab`/`tool`/`conversation`） |
| `Render` | 推送心智（含完整体温/伤病/饥饿/魔力/受击/来话）、里思考视图与 `slot_facts` B-7 透明提示 |
| `Decide` | L2 纯状态机：事实判停、评档、卡住上交、逐槽绑定、紧急事件 `{:cancel_outer, _}`（漏洞 1）与失败交回不死锁 |
| `Executor` | L1 可恢复数据树执行器（`do_in_order`/`try_in_order`/`repeat`/`wait_seconds`/`do_listed`/`$result`/`sleep_until` 发 `step_done`、`go_idle` 按 `frame_id` 隔离） |
| `DeepSeek` | 基于 `NpcServer.Http` + `ModelUsage` + `SpendBudget` 的原生 DeepSeek `/beta` strict 多轮客户端 |

## Gemini 工具参数与边干边聊

[Gemini FunctionCall.args](https://github.com/googleapis/googleapis/blob/master/google/ai/generativelanguage/v1beta/content.proto) 经 Struct 传输，
[Value.number_value](https://protobuf.dev/reference/protobuf/google.protobuf/#value) 为 double。按 [ProtoJSON 的 64 位整数约定](https://protobuf.dev/programming-guides/json/#strings-for-int64)，
只有 Gemini 在工具边界用十进制字符串传递 `Formats.large_int_id_fields/0` 指定的标识。动作句柄的 `owner` 和预制件 `instance` 是同构整数数组，
首项 birth 为 u64，故两项一起传字符串。DeepSeek 严格表、内部整数、引用及多轮回放的原始参数保持原样。

边干边聊只接纳对应的 `say` 或 `party_say`。回复沿用来话频道和会话，密语只回原说话人。正常结束且未调用工具时保持沉默。
通过 `npc_mind_core_dialogue_failed`、`npc_mind_core_say_rejected` 和 `npc_mind_core_memory_recall_failed` 区分生成、投递和召回失败。
Runtime 在 dialogue、Jev、outer 全部结束时通知 Body 清除思考状态。

交互自动召回默认共用 2 秒（与交互 HTTP 取连接预算一致），显式 `hindsight.recall_timeout_ms` 优先。各路按剩余时间排队和请求，
用 [Task.yield/2 与 Task.shutdown/2](https://hexdocs.pm/elixir/Task.html#yield/2) 在许可内终止超时请求，保留已返回的记忆与限流器冷却。
后台与主动查询沿用原单次预算。

WSL 在本目录运行 `mix test --no-start`，以终端 ExUnit 结果为证。Gemini、Jev、Hindsight 用替身，
以真实大整数样本检查工具表、解码、Runtime 通知、发言命令和召回超时。带数据库的用例由测试 VM 自建自清，
不覆盖线上模型或客户端显示。

## 验证入口（WSL Linux）

```bash
cd apps/npc_server
MIX_ENV=test mix test --no-start \
  test/npc_server/npc_world_coverage_test.exs \
  test/npc_server/npc_body_events_test.exs \
  test/npc_server/npc_perception_inspect_test.exs \
  test/npc_server/mind_core_store_queue_test.exs \
  test/npc_server/mind_core_formats_accept_test.exs \
  test/npc_server/mind_core_decide_executor_test.exs \
  test/npc_server/npc_mind_core_integration_test.exs
```
