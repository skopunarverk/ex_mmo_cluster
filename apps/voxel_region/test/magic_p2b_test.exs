defmodule VoxelRegion.MagicP2BTest do
  @moduledoc """
  魔法 v3 P2-B 纯值核契约测试（遵循 Voxim/Docs/Testing.md §2.1）：
  覆盖目录 v6 P2-B（27 已发布 / 20 预留 / 18 封存）、cond.memo(43) 规则记忆与 cond.timer(from) 见证、
  resp.backup(53) 未满足/无法判定兜底与计价、resp.split(45) 守恒分裂、以及 act.adjust(1) 施法者远程调节。
  """
  use ExUnit.Case, async: true

  alias VoxelRegion.Magic.{Catalog, Cost, Program, Structure}

  @site %{
    ambient_k: 300.0,
    formation_distance_m: 1.5,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  setup_all do
    v6 = Catalog.load(Catalog.published_path())
    %{v6: v6}
  end

  defp dec(0), do: <<0::16>>

  defp dec(val) when is_integer(val) and val > 0 do
    {e, m} =
      Enum.find_value(0..15, fn e ->
        factor = Integer.pow(10, e)
        if rem(val, factor) == 0 and div(val, factor) in 1..4095, do: {e, div(val, factor)}
      end)

    <<e::4, m::12>>
  end

  defp base_inputs(overrides \\ []) do
    Map.merge(
      %{
        temperature_k: 300.0,
        cell_heat_capacity_j_per_k: 2_000_000.0,
        neighbors: [],
        embedded: false,
        net_heat_j: 0.0,
        feed_w: 0.0,
        fields: [],
        release_doses: [],
        contact: false,
        contact_hit: false,
        contact_pressure: 0,
        rate_env: 0.0,
        now_us: 0
      },
      Map.new(overrides)
    )
  end

  defp assert_closed(%{ledger: l}) do
    in_sum = Enum.sum(Map.values(l.in))
    out_sum = Enum.sum(Map.values(l.out))

    assert l.stored_before_mj + in_sum == l.stored_after_mj + out_sum,
           "结构账不闭合: before=#{l.stored_before_mj} in=#{inspect(l.in)} after=#{l.stored_after_mj} out=#{inspect(l.out)}"
  end

  test "目录 P2-B 结构完整：27 已发布 / 20 预留 / 18 封存、backup_modes=[0,1,2]、2 个新预设零 rejects", %{v6: v6} do
    assert map_size(v6.symbols) == 27
    assert map_size(v6.reserved) == 20
    assert map_size(v6.retired) == 18
    assert v6.limits.backup_modes == [0, 1, 2]

    all_idx =
      (Map.keys(v6.symbols) ++ Map.keys(v6.reserved) ++ Map.keys(v6.retired))
      |> Enum.sort()

    assert all_idx == Enum.to_list(0..64)

    for id <- ~w(split_burst staged_beacon) do
      preset = Enum.find(v6.presets, &(&1.id == id))
      assert preset != nil, "缺少预设 #{id}"
      {:ok, prog} = Program.diagnose_ir(preset.program, v6)
      q = Cost.quote_structure(prog, v6, @site)
      assert q.rejects == [], "#{id} rejects=#{inspect(q.rejects)}"
    end

    # N3：resp.backup(53) 不得作为 Glyph 下标出现在字节流（包括响应列表）
    bad_backup_glyph =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 150::16, 0::16, 0::16, dec(0)::binary, 1, 16::16,
        dec(100)::binary, 1, 27::16, dec(50_000)::binary, 0, 1, 0, 1, 35::16, 200::16, 0xFF, 1,
        53::16, 0>>

    assert {:error, {:not_in_program, _, "resp.backup"}} =
             Program.diagnose_ir(bad_backup_glyph, v6)
  end

  test "签名层 N1 见证：cond.memo 不允许 0xFF 或指向自身/之后；cond.timer(from) 须有同组 cond.memo 见证", %{
    v6: v6
  } do
    # 1. cond.memo(rule: 0xFF) -> 签名拒绝 :refs
    memo_nil =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 150::16, 0::16, 0::16, dec(0)::binary, 1, 16::16,
        dec(100)::binary, 1, 27::16, dec(50_000)::binary, 0, 1, 0, 1, 43::16, 0xFF, 1, 44::16, 0>>

    assert {:error, {:signature, [%{check: :refs, symbol: "cond.memo"}]}} =
             Program.diagnose_ir(memo_nil, v6)

    # 2. cond.timer(from: 0) 写在规则 1，但组内没有 cond.memo(rule: 0) -> 签名拒绝 :refs
    timer_no_memo =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 150::16, 0::16, 0::16, dec(0)::binary, 1, 16::16,
        dec(100)::binary, 1, 27::16, dec(50_000)::binary, 0, 2, 0, 1, 35::16, 200::16, 0xFF, 1,
        64::16, 0, dec(200)::binary, 0, 1, 1, 35::16, 200::16, 0, 1, 44::16, 0>>

    assert {:error, {:signature, [%{check: :refs, symbol: "cond.timer"}]}} =
             Program.diagnose_ir(timer_no_memo, v6)

    # 3. 兜底 resp.backup 计价：带 backup=1 的规则比无 backup 的同规则恰好高出 resp.backup(1) + glow.power(0.5) = 1.5 单元
    staged = Enum.find(v6.presets, &(&1.id == "staged_beacon"))
    {:ok, prog_with_backup} = Program.diagnose_ir(staged.program, v6)
    q_with = Cost.quote_structure(prog_with_backup, v6, @site)

    # 去掉规则 1 的 backup（改最后 6 字节 01 00 40 00 00 32 为 00）
    no_backup_bytes = binary_part(staged.program, 0, byte_size(staged.program) - 6) <> <<0>>
    {:ok, prog_without} = Program.diagnose_ir(no_backup_bytes, v6)
    q_without = Cost.quote_structure(prog_without, v6, @site)

    assert q_with.units == q_without.units + 1.5
  end

  test "act.adjust(1) 解码、规范零填充、旋钮区间校验、计价与 T6 施法域检查", %{v6: v6} do
    # 1. knob 模式：调 glow.power(0) = 500 W
    adj_knob = <<2, 0, 1, 1::16, 0, 0, dec(500)::binary>>
    {:ok, prog_knob} = Program.diagnose_ir(adj_knob, v6)
    assert prog_knob.kind == :caster_action
    assert prog_knob.action.params["target_op"] == "knob"
    assert prog_knob.action.params["knob_id"] == "glow.power"
    q_near = Cost.quote_structure(prog_knob, v6, @site)
    assert q_near.rejects == []
    assert q_near.physical_mj == 500_000

    # 超出 6 m 本地施法域 -> T6 domain 拒绝
    q_far = Cost.quote_structure(prog_knob, v6, %{@site | formation_distance_m: 8.5})
    assert Enum.any?(q_far.rejects, &(&1.check == :domain))

    # 2. release 模式（500 J）与 rebuild_vent 模式（2000 J）
    adj_rel = <<2, 0, 1, 1::16, 1, 0, dec(0)::binary>>
    {:ok, prog_rel} = Program.diagnose_ir(adj_rel, v6)
    assert Cost.quote_structure(prog_rel, v6, @site).physical_mj == 500_000

    adj_vent = <<2, 0, 1, 1::16, 2, 0, dec(0)::binary>>
    {:ok, prog_vent} = Program.diagnose_ir(adj_vent, v6)
    assert Cost.quote_structure(prog_vent, v6, @site).physical_mj == 2_000_000

    # release 带非零填充 -> 字节层拒绝
    bad_pad = <<2, 0, 1, 1::16, 1, 1, dec(0)::binary>>
    assert {:error, {:out_of_range, _, "knob", 1}} = Program.diagnose_ir(bad_pad, v6)
  end

  test "cond.memo + cond.timer(from) + resp.backup(:unmet) 完整状态机与整数闭账", %{v6: v6} do
    staged = Enum.find(v6.presets, &(&1.id == "staged_beacon"))
    {:ok, %Program{groups: [grp]} = prog} = Program.diagnose_ir(staged.program, v6)
    q = Cost.quote_structure(prog, v6, @site)
    s0 = Structure.new({10, 0}, grp, q, 0)
    assert s0.glow_w == 100
    assert s0.memos == %{}

    # 第 1 拍（0.5 s）：规则 0 未到 2s，规则 1 未满足 -> 触发 backup(:unmet) 把发光降到 50 W
    {s1, out1} = Structure.step(s0, base_inputs(), 1, v6)
    assert_closed(out1)
    assert [%{rule: 1, outcome: :unmet, responses: [resp1]}] = out1.triggered
    {s1, r_out1} = Structure.respond(s1, resp1, v6)
    assert_closed(r_out1)
    assert s1.glow_w == 50
    assert s1.memos == %{}

    # 推进至第 5 拍（2.5 s，已过第 1 拍兜底调光的 2 s 旋钮冷却）：规则 0 到期满足 -> 发光升至 200 W，
    # 且 memos[0] == 5 锁存并扣 500 J 记忆写入耗散
    {s5, out5} =
      Enum.reduce(2..5, {s1, nil}, fn t, {acc, _} ->
        {ns, out} = Structure.step(acc, base_inputs(), t, v6)
        assert_closed(out)
        {ns, out}
      end)

    assert s5.memos[0] == 5

    assert Map.get(out5.ledger.out, :memo_heat_mj, 0) +
             Map.get(out5.ledger.out, :memo_radiation_mj, 0) == 500_000

    assert [%{rule: 0, outcome: :met, responses: [resp0]}, %{rule: 1, outcome: :unmet}] =
             out5.triggered

    {s5, r_out5} = Structure.respond(s5, resp0, v6)
    assert_closed(r_out5)
    assert s5.glow_w == 200

    # 第 6..8 拍：规则 1 的 cond.timer(200 cs = 4 拍, from: 0) 尚未到期（5 + 4 = 9）
    s8 =
      Enum.reduce(6..8, s5, fn t, acc ->
        {ns, out} = Structure.step(acc, base_inputs(), t, v6)
        assert_closed(out)
        refute Enum.any?(out.triggered, &(&1.rule == 1 and &1.outcome == :met))
        ns
      end)

    # 第 9 拍（锁存后满 2.0 s）：规则 1 满足触发 resp.release 终止
    {s9, out9} = Structure.step(s8, base_inputs(), 9, v6)
    assert_closed(out9)
    assert [%{rule: 1, outcome: :met, responses: [rel_resp]}] = out9.triggered
    {s_end, rel_out} = Structure.respond(s9, rel_resp, v6)
    assert_closed(rel_out)
    assert s_end.status == {:terminated, :released}
  end

  test "resp.backup(:undecidable)：越线失准读数丢失时执行兜底且保留待决读数", %{v6: v6} do
    # 带〈投〉以提供 motion:throw（满足 cond.contact 前提）；规则 0：cond.contact -> resp.release，backup=2(:undecidable) + resp.adjust(glow.power=50)
    prog_bytes =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 150::16, 0::16, 0::16, dec(0)::binary, 1, 16::16,
        dec(100)::binary, 1, 27::16, dec(50_000)::binary, 1, 30::16, 5000::16, 1, 0, 1, 34::16, 1,
        44::16, 2, 64::16, 0, dec(50)::binary>>

    {:ok, %Program{groups: [grp]} = prog} = Program.diagnose_ir(prog_bytes, v6)
    q = Cost.quote_structure(prog, v6, @site)
    # 注入高欠账使 reading_lost? 在某个拍号稳定命中
    s_base = %{Structure.new({77, 0}, grp, q, 0) | debt_micro: 800_000}

    {tick, s_lost, trig} =
      Enum.find_value(1..100, fn t ->
        {ns, triggered} = Structure.evaluate_rules(s_base, %{contact: true}, t, v6)
        if match?([%{outcome: :undecidable}], triggered), do: {t, ns, hd(triggered)}
      end)

    assert tick != nil
    assert trig.responses == [hd(grp.rules).backup_response]
    # 读数未消费：contact 仍保持 pending
    assert hd(hd(s_lost.rules).readings).pending == true

    {s_adj, r_out} = Structure.respond(s_lost, hd(trig.responses), v6)
    assert_closed(r_out)
    assert s_adj.glow_w == 50
  end

  test "resp.split(3, 25)：分裂火球守恒切分能量、热容与体积，碎片无规则不可再分裂", %{v6: v6} do
    burst = Enum.find(v6.presets, &(&1.id == "split_burst"))
    {:ok, %Program{groups: [grp]} = prog} = Program.diagnose_ir(burst.program, v6)
    q = Cost.quote_structure(prog, v6, @site)
    s0 = Structure.new({20, 0}, grp, q, 0)
    before_op = s0.e_op_mj
    before_th = s0.e_th_mj
    before_kin = s0.kinetic_mj

    split_glyph = hd(hd(grp.rules).responses)
    {s_end, out} = Structure.respond(s0, split_glyph, v6)
    assert_closed(out)
    assert s_end.status == {:terminated, :released}

    assert [{:split_spawn, %{count: 3, spread_deg: 25, fragments: frags}}] = out.requests
    assert length(frags) == 3

    # 守恒断言：三片总和逐毫焦等于父结构原值
    assert Enum.sum(Enum.map(frags, & &1.e_op_mj)) == before_op
    assert Enum.sum(Enum.map(frags, & &1.e_th_mj)) == before_th
    assert Enum.sum(Enum.map(frags, & &1.kinetic_mj)) == before_kin
    assert_in_delta Enum.sum(Enum.map(frags, & &1.volume_m3)), s0.volume_m3, 1.0e-9
    assert_in_delta Enum.sum(Enum.map(frags, & &1.c_th_j_per_k)), s0.c_th_j_per_k, 1.0e-9

    # 碎片无规则、无泄放口，杜绝递归分裂风暴（T7）
    for f <- frags do
      assert f.rules == []
      assert f.vent == nil
      assert f.status == :running
    end
  end

  test "Structure.caster_adjust/5：远程调旋钮不扣目标 E_op、主动终止释放、重建泄放口并清除 vent_damaged", %{
    v6: v6
  } do
    # 构造同时含〈泄〉与〈辉〉的结构
    bytes =
      <<2, 1, 1, 7::16, 0, 2, 2::16, 0, 200::16, 0::16, 0::16, dec(0)::binary, 3::16, 0, 1,
        16::16, dec(100)::binary, 1, 27::16, dec(50_000)::binary, 0, 0>>

    {:ok, %Program{groups: [grp]} = prog} = Program.diagnose_ir(bytes, v6)
    q = Cost.quote_structure(prog, v6, @site)
    s0 = Structure.new({30, 0}, grp, q, 0)

    # 1. 远程调 glow.power -> 300 W（不扣结构自身 e_op_mj，由施法者远程付耗散）
    adj_knob = %Program.Glyph{
      index: 1,
      id: "act.adjust",
      params: %{"target_op" => "knob", "knob" => 0, "knob_id" => "glow.power", "value_raw" => 300}
    }

    assert {:ok, s1, out1} = Structure.caster_adjust(s0, adj_knob, v6, 0)
    assert_closed(out1)
    assert s1.glow_w == 300
    assert s1.e_op_mj == s0.e_op_mj

    # 目标没有〈热〉却远程调 thermal.enabled -> 显式拒绝 :unsupported_knob
    adj_bad = %Program.Glyph{
      index: 1,
      id: "act.adjust",
      params: %{
        "target_op" => "knob",
        "knob" => 2,
        "knob_id" => "thermal.enabled",
        "value_raw" => 0
      }
    }

    assert {:error, :unsupported_knob} = Structure.caster_adjust(s1, adj_bad, v6, 0)

    # 2. 泄放口耗尽置 :vent_damaged 后，远程 rebuild_vent 恢复 remaining = 3
    s_damaged = %{s1 | vent: %{s1.vent | remaining: 0}}

    adj_rebuild = %Program.Glyph{
      index: 1,
      id: "act.adjust",
      params: %{"target_op" => "rebuild_vent", "knob" => 0, "value_raw" => 0}
    }

    assert {:ok, s2, out2} = Structure.caster_adjust(s_damaged, adj_rebuild, v6, 0)
    assert_closed(out2)
    assert s2.vent.remaining == 3

    # 3. 远程 release 主动终止并闭账释放
    adj_rel = %Program.Glyph{
      index: 1,
      id: "act.adjust",
      params: %{"target_op" => "release", "knob" => 0, "value_raw" => 0}
    }

    assert {:ok, s3, out3} = Structure.caster_adjust(s2, adj_rel, v6, 0)
    assert_closed(out3)
    assert s3.status == {:terminated, :released}
  end
end
