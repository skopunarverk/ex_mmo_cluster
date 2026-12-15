defmodule AuthServerWeb.VoxelPrefabsControllerTest do
  @moduledoc "只测试：属性目录下发验证真实账号、开发与邀请入口，邮件由 TestMailer 接收。D3-2 prefab 列表经真实 World 启动加载 .pub/.vxpd 后由 HTTP 入口原样返回冻结字节。"
  use AuthServerWeb.ConnCase, async: false
  import ExUnit.CaptureLog

  Code.require_file("../../../../data_service/test/support/database.exs", __DIR__)

  @content_version 0x5F84_4009_CA44_A605

  # 与 MmoContracts.R7PrefabTest 及 Voxim.R7.Prefab.PublishedList 同一冻结样本。
  @a "VXPD" <> <<3::32-little, 0::32, 0::32, 0::32, 1::32-little, 0::96, 11::16-little>>
  @b "VXPD" <>
       <<3::32-little, 0::32, 0::32, 0::32, 1::32-little, 255, 255, 255, 255, 0::32, 2, 0, 0, 0,
         19, 0>>

  setup_all do
    IO.puts(
      "prefab_http_database=" <>
        Jason.encode!(%{
          database: DataService.Repo.config()[:database],
          hostname: DataService.Repo.config()[:hostname],
          port: DataService.Repo.config()[:port],
          owner_pid: System.pid()
        })
    )

    MmoTest.Database.start!()
    :ok
  end

  setup context do
    {:ok, _auth_started} = Application.ensure_all_started(:auth_server)

    previous_auto_login = Application.get_env(:auth_server, :dev_auto_login, false)
    previous_routes = Application.fetch_env(:world_server, :movement_routes)
    previous_scene = Application.fetch_env(:auth_server, :voxel_scene_id)
    previous_access = Application.get_env(:auth_server, :playtest_access_file)

    root =
      Path.join(System.tmp_dir!(), "voxim_prefabs_test_#{System.unique_integer([:positive])}")

    prefabs = Path.join([root, Base.encode16(<<@content_version::64>>, case: :lower), "prefabs"])
    File.mkdir_p!(prefabs)

    # 发布序与文件名序相反，证明按 .pub 序号而非目录顺序排列；B 为 Hello18 前的 12 字节记录（空名）。
    for {pub, bytes} <- [{<<2::32, 9::64>>, @b}, {<<1::32, 0x0102030405060708::64, "石屋">>, @a}] do
      stem = Path.join(prefabs, Base.encode16(:crypto.hash(:sha256, bytes), case: :lower))
      File.write!(stem <> ".vxpd", bytes)
      File.write!(stem <> ".pub", pub)
    end

    Application.put_env(:auth_server, :dev_auto_login, true)

    path =
      if context[:properties],
        do:
          Path.expand(
            "../../../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
            __DIR__
          )

    start_supervised!(
      {VoxelRegion.World, root: root, name: :voxim_http_prefabs_test, property_catalog_path: path}
    )

    Application.put_env(:auth_server, :voxel_scene_id, 7)

    Application.put_env(:world_server, :movement_routes, %{
      7 => %{
        scene_ref: {:voxim_http_scene, node()},
        world_ref: {:voxim_http_prefabs_test, node()},
        scene_epoch: 1
      }
    })

    on_exit(fn ->
      Application.put_env(:auth_server, :dev_auto_login, previous_auto_login)
      Application.put_env(:auth_server, :playtest_access_file, previous_access)

      for {app, key, value} <- [
            {:world_server, :movement_routes, previous_routes},
            {:auth_server, :voxel_scene_id, previous_scene}
          ] do
        case value do
          {:ok, old} -> Application.put_env(app, key, old)
          :error -> Application.delete_env(app, key)
        end
      end

      File.rm_rf!(root)
    end)

    {:ok, prefabs: prefabs, catalog_path: path}
  end

  defp post_prefabs(conn, route),
    do: conn |> put_req_header("content-type", "application/octet-stream") |> post(route, "")

  test "POST /ingame/voxel/prefabs returns the frozen list bytes; gated by dev_auto_login", %{
    conn: conn
  } do
    frozen =
      <<2, 0, 0, 0, 8, 7, 6, 5, 4, 3, 2, 1, 6, 0, 0xE7, 0x9F, 0xB3, 0xE5, 0xB1, 0x8B, 38, 0, 0,
        0>> <>
        @a <> <<9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 38, 0, 0, 0>> <> @b

    response = post_prefabs(conn, ~p"/ingame/voxel/prefabs")
    assert response.status == 200
    assert response.resp_body == frozen
    assert ["application/octet-stream" <> _] = get_resp_header(response, "content-type")

    # 正式账号部署在 PlaytestAccess 处以 404 拒绝全部旧入口（见 playtest_access_test），不再到达控制器的 403。
    Application.put_env(:auth_server, :dev_auto_login, false)
    assert post_prefabs(build_conn(), ~p"/ingame/voxel/prefabs").status == 404
  end

  test "POST /ingame/voxel/prefabs returns 503 when a cold published source disappears", %{
    conn: conn,
    prefabs: prefabs
  } do
    assert [%{id: id}, _] = VoxelRegion.World.published_prefab_metadata(:voxim_http_prefabs_test)

    assert VoxelRegion.World.stats(:voxim_http_prefabs_test).shared_cache.namespaces.prefab.entries ==
             0

    # 只测试：合法启动后的冷源失效注入；不改目录、缓存或运行中的 authority 真值。
    File.rm!(Path.join(prefabs, Base.encode16(id, case: :lower) <> ".vxpd"))

    log =
      capture_log(fn ->
        response = post_prefabs(conn, ~p"/ingame/voxel/prefabs")
        assert json_response(response, 503) == %{"error" => "voxel_prefabs_unavailable"}
      end)

    assert log =~ "voxel_prefabs_unavailable"
    assert log =~ "definition_read"
    assert log =~ "enoent"
  end

  test "属性目录未发布、开发入口关闭和未知世界分别返回明确错误", %{conn: conn} do
    assert json_response(post_prefabs(conn, "/ingame/voxel/properties"), 503) == %{
             "error" => "voxel_properties_unavailable"
           }

    assert json_response(post_prefabs(conn, "/ingame/voxel/properties?world_id=missing"), 404) ==
             %{"error" => "unknown_world"}

    Application.put_env(:auth_server, :dev_auto_login, false)
    assert post_prefabs(conn, "/ingame/voxel/properties").status == 404
  end

  @tag properties: true
  test "正式账号登录后可取同一世界属性目录", %{catalog_path: catalog} do
    for {key, value} <- [mail_adapter: AuthServer.TestMailer, test_mail_recipient: self()] do
      old = Application.fetch_env(:auth_server, key)
      Application.put_env(:auth_server, key, value)

      on_exit(fn ->
        case old do
          {:ok, v} -> Application.put_env(:auth_server, key, v)
          :error -> Application.delete_env(:auth_server, key)
        end
      end)
    end

    email = "properties-#{System.unique_integer([:positive])}@example.test"
    {:ok, [invite]} = AuthServer.Admin.generate_invites(1, "properties", nil)
    :ok = AuthServer.Identity.send_registration_email(email, invite.code, email)
    assert_receive {:account_mail, ^email, :registration, code}
    {:ok, _} = AuthServer.Identity.register(email, "test-password", code, invite.code)
    {:ok, session} = AuthServer.Identity.login(email, "test-password", false)

    response =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> session.access_token)
      |> post_prefabs("/game/properties")

    assert_catalog(response, catalog)
  end

  defp assert_catalog(response, path) do
    raw = File.read!(path)
    bytes = response.resp_body
    original = Jason.decode!(raw)
    refute Map.has_key?(original, "items")

    assert Jason.decode!(bytes) ==
             Map.put(original, "items", MmoContracts.Items.default_catalog())

    assert VoxelRegion.Damage.load(path).digest == :crypto.hash(:sha256, bytes)
    assert Path.basename(path, ".json") == Base.encode16(:crypto.hash(:sha256, raw), case: :lower)
    digest = Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    assert response.status == 200
    assert [^digest] = get_resp_header(response, "x-property-catalog-sha256")
    assert ["application/octet-stream"] = get_resp_header(response, "content-type")
  end

  @tag properties: true
  test "开发和邀请入口下发相同有效目录与摘要，邀请入口需要凭证", %{catalog_path: catalog} do
    path = Path.join(System.tmp_dir!(), "invites-#{System.unique_integer([:positive])}.json")
    digest = :crypto.hash(:sha256, "test-invite") |> Base.encode16(case: :lower)
    File.write!(path, Jason.encode!(%{digest => "invited_player"}))
    dev = post_prefabs(build_conn(), "/ingame/voxel/properties")
    Application.put_env(:auth_server, :playtest_access_file, path)
    on_exit(fn -> File.rm(path) end)

    assert post_prefabs(build_conn(), "/playtest/prefabs").status == 401

    invited =
      build_conn()
      |> put_req_header("authorization", "Bearer test-invite")
      |> post_prefabs("/playtest/prefabs")

    assert post_prefabs(build_conn(), "/playtest/properties").status == 401
    assert post_prefabs(build_conn(), "/game/properties").status == 401

    for response <- [
          dev,
          build_conn()
          |> put_req_header("authorization", "Bearer test-invite")
          |> post_prefabs("/playtest/properties")
        ] do
      assert_catalog(response, catalog)
    end

    assert invited.status == 200
    assert <<2::32-little, _::binary>> = invited.resp_body
  end
end
