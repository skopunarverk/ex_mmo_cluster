defmodule VoxelRegion.MagicP2CWorldTest do
  @moduledoc """
  真实 World、日志、热内核与投射物，角色进程替代 Scene 的姿态和授权。每例通过正式开户入账，
  在独立平地世界投递热拍，按收付款角色、结构和热源核对整数账，不覆盖客户端和网络。
  """
  use ExUnit.Case, async: false
  alias MmoContracts.Voxel.Codec
  alias VoxelRegion.{World, TestSupport}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.TestSupport.{Actor, Log, Source}
  @fixtures Path.expand("fixtures/combustion", __DIR__)
  @scope {{-8, 0, -4}, {12, 6, 10}}
  @box {{-1, -1, -1}, {2, 2, 2}}
  @forward {0.0, 0.0, 1.0}
  @back {0.0, 0.0, -1.0}

  defmodule Clock do
    @moduledoc "只测试，手动投递提交和飞行拍。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(nil), do: 0
    def now(pid), do: Agent.get(pid, & &1)
    @impl true
    def schedule(_, _, _, _), do: make_ref()
    @impl true
    def cancel(_, _), do: false
  end

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "magic_p2c_" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    clock = start_supervised!({Agent, fn -> 1_000_000_000 end})
    c = %{root: root, clock: clock, catalog: Catalog.load(Catalog.published_path())}
    w = start_world(c)
    {:ok, _} = World.apply_edits(w, for(x <- -1..2, z <- -2..6, do: {{x, 0, z}, 11}))
    :ok = TestSupport.activate_simulation(w, @scope)
    Map.merge(c, %{w: w, a: player(w, 101, 0.5, 1), b: player(w, 102, 4.5, 2)})
  end

  defp start_world(c) do
    start_supervised!(
      {World,
       source: Source,
       log: Log,
       root: c.root,
       observer: self(),
       name: nil,
       clock: {Clock, nil},
       server_clock: {Clock, c.clock},
       property_catalog_path:
         Path.join(
           @fixtures,
           "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec.json"
         ),
       thermal_environment_path: Path.join(@fixtures, "environment-radiation.json"),
       magic_catalog_path: Catalog.published_path()},
      id: :world
    )
  end

  defp player(w, cid, z, party, scope \\ @scope) do
    a = %{
      cid: cid,
      party_id: party,
      gate: self(),
      identity: make_ref(),
      refresh: &Actor.tool_context/2,
      eye: {0.5, 2.5, z},
      feet: {0.5, 1.0, z},
      tick_us: 16_667,
      controller: :player,
      combat_scope: scope
    }

    a = Map.put(a, :player, start_supervised!({Actor, a}, id: cid))
    {:ok, _} = World.send_caster_state(w, cid, 0, {self(), a.identity})
    a
  end

  defp snapshot(c), do: TestSupport.observe(c.w, [101, 102, 103], @box)
  defp ledger(c), do: snapshot(c).thermal

  defp balance(c, a) do
    {:ok, caster} = World.caster_state(c.w, a.cid)
    round(caster.energy_j * 1000)
  end

  defp cast(c, a, bytes, dir) do
    dir =
      if bytes == "chain_overcharge" do
        dz = elem(a.eye, 2) + 0.85
        h = :math.sqrt(dz * dz + 1.35 * 1.35)
        {0.0, -1.35 / h, -dz / h}
      else
        dir
      end

    seq = System.unique_integer([:positive, :monotonic])
    program = Enum.find_value(c.catalog.presets, bytes, &(&1.id == bytes && &1.program))

    request = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: c.catalog.digest,
      direction: dir,
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      program: program
    }

    TestSupport.spell(
      c.w,
      Map.merge(a, %{received_us: seq * 1_000_000, clock_node: node()}),
      request
    )
  end

  defp build(c, a, bytes, dir) do
    assert {:ok, %{outcome: nil, seq: seq}} = cast(c, a, bytes, dir)
    {seq, 0}
  end

  defp await(pred) do
    assert Enum.any?(1..500, fn _ ->
             pred.() ||
               (
                 Process.sleep(10)
                 false
               )
           end)
  end

  defp tick(c) do
    before = Map.get(ledger(c), :commit_tick, 0)
    Agent.update(c.clock, &(&1 + 500_000))
    send(c.w, :thermal_commit)
    await(fn -> Map.get(ledger(c), :commit_tick, 0) > before end)
    closed(c)
  end

  defp closed(c) do
    l = ledger(c)
    sum = fn keys -> Enum.sum(for k <- keys, do: Map.get(l, k, 0)) end

    assert sum.([:structure_created_mj, :structure_heat_in_mj, :structure_feed_mj]) ==
             sum.([
               :structure_light_mj,
               :anima_radiated_mj,
               :structure_leak_heat_mj,
               :structure_released_mj,
               :structure_body_mj,
               :structure_mech_work_mj,
               :structure_stored_mj
             ])

    assert sum.([:chain_paid_mj]) == sum.([:structure_feed_mj, :chain_waste_mj, :chain_loss_mj])
    l
  end

  defp shield(key, rule \\ <<0>>) do
    imprint = if key == 0, do: <<>>, else: <<22::16, key>>
    count = if key == 0, do: 2, else: 3

    <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 150::16, 0::48, count, 19::16, 0x23E8::16, 50::16, 1,
      21::16, 1, imprint::binary, 1, 27::16, 0x21F4::16, 0, rule::binary>>
  end

  defp sample(c) do
    build(c, c.b, "anima_absorb_shield", @back)
    build(c, c.a, "fireball", @forward)
    Agent.update(c.clock, &(&1 + 350_000))
    send(c.w, :projectile_tick)
    await(fn -> TestSupport.projectiles_settled?(c.w) end)
    l = closed(c)
    assert l.projectile_absorbed_mj >= 1_000_000

    assert l.sampled_signatures[{102, 101}] ==
             MmoContracts.ServerTime.server_us({Clock, c.clock}) + 600_000_000
  end

  test "灯持续供能，冷恢复续扣，超距永久断链并自然衰竭", c do
    id = build(c, c.a, "sustained_lamp", @forward)
    initial = balance(c, c.a)
    assert tick(c).structure_feed_mj == 500_000
    assert balance(c, c.a) == initial - 500_000
    :ok = stop_supervised(:world)
    c = %{c | w: start_world(c)}
    :ok = TestSupport.activate_simulation(c.w, @scope)
    assert balance(c, c.a) == initial - 500_000
    assert tick(c).structure_feed_mj == 1_000_000
    assert balance(c, c.a) == initial - 1_000_000
    :ok = GenServer.call(c.a.player, {:eye, {0.5, 2.5, 8.5}})
    assert tick(c).feed_chains == %{}
    assert Map.has_key?(snapshot(c).structures, id)

    Enum.reduce_while(1..110, nil, fn _, _ ->
      if tick(c).structures == 0, do: {:halt, nil}, else: {:cont, nil}
    end)

    assert ledger(c).structures == 0
    assert balance(c, c.a) == initial - 1_000_000
  end

  test "E4 无签名拒绝，吸收火球后灌爆开放盾，溢出只落灌能方脚下", c do
    id = build(c, c.a, shield(0), @back)
    assert {:error, :signature_required} = cast(c, c.b, "chain_overcharge", @back)
    sample(c)
    build(c, c.b, "chain_overcharge", @back)
    initial = balance(c, c.b)
    l = ledger(c)

    for _ <- 1..5 do
      before = ledger(c)
      after_tick = tick(c)
      waste = after_tick.chain_waste_mj - Map.get(before, :chain_waste_mj, 0)

      if waste > 0 do
        assert_in_delta after_tick.sources[{0, 0, 4}].remaining_j * 1000, waste, 0.001
        refute Map.has_key?(after_tick.sources, {0, 0, 0})
      end
    end

    assert ledger(c).chain_waste_mj > 0
    before_cancel = balance(c, c.b)
    build(c, c.b, "chain_overcharge", @back)
    # 主动断链同样支付构型损耗。
    fee = before_cancel - balance(c, c.b)

    Enum.reduce_while(1..32, nil, fn _, _ ->
      tick(c)
      if Map.has_key?(snapshot(c).structures, id), do: {:cont, nil}, else: {:halt, nil}
    end)

    refute Map.has_key?(snapshot(c).structures, id)
    done = ledger(c)
    assert done.chain_waste_mj > 0
    assert done.chain_paid_mj + fee == initial - balance(c, c.b)
    assert_in_delta (done.cast_waste_j - l.cast_waste_j) * 1000, done.chain_waste_mj + fee, 0.001
    assert fee > 0
    assert done.feed_chains == %{}
    assert done.feed_collapses == 1
  end

  test "密钥盾拒绝持签名者，签名跨重启保留，十分钟边界失效", c do
    sample(c)
    id = build(c, c.a, "keyed_shield", @back)

    persisted =
      Path.join(c.root, "overlay.log") |> VoxelRegion.OverlayLog.File.replay() |> List.last()

    assert {:secret, token} = persisted.thermal.structures[id].structure.receive_policy
    snap = snapshot(c)
    refute Map.has_key?(snap.structures[id], :receive_policy)

    assert {:raw, tail} =
             Codec.encode_property_batch_payload(%{
               transaction_seq: snap.seq,
               l0_min: elem(@box, 0),
               l0_max_exclusive: elem(@box, 1),
               complete: 1,
               hp_enabled: 1,
               digest: snap.property_digest,
               thermal_enabled: 1,
               ambient_kelvin: 300.0,
               epochs: <<>>,
               states: [],
               protection: <<>>,
               structures: Codec.encode_structures(snap.structures),
               casts: <<>>,
               structure_states: <<>>,
               bursts: <<>>
             })

    assert :binary.match(tail, token) == :nomatch
    assert :ok = World.compact(c.w)
    :ok = stop_supervised(:world)
    c = %{c | w: start_world(c)}
    :ok = TestSupport.activate_simulation(c.w, @scope)

    assert ledger(c).sampled_signatures[{102, 101}] >
             MmoContracts.ServerTime.server_us({Clock, c.clock})

    assert {:error, :key_required} = cast(c, c.b, "chain_overcharge", @back)
    Agent.update(c.clock, &(&1 + 600_000_000))
    after_tick = tick(c)
    assert after_tick.sampled_signatures == %{}
    assert after_tick.structure_feed_mj == 1_000_000
  end

  test "同队续能，非队友拒绝，读输入功率自动闭阀阻止后续推送", c do
    rule = <<1, 0, 1, 63::16, 12, 1, 0::16, 255, 1, 64::16, 7, 0::16, 0>>
    id = build(c, c.a, shield(1, rule), @back)
    assert {:error, :party_required} = cast(c, c.b, "chain_overcharge", @back)
    ally = player(c.w, 103, 3.5, 1)
    build(c, ally, "chain_overcharge", @back)
    l = tick(c)
    assert l.structure_feed_mj > 0
    refute l.magic_ports[id].receive_enabled
    assert tick(c).structure_feed_mj == l.structure_feed_mj
  end

  test "外链按准星命中处复核距离、战斗范围，供能者离线不再扣款", c do
    build(c, c.a, shield(0), @back)
    far = player(c.w, 103, 6.5, 1)
    assert {:error, :chain_out_of_range} = cast(c, far, "chain_overcharge", @back)

    assert {:error, :harm_forbidden} =
             cast(c, player(c.w, 104, 4.5, 2, nil), "chain_overcharge", @back)

    :ok = GenServer.call(c.a.player, {:presence, c.w, :present})
    build(c, c.a, "sustained_lamp", @forward)
    initial = balance(c, c.a)
    :ok = GenServer.call(c.a.player, {:presence, c.w, :absent})
    assert tick(c).feed_chains == %{}
    assert balance(c, c.a) == initial
  end

  test "付款不足整拍就断开，不透支也不赊欠目标", c do
    # 500 kW、0.5 s 每拍应付 250 kJ。5 MJ 开户额还要支付建造，不足 20 拍。
    chain =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 500::16, 0::48, 1, 21::16, 1, 2, 27::16, 0x21F4::16,
        28::16, 0x31F4::16, 6, 0, 0>>

    id = build(c, c.a, chain, @forward)
    before = balance(c, c.a)
    for _ <- 1..div(before, 250_000_000), do: tick(c)
    assert Map.has_key?(ledger(c).feed_chains, {id, 101})
    assert tick(c).feed_chains == %{}
    assert balance(c, c.a) == rem(before, 250_000_000)
  end

  test "同一会话复活后旧供能链不扣新生命的余额", c do
    :ok = GenServer.call(c.a.player, :next_life)
    build(c, c.a, "sustained_lamp", @forward)
    assert tick(c).structure_feed_mj == 500_000
    before = balance(c, c.a)
    :ok = GenServer.call(c.a.player, :next_life)
    assert tick(c).feed_chains == %{}
    assert balance(c, c.a) == before
  end

  test "会话失效不再给旧链扣款", c do
    build(c, c.a, "sustained_lamp", @forward)
    before = balance(c, c.a)
    :ok = GenServer.call(c.a.player, :seal)
    assert tick(c).feed_chains == %{}
    assert balance(c, c.a) == before
  end

  test "链截流的 1 kJ 按原供能者采样", c do
    lamp = Enum.find(c.catalog.presets, &(&1.id == "sustained_lamp")).program
    build(c, c.a, :binary.replace(lamp, <<28::16, 1000::16>>, <<28::16, 2000::16>>), @forward)
    :ok = GenServer.call(c.a.player, {:pose, {0.5, 2.5, 5.5}, {0.5, 1.0, 5.5}})
    build(c, c.b, "anima_absorb_shield", @back)
    l = tick(c)
    assert l.chain_absorbed_mj == 1_000_000

    assert l.sampled_signatures[{102, 101}] ==
             MmoContracts.ServerTime.server_us({Clock, c.clock}) + 600_000_000
  end

  for {mode, expected} <- [{0, :chain_absorbed_mj}, {1, :chain_loss_mj}] do
    @mode mode
    @expected expected
    test "线段截流模式 #{mode}，全额截流断链", c do
      build(c, c.a, "sustained_lamp", @forward)
      :ok = GenServer.call(c.a.player, {:pose, {0.5, 2.5, 5.5}, {0.5, 1.0, 5.5}})

      field =
        <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 250::16, 0::48, 1, 20::16, @mode, 0x17D0::16, 1000::16,
          1, 27::16, 0x21F4::16, 0, 0>>

      build(c, c.b, field, @back)
      l = tick(c)
      assert l[@expected] == 500_000
      assert l.feed_chains == %{}
      assert balance(c, c.a) > 0
    end
  end
end
