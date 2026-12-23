# data_service

PostgreSQL / Ecto 持久化应用，提供账号与角色数据、体素日志与页表等公共存储边界。

## 当前运行时

`DataService.Application` 启动：

- `DataService.Repo`
- `DataService.DispatcherSup`
- `DataService.UidGenerator`

## 体素持久化

当前 SQL 存储由 `DataService.Voxel.OverlayLogStore` 与 `DataService.Voxel.PageStore` 提供；
`VoxelRegion.World` 拥有体素权威提交。存储契约、旧 chunk 链路退出边界与测试世界清理见
[DataService 体素边界](lib/data_service/voxel/README.md)。

## v6 抄本离线迁移

依据[统筹决策 §6](../../docs/10-active/cross-cutting/2026-12-23-unified-highspeed-and-infowave-design.md)，离线调用方注入 VoxelRegion 的纯转换器，DataService 只负责活动书与审计清单的分流。来源和目标是冻结的 `b5e443d0…` 与 `879e4f6d…`。转换器按两版 IR 和签名校验，沿用 [Elixir 二进制模式匹配](https://hexdocs.pm/elixir/binaries-strings-and-charlists.html) 按已验证的符号宽度定位速度槽，避免误删其他参数中相同的字节。

在伞仓根目录以 `MIX_ENV=test iex -S mix run --no-start` 运行。输入为离线导出的行或按角色分批的行流，含原表原子键 `id`、`cid`、`name`、`program`、32 字节 `catalog_digest`、`listed_for_sale` 和 `sale_price`。每批只枚举一次。

```elixir
report = DataService.CharacterSpells.migrate_catalog_records(
  rows, &VoxelRegion.Magic.CatalogMigration.migrate_v6_to_v7/1
)
Map.new(report, fn {kind, records} -> {kind, length(records)} end)
```

- `active` 是唯一活动书输出，保留原主键。v7 原样保留，普通旧稿仅换摘要，默认 40 m/s 远传移除速度槽。变更清单见 `migrated`。
- `review_required` 保留改速原稿与 `review.candidate_program`，待作者确认。`rejected` 保留未知摘要或非法原稿与原因。两类均须独立留档，不能并回活动表占用容量和同名位置。
- 摘要或程序变更沿用 `update/5` 的撤单规则。待确认和拒绝原稿也撤单，`delisted_ids` 仅列原先在售者。重新运行 `active` 不产生重复变更。
- 此入口只生成离线结果，不访问 Repo。实际切换须用 `active` 替换同批活动行，保留审计档并清理技能栏对隔离条目的引用。仅生成报告不会改变线上容量、挂牌或购买记录。

无数据库复验用 `mix test --no-start apps/voxel_region/test/magic_catalog_migration_test.exs apps/data_service/test/data_service/spell_catalog_migration_test.exs --seed 0`。

## 历史参考

- [2026-04-10-应用说明](docs/2026-04-10-应用说明.md)（历史设计，不作为当前运行时事实）
