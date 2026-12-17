defmodule MmoContracts.SovereigntyWireCodecTest do
  @moduledoc "Hello 69 主权扩展帧（67..70：SovereigntyQuery / View / Action / Result）编解码与反例契约测试。"
  use ExUnit.Case, async: true

  alias MmoContracts.Session
  alias MmoContracts.Session.Codec

  @id %Session.Identity{session_epoch: 1, scene_id: 2, scene_epoch: 3}

  test "67..70 主权查询、权威视图、动作与回执完整往返编码解码" do
    q = %Session.SovereigntyQuery{
      identity: @id,
      request_id: 501,
      world_id: "qinglan",
      zone_x: -2,
      zone_z: 4,
      radius_units: 6
    }

    {:ok, <<255, 1::16, 1, 67, _::binary>> = q_bin} = Codec.encode(q)
    assert {:ok, ^q} = Codec.decode(q_bin)

    view = %Session.SovereigntyView{
      identity: @id,
      request_id: 501,
      world_id: "qinglan",
      actor_chain_text: "星海联邦 · 苍鹰团",
      can_declare_war: 1,
      current_utc_hour: 23,
      zones: [
        %Session.SovereigntyZoneEntry{
          zx: -1,
          zz: 2,
          zone_id: 40,
          security_tier: 5,
          sovereign_id: 10,
          tax_bps: 250,
          name: "暮光裂隙 40 区",
          sovereign_name: "星海联邦"
        }
      ],
      hubs: [
        %Session.SovereigntyHubEntry{
          hub_id: 101,
          zone_id: 40,
          zone_name: "暮光裂隙 40 区",
          alliance_id: 10,
          alliance_name: "星海联邦",
          state: 2,
          fuel_units: 6400,
          base_hourly_fuel: 100,
          effective_hourly_fuel: 150,
          alliance_hub_count: 3,
          vuln_start_utc: 22,
          vuln_end_utc: 2,
          anchor_x: 1280,
          anchor_z: -640,
          can_manage: 1,
          can_contest: 0,
          next_transition_text: "持续生效"
        }
      ],
      wars: [
        %Session.GuildWarEntry{
          war_id: 501,
          attacker_org_id: 12,
          defender_org_id: 19,
          attacker_name: "苍鹰团",
          defender_name: "铁砧矿业",
          state: 2,
          weekly_fee: 5000,
          locked_hostile: 1,
          can_renew: 1,
          phase_timer_text: "剩余 5 天"
        }
      ],
      frozen_plots: [
        %Session.FrozenPlotEntry{
          grace_id: 801,
          zone_name: "寒岭旧区",
          holder_label: "苍鹰团",
          bounds_text: "[1024..1088, -320..-256]",
          grace_remaining_hours: 114.5,
          can_evacuate: 1
        }
      ],
      vaults: [
        %Session.PlotVaultEntry{
          vault_id: 301,
          zone_name: "旧矿港",
          label: "地块包 1:1",
          block_count: 4820,
          payload_bytes: 18432,
          reason_text: "owner_evacuated"
        }
      ]
    }

    {:ok, <<255, 1::16, 1, 68, _::binary>> = v_bin} = Codec.encode(view)
    assert {:ok, ^view} = Codec.decode(v_bin)

    [zone] = view.zones

    for count <- [300, 1024, 1025] do
      expanded = %{view | zones: Enum.map(1..count, &%{zone | zx: &1})}
      {:ok, bytes} = Codec.encode(expanded)

      if count <= 1024 do
        assert {:ok, ^expanded} = Codec.decode(bytes)
      else
        assert {:error, :invalid_m1_message} = Codec.decode(bytes)
      end
    end

    act = %Session.SovereigntyAction{
      identity: @id,
      request_id: 502,
      world_id: "qinglan",
      action: 1,
      target_id: 101,
      amount: 2400,
      param_a: 0,
      param_b: 0,
      text_param: ""
    }

    {:ok, <<255, 1::16, 1, 69, _::binary>> = a_bin} = Codec.encode(act)
    assert {:ok, ^act} = Codec.decode(a_bin)

    res = %Session.SovereigntyResult{
      identity: @id,
      request_id: 502,
      ok: 1,
      action: 1,
      reason: "ok",
      target_id: 101,
      balance: 15000
    }

    {:ok, <<255, 1::16, 1, 70, _::binary>> = r_bin} = Codec.encode(res)
    assert {:ok, ^res} = Codec.decode(r_bin)

    for action <- 6..9,
        frame <- [%{act | action: action, param_a: -2, text_param: "-7"}, %{res | action: action}] do
      assert {:ok, bytes} = Codec.encode(frame)
      assert {:ok, ^frame} = Codec.decode(bytes)
    end

    {:ok, bytes} = Codec.encode(%{res | action: 10})
    assert {:error, :invalid_m1_message} = Codec.decode(bytes)
  end

  test "非法主权动作码、超界小时与矛盾回执在解码信任边界被拒绝" do
    bad_act = %Session.SovereigntyAction{
      identity: @id,
      request_id: 1,
      world_id: "qinglan",
      action: 10,
      target_id: 1,
      amount: 0,
      param_a: 0,
      param_b: 0,
      text_param: ""
    }

    {:ok, bad_act_bin} = Codec.encode(bad_act)
    assert {:error, :invalid_m1_message} = Codec.decode(bad_act_bin)

    bad_res = %Session.SovereigntyResult{
      identity: @id,
      request_id: 2,
      ok: 1,
      action: 1,
      reason: "not_ok",
      target_id: 1,
      balance: 0
    }

    {:ok, bad_res_bin} = Codec.encode(bad_res)
    assert {:error, :invalid_m1_message} = Codec.decode(bad_res_bin)

    bad_view = %Session.SovereigntyView{
      identity: @id,
      request_id: 3,
      world_id: "qinglan",
      actor_chain_text: "",
      can_declare_war: 0,
      current_utc_hour: 25,
      zones: [],
      hubs: [],
      wars: [],
      frozen_plots: [],
      vaults: []
    }

    {:ok, bad_view_bin} = Codec.encode(bad_view)
    assert {:error, :invalid_m1_message} = Codec.decode(bad_view_bin)
  end
end
