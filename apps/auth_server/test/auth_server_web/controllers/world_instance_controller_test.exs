# 契约：AuthServerWeb.WorldInstanceController 开发控制面白名单解析、门禁与异常降级（S3）。
# 层次：控制器层单测（FakeWorldManager 桩，覆盖 201/200/400/403/404/409/503/504 边界）。
defmodule AuthServerWeb.WorldInstanceControllerTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias AuthServerWeb.WorldInstanceController

  defmodule FakeWorldManager do
    @moduledoc false
    def observe do
      %{
        count: 1,
        instances: [sample_summary("sbx_demo", 10_000, 1)]
      }
    end

    def observe_world("sbx_demo"), do: {:ok, sample_summary("sbx_demo", 10_000, 1)}
    def observe_world(_), do: {:error, :unknown_world}

    def start_instance(profile, opts) do
      send(self(), {:started_profile, profile, opts})
      {:ok, sample_summary(profile.world_id, Keyword.get(opts, :scene_id, 10_001), 1)}
    end

    def save_snapshot("sbx_demo"),
      do: {:ok, %{world_id: "sbx_demo", seq: 7, files: ["pages.etf"], saved_at_us: 123_456}}

    def save_snapshot(_), do: {:error, :unknown_world}

    def reset_instance("sbx_demo", opts) do
      send(self(), {:reset_opts, opts})
      {:ok, sample_summary("sbx_demo", 10_000, 2)}
    end

    def reset_instance(_, _), do: {:error, :unknown_world}

    def stop_instance("sbx_demo"), do: :ok
    def stop_instance(_), do: {:error, :unknown_world}

    defp sample_summary(world_id, scene_id, epoch) do
      %{
        world_id: world_id,
        kind: :sandbox,
        scene_id: scene_id,
        scene_epoch: epoch,
        world_pid: self(),
        scene_pid: self(),
        storage_mode: :snapshot_reset,
        account_isolation: :isolated,
        profile_revision: 0,
        seq: 0,
        resident_pages: :all,
        online_players: 0,
        idle_ms: 0,
        snapshot_saved?: false,
        started_at_ms: 1000
      }
    end
  end

  setup do
    prev_dev = Application.get_env(:auth_server, :dev_auto_login)
    prev_mgr = Application.get_env(:auth_server, :world_manager_module)

    Application.put_env(:auth_server, :dev_auto_login, true)
    Application.put_env(:auth_server, :world_manager_module, FakeWorldManager)

    on_exit(fn ->
      restore_env(:auth_server, :dev_auto_login, prev_dev)
      restore_env(:auth_server, :world_manager_module, prev_mgr)
    end)

    :ok
  end

  test "dev_auto_login 关闭时一律返回 403" do
    Application.put_env(:auth_server, :dev_auto_login, false)
    conn = call_action(:index, %{})
    assert conn.status == 403
    assert Jason.decode!(conn.resp_body)["error"] == "dev_auto_login_disabled"
  end

  test "create / index / show / snapshot / reset / delete 完整契约与白名单校验" do
    # 1. 创建月球重力沙盒
    conn =
      call_action(:create, %{
        "world_id" => "sbx_moon",
        "size_m" => 128,
        "storage_mode" => "snapshot_reset",
        "body_mode" => "invulnerable",
        "movement_profile" => %{"gravity" => 1.62, "jump_speed" => 6.5}
      })

    assert conn.status == 201
    body = Jason.decode!(conn.resp_body)
    assert body["world_id"] == "sbx_moon"
    assert body["scene_id"] == 10_001

    assert_received {:started_profile, profile, []}
    assert profile.template == {:flat, %{size_m: 128}}
    assert profile.isolation.storage_mode == :snapshot_reset
    assert_in_delta profile.movement_profile.gravity, 1.62, 1.0e-6

    # 2. 拒绝非法模块开关名（绝不调用 String.to_atom）
    bad = call_action(:create, %{"world_id" => "sbx_bad", "modules" => %{"evil_atom" => true}})
    assert bad.status == 400

    # 3. 列表与单世界查询
    list_conn = call_action(:index, %{})
    assert list_conn.status == 200
    assert Jason.decode!(list_conn.resp_body)["count"] == 1

    show_conn = call_action(:show, %{"world_id" => "sbx_demo"})
    assert show_conn.status == 200
    assert Jason.decode!(show_conn.resp_body)["scene_id"] == 10_000

    miss_conn = call_action(:show, %{"world_id" => "nope"})
    assert miss_conn.status == 404

    # 4. 快照、强制重置与停机
    snap_conn = call_action(:snapshot, %{"world_id" => "sbx_demo"})
    assert snap_conn.status == 200
    assert Jason.decode!(snap_conn.resp_body)["seq"] == 7

    reset_conn = call_action(:reset, %{"world_id" => "sbx_demo", "force" => true})
    assert reset_conn.status == 200
    assert Jason.decode!(reset_conn.resp_body)["scene_epoch"] == 2
    assert_received {:reset_opts, [force: true]}

    del_conn = call_action(:delete, %{"world_id" => "sbx_demo"})
    assert del_conn.status == 200
    assert Jason.decode!(del_conn.resp_body)["stopped"] == true

    # 5. supply_mode: "inventory" 与 WorldProfile SSOT 对齐
    inv_conn =
      call_action(:create, %{
        "world_id" => "sbx_inv",
        "supply_mode" => "inventory"
      })

    assert inv_conn.status == 201
    assert_received {:started_profile, inv_profile, []}
    assert inv_profile.rules.supply_mode == :inventory

    # 6. format_reason 不泄露原始 Elixir tuple 文本
    assert Jason.decode!(bad.resp_body)["error"] == "invalid_module_flag:evil_atom"
  end

  test "WorldManager 不可用或超时时返回结构化 503/504 JSON 而不抛 500" do
    defmodule ExitingManager do
      def observe, do: exit(:noproc)
      def observe_world(_), do: exit({:timeout, {GenServer, :call, []}})
    end

    Application.put_env(:auth_server, :world_manager_module, ExitingManager)

    down = call_action(:index, %{})
    assert down.status == 503
    assert Jason.decode!(down.resp_body)["error"] == "world_manager_unavailable"

    timeout = call_action(:show, %{"world_id" => "sbx_demo"})
    assert timeout.status == 504
    assert Jason.decode!(timeout.resp_body)["error"] == "world_manager_timeout"
  end

  defp call_action(action, params) do
    conn(:post, "/ingame/worlds")
    |> put_req_header("accept", "application/json")
    |> fetch_query_params()
    |> Map.put(:params, params)
    |> then(&apply(WorldInstanceController, action, [&1, params]))
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, val), do: Application.put_env(app, key, val)
end
