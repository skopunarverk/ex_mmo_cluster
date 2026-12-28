defmodule AuthServerWeb.AccountControllerTest do
  use AuthServerWeb.ConnCase, async: false
  alias AuthServer.Admin
  Code.require_file("../../../../data_service/test/support/database.exs", __DIR__)

  setup_all do
    MmoTest.Database.start!()
    {:ok, _} = Application.ensure_all_started(:auth_server)
    :ok
  end

  setup do
    Application.put_env(:auth_server, :mail_adapter, AuthServer.TestMailer)
    Application.put_env(:auth_server, :test_mail_recipient, self())
    old = Application.get_env(:auth_server, :playtest_access_file)
    Application.put_env(:auth_server, :playtest_access_file, "does-not-authorize-new-routes.json")

    on_exit(fn ->
      Application.delete_env(:auth_server, :mail_adapter)
      Application.delete_env(:auth_server, :test_mail_recipient)
      Application.put_env(:auth_server, :playtest_access_file, old)
    end)

    %{email: "http-#{System.unique_integer([:positive])}@example.test", password: "12345678"}
  end

  defp request(path, params, token \\ nil) do
    conn = build_conn() |> put_req_header("content-type", "application/json")
    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn
    post(conn, path, Jason.encode!(params))
  end

  defp register(c) do
    {:ok, [invite]} = Admin.generate_invites(1, "http", nil)

    assert %{"ok" => true} =
             request("/account/registration-email", %{email: c.email, invite: invite.code})
             |> json_response(200)

    assert_receive {:account_mail, email, :registration, code}
    assert email == c.email

    assert %{"account_id" => id} =
             request("/account/register", %{
               email: c.email,
               password: c.password,
               code: code,
               invite: invite.code
             })
             |> json_response(201)

    assert is_binary(id)
    request("/account/login", %{email: c.email, password: c.password}) |> json_response(200)
  end

  test "registration API enforces both length boundaries before checking the email proof", c do
    for {password, error} <- [
          {"1234567", "invalid_password"},
          {"12345678", "invalid_verification"},
          {"12345678901234567890", "invalid_verification"},
          {"123456789012345678901", "invalid_password"}
        ] do
      assert %{"error" => ^error} =
               request("/account/register", %{
                 email: c.email,
                 password: password,
                 code: "000000",
                 invite: ""
               })
               |> json_response(400)
    end
  end

  test "real HTTP register/login, admin permission, revoke, and no legacy route bypass", c do
    session = register(c)

    assert %{"error" => "forbidden"} =
             request("/account/admin/policy", %{invite_required: false}, session["access_token"])
             |> json_response(403)

    :ok = Admin.grant(c.email)

    assert %{"ok" => true} =
             request("/account/admin/policy", %{invite_required: true}, session["access_token"])
             |> json_response(200)

    assert %{"invites" => [%{"code" => code}]} =
             request(
               "/account/admin/invites",
               %{count: 1, batch: "via-admin"},
               session["access_token"]
             )
             |> json_response(201)

    assert byte_size(code) == 5
    assert code =~ ~r/[A-Z]/ and code =~ ~r/[2-9]/

    assert %{"ok" => true} =
             request("/account/logout", %{}, session["access_token"]) |> json_response(200)

    assert %{"error" => "invalid_session"} =
             request("/account/admin/invites", %{count: 1}, session["access_token"])
             |> json_response(401)
  end

  test "admin generated invitations remain fully visible after revisiting and searching", c do
    register(c)
    :ok = Admin.grant(c.email)
    conn = post(build_conn(), "/admin/login", %{email: c.email, password: c.password})
    assert redirected_to(conn) == "/admin"
    batch = "visible-#{System.unique_integer([:positive])}"
    conn = recycle(conn) |> post("/admin/invites", %{count: "1", batch: batch, max_uses: "7"})
    assert html_response(conn, 200)
    [invite] = Admin.list_invites(%{search: batch})
    [_, code] = Regex.run(~r/<li title="[^"]+">([A-HJ-NP-Z2-9]{5})<\/li>/, conn.resp_body)
    assert invite.hint == code
    assert invite.max_uses == 7
    body = recycle(conn) |> get("/admin", %{search: code}) |> html_response(200)
    assert body =~ ~s(<span class="ac-code">#{code}</span>)
    refute body =~ "列表仅保留掩码"
    assert body =~ "0 / 7 人"
    conn = recycle(conn) |> post("/admin/invites/#{invite.id}/limit", %{max_uses: "12"})
    assert redirected_to(conn) == "/admin"
    assert recycle(conn) |> get("/admin", %{search: code}) |> html_response(200) =~ "0 / 12 人"

    for suffix <- ["first", "second"] do
      params = %{email: "#{suffix}-#{c.email}", password: c.password, invite: code}

      assert post(build_conn(), "/auth/registration-email", params) |> html_response(200) =~
               "验证邮件已发送"

      assert_receive {:account_mail, _, :registration, verification}

      assert post(build_conn(), "/auth/register", Map.put(params, :code, verification))
             |> redirected_to() == "/auth/login"
    end

    body = recycle(conn) |> get("/admin", %{search: code}) |> html_response(200)
    assert body =~ "2 / 12 人"
    assert body =~ "可使用"
    assert body =~ ~s(action="/admin/invites/#{invite.id}/revoke")
    rejected = recycle(conn) |> post("/admin/invites/#{invite.id}/limit", %{max_uses: "1"})
    assert html_response(rejected, 400) =~ "人数上限不能低于已注册人数"
  end

  test "unauthenticated game resources and admin lists reject access" do
    assert %{"error" => "invalid_session"} = request("/game/regions", %{}) |> json_response(401)

    assert build_conn() |> get("/account/admin/invites") |> json_response(401) == %{
             "error" => "invalid_session"
           }

    conn = build_conn() |> get("/admin")
    assert redirected_to(conn) == "/admin/login"
    assert build_conn() |> get("/admin/login") |> html_response(200) =~ "管理员登录"
  end

  @tag :tmp_dir
  test "正式账号访问双世界目录、申请票据及下载带版本的 Fine32", c do
    session = register(c)
    access = session["access_token"]
    conn = put_req_header(build_conn(), "authorization", "Bearer " <> access)
    old = Application.get_env(:gate_server, :quic)
    dev = Application.get_env(:auth_server, :dev_auto_login)
    Application.put_env(:auth_server, :dev_auto_login, false)
    Application.put_env(:gate_server, :quic, hello: :test_hello)

    on_exit(fn ->
      Application.put_env(:gate_server, :quic, old)
      Application.put_env(:auth_server, :dev_auto_login, dev)
    end)

    assert get(build_conn(), "/game/worlds").status == 401
    assert get(build_conn(), "/ingame/worlds_catalog").status == 404
    assert get(build_conn(), "/ingame/voxel/fine32?world_id=ortutol").status == 404
    path = Path.join(c.tmp_dir, "test.vxf32")
    File.write!(path, "VXF1")

    template = %{
      bundle_dir: c.tmp_dir,
      fine32_path: path,
      display_name: "城",
      subtitle: "港口",
      badge: "Fine32"
    }

    {:ok, profile} =
      MmoContracts.WorldProfile.mmo_default(%{
        world_id: "ortutol",
        template: {:city_bundle, template}
      })

    assert {:ok, _} =
             WorldServer.WorldManager.start_instance(profile,
               scene_id: 100,
               root: c.tmp_dir,
               scene_config: WorldServer.WorldManager.build_flat_scene_config(32),
               source: VoxelRegion.FlatStore,
               source_opts: [
                 size_m: 32,
                 property_catalog_path:
                   Path.expand("../../../../../deploy/gameplay/qinglan/properties.json", __DIR__)
               ]
             )

    on_exit(fn -> WorldServer.WorldManager.stop_instance("ortutol") end)

    assert %{
             "default_world_id" => "main",
             "worlds" => [
               %{"name" => "青岚"},
               %{"scene_id" => 100, "fine32_version" => version, "fine32_bytes" => 4}
             ]
           } = json_response(get(conn, "/game/worlds"), 200)

    assert %{"token" => token} =
             json_response(request("/account/game-ticket", %{scene_id: 100}, access), 200)

    alias MmoContracts.Voxel.Codec
    old_router = Application.get_env(:voxel_region, :shard_router)
    on_exit(fn -> Application.put_env(:voxel_region, :shard_router, old_router) end)
    {:ok, city} = VoxelRegion.WorldRegistry.fetch("ortutol")
    Application.put_env(:voxel_region, :shard_router, %{shards: [%{server: city}]})
    binary = put_req_header(conn, "content-type", "application/octet-stream")
    empty = IO.iodata_to_binary(Codec.encode_request(0, []))
    version_id = VoxelRegion.World.content_version(city)

    for query <- ["", "?world_id=", "?world_id=main"] do
      reply = post(binary, "/game/regions" <> query, empty)
      assert {:ok, ^version_id, []} = Codec.decode_reply(response(reply, 200))
    end

    # 分片的空请求和城市读取必须分开，移除可用分片后城市仍正常响应。
    Application.put_env(:voxel_region, :shard_router, %{shards: [%{server: :absent_shard}]})
    reply = post(binary, "/game/regions?world_id=ortutol", empty)
    assert {:ok, ^version_id, []} = Codec.decode_reply(response(reply, 200))

    for resource <- ["properties", "prefabs"] do
      assert post(binary, "/game/#{resource}?world_id=ortutol", "").status == 200
    end

    assert is_binary(token)

    assert %{"error" => "unknown_world"} =
             json_response(get(conn, "/game/fine32?world_id=unknown"), 404)

    assert get(conn, "/game/fine32?world_id=main").status == 404
    url = "/game/fine32?world_id=ortutol"
    response = get(conn, url)
    assert response(response, 200) == "VXF1"
    assert get_resp_header(response, "x-fine32-version") == [version]
    tag = "\"" <> version <> "\""

    for v <- [tag, version] do
      cached = get(put_req_header(conn, "if-none-match", v), url)
      assert cached.status == 304
      assert get_resp_header(cached, "etag") == [tag]
    end
  end
end
