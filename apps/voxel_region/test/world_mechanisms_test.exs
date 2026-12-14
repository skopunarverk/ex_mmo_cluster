defmodule VoxelRegion.WorldMechanismsTest do
  use ExUnit.Case, async: false
  alias VoxelRegion.{World, Prefab, TestSupport}
  alias VoxelRegion.Magic.Catalog
  alias VoxelRegion.TestSupport.{Actor, Source, WorldClock}
  alias MmoContracts.Voxel.{MechanismSnapshot, Codec, Payload}
  @v7_catalog "7903d8e8dd88e03cb874ea419f4c0aadcec02090ae97f8cafa0de161932dc4b8"

  setup context do
    root =
      Path.join(
        System.tmp_dir!(),
        "world_mech_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    clock = start_supervised!({WorldClock, 0})

    props =
      hd(
        Path.wildcard("../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a*.json")
      )

    w =
      start_supervised!(
        {World,
         [
           source: Source,
           root: root,
           observer: self(),
           name: nil,
           clock: {WorldClock, clock},
           property_catalog_path: props,
           magic_catalog_path:
             if(context[:magic],
               do: Path.join(Path.dirname(Catalog.published_path()), @v7_catalog <> ".json")
             ),
           thermal_environment_path:
             if(context[:magic], do: "test/fixtures/combustion/environment-radiation.json"),
           production_materials: [11, 19]
         ]}
      )

    identity = %MmoContracts.Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

    actor = %{
      cid: 1001,
      gate: self(),
      identity: identity,
      refresh: &Actor.tool_context/2,
      eye: {1.0, 2.25, 2.0},
      tick_us: 16667
    }

    a = Map.put(actor, :player, start_supervised!({Actor, actor}))
    %{w: w, a: a, clock: clock, root: root}
  end

  defp bytes(name, light_face \\ 0, source \\ nil) do
    json = Jason.decode!(File.read!("bench/workshop_#{name}.json"))
    cells = for p <- json["parts"], [x, y, z, m] <- p["cells"], do: {{x, y, z}, m}

    parts =
      for p <- json["parts"] do
        keys = for [x, y, z, _] <- p["cells"], do: {:micro, {x, y, z}}
        %{id: p["id"], role: if(p["role"] == "fixed", do: :fixed, else: :dynamic), cells: keys}
      end

    mounts =
      for m <- json["mounts"] do
        j = m["energy_j"]

        program =
          case m["coupling"] do
            [q, b, r] -> {:coupling, [q_j_kg: q, b_per_s: b, radius_m: r, energy_j: j]}
            nil -> {:glow, m["glow_w"], j}
          end

        mount = %{
          id: m["id"],
          part: m["part"],
          cell: {:micro, List.to_tuple(m["cell"])},
          program: program,
          face: if(m["id"] == "light", do: light_face, else: 0),
          auto_trimmed: true
        }

        if m["id"] == "light" and source != nil,
          do: Map.merge(mount, %{program: {:glow, 100, 50_000}, source: source}),
          else: mount
      end

    Prefab.encode(%{children: [], cells: cells, mechanism: %{parts: parts, mounts: mounts}})
  end

  defp act(c, id, seq, action) do
    r =
      Map.merge(
        %{
          instance_id: id,
          part_index: if(id == {0, 0}, do: 0, else: 1),
          request_id: seq,
          logical_scene_id: 2,
          client_intent_seq: seq
        },
        action
      )

    {:ok, bytes} = Codec.encode({:voxel_mechanism_intent, r})
    {:ok, {:voxel_mechanism_intent, msg}} = Codec.decode(bytes)
    World.mechanism_intent(c.w, c.a, msg)
  end

  defp steps(c, n) do
    Enum.reduce(1..n, nil, fn _, _ ->
      WorldClock.advance(c.clock, 50)
      World.mechanism_snapshot(c.w)
    end)
  end

  @lamp %{
    digest: Base.decode16!(@v7_catalog, case: :lower),
    bytes:
      Base.decode16!("020101000700010002000096000000000000010010006401001b21f40000", case: :lower)
  }
  @timer %{
    @lamp
    | bytes:
        Base.decode16!(
          "020101000700010002000096000000000000010010006401001b21f40001000100230064ff0100400000fa00",
          case: :lower
        )
  }

  test "未配置生产魔法目录时拒绝发布玩家术式，原生机构不受影响", c do
    assert {:error, :magic_unavailable} =
             World.publish_prefab(c.w, c.a, bytes("streetlamp", 4, @lamp))

    assert World.published_prefabs(c.w) == []
  end

  @tag :magic
  test "v7 原灯和定时灯按源程序发布、读回、放置与逐热拍出光", c do
    assert World.magic_digest(c.w) == @lamp.digest

    assert {:error, :invalid_definition} =
             World.publish_prefab(c.w, c.a, bytes("streetlamp", 4, %{@lamp | digest: <<0::256>>}))

    assert World.published_prefabs(c.w) == []

    original = bytes("streetlamp", 4, @lamp)
    assert byte_size(original) == 802
    assert {:ok, original_id} = World.publish_prefab(c.w, c.a, original)

    assert Base.encode16(original_id, case: :lower) ==
             "5a4d20431530ce27d80357e389d22af238ca70fc11d7d8d67f5c0605c21b5d17"

    timed = bytes("streetlamp", 4, @timer)
    assert byte_size(timed) == 816
    assert {:ok, id} = World.publish_prefab(c.w, c.a, timed)

    assert Base.encode16(id, case: :lower) ==
             "f2b1bf7e50190937dfa0a742f08d82af327cf2552789a6f59aab71d1aa14ff0d"

    assert {:ok, ^timed} = World.prefab_definition(c.w, id)

    assert Map.new(Prefab.load_published(Path.join(c.root, "prefabs")), &{&1.id, &1.bytes}) ==
             %{original_id => original, id => timed}

    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 0, 2}, 11)
    assert {:ok, _} = World.material_supply(c.w, 1001, "lamp", %{11 => 4096 * 25, 19 => 4096 * 5})
    request = %{definition_id: id, anchor: {8, 8, 16}, orientation: 0, client_intent_seq: 1}
    assert {:ok, birth} = World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, request)
    key = {birth, 0}

    assert [%{instance_id: ^key, definition_id: ^id, parts: [%{energy_j: energy}]}] =
             World.mechanism_snapshot(c.w)

    assert energy == 50_000

    for power <- [100.0, 100.0, 250.0, 250.0] do
      assert [%{instance_id: ^key, parts: [%{light_w: ^power, seated: false}]}] = steps(c, 10)
    end

    assert {:ok, _} = act(c, key, 2, %{action: :set_power, mode: :isolate})
    assert [%{parts: [%{light_w: +0.0}]}] = steps(c, 10)
    assert {:ok, _} = act(c, key, 3, %{action: :set_power, mode: :restore})

    for power <- [100.0, 100.0, 250.0] do
      assert [%{instance_id: ^key, parts: [%{light_w: ^power}]}] = steps(c, 10)
    end
  end

  test "路灯灯头中心只接纳外露面，v6 发布目录与按 ID 读取保留原始字节", c do
    assert {:error, :invalid_definition} = World.publish_prefab(c.w, c.a, bytes("streetlamp", 2))
    assert World.published_prefabs(c.w) == []

    gold = bytes("streetlamp", 4)
    assert byte_size(gold) == 728
    assert {:ok, id} = World.publish_prefab(c.w, c.a, gold)

    assert Base.encode16(id, case: :lower) ==
             "cdf344fd89f809aae0c83d007324eb10cd3eafb2aeb84d4f6f1d5275232fdaa3"

    assert {:ok, ^gold} = World.prefab_definition(c.w, id)
    assert [%{id: ^id, bytes: ^gold}] = Prefab.load_published(Path.join(c.root, "prefabs"))
  end

  # 独立按小端字段生成的 Phase B 摘要。
  for {name, fixed, dynamic, digest} <- [
        {"chandelier", 1, 6, "4274dbcac92aeecb53970330c32112f9feafa3b3024ff3263627b10ceb30e269"},
        {"streetlamp", 25, 5, "bf54e7ca87880fc16a7eab9fbfe5f7f653583d4e2112566d18fa240695cb7117"}
      ] do
    test "发布、付费放置、连续复制与移除 #{name}", c do
      w = c.w
      assert {:ok, _} = World.apply_edit(w, :operator, {1, 0, 2}, 11)
      assert {:ok, id} = World.publish_prefab(w, c.a, bytes(unquote(name)))
      assert Base.encode16(id, case: :lower) == unquote(digest)

      assert {:ok, _} =
               World.material_supply(w, 1001, "mech", %{
                 11 => 4096 * unquote(fixed),
                 19 => 4096 * unquote(dynamic)
               })

      assert {:ok, _} = act(c, {0, 0}, 1, %{action: :subscribe})
      request = %{definition_id: id, anchor: {8, 8, 16}, orientation: 0, client_intent_seq: 2}
      assert {:ok, birth} = World.prefab_intent(w, c.a, :voxel_prefab_place_v1, request)
      key = {birth, 0}
      assert Enum.all?(World.material_balances(w, 1001), &(&1.balance == 0))
      payload = TestSupport.payload(w, 0, {0, 0, 0})

      assert Enum.sum_by(payload.refined, fn {_, slots} -> Enum.count(slots) end) ==
               unquote(fixed)

      assert Payload.value(payload, Payload.local({0, 0, 0}, {1, 0, 2})) |> elem(0) == 11
      assert [%{instance_id: ^key, definition_id: ^id, parts: [p]}] = steps(c, 10)
      assert p.light_w == 100 and not p.seated and p.clearance_m > 0

      assert_receive {:mmo_reliable, _, 2,
                      %MechanismSnapshot{instances: [%{instance_id: ^key}]} = snap}

      assert {:ok, b} = Codec.encode_m1(snap)
      assert {:ok, ^snap} = Codec.decode_m1(b)
      kick = %{action: :kick, dv: {0.12, 0, 0}, dw: {0, 0, 0.1}}
      assert {:ok, _} = act(c, key, 3, kick)
      assert {:ok, _} = act(c, key, 3, kick)
      assert [%{parts: [moved]}] = steps(c, 2)
      assert abs(hd(moved.pose) - hd(p.pose)) > 0.001
      assert {:ok, _} = act(c, key, 4, %{action: :set_load, kg: 0.4})
      assert {:ok, _} = act(c, key, 5, %{action: :set_power, mode: :cut})
      assert [%{power_enabled: false, parts: [%{extra_load_kg: 0.4}]}] = steps(c, 1)
      assert {:ok, _} = act(c, key, 6, %{action: :set_power, mode: :isolate})
      assert [%{parts: [off]}] = steps(c, 20)
      assert off.seated and off.light_w == 0 and off.energy_j == 0
      assert Enum.at(off.pose, 1) > 1.0

      assert abs(off.clearance_m) < 1.0e-8
      assert Enum.at(off.pose, 1) < unquote(if name == "chandelier", do: 1.25, else: 2.8)

      assert {:ok, _} = act(c, key, 7, %{action: :set_power, mode: :restore})
      assert [%{parts: [%{light_w: 100.0}]}] = steps(c, 10)

      assert {:ok, _} =
               World.prefab_intent(w, c.a, :voxel_prefab_remove_v1, %{
                 instance_id: key,
                 client_intent_seq: 8
               })

      assert World.mechanism_snapshot(w) == []
      assert TestSupport.payload(w, 0, {0, 0, 0}).refined == %{}

      assert Enum.sum_by(World.material_balances(w, 1001), & &1.balance) ==
               4096 * (unquote(fixed) + unquote(dynamic))

      assert {:error, :instance_not_found} = act(c, key, 9, kick)
    end
  end

  test "动态净空与动态材料均在提交前裁决，拒绝后无静态残留", c do
    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes("chandelier"))
    assert {:ok, _} = World.material_supply(c.w, 1001, "anchor", %{11 => 4096})
    # 锚点上移五微格，使顶锚与灯身分别落在两个宏格。
    request = %{definition_id: id, anchor: {8, 13, 16}, orientation: 0, client_intent_seq: 1}
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 2, 2}, 11)
    assert {:error, :occupied} = World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, request)
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 2, 2}, 0)

    assert {:error, :insufficient_material} =
             World.prefab_intent(c.w, c.a, :voxel_prefab_place_v1, %{
               request
               | client_intent_seq: 2
             })

    assert World.mechanism_snapshot(c.w) == []
    assert TestSupport.payload(c.w, 0, {0, 0, 0}).refined == %{}
  end

  test "旋转后以世界坐标施力，角色距离和冲量上限均生效", c do
    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes("chandelier"))
    assert {:ok, birth} = World.place_prefab(c.w, id, {8, 8, 16}, 1)
    assert [%{orientation: 1, parts: [%{pose: [x, _, z | _]}]}] = World.mechanism_snapshot(c.w)
    assert {x, z} == {0.6875, 2.3125}
    key = {birth, 0}
    kick = %{action: :kick, dv: {0.1, 0, 0}, dw: {0, 0, 0}}
    assert {:error, :out_of_range} = act(c, key, 1, %{kick | dv: {100, 0, 0}})
    assert {:ok, _} = act(c, key, 2, kick)
    assert [%{parts: [%{pose: [after_x | _]}]}] = steps(c, 1)
    assert after_x > x
    :ok = GenServer.call(c.a.player, {:eye, {100, 100, 100}})
    assert {:error, :out_of_reach} = act(c, key, 3, kick)
    assert {:ok, _} = World.remove_prefab(c.w, key)
    assert World.mechanism_snapshot(c.w) == []
  end

  test "真实支撑拆除后释放接触，抛落到下一层", c do
    assert {:ok, _} = World.apply_edits(c.w, [{{1, 0, 2}, 11}, {{1, 1, 2}, 11}])
    assert {:ok, id} = World.publish_prefab(c.w, c.a, bytes("chandelier"))
    assert {:ok, birth} = World.place_prefab(c.w, id, {8, 8, 16}, 0)
    assert {:ok, _} = act(c, {birth, 0}, 1, %{action: :set_power, mode: :isolate})
    assert [%{parts: [%{seated: true, pose: [_, high | _]}]}] = steps(c, 16)
    assert_in_delta high, 2 + 1 / 12, 1.0e-7
    assert {:ok, _} = World.apply_edit(c.w, :operator, {1, 1, 2}, 0)
    assert [%{parts: [%{seated: true, pose: [_, low | _]}]}] = steps(c, 16)
    assert_in_delta low, 1 + 1 / 12, 1.0e-7
  end
end
