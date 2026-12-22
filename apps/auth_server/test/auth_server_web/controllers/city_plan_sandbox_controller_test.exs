defmodule AuthServerWeb.CityPlanSandboxControllerTest do
  @moduledoc """
  城市规划沙盒 HTTP 控制器测试：验证 open / show / apply / refresh / delete 全链路，
  并实证既有 `POST /ingame/voxel/regions?world_id=<sandbox_world_id>` 可直接读取沙盒真实体素载荷。
  """
  use AuthServerWeb.ConnCase, async: false

  alias MmoContracts.Voxel.Codec, as: RegionCodec
  alias MmoContracts.Voxel.Payload

  @content_version 0x4E38_8419_7A1E_B247

  defmodule EmptySource do
    @moduledoc false
    @cv 0x4E38_8419_7A1E_B247
    def open(opts), do: {:ok, %{root: Keyword.fetch!(opts, :root)}}
    def content_version(_), do: @cv
    def world_dir(s), do: s.root
    def generated(_), do: 0
    def ensure(_s, _level, _region), do: :ok

    def read(_s, level, region) do
      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, @cv)
      {:ok, h} = RegionCodec.decode_payload_header(bytes)
      {:ok, bytes, h}
    end
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:auth_server)

    prev_auto = Application.get_env(:auth_server, :dev_auto_login, false)
    prev_routes = Application.fetch_env(:world_server, :movement_routes)
    prev_scene = Application.fetch_env(:auth_server, :voxel_scene_id)
    prev_sb_opts = Application.fetch_env(:voxel_region, :sandbox_world_opts)

    root =
      Path.join(System.tmp_dir!(), "voxim_http_sb_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)

    catalog_path =
      Path.expand(
        "../../../../../../Voxim/Content/Voxel/Properties/Playable/Published/7175e287796154282593c925ee8b787c5d0ddce50ceba41925973d3612543d20.json",
        __DIR__
      )

    env_path = Path.join(root, "environment.json")

    File.write!(
      env_path,
      Jason.encode!(%{
        ambient_kelvin: 293.15,
        environment_w_per_m2_k: 0.0,
        tolerance_kelvin: 0.00001,
        emissivity: 0.0,
        view_range_cells: 8,
        circuit_min_power_w: 1.0
      })
    )

    shared_opts = [
      source: EmptySource,
      log: VoxelRegion.OverlayLog.File,
      property_catalog_path: catalog_path,
      thermal_environment_path: env_path,
      gm_tools: true
    ]

    live_name = :"voxim_http_sb_live_#{System.unique_integer([:positive])}"

    start_supervised!({VoxelRegion.World, shared_opts ++ [root: root, name: live_name]})

    # 在活世界写入一块 0..15 草地
    edits = for x <- 0..15, z <- 0..15, y <- 0..5, do: {{x, y, z}, if(y == 5, do: 1, else: 11)}
    {:ok, _} = VoxelRegion.World.apply_edits(live_name, edits)

    Application.put_env(:auth_server, :dev_auto_login, true)
    Application.put_env(:auth_server, :voxel_scene_id, 17)

    Application.put_env(:world_server, :movement_routes, %{
      17 => %{
        scene_ref: {:voxim_http_sb_scene, node()},
        world_ref: {live_name, node()},
        scene_epoch: 1
      }
    })

    Application.put_env(:voxel_region, :sandbox_world_opts, shared_opts)

    on_exit(fn ->
      Application.put_env(:auth_server, :dev_auto_login, prev_auto)

      for {app, key, val} <- [
            {:world_server, :movement_routes, prev_routes},
            {:auth_server, :voxel_scene_id, prev_scene},
            {:voxel_region, :sandbox_world_opts, prev_sb_opts}
          ] do
        case val do
          {:ok, old} -> Application.put_env(app, key, old)
          :error -> Application.delete_env(app, key)
        end
      end

      File.rm_rf!(root)
    end)

    %{live_name: live_name}
  end

  defp region_request(items, content_version) do
    body =
      Enum.map(items, fn {level, {x, y, z}, have_seq, have_hash} ->
        <<level::8, x::32-little-signed, y::32-little-signed, z::32-little-signed,
          have_seq::64-little, have_hash::64-little>>
      end)

    IO.iodata_to_binary([
      <<"VXRQ", 1::32-little, content_version::64-little, length(items)::32-little>> | body
    ])
  end

  defp plan_payload(target_y) do
    %{
      "schema_version" => 1,
      "plan_id" => "http_sb_demo",
      "display_name" => "HTTP 沙盒验收",
      "geo_anchor" => %{
        "sekai_world_fingerprint_hex" => nil,
        "sekai_settlement_id" => nil,
        "sekai_generator_version" => nil,
        "source_window_m" => [16.0, 16.0],
        "target_world_key" => "test_live",
        "target_frame" => "world",
        "voxim_content_version_hex" => "4e3884197a1eb247",
        "origin_macro" => [8, 6, 8],
        "basis_2x2" => [[1, 0], [0, 1]],
        "elevation_datum" => "world_surface",
        "elevation_offset_m" => 0
      },
      "bounds_macro_xyz" => [[0, 0, 0], [16, 16, 16]],
      "phases" => [%{"id" => "p1", "label" => "一期", "order" => 1}],
      "earthworks" => [
        %{
          "id" => "ew_pad",
          "kind" => "terrace_pad",
          "phase_id" => "p1",
          "polygon_xz" => [[2.0, 2.0], [10.0, 2.0], [10.0, 10.0], [2.0, 10.0]],
          "target_y" => target_y,
          "surface_material" => 14,
          "fill_material" => 10,
          "edge_mode" => "retaining_wall"
        }
      ],
      "networks" => %{"nodes" => [], "road_edges" => [], "linear_chains" => []},
      "districts" => [],
      "lots" => [],
      "massings" => [],
      "placements" => []
    }
  end

  test "HTTP 沙盒 open -> regions?world_id 拉取 -> apply 增量 -> refresh 外部同步 -> delete", %{
    conn: conn,
    live_name: live_name
  } do
    # 1. 打开沙盒
    open_conn = post(conn, "/ingame/city_plan/sandbox/open", %{"plan" => plan_payload(7)})
    opened = json_response(open_conn, 200)
    sandbox_id = opened["sandbox_id"]
    world_id = opened["world_id"]
    assert is_binary(sandbox_id) and String.starts_with?(world_id, "cityplan_sb_")

    # 2. 通过既有 /ingame/voxel/regions?world_id=<world_id> 直接拉取沙盒 L0 载荷（零新协议）
    req_body = region_request([{0, {0, 0, 0}, 0, 0}], @content_version)

    reg_conn =
      conn
      |> put_req_header("content-type", "application/octet-stream")
      |> post("/ingame/voxel/regions?world_id=#{world_id}", req_body)

    assert reg_conn.status == 200

    assert {:ok, @content_version, [{:payload, 0, {0, 0, 0}, _bin}]} =
             RegionCodec.decode_reply(reg_conn.resp_body)

    # 3. 增量抬升台地至 y=8（必须携带 session_nonce 与 expected_revision）
    nonce = opened["session_nonce"]
    assert is_binary(nonce) and byte_size(nonce) > 0

    # 仅缺 expected_revision（携带合法 nonce）必须返回 422
    missing_rev_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/apply", %{
        "plan" => plan_payload(8),
        "expected_session_nonce" => nonce
      })

    assert missing_rev_conn.status == 422

    # 仅缺 expected_session_nonce 也必须返回 422；publish 缺参同理（R6 P0-4）
    missing_nonce_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/apply", %{
        "plan" => plan_payload(8),
        "expected_revision" => opened["revision"]
      })

    assert missing_nonce_conn.status == 422

    missing_pub_nonce_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/publish", %{
        "key" => "http-missing-nonce",
        "expected_revision" => opened["revision"]
      })

    assert missing_pub_nonce_conn.status == 422

    apply_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/apply", %{
        "plan" => plan_payload(8),
        "expected_revision" => opened["revision"],
        "expected_session_nonce" => nonce
      })

    applied = json_response(apply_conn, 200)
    assert applied["diff_edits_count"] > 0
    assert [0, 0, 0, 0] in applied["dirty_regions"]

    # 3b. 纯只读真实地块校验（validate 不推进 revision，也不修改沙盒 World）
    val_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/validate", %{"plan" => plan_payload(9)})

    validated = json_response(val_conn, 200)
    assert validated["ok"] == true
    assert validated["revision"] == applied["revision"]
    assert validated["edits_count"] > 0

    # 3c. 静置模拟增量 changes 与局部探针 probe_box
    chg0 =
      json_response(
        get(
          conn,
          "/ingame/city_plan/sandbox/#{sandbox_id}/changes?since_seq=#{applied["sandbox_seq"]}&probe_box=2,5,2,10,10,10"
        ),
        200
      )

    assert chg0["dirty_regions"] == []
    assert chg0["reset_required"] == false
    assert is_map(chg0["telemetry"])
    assert chg0["telemetry"]["observed_at_seq"] == applied["sandbox_seq"]

    # 直接在沙盒 World 产生一次涌现写入（2 格 23=glowstone 荧光石, 1 格 51=gilded_stone 非荧光石）后，无需改动规划即可由 changes 拉回脏区
    sb_pid = VoxelRegion.WorldRegistry.whereis(world_id)
    assert is_pid(sb_pid)

    {:ok, _} =
      VoxelRegion.World.apply_edits(sb_pid, [
        {{12, 6, 12}, 23},
        {{12, 7, 12}, 23},
        {{13, 6, 12}, 51}
      ])

    chg1 =
      json_response(
        get(
          conn,
          "/ingame/city_plan/sandbox/#{sandbox_id}/changes?since_seq=#{applied["sandbox_seq"]}&probe_box=11,5,11,14,8,14"
        ),
        200
      )

    assert chg1["sandbox_seq"] > applied["sandbox_seq"]
    assert [0, 0, 0, 0] in chg1["dirty_regions"]
    assert chg1["telemetry"]["luminous_material_cells"] == 2

    # 3d. 过时 session_nonce 提交必须返回 HTTP 409 sandbox_session_mismatch
    bad_nonce_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/publish", %{
        "key" => "http-bad-nonce-key",
        "expected_revision" => applied["revision"],
        "expected_session_nonce" => "deadbeef00000000"
      })

    assert json_response(bad_nonce_conn, 409)["error"] == "sandbox_session_mismatch"

    # 4. 外部无变更刷新 -> changed=false；外部活世界改格后刷新 -> changed=true
    r1 = json_response(post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/refresh"), 200)
    assert r1["changed"] == false

    {:ok, _} = VoxelRegion.World.apply_edits(live_name, [{{13, 6, 13}, 14}])

    # 4b. 未刷新直接发布必须返回 HTTP 409 stale_live_parcel（原子基线 CAS）
    stale_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/publish", %{
        "key" => "http-pub-v1",
        "expected_revision" => applied["revision"],
        "expected_session_nonce" => nonce
      })

    stale_body = json_response(stale_conn, 409)
    assert stale_body["error"] == "stale_live_parcel"
    assert is_integer(stale_body["current_seq"])

    r2 = json_response(post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/refresh"), 200)
    assert r2["changed"] == true

    # 4c. 预期修订号不匹配时返回 HTTP 409 sandbox_revision_mismatch
    mismatch_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/publish", %{
        "key" => "http-pub-v1",
        "expected_revision" => 999,
        "expected_session_nonce" => nonce
      })

    assert json_response(mismatch_conn, 409)["error"] == "sandbox_revision_mismatch"

    # 4d. 刷新后携带正确 expected_revision + session_nonce 发布 -> HTTP 200 成功
    pub_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/publish", %{
        "key" => "http-pub-v1",
        "expected_revision" => r2["revision"],
        "expected_session_nonce" => nonce
      })

    pub_body = json_response(pub_conn, 200)
    assert pub_body["key"] == "http-pub-v1"
    assert pub_body["live_seq"] > 0
    assert pub_body["vxpl_bytes"] > 0

    # 4e. 非法河渠水位（water_y < bed_y）返回标准 HTTP 422（不抛 WithClauseError）
    bad_canal_plan =
      Map.put(plan_payload(8), "earthworks", [
        %{
          "id" => "ew_bad_canal",
          "kind" => "channel_basin",
          "phase_id" => "p1",
          "points_xz" => [[2.0, 6.0], [10.0, 6.0]],
          "width_m" => 3.0,
          "bed_y" => 6,
          "water_y" => 4,
          "bank_material" => 10
        }
      ])

    bad_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/apply", %{
        "plan" => bad_canal_plan,
        "expected_revision" => r2["revision"],
        "expected_session_nonce" => nonce
      })

    assert bad_conn.status == 422

    # 4f. R6 §4.3 + P1-6 HTTP 闭环：外部在台地上方放障碍 H=(5,10,5) -> 连续刷新两次 409（第 2 次为 full refresh），
    # 只读 validate 409 不得拼接历史 refresh 诊断，且携原 revision 提交避障修正稿仍能 200 成功
    {:ok, _} = VoxelRegion.World.apply_edits(live_name, [{{5, 10, 5}, 10}])

    c409_1 = json_response(post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/refresh"), 409)
    assert c409_1["error"] == "external_conflict"
    c409_2 = json_response(post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/refresh"), 409)
    assert c409_2["error"] == "external_conflict"

    val_conflict =
      json_response(
        post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/validate", %{
          "plan" => plan_payload(8)
        }),
        409
      )

    assert val_conflict["error"] == "placement_conflict"
    refute Map.has_key?(val_conflict, "merged_ext_cells")
    refute Map.has_key?(val_conflict, "conflicts")

    fixed_plan = Map.put(plan_payload(8), "earthworks", [])

    fix_conn =
      post(conn, "/ingame/city_plan/sandbox/#{sandbox_id}/apply", %{
        "plan" => fixed_plan,
        "expected_revision" => r2["revision"],
        "expected_session_nonce" => nonce
      })

    fix_body = json_response(fix_conn, 200)
    assert fix_body["revision"] == r2["revision"] + 1

    # 5. 关闭沙盒并确认 404
    del = json_response(delete(conn, "/ingame/city_plan/sandbox/#{sandbox_id}"), 200)
    assert del["ok"] == true

    not_found = get(conn, "/ingame/city_plan/sandbox/#{sandbox_id}")
    assert not_found.status == 404
  end
end
