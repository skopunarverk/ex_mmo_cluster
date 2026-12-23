defmodule VoxelRegion.MagicInfoWaveTest do
  use ExUnit.Case, async: true
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Signature, Structure}

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 0.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  test "传输段严格随符号发布，拒绝非法系数与缺项" do
    data = Jason.decode!(File.read!(Catalog.published_path()))

    for bad <- [
          Map.delete(data, "infowave"),
          put_in(data, ["infowave", "solid_atten_per_m"], 0),
          put_in(data, ["infowave", "compact_run_factor"], [1, 1.1]),
          put_in(data, ["infowave", "decode_rad"], [2])
        ] do
      assert_raise ArgumentError, ~r/infowave/, fn -> Catalog.decode(Jason.encode!(bad)) end
    end
  end

  test "新目录全部程序接纳，旧预设字节与顺序不变" do
    c = Catalog.load(Catalog.published_path())

    old =
      Catalog.load(
        Application.app_dir(
          :voxel_region,
          "priv/magic/5d170f2b6bb43c36d1f7514fc39cef419943e91551b3e446dd2fe0b1a8797605.json"
        )
      )

    assert Enum.take(c.presets, 39) == old.presets

    for p <- c.presets do
      assert {:ok, program} = Program.diagnose_ir(p.program, c)
      assert :ok = Signature.check(program.groups, c)
      q = Cost.quote_structure(program, c, @site)
      assert q.rejects == [], inspect({p.id, q.rejects})
    end
  end

  test "缺握、缺指、混投均非法" do
    c = Catalog.load(Catalog.published_path())

    <<2, 1, 1, 7::16, 1, 11::16, tail::binary>> =
      bytes = Enum.find(c.presets, &(&1.id == "remote_lamp")).program

    for bad <- [
          <<2, 1, 1, 8::16, 255, 1, 11::16, tail::binary>>,
          <<2, 1, 1, 7::16, 0, tail::binary>>,
          :binary.replace(bytes, <<1, 31::16>>, <<2, 30::16, 10000::16, 31::16>>)
        ] do
      assert {:error, {:signature, _}} = Program.diagnose_ir(bad, c)
    end
  end

  test "六个远程预设逐个通过签名与手边报价" do
    c = Catalog.load(Catalog.published_path())

    for id <-
          ~w(remote_lamp remote_scorch remote_explosion remote_cold_trap remote_viscous_field remote_dispel) do
      assert p = Enum.find(c.presets, &(&1.id == id))
      assert {:ok, program} = Program.diagnose_ir(p.program, c)
      q = Cost.quote_structure(program, c, @site)
      assert Cost.staged_failure(q, 5_000_000_000, c.caster.resolution_omega) == nil, id
      [group] = program.groups
      s = Structure.new({1, 0}, group, q, 0)

      # 灯的 S=4、P=1、r=0.15m、装载 100kJ，标准解码 288J 调整加 2293.819J 维护。
      if id == "remote_lamp", do: assert(Structure.decode_cost_mj(s, "standard", c) == 2_581_819)
      assert s.e_op_mj == hd(group.energy).params["energy_mj"]
      env = %{temperature_k: 293.15, medium: :air, compactness: "standard"}
      {tx, out} = Structure.step_transmit(s, env, 0.1, 4.0, c)

      assert out.ledger.out.prop_radiation_mj ==
               round((s.e_op_mj + abs(s.e_th_mj)) * 0.0314934179208024)

      assert tx.e_op_mj < s.e_op_mj - out.ledger.out.prop_radiation_mj
      assert out.ledger.out.light_mj == 0

      assert Structure.decode_cost_mj(tx, "compact", c) >
               Structure.decode_cost_mj(tx, "standard", c)

      {compact, _} = Structure.step_transmit(s, %{env | compactness: "compact"}, 0.1, 4.0, c)
      assert compact.e_op_mj > tx.e_op_mj
      {wet, _} = Structure.step_transmit(s, %{env | medium: :liquid}, 0.1, 4.0, c)
      assert wet.e_op_mj < tx.e_op_mj
      {arrived, _} = Structure.step_transmit(tx, env, 0.65, 26.0, c)
      {live, result} = Structure.settle_decode(%{arrived | last_tick: 6}, env, "standard", c)
      assert live.status == :running
      if id == "remote_dispel", do: assert(Structure.disruption_field(live, 0, 7, c) != nil)

      assert result.ledger.stored_before_mj ==
               result.ledger.stored_after_mj + Enum.sum(Map.values(result.ledger.out))
    end
  end

  for {name, id} <- [
        fold: "remote_lamp",
        orphan: "remote_lamp",
        contact: "remote_lamp",
        shield: "contact_shield",
        track: "homing_bolt"
      ] do
    test "完整签名拒绝非法传输 #{name}" do
      c = Catalog.load(Catalog.published_path())
      b = Enum.find(c.presets, &(&1.id == unquote(id))).program
      tx = <<1, 31::16, 40000::16, 1>>
      target = fn b -> :binary.replace(b, <<7::16, 0>>, <<7::16, 1, 11::16>>) end

      bad =
        case unquote(name) do
          :fold -> :binary.replace(b, tx, <<2, 31::16, 40000::16, 1, 32::16, 0, 100::16>>)
          :orphan -> :binary.replace(b, tx, <<0>>)
          :contact -> :binary.replace(b, tx <> <<0>>, tx <> <<1, 0, 1, 34::16, 1, 44::16, 0>>)
          :shield -> binary_part(target.(b), 0, byte_size(b)) <> tx <> <<0>>
          :track -> target.(b)
        end

      assert {:error, {:signature, _}} = Program.diagnose_ir(bad, c)
    end
  end

  test "10 ms 扰乱仅按有效交集积分，切成 32 段不重复计时" do
    c = Catalog.load(Catalog.published_path())
    {:ok, p} = Program.diagnose_ir(Enum.find(c.presets, &(&1.id == "remote_lamp")).program, c)
    s = Structure.new({1, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)

    run = fn n ->
      dt = 0.1 / n

      Enum.reduce(0..(n - 1), s, fn i, acc ->
        field = %{env: 100, seconds: 0.01, start_s: -i * dt, end_s: 0.01 - i * dt}
        site = %{temperature_k: 293.15, medium: :air, compactness: "standard", fields: [field]}

        # 固定装载率，仅比较场的时间积分，隔离每段维持扣款造成的扰乱速度变化。
        elem(Structure.step_transmit(%{acc | e_op_mj: s.e_op_mj}, site, dt, 0, c), 0)
      end)
    end

    assert_in_delta run.(1).debt_int_micro, run.(32).debt_int_micro, 32
  end

  test "同位波包与静止结构互为邻居，波包按标准紧凑度贡献功率" do
    alias VoxelRegion.World.Structures
    c = Catalog.load(Catalog.published_path())
    {:ok, p} = Program.diagnose_ir(Enum.find(c.presets, &(&1.id == "remote_lamp")).program, c)
    s = Structure.new({1, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)
    pos = {0.0, 0.0, 0.0}

    body = %{
      rest: pos,
      origin: pos,
      velocity: {40.0, 0.0, 0.0},
      flight: %{age_s: 0.0},
      infowave: %{mode: "standard"}
    }

    idx =
      Structures.neighbor_index(
        [{1, %{structure: s, body: body}}, {2, %{structure: s, body: %{rest: pos}}}],
        c
      )

    [stationary] = Structures.neighbors_of(idx, 1, pos, c)
    [wave] = Structures.neighbors_of(idx, 2, pos, c)
    assert wave.leak_w == stationary.leak_w * 0.5
  end

  test "整段和分段解码都只支付一次构型费和实际修复费" do
    c = Catalog.load(Catalog.published_path())
    {:ok, p} = Program.diagnose_ir(Enum.find(c.presets, &(&1.id == "remote_lamp")).program, c)
    s = Structure.new({1, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)
    site = %{temperature_k: 293.15, medium: :air}
    cost = Structure.decode_cost_mj(s, "standard", c)
    # 常温空气、无欠账、未越线，每段按该段起始装载比修复。
    repair = fn entry, dt ->
      rate = Structure.disruption_rate(entry, Structure.load_ratio(entry), 1, c)
      assert rate <= Structure.repair_cap(entry, 0, c)
      round(1000 * Structure.repair_unit_cost_j(entry, c) * rate * dt)
    end

    {single, _} = Structure.settle_decode(s, site, "standard", c)
    {mid, _} = Structure.step_decode_interval(s, site, 0.1, c)
    {split, _} = Structure.settle_decode(mid, site, 0.15, cost, c)

    assert {s.e_op_mj - single.e_op_mj, s.e_op_mj - split.e_op_mj} ==
             {cost + repair.(s, 0.25), cost + repair.(s, 0.1) + repair.(mid, 0.15)}
  end
end
