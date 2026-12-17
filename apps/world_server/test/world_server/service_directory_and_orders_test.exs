defmodule WorldServer.ServiceDirectoryAndOrdersTest do
  @moduledoc "Hello 68 统一服务入口目录（物理锚点 + NPC 双载体距离裁决）、HubPolicy 多载体校验与 Genesis 清单单测。"
  use ExUnit.Case, async: true

  alias MmoContracts.Session.ServiceEndpointEntry
  alias WorldServer.Economy.HubPolicy
  alias WorldServer.Genesis.Manifest
  alias WorldServer.ServiceDirectory

  test "ServiceDirectory 合并同一 Scene 内的物理锚点与在线功能 NPC 并按双载体裁决距离" do
    physical_anchors = [
      %{
        id: "qinglan_counter",
        scene_id: 1,
        service_kind: :market,
        target_id: "qinglan_market",
        label: "青岚行情台",
        core: {80, 4136, 160},
        core_m: {10.0625, 517.0625, 20.0625},
        reach_m: 6.0
      },
      %{
        id: "adv_board",
        scene_id: 1,
        service_kind: :adventurer_guild,
        target_id: "冒险者公会",
        label: "冒险者委托板",
        core: {-128, 4136, 160},
        core_m: {-15.9375, 517.0625, 20.0625},
        reach_m: 5.5
      }
    ]

    legacy = %{hd(physical_anchors) | scene_id: nil}

    assert {:ok, []} =
             ServiceDirectory.list_for_scene(2, physical_anchors: [legacy], scene_ids: [1, 2])

    assert {:ok, []} =
             ServiceDirectory.list_for_scene(1, physical_anchors: [legacy], scene_ids: [1, 2])

    assert {:ok, [_]} =
             ServiceDirectory.list_for_scene(1, physical_anchors: [legacy], scene_ids: [1])

    npc_positions = [
      %{entity_id: 7001, name: "青岚市集官·周衡", position: {30.0, 517.0, 32.0}},
      %{entity_id: 7002, name: "冒险者委托官·林疏", position: {-18.0, 517.0, 22.0}},
      %{entity_id: 7003, name: "路人甲", position: {0.0, 517.0, 0.0}}
    ]

    bindings = [
      %{
        scene_id: 1,
        npc_cid: 7001,
        service_kind: :market,
        target_id: "qinglan_market",
        label: "青岚市集"
      },
      %{
        scene_id: 1,
        npc_cid: 7002,
        service_kind: :adventurer_guild,
        target_id: "冒险者公会",
        label: "委托板"
      }
    ]

    assert {:ok, entries} =
             ServiceDirectory.list_for_scene(1,
               physical_anchors: physical_anchors,
               npc_bindings: bindings,
               npc_positions: npc_positions
             )

    assert length(entries) == 4

    assert Enum.any?(
             entries,
             &match?(
               %ServiceEndpointEntry{
                 carrier_kind: 1,
                 service_kind: 1,
                 target_id: "qinglan_market",
                 core_x: 80
               },
               &1
             )
           )

    assert Enum.any?(
             entries,
             &match?(
               %ServiceEndpointEntry{
                 carrier_kind: 2,
                 service_kind: 1,
                 target_id: "qinglan_market",
                 carrier_entity_id: 7001
               },
               &1
             )
           )

    assert Enum.any?(
             entries,
             &match?(
               %ServiceEndpointEntry{carrier_kind: 1, service_kind: 2, target_id: "冒险者公会"},
               &1
             )
           )

    assert Enum.any?(
             entries,
             &match?(
               %ServiceEndpointEntry{
                 carrier_kind: 2,
                 service_kind: 2,
                 target_id: "冒险者公会",
                 carrier_entity_id: 7002
               },
               &1
             )
           )

    # 普通无绑定 NPC 不进入服务目录
    refute Enum.any?(entries, &(&1.carrier_entity_id == 7003))

    opts = [
      npc_bindings: bindings,
      physical_anchors: physical_anchors,
      npc_positions: npc_positions
    ]

    # 靠近物理柜台 -> 放行
    assert :ok ==
             ServiceDirectory.check_proximity(
               :market,
               "qinglan_market",
               1,
               {12.0, 517.0, 20.0},
               opts
             )

    # 远离物理柜台但靠近在线市集官周衡 -> 同样放行！
    assert :ok ==
             ServiceDirectory.check_proximity(
               :market,
               "qinglan_market",
               1,
               {32.0, 517.0, 32.0},
               opts
             )

    # 远离柜台也远离市集官 -> 显式拒绝
    assert {:error, :service_out_of_range} ==
             ServiceDirectory.check_proximity(
               :market,
               "qinglan_market",
               1,
               {100.0, 517.0, 100.0},
               opts
             )

    # HubPolicy 同步走双载体距离校验（即使远超 hub.position，只要靠近周衡也放行）
    hub = %{hub_id: "qinglan_market", scene_id: 1, position: {0.0, 517.0, 0.0}, radius_m: 6.0}

    assert :ok ==
             HubPolicy.check_proximity(hub, [
               {:scene_id, 1},
               {:position, {32.0, 517.0, 32.0}} | opts
             ])

    assert {:error, :hub_out_of_range} ==
             HubPolicy.check_proximity(hub, [
               {:scene_id, 1},
               {:position, {0.0, 517.0, 0.0}} | opts
             ])

    assert {:error, :service_unavailable} =
             HubPolicy.check_proximity(hub,
               scene_id: 1,
               position: hub.position,
               npc_positions: []
             )

    assert {:error, :position_unavailable} = HubPolicy.check_proximity(hub, scene_ref: self())

    assert {:error, :service_unavailable} =
             ServiceDirectory.list_for_scene(1, world_ref: :absent_world)

    assert {:error, :service_unavailable} =
             ServiceDirectory.check_proximity(:market, hub.hub_id, 1, hub.position,
               scene_ref: :absent_scene
             )

    assert {:ok, []} = ServiceDirectory.list_for_scene(2, physical_anchors: physical_anchors)

    # 若没有任何载体（旧单测无 World/Scene 替身），HubPolicy 安全回退至 hub.position
    assert :ok == HubPolicy.check_proximity(hub, scene_id: 1, position: {1.0, 517.0, 0.0})
  end

  test "Genesis Manifest 正确解析居民 services 与 world_features.service_anchors 并拒绝非法枚举" do
    raw = %{
      "schema_version" => 1,
      "world_pack" => "service_test_pack",
      "orgs" => [%{"kind" => "order", "name" => "冒险者公会"}],
      "residents" => [
        %{
          "name" => "青岚市集官·周衡",
          "scene_id" => 1,
          "spawn" => [16.0, 517.0, 32.0],
          "brain" => "mind_core",
          "params" => %{},
          "services" => [
            %{
              "service_kind" => "market",
              "target_id" => "qinglan_market",
              "label" => "青岚市集",
              "reach_m" => 6.0
            }
          ]
        }
      ],
      "world_features" => %{
        "service_anchors" => [
          %{
            "key" => "adv_board_01",
            "service_kind" => "adventurer_guild",
            "target_id" => "冒险者公会",
            "label" => "冒险者委托板",
            "core" => [-128, 4136, 160],
            "reach_m" => 5.5
          }
        ]
      }
    }

    assert {:ok, m} = Manifest.parse(raw)
    assert [%{services: [%{service_kind: :market, target_id: "qinglan_market"}]}] = m.residents

    assert [%{id: "adv_board_01", service_kind: :adventurer_guild, core: {-128, 4136, 160}}] =
             m.world_features.service_anchors

    bad =
      put_in(
        raw,
        ["world_features", "service_anchors", Access.at(0), "service_kind"],
        "unknown_kind"
      )

    assert {:error, _} = Manifest.parse(bad)
  end
end
