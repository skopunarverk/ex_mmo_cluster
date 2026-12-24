defmodule VoxelRegion.World.ProjectilesResultKeysTest do
  @moduledoc "只测试：Projectiles.result_keys/2 对 5 元本地采样与 6 元带候选后端采样返回同一页集合；不启动 World 或数据库。"
  use ExUnit.Case, async: true
  @moduletag :t0

  alias VoxelRegion.World.Projectiles

  @tag :corridor_review
  test "追踪视线混向过棱时也装入附件面槽归属页" do
    track = %{id: 9, life_generation: 2}
    target = Map.merge(track, %{position: {320.0, 2.5, 64.0}, profile: %{radius: 0.35}})

    body = %{
      origin: {2.0, 2.5, 381.0},
      velocity: {20.0, 0, 0},
      massless: true,
      flight: %{age_s: 0.0, track_target: track}
    }

    state = %{magic: nil, thermal: %{structures: %{42 => %{body: body}}}}
    results = [{42, 0.0, {:sample, 0.05, nil, nil, 50_000, [target]}}]
    slot = {0, 0, {1536, 20, 1536}}
    assert {0, VoxelRegion.Attachments.region(slot)} in Projectiles.result_keys(state, results)
  end

  @tag :corridor_review
  test "多起点局部包络包含贴负向页界的闭端" do
    plan = %{
      starts: [{65, 1, 1}, {65, 3, 3}],
      velocity: {-20, 0, 0},
      massless: true,
      horizon_s: 0.05
    }

    assert {0, {0, 0, 0}} in Projectiles.corridor_keys(plan)
  end

  test "采样闭包中只读的波包走廊不扩环或祖页" do
    body = %{
      origin: {63.5, 4, 4},
      velocity: {20.0, 0, 0},
      massless: true,
      flight: %{age_s: 0.0},
      rest: {64.5, 4, 4},
      infowave: %{anchor_lost: true, speed: 20.0}
    }

    ref = make_ref()

    state = %{
      thermal: %{structures: %{42 => %{body: body}}},
      projectile_task: %Task{ref: ref, pid: self(), owner: self(), mfa: {__MODULE__, :test, 0}}
    }

    results = [{42, 0.0, {:sample, 0.05, nil, nil, 50_000}}]

    assert {[], [{0, {0, 0, 0}}, {0, {1, 0, 0}}], []} =
             VoxelRegion.World.Closure.needs(state, {ref, results})

    assert {:ok, {[], [{0, {0, 0, 0}}, {0, {1, 0, 0}}], []}} =
             Projectiles.residency_dependencies(state)
  end

  test "同代追踪跨 256 米只到目标表面，过期代际不预装" do
    track = %{id: 9, life_generation: 2}
    target = Map.merge(track, %{position: {320.1, 4, 4}, profile: %{radius: 0.35}})

    body = %{
      origin: {30.0, 4, 4},
      velocity: {20.0, 0, 0},
      massless: true,
      flight: %{age_s: 0.0, track_target: track}
    }

    state = %{magic: nil, thermal: %{structures: %{42 => %{body: body}}}}

    keys = fn t ->
      Projectiles.result_keys(state, [{42, 0.0, {:sample, 0.05, nil, nil, 50_000, [t]}}])
    end

    assert keys.(%{target | life_generation: 3}) == [{0, {0, 0, 0}}]
    assert keys.(target) == for(x <- 0..4, do: {0, {x, 0, 0}})
  end

  test "单起点穿角弦段不装擦角的页" do
    plan = %{
      starts: [{63.5, 63.5, 63.5}],
      velocity: {20, 20, 20},
      massless: true,
      horizon_s: 0.05
    }

    assert Projectiles.corridor_keys(plan) == [{0, {0, 0, 0}}, {0, {1, 1, 1}}]
  end

  test "6 元带候选 :sample 与 5 元本地 :sample 返回相同弦段页集合，过期 from 被忽略" do
    # 起点位于 region {0, 0, 0}，沿 +X 100 m/s 无重力飞行 0.8 s（x: 10.0 -> 90.0，跨越 L0 region 边界）。
    body = %{
      origin: {10.0, 4.0, 4.0},
      velocity: {100.0, 0.0, 0.0},
      massless: true,
      flight: %{age_s: 0.0}
    }

    state = %{magic: nil, thermal: %{structures: %{42 => %{body: body}}}}

    five_tuple = [{42, 0.0, {:sample, 0.8, nil, nil, 1_000_000}}]
    six_tuple = [{42, 0.0, {:sample, 0.8, %{cid: 1}, nil, 1_000_000, [%{id: 2}]}}]
    stale_from = [{42, 0.2, {:sample, 0.8, %{cid: 1}, nil, 1_000_000, []}}]

    keys_five = Projectiles.result_keys(state, five_tuple)
    keys_six = Projectiles.result_keys(state, six_tuple)

    assert length(keys_five) >= 2
    assert {0, {0, 0, 0}} in keys_five
    assert keys_six == keys_five
    assert Projectiles.result_keys(state, stale_from) == []
  end

  @tag :slice4
  test "有体积弹丸擦过相邻页，预装同一半径走廊" do
    body = %{
      shape: 0,
      half: {0.25, 0.25, 0.25},
      origin: {1.0, 2.0, 63.9},
      velocity: {40, 0, 0},
      massless: true,
      flight: %{age_s: 0.0}
    }

    state = %{magic: nil, thermal: %{structures: %{42 => %{body: body}}}}
    results = [{42, 0.0, {:sample, 0.05, nil, nil, 50_000}}]
    assert {0, {0, 0, 1}} in Projectiles.result_keys(state, results)
  end
