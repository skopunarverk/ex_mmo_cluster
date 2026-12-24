defmodule VoxelRegion.MagicInfoWaveTest do
  use ExUnit.Case, async: true
  alias VoxelRegion.Magic.{Catalog, Cost, Program, Signature, Structure}

  @air %{temperature_k: 293.15, medium: :air, compactness: "standard"}

  defp plan(initial, arrived, env, c) do
    {:ok, wave} =
      Structure.decode_plan(arrived, env, initial.e_op_mj + abs(initial.e_th_mj), 0, c)

    wave
  end

  @site %{
    ambient_k: 293.15,
    formation_distance_m: 0.0,
    emissivity: 0.9,
    exchange_w_per_m2_k: 10.0
  }

  test "传输段严格随符号发布，拒绝非法系数与缺项" do
    data = Jason.decode!(File.read!(Catalog.published_path()))

    assert_raise ArgumentError, ~r/magic catalog v7: infowave/, fn ->
      Catalog.decode(Jason.encode!(Map.delete(data, "infowave")))
    end

    for bad <- [
          Map.delete(data, "infowave"),
          put_in(data, ["infowave", "speed_mps"], 0),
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

  test "v7 调整远程射程至 500 m 与空气衰减 0.0035/m，既有 45 份预设字节不变并追加两份远距预设" do
    path = Catalog.published_path()
    catalog = Catalog.load(path)

    old =
      Path.join(
        Path.dirname(path),
        "f49caac7adb263d0cdf90870707dcb8799b25b03ecc2e0cf439ea357f79ae5e4.json"
      )
      |> File.read!()
      |> JSON.decode!()

    data = File.read!(path) |> JSON.decode!()
    assert length(catalog.presets) == 49
    assert Enum.take(data["presets"], 45) == old["presets"]

    assert Enum.map(Enum.drop(catalog.presets, 45), & &1.id) ==
             ["remote_sky_pillar", "remote_nova", "halo_barrage", "sphere_convergence"]
    assert catalog.limits.range_m == 30.0 and catalog.limits.local_domain_m == 6.0
    assert %{air_atten_per_m: 0.0035, max_range_m: 500.0} = catalog.infowave

    for invalid <- [
          Map.delete(data["infowave"], "max_range_m"),
          Map.put(data["infowave"], "max_range_m", 29)
        ] do
      assert_raise ArgumentError, ~r/infowave.max_range_m/, fn ->
        Catalog.decode(JSON.encode!(Map.put(data, "infowave", invalid)))
      end
    end
  end

  test "八个远程预设逐个通过签名与手边报价" do
    c = Catalog.load(Catalog.published_path())

    for id <-
          ~w(remote_lamp remote_scorch remote_explosion remote_cold_trap remote_viscous_field remote_dispel remote_sky_pillar remote_nova) do
      assert p = Enum.find(c.presets, &(&1.id == id))
      assert {:ok, program} = Program.diagnose_ir(p.program, c)
      q = Cost.quote_structure(program, c, @site)
      assert Cost.staged_failure(q, 5_000_000_000, c.caster.resolution_omega) == nil, id
      [group] = program.groups
      s = Structure.new({1, 0}, group, q, 0)

      # 灯的 S=4、P=1、r=0.15m、装载 100kJ，标准解码 288J 调整加 2293.819J 维护。
      if id == "remote_lamp", do: assert(plan(s, s, @air, c).decode_cost_mj == 2_581_819)
      assert s.e_op_mj == hd(group.energy).params["energy_mj"]
      env = %{temperature_k: 293.15, medium: :air, compactness: "standard"}
      {tx, out} = Structure.step_transmit(s, env, 0.1, 4.0, c)

      assert out.ledger.out.prop_radiation_mj ==
               round((s.e_op_mj + abs(s.e_th_mj)) * (1 - :math.exp(-c.infowave.air_atten_per_m * 4)))

      assert tx.e_op_mj + tx.e_th_mj < s.e_op_mj + s.e_th_mj - out.ledger.out.prop_radiation_mj
      assert out.ledger.stored_before_mj == out.ledger.stored_after_mj + Enum.sum(Map.values(out.ledger.out))
      assert out.ledger.out.light_mj == 0

      assert plan(s, tx, %{env | compactness: "compact"}, c).decode_cost_mj >
               plan(s, tx, env, c).decode_cost_mj

      {compact, _} = Structure.step_transmit(s, %{env | compactness: "compact"}, 0.1, 4.0, c)
      assert compact.e_op_mj > tx.e_op_mj
      {wet, _} = Structure.step_transmit(s, %{env | medium: :liquid}, 0.1, 4.0, c)
      assert wet.e_op_mj < tx.e_op_mj
      {arrived, _} = Structure.step_transmit(tx, env, 0.65, 26.0, c)
      w = plan(s, arrived, env, c)

      {live, result} =
        Structure.step_decode_interval(%{arrived | last_tick: 6}, env, w, w.decode_end_us, c)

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
      tx = <<1, 31::16, 1>>
      target = fn b -> :binary.replace(b, <<7::16, 0>>, <<7::16, 1, 11::16>>) end

      bad =
        case unquote(name) do
          :fold -> :binary.replace(b, tx, <<2, 31::16, 1, 32::16, 0, 100::16>>)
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
      velocity: {600.0, 0.0, 0.0},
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
    assert Structure.neighbor_leak_w(s, %{body | flight: nil}, c) == stationary.leak_w
  end

  test "整段和分段解码都只支付一次构型费和实际修复费" do
    c = Catalog.load(Catalog.published_path())
    {:ok, p} = Program.diagnose_ir(Enum.find(c.presets, &(&1.id == "remote_lamp")).program, c)
    s = Structure.new({1, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)
    site = %{temperature_k: 293.15, medium: :air}
    w = plan(s, s, @air, c)
    cost = w.decode_cost_mj
    # 常温空气、无欠账、未越线，每段按该段起始装载比修复。
    repair = fn entry, dt ->
      rate = Structure.disruption_rate(entry, Structure.load_ratio(entry), 1, c)
      assert rate <= Structure.repair_cap(entry, 0, c)
      round(1000 * Structure.repair_unit_cost_j(entry, c) * rate * dt)
    end

    {single, _} = Structure.step_decode_interval(s, site, w, 250_000, c)
    {mid, _} = Structure.step_decode_interval(s, site, w, 100_000, c)

    {split, _} =
      Structure.step_decode_interval(mid, site, %{w | decode_sampled_us: 100_000}, 250_000, c)

    assert {s.e_op_mj - single.e_op_mj, s.e_op_mj - split.e_op_mj} ==
             {cost + repair.(s, 0.25), cost + repair.(s, 0.1) + repair.(mid, 0.15)}
  end

  test "抵达时相干折半且扰乱达修复上限四倍，标准展开由 250 ms 延至 1 s" do
    c = Catalog.load(Catalog.published_path())
    {:ok, p} = Program.diagnose_ir(Enum.find(c.presets, &(&1.id == "remote_lamp")).program, c)
    s = Structure.new({1, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)

    env =
      4 * Structure.repair_cap(s, 0, c) /
        Structure.disruption_rate(s, Structure.load_ratio(s), 1, c)

    site = Map.put(@air, :fields, [%{env: env - 1}])
    assert_in_delta plan(s, %{s | debt_micro: 500_000}, site, c).decode_end_us, 1_000_000, 1

    assert {:error, :cannot_decode} =
             Structure.decode_plan(%{s | e_op_mj: 0}, @air, s.e_op_mj, 0, c)
  end

  test "干预首段相干越线立即终止，不得靠余下 40 ms 偿债复活" do
    c = Catalog.load(Catalog.published_path())
    {:ok, p} = Program.diagnose_ir(Enum.find(c.presets, &(&1.id == "remote_lamp")).program, c)
    s = Structure.new({1, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)
    w = plan(s, s, @air, c)
    s = %{s | debt_micro: 699_900, debt_int_micro: 699_900}
    site = Map.put(@air, :fields, [%{env: 1.0, seconds: 0.01}])
    {early, out} = Structure.step_decode_interval(s, site, w, 10_000, c)
    assert early.status == {:terminated, :dispelled}
    assert {early, out} == Structure.step_decode_interval(s, site, w, 50_000, c)
  end

  test "微光灯快传后按剩余装载展开，每段守恒且总价无舍入漂移" do
    c = Catalog.load(Catalog.published_path())
    {:ok, p} = Program.diagnose_ir(Enum.find(c.presets, &(&1.id == "remote_lamp")).program, c)
    s = Structure.new({1, 0}, hd(p.groups), Cost.quote_structure(p, c, @site), 0)

    for {distance, alpha, seconds, success} <- [
          {20, 0.008, 0.293, true},
          {30, 0.008, 0.318, true},
          {100, 0.008, 0.557, true},
          {300, 0.008, 2.775, false},
          {300, 0.006, 1.519, true}
        ] do
      c = put_in(c.infowave.air_atten_per_m, alpha)

      arrived =
        Enum.reduce(1..(distance * 8), s, fn _, acc ->
          elem(Structure.step_transmit(acc, @air, 0.125 / c.infowave.speed_mps, 0.125, c), 0)
        end)

      w = plan(s, arrived, @air, c)
      assert_in_delta w.decode_end_us / 1.0e6, seconds, 0.003

      {last, paid, time} =
        Enum.reduce_while(1..ceil(w.decode_end_us / 50_000), {arrived, 0, 0}, fn n,
                                                                                 {acc, paid, t} ->
          stop = min(n * 50_000, w.decode_end_us)

          {next, %{ledger: l}} =
            Structure.step_decode_interval(acc, @air, %{w | decode_sampled_us: t}, stop, c)

          assert l.stored_before_mj == l.stored_after_mj + Enum.sum(Map.values(l.out))
          total = paid + l.out.decode_heat_mj + l.out.decode_radiation_mj

          if next.status == :running,
            do: assert(total == round(w.decode_cost_mj * stop / w.decode_end_us))

          {if(next.status == :running, do: :cont, else: :halt), {next, total, stop}}
        end)

      assert last.status == :running == success

      if success do
        assert paid == w.decode_cost_mj
      else
        # 0.85 s 仍存活，下一次 50 ms 结算跌破最低储能。
        assert time == 900_000 and paid < w.decode_cost_mj
      end
    end
  end

  test "高温远距结构按 e_op/e_th 比例承担传输衰减，远距爆裂与新战略预设在 350 m 可完整显现且严格守恒" do
    c = Catalog.load(Catalog.published_path())
    assert %{air_atten_per_m: 0.0035, max_range_m: 500.0} = c.infowave

    for {id, mode, dist_m} <- [
          {"remote_explosion", "standard", 350},
          {"remote_sky_pillar", "standard", 400},
          {"remote_nova", "compact", 400}
        ] do
      assert p = Enum.find(c.presets, &(&1.id == id)), "缺少预设 #{id}"
      assert {:ok, prog} = Program.diagnose_ir(p.program, c)
      assert :ok = Signature.check(prog.groups, c)
      q = Cost.quote_structure(prog, c, @site)
      assert q.rejects == [], inspect({id, q.rejects})
      assert Cost.staged_failure(q, 5_000_000_000, c.caster.resolution_omega) == nil, id
      s = Structure.new({1, 0}, hd(prog.groups), q, 0)
      env = %{temperature_k: 293.15, medium: :air, compactness: mode}
      flight_s = dist_m / c.infowave.speed_mps
      n_tx = ceil(flight_s / 0.05)

      arrived =
        Enum.reduce(1..n_tx, {s, 0.0}, fn i, {acc, t} ->
          t_next = min(i * 0.05, flight_s)
          dt = t_next - t
          {nxt, %{ledger: l}} = Structure.step_transmit(acc, env, dt, dt * c.infowave.speed_mps, c)
          assert l.stored_before_mj == l.stored_after_mj + Enum.sum(Map.values(l.out))
          if acc.e_th_mj > 0, do: assert(nxt.e_th_mj < acc.e_th_mj)
          assert nxt.status == :running, "#{id} 在 #{Float.round(t_next * c.infowave.speed_mps, 1)} m 飞行中提前终止: #{inspect(nxt.status)}"
          {nxt, t_next}
        end)
        |> elem(0)

      w = plan(s, arrived, env, c)
      n_dec = ceil(w.decode_end_us / 50_000)

      live =
        Enum.reduce(1..n_dec, {arrived, 0}, fn i, {acc, t_us} ->
          stop = min(i * 50_000, w.decode_end_us)
          {nxt, %{ledger: l}} = Structure.step_decode_interval(acc, env, %{w | decode_sampled_us: t_us}, stop, c)
          assert l.stored_before_mj == l.stored_after_mj + Enum.sum(Map.values(l.out))
          assert nxt.status == :running, "#{id} 在解码 #{stop} µs 处耗尽"
          {nxt, stop}
        end)
        |> elem(0)

      assert live.status == :running
      if id in ["remote_explosion", "remote_nova"], do: assert(live.e_th_mj > 400_000_000)
    end
    # 极寒雪山（240 K / 258 K）下 remote_nova 与 remote_sky_pillar 均在 5 MJ 上限内合法起手，
    # 且 remote_nova 在 480 m 仍能显形并触发定时器 resp.release（live 6）释放 >300 kJ。
    nova = Enum.find(c.presets, &(&1.id == "remote_nova"))
    {:ok, nova_prog} = Program.diagnose_ir(nova.program, c)

    for cold_k <- [258.0, 240.0] do
      q_cold = Cost.quote_structure(nova_prog, c, %{@site | ambient_k: cold_k})
      assert q_cold.rejects == []
      assert Cost.staged_failure(q_cold, 5_000_000_000, c.caster.resolution_omega) == nil
    end

    s0 = Structure.new({2, 0}, hd(nova_prog.groups), Cost.quote_structure(nova_prog, c, @site), 0)
    env_c = %{temperature_k: 293.15, medium: :air, compactness: "compact"}
    fl_480 = 480.0 / c.infowave.speed_mps
    n_tx_480 = ceil(fl_480 / 0.05)

    arr_480 =
      Enum.reduce(1..n_tx_480, {s0, 0.0}, fn i, {acc, t} ->
        tn = min(i * 0.05, fl_480)
        {nxt, _} = Structure.step_transmit(acc, env_c, tn - t, (tn - t) * c.infowave.speed_mps, c)
        assert nxt.status == :running
        {nxt, tn}
      end)
      |> elem(0)

    w480 = plan(s0, arr_480, env_c, c)

    dec_480 =
      Enum.reduce(1..ceil(w480.decode_end_us / 50_000), {arr_480, 0}, fn i, {acc, t_us} ->
        stop = min(i * 50_000, w480.decode_end_us)
        {nxt, _} = Structure.step_decode_interval(acc, env_c, %{w480 | decode_sampled_us: t_us}, stop, c)
        assert nxt.status == :running
        {nxt, stop}
      end)
      |> elem(0)

    {after_tick1, out1} =
      Structure.step(
        dec_480,
        %{
          net_heat_j: 0.0,
          feed_w: 0.0,
          temperature_k: 293.15,
          cell_heat_capacity_j_per_k: 1200.0,
          embedded: false,
          neighbors: [],
          fields: [],
          release_doses: [],
          contact: nil
        },
        1,
        c
      )

    assert after_tick1.status == :running
    assert Enum.any?(out1.triggered, fn %{responses: rs} -> Enum.any?(rs, &(&1.id == "resp.release")) end)
    assert after_tick1.e_op_mj + after_tick1.e_th_mj > 300_000_000
  end

  test "旧 alpha=0.006 下的高温远距爆裂不再把全部热能衰减转嫁给 e_op 而在 60 m 空中自爆" do
    c = Catalog.load(Catalog.published_path()) |> put_in([Access.key(:infowave), Access.key(:air_atten_per_m)], 0.006)
    p = Enum.find(c.presets, &(&1.id == "remote_explosion"))
    {:ok, prog} = Program.diagnose_ir(p.program, c)
    s = Structure.new({1, 0}, hd(prog.groups), Cost.quote_structure(prog, c, @site), 0)

    # 飞行 120 m（0.20 s，4 拍）：旧实现在 ~58 m 就会因 e_op 耗尽而空中自爆；按比例分摊后 e_op 与 e_th 同步衰减，120 m 依然存活。
    after_120m =
      Enum.reduce(1..4, s, fn _, acc ->
        {nxt, %{ledger: l}} = Structure.step_transmit(acc, @air, 0.05, 30.0, c)
        assert l.stored_before_mj == l.stored_after_mj + Enum.sum(Map.values(l.out))
        nxt
      end)

    assert after_120m.status == :running
    assert after_120m.e_th_mj < s.e_th_mj
    assert after_120m.e_op_mj > div(s.e_op_mj, 3)
  end
end
