defmodule Ortutol.Smoke do
  @moduledoc "仅本地双世界验收。真实 HTTP、同一账号和同一 QUIC 监听。"
  alias MmoContracts.Voxel.{Codec, Payload}

  defp curl(path, args) do
    {out, 0} =
      System.cmd("curl", [
        "--noproxy",
        "*",
        "--max-time",
        "45",
        "-fsS",
        "http://127.0.0.1:20080" <> path | args
      ])

    out
  end

  @doc "逐步验证两个场景及同一份包的版本。"
  def run do
    dir = System.fetch_env!("ORTUTOL_RUN")

    %{"access_token" => access} =
      curl("/account/login", [
        "-H",
        "Content-Type: application/json",
        "--data",
        Jason.encode!(%{email: "dual@example.test", password: "OrtutolDemo1"})
      ])
      |> Jason.decode!()

    auth = ["-H", "Authorization: Bearer " <> access]
    catalog = curl("/game/worlds", auth) |> Jason.decode!()
    File.write!(dir <> "/catalog.json", Jason.encode!(catalog, pretty: true))

    %{
      "default_world_id" => "main",
      "worlds" => [
        %{"scene_id" => 1, "status" => "online", "world_id" => "main"},
        %{
          "world_id" => "ortutol",
          "status" => "online",
          "scene_id" => 100,
          "fine32" => true,
          "fine32_version" => version,
          "fine32_bytes" => size
        }
      ]
    } = catalog

    ^catalog = Jason.decode!(curl("/ingame/worlds_catalog", []))

    [main, city] =
      for scene <- [1, 100] do
        %{"token" => token} =
          ticket =
          curl(
            "/account/game-ticket",
            auth ++
              [
                "-H",
                "Content-Type: application/json",
                "--data",
                Jason.encode!(%{scene_id: scene})
              ]
          )
          |> Jason.decode!()

        true = byte_size(token) > 0
        ticket
      end

    true = main["cid"] == city["cid"] and main["token"] != city["token"]
    IO.puts("login catalog tickets 1/100 OK")

    items =
      for {l, r} <- [{0, {5, 0, 3}}, {1, {2, 0, 1}}, {0, {10, 0, 9}}],
          do: %{level: l, region: r, have_hash: 0, have_seq: 0}

    File.write!(dir <> "/request.bin", Codec.encode_request(0, items))

    bytes =
      curl(
        "/game/regions?world_id=ortutol",
        auth ++
          [
            "-H",
            "Content-Type: application/octet-stream",
            "--data-binary",
            "@" <> dir <> "/request.bin"
          ]
      )

    File.write!(dir <> "/regions.bin", bytes)

    {:ok, cv,
     [
       {:payload, 0, {5, 0, 3}, l0},
       {:payload, 1, {2, 0, 1}, l1},
       {:payload, 0, {10, 0, 9}, coast}
     ]} = Codec.decode_reply(bytes)

    {:ok, %{content_version: ^cv} = p} = Payload.decode(l0)
    {:ok, %{format_version: 6, content_version: ^cv}} = Payload.decode(l1)
    {:ok, %{format_version: 4, content_version: ^cv}} = Payload.decode(coast)
    true = Payload.material(p, Payload.local(p.region, {364, 9, 200})) != 0
    0 = Payload.material(p, Payload.local(p.region, {364, 10, 200}))

    count =
      Enum.count(p.refined, fn {_, slots} ->
        map_size(slots) == 288 and Enum.all?(slots, fn {_, {mat, _}} -> mat in [24, 48, 52] end) and
          Enum.any?([1, 64], fn axis ->
            heights = for i <- 0..7, do: Enum.count(0..7, &Map.has_key?(slots, i * axis + 8 * &1))
            heights in [Enum.to_list(1..8), Enum.to_list(8..1//-1)]
          end)
      end)

    true = count > 0
    IO.inspect({cv, p.format_version, count}, label: "region_version_format_roofs")
    url = "/game/fine32?world_id=ortutol"
    file = dir <> "/download"
    headers = curl(url, auth ++ ["-D", "-", "-o", file]) |> String.downcase()

    true =
      String.contains?(headers, "200 ok") and String.contains?(headers, "etag: \"#{version}\"") and
        String.contains?(headers, "x-fine32-bytes: #{size}") and
        String.contains?(headers, "x-fine32-version: #{version}")

    ^size = File.stat!(file).size

    ^version =
      :crypto.hash(:sha256, File.read!(file)) |> binary_part(0, 8) |> Base.encode16(case: :lower)

    File.rm!(file)

    "304" =
      curl(
        url,
        auth ++ ["-H", "If-None-Match: \"#{version}\"", "-o", "/dev/null", "-w", "%{http_code}"]
      )

    IO.inspect({version, size}, label: "fine32_200_304")
    Code.require_file("probe.exs", __DIR__)
    apply(Ortutol.Probe, :run, [city])
  end
end

Ortutol.Smoke.run()
