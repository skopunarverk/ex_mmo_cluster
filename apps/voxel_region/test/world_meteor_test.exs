defmodule VoxelRegion.WorldMeteorTest do
  use ExUnit.Case, async: false
  alias VoxelRegion.World
  alias VoxelRegion.World.Pages
  import VoxelRegion.TestSupport.FlightWorld

  setup do
    root = Path.join(System.tmp_dir!(), "meteor_#{System.pid()}_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)
    clock = start_supervised!({Agent, fn -> 1_000_000_000 end})
    %{w: start(root, clock), clock: clock, tmp_dir: root}
  end

  test "发射拒绝超预算、无效半径与无效数值，不入世界", %{w: w} do
    for bad <- [
          %{max_crater_cells: 1},
          %{max_crater_cells: 513},
          %{radius_m: 0},
          %{velocity: {:nan, 1, 2}},
          %{crater_radius_m: 1.0e100}
        ] do
      assert {:error, _} = World.launch_meteor(w, Map.merge(spec(50), bad))
    end

    assert World.seq(w) == 0
  end

  for kind <- [:cold, :hot] do
    @tag kind: kind
    test "轨道预热后新墙改落点，终态与跨页整坑同序、粗层同步 #{kind}", %{w: w, clock: clock, tmp_dir: root, kind: kind} do
      assert {:ok, _} = World.apply_edits(w, [{{80, 4, 4}, 11}, {{65, 4, 4}, 11}, {{64, 4, 6}, 11}])

      w =
        if kind == :cold do
          assert :ok = World.compact(w)
          stop_supervised!("local")
          world = start(root, clock)
          refute Pages.resident?(:sys.get_state(world), {0, {1, 0, 0}})
          world
        else
          w
        end

      assert {:ok, id} = World.launch_meteor(w, spec(50))
      assert Pages.resident?(:sys.get_state(w), {0, {1, 0, 0}})
      fly(w, clock, 50_000)

      assert {:ok, seq} =
               World.apply_edits(w, [
                 {{64, 4, 4}, 11},
                 {{64, 5, 4}, 11},
                 {{64, 4, 5}, 11},
                 {{64, 5, 5}, 11},
                 {{63, 5, 4}, 11}
               ])

      assert material(w, {32, 2, 2}, 1) != 0
      fly(w, clock, 150_000)
      assert [txn] = World.entries_after(w, seq)
      assert txn.structures[id].live == 2
      assert txn.structures[id].rest == {63.875, 4.5, 4.5}
      assert txn.entries != []
      assert World.shard_info(w).structures_count == 0

      for cell <- [{64, 4, 4}, {64, 5, 4}, {64, 4, 5}, {64, 5, 5}, {63, 5, 4}, {65, 4, 4}],
          do: assert(material(w, cell) == 0)

      assert material(w, {32, 2, 2}, 1) == 0
      assert material(w, {80, 4, 4}) == 11
      assert material(w, {64, 4, 6}) == 11
    end
  end

  test "未落地的有质量陨石压实重启只结算一次", %{w: w, clock: clock, tmp_dir: root} do
    assert {:ok, id} = World.launch_meteor(w, %{spec(5) | massless: false})
    fly(w, clock, 50_000)
    :ok = World.compact(w)
    stop_supervised!("local")
    w = start(root, clock)
    assert World.shard_info(w).structures_count == 0
    assert [%{structures: %{^id => %{live: 3}}}] = World.entries_after(w, 1)
    stop_supervised!("local")
    assert World.seq(start(root, clock)) == 2
  end

  test "几何守卫一次拒绝整批，不发布半坑", %{tmp_dir: root, clock: clock} do
    stop_supervised!("local")
    owner = self()

    guard = fn _, edits, _ ->
      if {{32, 4, 4}, 0} in edits do
        send(owner, {:guard, edits})
        {:error, :hub_invulnerable}
      else
        :ok
      end
    end

    w = start(root, clock, nil, voxel_edit_guard_fn: guard)
    assert {:ok, _} = World.apply_edits(w, [{{31, 4, 4}, 11}, {{32, 4, 4}, 11}])
    assert {:ok, id} = World.launch_meteor(w, spec(26))
    fly(w, clock, 50_000)
    assert_receive {:guard, edits}
    assert {{31, 4, 4}, 0} in edits and {{32, 4, 4}, 0} in edits
    assert {{30, 4, 4}, 0} in edits
    refute_received {:guard, _}
    assert [%{structures: %{^id => %{live: 2}}, entries: []}] = World.entries_after(w, 2)
    assert material(w, {31, 4, 4}) == 11
    assert material(w, {32, 4, 4}) == 11
  end

  test "闭球含一格细分预制件，整坑拒绝", %{w: w, clock: clock, tmp_dir: root} do
    dir = Path.join(root, "defs")
    File.mkdir_p!(dir)

    bytes =
      <<"VXPD", 1::32-little, 1::32-little, 0::signed-little-32, 0::signed-little-32, 0::signed-little-32,
        11::16-little, 0::32-little>>

    File.write!(Path.join(dir, "one.vxpd"), bytes)
    :ok = World.publish_prefabs(w, dir)
    {:ok, _} = World.place_prefab(w, :crypto.hash(:sha256, bytes), {256, 32, 32}, 0)
    {:ok, _} = World.apply_edit(w, :operator, {31, 4, 4}, 11)
    {:ok, id} = World.launch_meteor(w, spec(26))
    seq = World.seq(w)
    fly(w, clock, 50_000)
    assert [%{structures: %{^id => %{live: 2}}, entries: []}] = World.entries_after(w, seq)
    assert material(w, {31, 4, 4}) == 11
    assert is_map_key(:sys.get_state(w).refined, {32, 4, 4})
  end

  test "闭球内他人空地也阻止整笔写入", %{w: w, clock: clock} do
    assert {:ok, _} = World.apply_edit(w, :operator, {31, 4, 4}, 11)
    assert {:ok, _} = World.claim_units(w, %{cid: 101}, :character, [{1, 0}])
    assert {:ok, id} = World.launch_meteor(w, spec(26))
    seq = World.seq(w)
    fly(w, clock, 50_000)
    assert [%{structures: %{^id => %{live: 2}}, entries: []}] = World.entries_after(w, seq)
    assert material(w, {31, 4, 4}) == 11
    assert material(w, {32, 4, 4}) == 0
  end
end
