defmodule VoxelRegion.TestSupport.MagicWorld do
  @moduledoc "只测试，端口用例共享的独立 World、施法、热提交和整数闭账夹具。"
  import ExUnit.Assertions
  import ExUnit.Callbacks
  alias VoxelRegion.{World, TestSupport}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.TestSupport.{Actor, Log, Source}
  @fixtures Path.expand("../fixtures/combustion", __DIR__)
  @scope {{-8, 0, -4}, {12, 6, 10}}
  @box {{-1, -1, -1}, {2, 2, 2}}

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

  def setup_world(_) do
    root =
      Path.join(
        System.tmp_dir!(),
        "magic_ports_" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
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

  def start_world(c) do
    start_supervised!(
      {World,
       world_profile: VoxelRegion.TestSupport.isolated_profile(),
       source: Source,
       projectile_backend: c[:backend],
       production_materials: [15],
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

  def player(w, cid, z, party, scope \\ @scope) do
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

  def snapshot(c), do: TestSupport.observe(c.w, [101, 102, 103], @box)
  def ledger(c), do: snapshot(c).thermal

  def balance(c, a) do
    {:ok, caster} = World.caster_state(c.w, a.cid)
    round(caster.energy_j * 1000)
  end

  def cast(c, a, bytes, dir) do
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

    request =
      case program do
        <<2, 1, 1, 8::16, _::binary>> ->
          {:ok, target} = World.tool_intent(c.w, a, Map.merge(request, %{action: 0, tool_id: 1}))

          Map.merge(
            request,
            Map.take(target, [:micro, :granularity, :incarnation, :owner, :material])
          )

        _ ->
          request
      end

    TestSupport.spell(
      c.w,
      Map.merge(a, %{received_us: seq * 1_000_000, clock_node: node()}),
      request
    )
  end

  def build(c, a, bytes, dir) do
    assert {:ok, %{outcome: nil, seq: seq}} = cast(c, a, bytes, dir)
    {seq, 0}
  end

  def await(pred) do
    assert Enum.any?(1..500, fn _ ->
             pred.() ||
               (
                 Process.sleep(10)
                 false
               )
           end)
  end

  def tick(c) do
    before = Map.get(ledger(c), :commit_tick, 0)
    Agent.update(c.clock, &(&1 + 500_000))
    send(c.w, :thermal_commit)
    await(fn -> Map.get(ledger(c), :commit_tick, 0) > before end)
    closed(c)
  end

  def closed(c) do
    l = ledger(c)
    sum = fn keys -> Enum.sum(for k <- keys, do: Map.get(l, k, 0)) end

    assert sum.([:structure_created_mj, :structure_heat_in_mj, :structure_gravity_work_mj, :structure_feed_mj]) ==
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
end
