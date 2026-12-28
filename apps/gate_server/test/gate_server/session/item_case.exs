defmodule GateServer.Session.ItemCase do
  @moduledoc "只测试，独立 World 与角色上下文。"
  use ExUnit.CaseTemplate
  alias GateServer.Session.Sink
  alias MmoContracts.Session
  alias VoxelRegion.{OverlayLog, World}
  @micro 4_096
  @playable_catalog Path.expand(
                      "../../../../../../Voxim/Content/Voxel/Properties/Playable/Published/d895178a66784aba51c15da909ad6d6c0a546d1488f5923f6fb054318ad08199.json",
                      __DIR__
                    )
  @thermal_env Path.expand(
                 "../../../../voxel_region/test/fixtures/combustion/environment-radiation.json",
                 __DIR__
               )

  defmodule FakeSource do
    alias MmoContracts.Voxel.{Codec, Payload}
    def open(opts), do: {:ok, %{root: Keyword.fetch!(opts, :root)}}
    def content_version(_), do: 123
    def world_dir(s), do: s.root
    def generated(_), do: 0
    def ensure(_, _, _), do: :ok

    def read(_, level, region) do
      p = %Payload{level: level, region: region, cells: :binary.copy(<<0, 0>>, 66 * 66 * 66)}
      bytes = Payload.encode(p, %{}, 0, 123)
      {:ok, h} = Codec.decode_payload_header(bytes)
      {:ok, bytes, h}
    end
  end

  setup context do
    root =
      Path.join(
        System.tmp_dir!(),
        "gate_gameplay_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(root, "prefabs"))
    catalog = Path.join(root, "catalog.json")
    data = @playable_catalog |> File.read!() |> Jason.decode!()

    # 交易只隔离热锻台前置，仍由正式制作扣料入库；热锻由 World 集成用例验证。
    items =
      for row <- MmoContracts.Items.default_raw_items() do
        cond do
          context[:trade] && row["item_id"] == 4 ->
            Map.put(row, "station", nil)

          context[:short_broth] && row["item_id"] == 15 ->
            update_in(
              row,
              ["consumable"],
              &Map.merge(&1, %{"duration_s" => 1.0, "cooldown_s" => 1.0})
            )

          true ->
            row
        end
      end

    File.write!(catalog, Jason.encode!(Map.put(data, "items", items)))

    env = Path.join(root, "environment.json")
    File.cp!(@thermal_env, env)
    on_exit(fn -> File.rm_rf!(root) end)

    w =
      start_supervised!(
        {World,
         [
           source: FakeSource,
           root: root,
           observer: self(),
           name: nil,
           log: OverlayLog.File,
           property_catalog_path: catalog,
           magic_catalog_path: context[:magic_catalog_path],
           thermal_environment_path: env,
           prefab_catalog_path: Path.join(root, "prefabs"),
           production_materials: [11, 15, 16, 19, 21, 24, 36, 37]
         ]}
      )

    cid = if context[:trade], do: 71001, else: 1001

    if Process.whereis(DataService.Repo) do
      Ecto.Adapters.SQL.query!(
        DataService.Repo,
        """
        TRUNCATE TABLE character_asset_receipts, character_materials, character_items,
                       character_loadouts, character_caster_state, character_beacon_attunements,
                       character_food_receipts, prefab_license_holders, prefab_licenses
        RESTART IDENTITY CASCADE
        """,
        []
      )
    end

    {:ok, _} =
      World.material_supply(w, cid, "seed-gate", %{
        11 => 100 * @micro,
        19 => 100 * @micro,
        24 => 100 * @micro
      })

    id = %Session.Identity{session_epoch: 1, scene_id: 1, scene_epoch: 1}

    actor_ctx = fn st ->
      {:ok,
       %{
         cid: st.cid,
         player: self(),
         gate: self(),
         eye: {3.5, 2.5, 2.5},
         feet: {3.5, 1.0, 2.5},
         tick_us: 16_667,
         identity: st.identity,
         received_us: 100_000,
         clock_node: node(),
         refresh: fn _, _ ->
           {:ok, %{cid: st.cid, eye: {3.5, 2.5, 2.5}, feet: {3.5, 1.0, 2.5}}}
         end
       }}
    end

    state = %{
      status: :in_scene,
      cid: cid,
      identity: id,
      sink: Sink.quic(self(), id),
      world_ref: w,
      actor_context_reader: actor_ctx
    }

    %{world: w, state: state, id: id}
  end
end
