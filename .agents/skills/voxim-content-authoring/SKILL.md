---
name: voxim-content-authoring
description: 为 Voxim 外部 AI 内容生产提供作者工具流程。适用于造城、CityPlan 规划、Prefab 建模、动态机构配平、创世包 genesis 预检、VXPL 导出和法术校验。
---

# Voxim 内容制作

只执行用户要求的阶段。先读[外部 AI 手册](../../../docs/30-reference/authoring/external-ai-api.md)，工具不可见时在服务端根用 `python tools/voxim_author_mcp/server.py --list-tools` 查看签名，以 `--call 工具名 'JSON对象'` 直调。手册列出开发态启动条件与 SDK。下列工具名均加 `voxim_` 前缀。

1. **确认输入。** 用 materials_list、materials_show 核实粒度与材料物性，用 schema_get 查 city_plan、prefab_ops、magic_program、genesis 中涉及的契约。法术先 magic_catalog 取当前目录预设和摘要，再 magic_validate 校验 preset、hex 或只含 ir_hex 的文件。保留报价和拒绝原因。
2. **选址。** 查 cityplan_state 和 cityplan_plan，先保护已有改动，再按需 load。记录 revision、dirty、offset。活沙盒激活前先用 cityplan_terrain_grid 在 plan_xz 采样 `mode=bare` 原始地形。激活后 bare 会返回 bare_unavailable_in_live_sandbox，此时用 effective 查工作副本，核对 terrain_source。每次最多 16384 点，步长 1–64 m，缺测不得当平地。世界取景要加 offset。
3. **制作。** 用 cityplan_edit 建台地、道路与体块，操作选中项前用 cityplan_ui 指定目标并复查 selection。Prefab 先查 prefab_state 和 prefab_catalog。替换旧稿前单独调用 save_draft 并核对结果。`.vxdraft` v1 尚不支持动态机构或外观绑定，此类草稿会返回 `rejected`。**保存失败立即停止替换，保留当前草稿，不执行 mechanism_preset 或 load_draft。** 定义局部 Y 向上，1 宏格等于每轴 8 微格，含宏格的子件和世界锚点三轴须 8 对齐。检查展开预算、物料与支撑。显式路径限 .vxdraft，禁用 .. 和 UNC。挂点选单格，动态机构执行 mechanism_auto_trim 后核对 results 中 verdict=stable 与 state.mechanism，热板单独处理。Prefab 的 close 独占，open 仅首项，publish 仅普通批次末项。普通批次遇拒即停，保留已应用项，先读回再改。`merge: true` 仅限纯内存草稿原子批，首错自动回滚草稿与选区并保留 redo 栈，禁止 undo、redo、load_draft、save_draft、publish。只回填已确认的 prefab_id。
4. **试验。** 保存总规到新文件，cityplan_cli 先 validate 后 compile。需要真实地块时选择客户端代理或直连沙盒，直连先 open、validate，再按授权 apply。使用同一会话最新 revision 和 session_nonce，查 changes 观察水尺或脏区。409 保留完整诊断，停止旧写入。结束释放自己的沙盒。发布和世界施工须在授权范围内，查回执和应用序号。
5. **自检。** 规划台用 cityplan_camera，世界用 view，在 canonical 世界米取俯视与行人视角。capture 用新绝对 PNG 路径，实际查看接地、遮挡、比例和道路衔接。结束用 off 或 reset 恢复。未看图就明确写未验视。
6. **交付。** 用相同场地与目录执行 cityplan_cli 的 export-vxpl。核对 skipped_optional，按需 export-override。将地块列入目标 genesis 副本后执行 genesis_preflight，报告文件、world_pack、版本、拒绝与未验项。不要把样本清单通过当成新包已验证，也不要把预检当成已上线。
