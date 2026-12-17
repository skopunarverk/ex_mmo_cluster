defmodule WorldGenesis.PreflightTest do
  @moduledoc """
  只测试（Layer 2.1 纯算法与反例测试，无 DB）：
  验证 `WorldGenesis.Manifest` 解析、`WorldGenesis.Preflight` 跨正交域交叉校验与
  `WorldGenesis.Release.preflight!/2` 离线运维 CLI 门禁：
  1. 仓库内置公测创世包 `deploy/genesis/qinglan/genesis.json` 通过完整 Preflight（含 30 项白名单）；
  2. 精准拦截未知组织、未知材质、缺失白名单材质、同枢纽买卖价倒挂、跨枢纽 NPC 套利、超界枢纽、未知执事、
     服务入口非法配置与重复键。
  """
  use ExUnit.Case, async: true

  @moduletag :t0

  alias WorldGenesis.{Manifest, Preflight, Release}

  @qinglan_genesis_path Path.expand("../../../../deploy/genesis/qinglan/genesis.json", __DIR__)
  @launch_production_materials [
    5,
    6,
    7,
    8,
    9,
    10,
    11,
    12,
    15,
    16,
    17,
    18,
    19,
    23,
    24,
    25,
    40,
    41,
    44,
    46,
    47,
    48,
    49,
    55,
    59,
    61,
    78,
    89,
    90,
    91
  ]

  test "Release CLI 离线预检：返回结构化摘要且对缺失文件显式抛错" do
    summary =
      Release.preflight!(@qinglan_genesis_path,
        production_materials: @launch_production_materials
      )

    assert summary.world_pack == "qinglan_launch_v1"
    assert summary.orgs == 5
    assert summary.sovereignty_zones == 4
    assert summary.sovereignty_cells == 448
    assert summary.hubs == 2
    assert summary.seed_orders == 76
    assert summary.seed_contracts == 5

    assert {:error, {:genesis_file_not_found, _}} =
             Release.preflight("/nonexistent/world_genesis.json")

    assert_raise RuntimeError, ~r/world_genesis_preflight_failed/, fn ->
      Release.preflight!("/nonexistent/world_genesis.json")
    end
  end

  test "多场景服务锚点必须声明所属场景并与市场一致" do
    {:ok, m} = Manifest.load_file(@qinglan_genesis_path)

    a = %{
      key: "a",
      id: "a",
      scene_id: nil,
      service_kind: :market,
      target_id: "qinglan_market",
      label: "市集",
      core: {0, 0, 0},
      reach_m: 6.0
    }

    m = put_in(m.world_features.service_anchors, [a])
    assert {:error, issues} = Preflight.validate(m)
    assert Enum.any?(issues, &(&1.code == :missing_service_scene))

    assert {:error, issues} =
             Preflight.validate(put_in(m.world_features.service_anchors, [%{a | scene_id: 2}]))

    assert Enum.any?(issues, &(&1.code == :unknown_service_hub))
    guild = %{a | service_kind: :adventurer_guild, target_id: "冒险者公会"}

    single = %{
      m
      | hubs: [hd(m.hubs)],
        residents: [],
        world_features: %{m.world_features | service_anchors: [guild]}
    }

    assert :ok = Preflight.validate(single)

    assert {:error, issues} =
             Preflight.validate(single,
               scene_bounds: %{
                 1 => {{-1000, 0, -1000}, {1000, 1000, 1000}},
                 2 => {{0, 0, 0}, {1, 1, 1}}
               }
             )

    assert Enum.any?(issues, &(&1.code == :missing_service_scene))
  end

  test "服务预检拒绝未知市场、错误行会、重复端点与超量目录" do
    {:ok, m} = Manifest.load_file(@qinglan_genesis_path)

    a = %{
      id: "board",
      key: "board",
      scene_id: 1,
      service_kind: :adventurer_guild,
      target_id: "青岚商会",
      label: "委托",
      core: {0, 0, 0},
      reach_m: 5.0
    }

    r = hd(m.residents)
    service = %{service_kind: :market, target_id: "missing", label: "市场", reach_m: 5.0}

    bad = %{
      m
      | residents: [%{r | services: List.duplicate(service, 65)}],
        world_features: %{m.world_features | service_anchors: [a]}
    }

    assert {:error, issues} = Preflight.validate(bad)

    for code <- [
          :unknown_service_hub,
          :invalid_service_order,
          :duplicate_endpoint,
          :too_many_endpoints
        ],
        do: assert(Enum.any?(issues, &(&1.code == code)))
  end

  test "内置公测创世包 qinglan/genesis.json 通过全部 Preflight 校验（含行会/主权区/居民/白名单与防套利）" do
    assert {:ok, manifest} = Manifest.load_file(@qinglan_genesis_path)
    assert manifest.world_pack == "qinglan_launch_v1"
    assert length(manifest.orgs) == 5
    assert Enum.any?(manifest.orgs, &(&1.name == "冒险者公会" and &1.kind == :order))
    assert length(manifest.sovereignty_zones) == 4
    assert length(manifest.residents) == 5
    assert length(manifest.parties) == 1
    assert length(manifest.hubs) == 2
    assert length(manifest.world_features.protection_regions) == 2

    assert :ok ==
             Preflight.validate(manifest,
               production_materials: @launch_production_materials,
               scene_bounds: %{
                 1 => {{-8192, -512, -8192}, {8192, 4096, 8192}},
                 2 => {{-8192, -512, -8192}, {8192, 4096, 8192}}
               }
             )
  end

  test "拦截主权分区/公共行会/居民/飞地保护区的类型与引用错配" do
    raw = %{
      "schema_version" => 1,
      "world_pack" => "bad_sov_pack",
      "orgs" => [
        %{"kind" => "nation", "name" => "青岚国"},
        %{"kind" => "guild", "name" => "青岚商会", "nation_name" => "青岚国"},
        %{"kind" => "order", "name" => "冒险者公会"}
      ],
      "sovereignty_zones" => [
        %{
          "world_id" => "qinglan",
          "zone_id" => 1,
          "name" => "非法公会主权区",
          "sovereign_name" => "青岚商会",
          "security_tier" => "city",
          "rects" => [[-32, -32, 31, 31]]
        },
        %{
          "world_id" => "qinglan",
          "zone_id" => 1,
          "name" => "重复分区号",
          "sovereign_name" => "青岚国",
          "security_tier" => "high_sec",
          "rects" => [[32, 32, 63, 63]]
        }
      ],
      "residents" => [
        %{
          "name" => "重名匠人",
          "scene_id" => 1,
          "spawn" => [0.0, 10.0, 0.0],
          "org_name" => "冒险者公会",
          "order_names" => ["青岚商会"]
        },
        %{
          "name" => "重名匠人",
          "scene_id" => 1,
          "spawn" => [1.0, 10.0, 0.0]
        }
      ],
      "world_features" => %{
        "protection_regions" => [
          %{"holder" => "order", "org_name" => "青岚商会", "min_xz" => [0, 0], "max_xz" => [8, 8]},
          %{
            "holder" => "guild",
            "org_name" => "冒险者公会",
            "min_xz" => [16, 16],
            "max_xz" => [24, 24]
          }
        ]
      }
    }

    assert {:ok, manifest} = Manifest.parse(raw)
    assert {:error, issues} = Preflight.validate(manifest)
    codes = MapSet.new(issues, & &1.code)
    assert MapSet.member?(codes, :invalid_sovereign_org_kind)
    assert MapSet.member?(codes, :duplicate_sovereignty_zone)
    assert MapSet.member?(codes, :duplicate_resident_name)
    assert MapSet.member?(codes, :invalid_resident_org_kind)
    assert MapSet.member?(codes, :invalid_order_org_kind)
    assert MapSet.member?(codes, :invalid_protection_holder_kind)
  end

  test "拦截市场挂单材质漏配 VOXIM_PRODUCTION_MATERIALS 白名单" do
    assert {:ok, manifest} = Manifest.load_file(@qinglan_genesis_path)

    # 故意复现旧 .env.example 漏配 15(煤矿) 与 24(铜) 的生产事故
    {:error, issues} =
      Preflight.validate(manifest, production_materials: [19, 11, 6, 16, 89, 90])

    codes = MapSet.new(issues, & &1.code)
    assert MapSet.member?(codes, :material_not_in_production_whitelist)
  end

  test "拦截未知组织、未知材质、同枢纽价格倒挂、超界坐标与未知执事" do
    raw = %{
      "schema_version" => 1,
      "world_pack" => "broken_pack",
      "orgs" => [
        %{"kind" => "guild", "name" => "孤儿公会", "nation_name" => "不存在的国家"}
      ],
      "standings" => [
        %{"from" => "孤儿公会", "to" => "孤儿公会", "relation" => "friendly"}
      ],
      "stewards" => [
        %{"key" => "s1", "name" => "执事甲", "org_name" => "未声明商会"}
      ],
      "hubs" => [
        %{
          "hub_id" => "bad_hub",
          "name" => "错误集市",
          "scene_id" => 1,
          "org_name" => "不存在的商会",
          "position" => [99_999.0, 10.0, 0.0],
          "radius_m" => 6.0,
          "seed_orders" => [
            %{
              "seed_key" => "dup",
              "side" => "buy",
              "asset_id" => 16,
              "unit_pack" => 4096,
              "unit_price" => 50,
              "target_qty" => 10
            },
            %{
              "seed_key" => "dup",
              "side" => "sell",
              "asset_id" => 16,
              "unit_pack" => 4096,
              "unit_price" => 45,
              "target_qty" => 10
            },
            %{
              "seed_key" => "bad_mat",
              "side" => "buy",
              "asset_id" => 999,
              "unit_pack" => 4096,
              "unit_price" => 10,
              "target_qty" => 10
            }
          ],
          "seed_contracts" => [
            %{
              "seed_key" => "c1",
              "steward_key" => "missing_steward",
              "offer_currency" => 100,
              "ask_assets" => [%{"kind" => 1, "id" => 16, "amount" => 4096}]
            }
          ]
        }
      ]
    }

    assert {:ok, manifest} = Manifest.parse(raw)

    assert {:error, issues} =
             Preflight.validate(manifest,
               scene_bounds: %{1 => {{-1000, -100, -1000}, {1000, 1000, 1000}}}
             )

    codes = MapSet.new(issues, & &1.code)
    assert MapSet.member?(codes, :unknown_org_reference)
    assert MapSet.member?(codes, :self_standing)
    assert MapSet.member?(codes, :hub_out_of_scene_bounds)
    assert MapSet.member?(codes, :duplicate_seed_key)
    assert MapSet.member?(codes, :crossed_seed_spread)
    assert MapSet.member?(codes, :unknown_material_id)
    assert MapSet.member?(codes, :unknown_steward_key)
  end

  test "拦截跨枢纽 NPC 无风险套利漏洞（B 枢纽收购价 >= A 枢纽出售价）" do
    raw = %{
      "schema_version" => 1,
      "world_pack" => "arb_pack",
      "orgs" => [%{"kind" => "nation", "name" => "青岚国"}],
      "hubs" => [
        %{
          "hub_id" => "hub_a",
          "name" => "甲市集",
          "scene_id" => 1,
          "org_name" => "青岚国",
          "position" => [0.0, 10.0, 0.0],
          "seed_orders" => [
            %{
              "seed_key" => "a_buy",
              "side" => "buy",
              "asset_id" => 16,
              "unit_pack" => 4096,
              "unit_price" => 20,
              "target_qty" => 50
            },
            %{
              "seed_key" => "a_sell",
              "side" => "sell",
              "asset_id" => 16,
              "unit_pack" => 4096,
              "unit_price" => 40,
              "target_qty" => 50
            }
          ]
        },
        %{
          "hub_id" => "hub_b",
          "name" => "乙市集",
          "scene_id" => 2,
          "org_name" => "青岚国",
          "position" => [0.0, 10.0, 0.0],
          "seed_orders" => [
            %{
              "seed_key" => "b_buy",
              "side" => "buy",
              "asset_id" => 16,
              "unit_pack" => 4096,
              "unit_price" => 42,
              "target_qty" => 50
            },
            %{
              "seed_key" => "b_sell",
              "side" => "sell",
              "asset_id" => 16,
              "unit_pack" => 4096,
              "unit_price" => 60,
              "target_qty" => 50
            }
          ]
        }
      ]
    }

    assert {:ok, manifest} = Manifest.parse(raw)
    assert {:error, issues} = Preflight.validate(manifest)
    assert Enum.any?(issues, &(&1.code == :cross_hub_seed_arbitrage))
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
