# 天降神雷 · 电磁落雷与热电效应

## 口径与分工

「天降神雷」是玩家可改造的目录配方，使用一次上空生成、导电、投掷与接触消散。正式天气的雷暴强度不产生落雷位置，本片也不写天气状态，不模拟空气击穿、电击伤害、自动追踪或自然闪电。

```mermaid
flowchart LR
  A[目录配方与准星目标] --> B[World.Casting 与 Structures]
  B --> C[权威起点、飞行与接触终态]
  C --> D[Voxim 现有导电电弧与光柱]
  C --> E[热源与材料损伤]
  E --> F[热提交]
  F --> G[电路读取温差]
```

- 生成和释放复用 [Structures](../../../apps/voxel_region/lib/voxel_region/world/structures.ex) 的导电结构、接触、受保护区约束与有限热源。视效复用 [VoxelMagicPresentation.cpp](../../../../Voxim/Source/Voxim/VoxelRender/VoxelMagicPresentation.cpp) 的导电结构表现分支。运行时代码不应查预设名称。
- 预期来自 [美国能源部托管的热电系统研究，第 5 页](https://www.energy.gov/sites/prod/files/2014/03/f13/chen_1.pdf#page=5) 所述的温差电动势和 [Circuit](../../../apps/voxel_region/lib/voxel_region/circuit.ex) 的现行材料界面契约。热电石两侧分别接铜与电阻合金，两种材料的热导率不同。热电石升温后两侧界面温度不同，可产生开路电动势。开路电流仍为零。只接入既有材料系统，不为落雷增加自动发电、储能写入或额外能量来源。

## 验证计划

1. 复用 [导电结构测试](../../../apps/voxel_region/test/electromagnetism_test.exs) 的 World 公共夹具和材料，在独立临时目录启动单个真实 World。空基底、会话角色和手控时钟是替身。通过作者入口一次布置有限石格与开路热电样本，以正常角色开户供能。禁止直接改余额、温度、命中或回填进程状态。
2. 通过工具查询取得地面身份，按正式发布目录施放。核对同一施法者、结构 ID、起点与落点的 XYZ、朝下速度、导电及接触终止。只推进完成本次飞行所需的有限时钟窗口。
3. 通过同一观察窗口检查实际材料热源，推进热提交后确认热电石相对环境升温，下一笔电路读取温差并产生非零开路电动势。普通无热电材料的地面不承诺电动势。仅承诺该样本中的涌现效果。
4. 在 WSL Linux 的 `apps/voxel_region` 执行 `mix test --no-start test/magic_sky_lightning_test.exs`，不启动 Gate 或网络探针。测试边界止于 World 的公开观察和事务，不证明 UE 视觉效果、真实双端或线上发布。