end

defmodule VoxelRegion.WaveReleasePagesTest do
  @moduledoc "只测试：文件页重启后用正式施法消息及手动投射物拍，比对解码终止时跨页的热源分摊。"
  use ExUnit.Case, async: false
  alias VoxelRegion.{TestSupport, World}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.TestSupport.MagicWorld

  defmodule City do
    @moduledoc "只测试：仅拒绝跨页外围格。"
    def structure_permitted?(_, cell), do: cell != {71, 64}
  end

  @tag :corridor_review
  test "远程爆裂跨页沉积在冷热两组产生相同热源" do
    root =
      Path.join(
        System.tmp_dir!(),
        "wave_release_" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    File.mkdir!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    catalog = Catalog.load(Catalog.published_path())
    preset = Enum.find(catalog.presets, &(&1.id == "remote_explosion"))

    # 调整为紧凑模式与 160 kJ（0x2640）操作能，通过首拍报价后在解码阶段耗尽并触发跨页多格释放。
    program =
      preset.program
      |> :binary.replace(<<27::16, 0x347E::16>>, <<27::16, 0x2640::16>>)
      |> :binary.replace(<<31::16, 1>>, <<31::16, 2>>)

    # 按新衰减系数取约 39 m 保留原光学厚度，瞄准段平行于页界，跨页外围格只在释放时才需读取。

    request = %{
      request_id: 1,
      client_intent_seq: 1,
      logical_scene_id: 1,
      action: 1,
      catalog_digest: catalog.digest,
      direction: {1.0, 0.0, 0.0},
      program: program,
      micro: {576, 192, 504},
      granularity: 0,
      incarnation: 1,
      owner: {0, 0},
      material: 11
    }

    anchor = {72, 24, 63}
    neighbor = {71, 24, 64}

    [cold, hot, denied] =
      for warm <- [false, true, :city] do
        clock = start_supervised!({Agent, fn -> 1_000_000_000 end}, id: make_ref())

        c = %{
          root: Path.join(root, to_string(warm)),
          clock: clock,
          backend: if(warm == :city, do: City)
        }

        File.mkdir!(c.root)
        w = MagicWorld.start_world(c)
        {:ok, _} = World.apply_edits(w, [{anchor, 11}, {neighbor, 11}, {{33, 22, 63}, 11}])
        :ok = World.compact(w)
        stop_supervised!(:world)
        w = MagicWorld.start_world(c)
        if warm == true, do: World.material_snapshot(w, [], [neighbor])
        release(w, request, if(warm == :city, do: :sovereignty))
        assert World.Pages.resident?(:sys.get_state(w), {0, {1, 0, 1}}) == (warm == true)

        for _ <- 1..20 do
          Agent.update(clock, &(&1 + 50_000))
          send(w, :projectile_tick)
          MagicWorld.await(fn -> TestSupport.projectiles_settled?(w) end)
        end

        MagicWorld.closed(%{w: w})
        sources = :sys.get_state(w).thermal.sources
        stop_supervised!(:world)
        Map.new([anchor, neighbor], &{&1, get_in(sources, [&1, :remaining_j])})
      end

    assert is_number(hot[neighbor]) and hot[neighbor] > 0
    assert cold == hot
    refute denied[neighbor]
    assert denied[anchor] == hot[anchor]
  end

  defp release(w, request, scope) do
    identity = make_ref()
    recipient = {self(), identity}

    actor = %{
      cid: 1001,
      combat_scope: scope,
      gate: self(),
      identity: identity,
      player: self(),
      eye: {33.0, 24.5, 63.15},
      feet: {33.0, 23.0, 63.15},
      position: {33.0, 23.9, 63.15},
      life_generation: 1,
      tick_us: 16_667,
      controller: :player,
      received_us: 2_000_000,
      clock_node: node(),
      coherence_factor: 1.0,
      caster_recipient: recipient
    }

    {:ok, _} = World.send_caster_state(w, actor.cid, 0, recipient)
    ref = make_ref()
    key = {identity, 1}
    send(w, {:prepare_cast, key, actor, request, {self(), ref}})
    assert_receive {:cast_prepared, ^key, _}, 4_000
    send(w, {:authorize_cast, key, actor, request})
    assert_receive {^ref, {:ok, %{outcome: nil}}}, 4_000
  end
end
