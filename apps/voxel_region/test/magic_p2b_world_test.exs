defmodule VoxelRegion.MagicP2bWorldTest do
  @moduledoc """
  只测试：魔法 v3 P2-B 真实 World + `voxim_thermal` NIF 集成闭环：
  1. `resp.split` 分裂生成：定时触发分裂为 3 片无规则碎片，父结构退出、3 片碎片进入 World 运行，全过程整数账严格闭合；
  2. `act.adjust` 施法者远程调节：射线命中自有结构修改旋钮、瞄空拒单 `:no_target`、远程主动终止释放，全过程整数账严格闭合；
  3. `staged_beacon`「记忆延时灯」预设：兜底调暗 → 定时锁存 `cond.memo` 并提亮 → `cond.timer(from)` 到期终止，整数账严格闭合。
  """
  use ExUnit.Case, async: false
  alias VoxelRegion.{OverlayLog, World}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.World.Structures
  alias VoxelRegion.TestSupport.{Actor, Log, Source}

  @properties "b1aca50376c972b4d40b75f19bc6fb36a535e897e0ae73223e8b0e52235aa3ec"
  @fixtures Path.expand("fixtures", __DIR__)
  @catalog Catalog.published_path()
  @external_resource @catalog
  @stone 11
  @battery 42
  @box {{-2, -2, -2}, {2, 2, 2}}
  @simulation_box {{-8, 0, -4}, {12, 6, 10}}
  @cid 1001
  @battery_micro {20, 12, 4}

  defmodule FlightClock do
    @moduledoc "只测试：可由测试推进的服务器单调时钟（µs）。"
    def now(agent), do: Agent.get(agent, & &1)
  end

  defmodule ManualClock do
    @moduledoc "只测试：手动推进热提交的时钟。"
    @behaviour VoxelRegion.World.Clock
    @impl true
    def now(_), do: 0
    @impl true
    def schedule(_, _, _, _), do: make_ref()
    @impl true
    def cancel(_, _), do: false
  end

  defp dec(0), do: <<0::16>>

  defp dec(val) do
    {e, m} =
      Enum.find_value(0..15, fn e ->
        p = Integer.pow(10, e)

        if rem(val, p) == 0 do
          m = div(val, p)
          if m in 1..4095, do: {e, m}
        end
      end)

    <<e::4, m::12>>
  end

  defp setup_world(edits) do
    root = Path.join(System.tmp_dir!(), "magic_p2b_world_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    File.cp!(
      Path.join([@fixtures, "combustion", @properties <> ".json"]),
      Path.join(root, "properties.json")
    )

    File.cp!(
      Path.join([@fixtures, "combustion", "environment-radiation.json"]),
      Path.join(root, "environment.json")
    )

    File.cp!(@catalog, Path.join(root, "magic.json"))

    clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: make_ref())
    w = start_world(root, clock)
    {:ok, _} = World.apply_edits(w, edits ++ [{{2, 1, 0}, @battery}])
    a = actor()
    {:ok, bat_row} = World.tool_intent(w, a, query(a, @battery_micro))
    seq = World.seq(w)
    :ok = stop_supervised({:world, root})

    OverlayLog.File.append(Path.join(root, "overlay.log"), %{
      seq: seq + 1,
      entries: [],
      coarse: [],
      property_states: [Map.merge(bat_row, %{stored_j: 2.0e7, seq: seq + 1, request_id: 0})]
    })

    w = start_world(root, clock)
    :ok = VoxelRegion.TestSupport.activate_simulation(w, @simulation_box)

    %{
      w: w,
      root: root,
      a: a,
      clock: clock,
      catalog: Catalog.load(@catalog),
      digest: :crypto.hash(:sha256, File.read!(@catalog))
    }
  end

  defp start_world(root, clock) do
    start_supervised!(
      {World,
       world_profile: VoxelRegion.TestSupport.isolated_profile(),
       source: Source,
       log: Log,
       root: root,
       observer: self(),
       name: nil,
       clock: {ManualClock, nil},
       server_clock: {FlightClock, clock},
       property_catalog_path: Path.join(root, "properties.json"),
       thermal_environment_path: Path.join(root, "environment.json"),
       magic_catalog_path: Path.join(root, "magic.json")},
      id: {:world, root}
    )
  end

  defp actor(extra \\ %{}) do
    a =
      %{
        cid: @cid,
        gate: self(),
        identity: make_ref(),
        refresh: &Actor.tool_context/2,
        eye: {0.5, 2.5, 0.5},
        feet: {0.5, 1.0, 0.5},
        tick_us: 16_667,
        controller: :player
      }
      |> Map.merge(extra)

    Map.put(a, :player, start_supervised!({Actor, a}, id: make_ref()))
  end

  defp next, do: System.unique_integer([:positive, :monotonic])
  defp observe(w), do: VoxelRegion.TestSupport.observe(w, [@cid], @box)
  defp tick(c), do: Map.get(observe(c.w).thermal, :commit_tick, 0)

  defp unit({x, y, z}) do
    l = :math.sqrt(x * x + y * y + z * z)
    {x / l, y / l, z / l}
  end

  defp aim(%{eye: {ex, ey, ez}}, {mx, my, mz}) do
    unit({(mx + 0.5) / 8 - ex, (my + 0.5) / 8 - ey, (mz + 0.5) / 8 - ez})
  end

  defp query(a, micro) do
    seq = next()

    %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: 0,
      tool_id: 1,
      direction: aim(a, micro),
      micro: micro,
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0
    }
  end

  defp spell_micro(c, micro, bytes, opts) do
    {:ok, target} = World.tool_intent(c.w, c.a, query(c.a, micro))
    seq = next()

    req =
      %{
        request_id: seq,
        client_intent_seq: seq,
        logical_scene_id: 1,
        action: Keyword.get(opts, :action, 1),
        catalog_digest: c.digest,
        direction: Keyword.get(opts, :direction, aim(c.a, micro)),
        program: bytes
      }
      |> Map.merge(Map.take(target, [:micro, :granularity, :incarnation, :owner, :material]))

    at = Keyword.get(opts, :at, seq * 1_000_000)

    VoxelRegion.TestSupport.spell(
      c.w,
      Map.merge(c.a, %{received_us: at, clock_node: node()}),
      req
    )
  end

  defp spell_dir(c, dir, bytes, opts) do
    seq = next()

    req = %{
      request_id: seq,
      client_intent_seq: seq,
      logical_scene_id: 1,
      action: Keyword.get(opts, :action, 1),
      catalog_digest: c.digest,
      direction: unit(dir),
      micro: {0, 0, 0},
      granularity: 0,
      incarnation: 0,
      owner: {0, 0},
      material: 0,
      program: bytes
    }

    at = Keyword.get(opts, :at, seq * 1_000_000)

    VoxelRegion.TestSupport.spell(
      c.w,
      Map.merge(c.a, %{received_us: at, clock_node: node()}),
      req,
      {0.0, 0.0, -1.0}
    )
  end

  defp fund(c, times) do
    draw = Enum.find(c.catalog.presets, &(&1.id == "draw_2mj")).program

    for i <- 1..times do
      assert {:ok, %{outcome: nil}} = spell_micro(c, @battery_micro, draw, at: i * 1_000_000)
    end
  end

  defp commit(c) do
    before = tick(c)
    Agent.update(c.clock, &(&1 + 500_000))
    send(c.w, :thermal_commit)

    Enum.reduce_while(1..500, nil, fn _, _ ->
      if tick(c) > before do
        {:halt, :ok}
      else
        Process.sleep(10)
        {:cont, nil}
      end
    end)
    |> then(&assert(&1 == :ok, "热提交超时"))
  end

  defp structures(w), do: :sys.get_state(w).thermal.structures

  defp assert_accounts_closed(c) do
    thermal = observe(c.w).thermal
    created = Map.get(thermal, :structure_created_mj, 0)
    heat_in = Map.get(thermal, :structure_heat_in_mj, 0)
    light = Map.get(thermal, :structure_light_mj, 0)
    radiated = Map.get(thermal, :anima_radiated_mj, 0)
    leak_heat = Map.get(thermal, :structure_leak_heat_mj, 0)
    released = Map.get(thermal, :structure_released_mj, 0)
    body = Map.get(thermal, :structure_body_mj, 0)
    stored = Map.get(thermal, :structure_stored_mj, 0)
    gap = created + heat_in - (light + radiated + leak_heat + released + body + stored)

    assert gap == 0,
           "结构整数账不闭合 gap=#{gap}: #{inspect(Map.take(thermal, [:structure_stored_mj | Structures.accounts()]))}"
  end

  test "resp.split(3, 25) 真实 World 分裂闭环：父结构终止并生成 3 片无规则碎片，整数账严格闭合" do
    ground = for x <- -2..4, z <- -2..4, do: {{x, 0, z}, @stone}
    c = setup_world(ground)
    fund(c, 2)

    # 手边生成 + 球 25cm 500g + 温度 1000K + 充能 40kJ | 规则 0：定时 50cs(0.5s=1拍) -> resp.split(3, 25)
    timer_split =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 250::16, 0::16, 0::16, dec(500)::binary, 1, 15::16,
        10_000::16, 1, 1, 27::16, dec(40_000)::binary, 0, 1, 0, 1, 35::16, 50::16, 0xFF, 1,
        45::16, 3, 25, 0>>

    assert {:ok, %{outcome: nil}} = spell_dir(c, {0.0, 0.0, 1.0}, timer_split, at: 5_000_000)
    assert map_size(structures(c.w)) == 1
    [{parent_id, _}] = Map.to_list(structures(c.w))

    # 推进 1 拍触发定时分裂
    commit(c)
    after_split = structures(c.w)
    assert map_size(after_split) == 3
    refute Map.has_key?(after_split, parent_id)

    for {_id, entry} <- after_split do
      assert entry.structure.rules == []
      assert entry.structure.vent == nil
    end

    assert_accounts_closed(c)
    # 碎片可继续正常步进且整数账持续闭合
    commit(c)
    assert_accounts_closed(c)
  end

  test "act.adjust(1) 真实 World 远程调节：命中自有结构改发光功率、瞄空拒单、远程释放并闭账" do
    ground = for x <- -2..4, z <- -2..4, do: {{x, 0, z}, @stone}
    c = setup_world(ground)
    fund(c, 2)

    # 在手边正前方 +Z 建一盏 100 W 灯（半径 20 cm，位置在 actor.eye + 0.5 * (0,0,1)）
    lamp =
      <<2, 1, 1, 7::16, 0, 1, 2::16, 0, 200::16, 0::16, 0::16, dec(0)::binary, 1, 16::16,
        dec(100)::binary, 1, 27::16, dec(60_000)::binary, 0, 0>>

    assert {:ok, %{outcome: nil}} = spell_dir(c, {0.0, 0.0, 1.0}, lamp, at: 5_000_000)
    [{lamp_id, lamp_entry}] = Map.to_list(structures(c.w))
    assert lamp_entry.structure.glow_w == 100

    # 1. 瞄反方向（-Z，空）发 act.adjust -> 显式拒绝 :no_target
    adj_400 = <<2, 0, 1, 1::16, 0, 0, dec(400)::binary>>
    assert {:error, :no_target} = spell_dir(c, {0.0, 0.0, -1.0}, adj_400, at: 6_000_000)

    # 2. 瞄准 +Z（命中自有灯）发 act.adjust(knob, glow.power=400) -> 发光升至 400 W
    assert {:ok, %{outcome: nil}} = spell_dir(c, {0.0, 0.0, 1.0}, adj_400, at: 7_000_000)
    assert structures(c.w)[lamp_id].structure.glow_w == 400
    assert_accounts_closed(c)

    # 3. 瞄准 +Z 发 act.adjust(release) -> 主动终止释放，结构清空且闭账
    adj_rel = <<2, 0, 1, 1::16, 1, 0, dec(0)::binary>>
    assert {:ok, %{outcome: nil}} = spell_dir(c, {0.0, 0.0, 1.0}, adj_rel, at: 8_000_000)
    assert map_size(structures(c.w)) == 0
    assert_accounts_closed(c)
  end

  test "staged_beacon「记忆延时灯」预设在真实 World 跑通兜底→记忆提亮→延迟终止完整生命周期" do
    ground = for x <- -2..4, z <- -2..4, do: {{x, 0, z}, @stone}
    c = setup_world(ground)
    fund(c, 2)

    staged = Enum.find(c.catalog.presets, &(&1.id == "staged_beacon")).program
    assert {:ok, %{outcome: nil}} = spell_dir(c, {0.0, 0.0, 1.0}, staged, at: 5_000_000)
    [{sid, s0}] = Map.to_list(structures(c.w))
    assert s0.structure.glow_w == 100

    # 第 1 拍：未满足兜底调暗至 50 W
    commit(c)
    assert structures(c.w)[sid].structure.glow_w == 50
    assert_accounts_closed(c)

    # 第 2..5 拍：规则 0 到期，锁存 memos[0] 且提亮至 200 W
    for _ <- 2..5, do: commit(c)
    assert structures(c.w)[sid].structure.memos[0] != nil
    assert structures(c.w)[sid].structure.glow_w == 200
    assert_accounts_closed(c)

    # 再推 4 拍（2.0 s）：规则 1 满足触发 resp.release 终止
    for _ <- 1..4, do: commit(c)
    assert map_size(structures(c.w)) == 0
    assert_accounts_closed(c)
  end
end
