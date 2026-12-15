defmodule VoxelRegion.CityPlan.Author do
  @moduledoc """
  分类：全局系统功能（城市总规出口 A：隔离作者 World 同基面编译执行与 `VXPL` 维护安装）。

  决策稿：`docs/10-active/cross-cutting/2026-12-10-city-planner-architecture-design.md` §6.2。
  严格遵循既有 World 与 Parcel 契约：
  - 活世界场址先经 `World.parcel_export/2 → World.parcel_install/4` 复制到隔离作者 World，
    保证编译切点与执行基面为同一份世界状态；
  - 编译产物在隔离作者 World 走既有 `World.apply_edits/2` 与 `World.place_prefab/4` 落地；
  - 导出为 `"VXPL"`（`ParcelCodec.encode/1`）并通过公共入口 `World.parcel_install/4`（独立修订 `key`）
    整盒替换安装到目标世界；
  - 若需管理保护区或信标，严格在 `World.parcel_install/4` 之后显式调用 `World.author_regions/2`
    与 `World.beacon_install/3`。
  """

  alias MmoContracts.CityPlan
  alias VoxelRegion.AuthorCli.CatalogPaths
  alias VoxelRegion.CityPlan.Compiler
  alias VoxelRegion.{ParcelCodec, World}

  defmodule EmptyStore do
    @moduledoc """
    离线作者 World 专用的全空气基底。与 GeneratedStore 的均匀区域共用同一编码器。
    平地或完整 VXPL 通过 World 公共写入口铺到此基底上，场址缺失时拒绝导出。
    """
    alias MmoContracts.Voxel.Codec

    @doc "读取隔离根和总规声明的内容版本。"
    def open(opts), do: {:ok, {Keyword.fetch!(opts, :root), Keyword.fetch!(opts, :cv)}}
    @doc "本次导出的目标内容版本。"
    def content_version({_, cv}), do: cv
    @doc "仅供本次导出的临时目录。"
    def world_dir({root, _}), do: root
    @doc "均匀基底无需预烘。"
    def ensure(_, _, _), do: :ok
    @doc "没有非均匀区域生成。"
    def generated(_), do: 0
    @doc "按完整区域坐标和层级生成空气基底。"
    def read({_, cv}, level, region) do
      bytes =
        Codec.encode_payload(level, region, 0, cv, VoxelRegion.Native.uniform_body(level, 0))

      with {:ok, header} <- Codec.decode_payload_header(bytes), do: {:ok, bytes, header}
    end
  end

  @doc "在独立临时 World 中安装指定基面并导出，已运行的作者 World 直接用 export_plan_to_vxpl_file/3。"
  def export_offline(%CityPlan{} = plan, parcel, opts) do
    root =
      Path.join(
        System.tmp_dir!(),
        "voxim-author-" <> Base.url_encode64(:crypto.strong_rand_bytes(12))
      )

    world_opts = [
      root: root,
      liquid_bounds: parcel.box,
      source: EmptyStore,
      cv: String.to_integer(plan.geo_anchor.voxim_content_version_hex, 16),
      log: VoxelRegion.OverlayLog.Ephemeral,
      property_catalog_path: CatalogPaths.properties(),
      thermal_environment_path: CatalogPaths.thermal(),
      prefab_catalog_path: opts.prefab_dir,
      voxel_edit_guard_fn: nil,
      on_voxels_committed_fn: nil,
      gm_tools: true
    ]

    caller = self()
    {owner, ref} = spawn_monitor(fn -> own_world(caller, world_opts) end)

    receive do
      {^owner, world} ->
        try do
          with :ok <- seed_site(world, parcel, opts.site_vxpl) do
            export_file(world, plan, opts.out, parcel.box)
          end
        after
          send(owner, :release)

          receive do
            {:DOWN, ^ref, :process, ^owner, :normal} -> :ok
            {:DOWN, ^ref, :process, ^owner, reason} -> exit(reason)
          end
        end

      {:DOWN, ^ref, :process, ^owner, reason} ->
        {:error, {:author_world_start_failed, reason}}
    end
  end

  # 资源由独立进程持有，调用者被取消时也按先停 World、再删目录的顺序回收。
  defp own_world(caller, opts) do
    ref = Process.monitor(caller)
    root = Keyword.fetch!(opts, :root)
    File.mkdir!(root)

    try do
      case GenServer.start(World, opts) do
        {:ok, world} ->
          send(caller, {self(), world})

          receive do
            :release -> :ok
            {:DOWN, ^ref, :process, ^caller, _} -> :ok
          end

          if Process.alive?(world), do: GenServer.stop(world)

        {:error, reason} ->
          exit(reason)
      end
    after
      File.rm_rf!(root)
    end
  end

  defp seed_site(world, %{cells: cells}, nil) do
    edits = for {coord, {mat, _}} <- cells, mat != 0, do: {coord, mat}
    apply_compiled_edits(world, edits)
  end

  defp seed_site(world, parcel, path) when is_binary(path) do
    with {:ok, _} <- World.parcel_install(world, "author-site", parcel, {0, 0, 0}), do: :ok
  end

  @doc "将活世界有界场址完整复制到隔离作者 World，作为后续编译与执行的唯一共同基面。"
  @spec copy_live_site(GenServer.server(), GenServer.server(), CityPlan.box3i(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def copy_live_site(live_world, author_world, box, key) when is_binary(key) do
    with {:ok, parcel} <- World.parcel_export(live_world, box) do
      World.parcel_install(author_world, key, parcel, {0, 0, 0})
    end
  end

  @doc "在隔离作者 World 上以同一冻结切点编译并落地 `CityPlan`。"
  @spec apply_to_author_world(GenServer.server(), CityPlan.t()) ::
          {:ok, %{compiled: Compiler.compiled(), after_seq: non_neg_integer()}} | {:error, term()}
  def apply_to_author_world(author_world, %CityPlan{} = plan) do
    apply_at_site(author_world, plan, plan.bounds_macro_xyz)
  end

  defp apply_at_site(author_world, plan, site_box) do
    with {:ok, frozen_parcel} <- World.parcel_export(author_world, site_box),
         site = Compiler.site_from_parcel(frozen_parcel),
         {:ok, catalog} <- load_referenced_geometries(author_world, plan),
         {:ok, compiled} <- Compiler.compile(plan, site, catalog),
         :ok <- apply_compiled_edits(author_world, compiled.edits),
         :ok <- apply_compiled_liquids(author_world, Map.get(compiled, :liquid_cells, [])),
         :ok <- apply_compiled_prefabs(author_world, compiled.prefabs) do
      {:ok, %{compiled: compiled, after_seq: World.seq(author_world)}}
    end
  end

  @doc "收集规划中引用的全部 Prefab 几何定义（Author 与 Sandbox 共用，避免重复实现）。"
  @spec load_referenced_geometries(GenServer.server(), CityPlan.t()) ::
          {:ok, map()} | {:error, term()}
  def load_referenced_geometries(world, %CityPlan{placements: placements}) do
    placements
    |> Enum.map(& &1.prefab_id)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, %{}}, fn hex_id, {:ok, acc} ->
      {:ok, id_bin} = Base.decode16(hex_id, case: :lower)

      case World.prefab_geometry(world, id_bin) do
        {:ok, geometry} -> {:cont, {:ok, Map.put(acc, id_bin, geometry)}}
        {:error, :definition_not_found} -> {:cont, {:ok, acc}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  @doc "从作者 World 导出有界完整盒并编码为 `VXPL` 紧凑 `.vxparcel` 二进制。"
  @spec export_vxpl(GenServer.server(), CityPlan.box3i()) :: {:ok, binary()} | {:error, term()}
  def export_vxpl(author_world, box) do
    with {:ok, parcel} <- World.parcel_export(author_world, box) do
      ParcelCodec.encode(parcel)
    end
  end

  @doc "在给定隔离作者 World 上一站式编译落地并导出 `VXPL` 文件，返回耗时与包体基线指标。"
  @spec export_plan_to_vxpl_file(GenServer.server(), CityPlan.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def export_plan_to_vxpl_file(author_world, %CityPlan{} = plan, out_path)
      when is_binary(out_path) do
    export_file(author_world, plan, out_path, plan.bounds_macro_xyz)
  end

  defp export_file(author_world, plan, out_path, site_box) do
    t0 = System.monotonic_time(:millisecond)

    with {:ok, %{compiled: compiled, after_seq: after_seq}} <-
           apply_at_site(author_world, plan, site_box),
         t_exp0 = System.monotonic_time(:millisecond),
         {:ok, vxpl_bytes} <- export_vxpl(author_world, plan.bounds_macro_xyz) do
      now = System.monotonic_time(:millisecond)
      File.mkdir_p!(Path.dirname(out_path))
      File.write!(out_path, vxpl_bytes)

      {:ok,
       %{
         status: "ok",
         plan_id: plan.plan_id,
         after_seq: after_seq,
         out_path: out_path,
         vxpl_bytes: byte_size(vxpl_bytes),
         edits_count: length(compiled.edits),
         prefabs_count: length(compiled.prefabs),
         earthwork_summary: compiled.earthwork_summary,
         skipped_optional: compiled.diagnostics.skipped_optional,
         apply_ms: t_exp0 - t0,
         export_ms: now - t_exp0,
         total_ms: now - t0
       }}
    end
  end

  @doc """
  将 `"VXPL"` 二进制经公共 `World.parcel_install/4` 安装到目标 World（整盒替换、按 `key` 幂等）。

  可选 `opts`（严格在实体安装完成后显式执行）：
  - `:author_regions` — 传给 `World.author_regions/2` 的管理保护区列表；
  - `:beacons` — `[{beacon_key, record}]` 列表，逐条传给 `World.beacon_install/3`。
  """
  @spec install_vxpl(
          GenServer.server(),
          String.t(),
          binary(),
          {integer(), integer(), integer()},
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  def install_vxpl(target_world, key, vxpl_bytes, delta \\ {0, 0, 0}, opts \\ [])
      when is_binary(key) and is_binary(vxpl_bytes) do
    install_opts =
      Keyword.take(opts, [:expected_base_fingerprint, :return_post_state, :source_tag])

    with {:ok, parcel} <- ParcelCodec.decode(vxpl_bytes),
         {:ok, receipt} <- World.parcel_install(target_world, key, parcel, delta, install_opts),
         :ok <- maybe_author_regions(target_world, Keyword.get(opts, :author_regions, [])),
         :ok <- maybe_install_beacons(target_world, Keyword.get(opts, :beacons, [])) do
      {:ok, receipt}
    end
  end

  # ---- 内部顺序执行助手 ----

  defp apply_compiled_edits(_world, []), do: :ok

  defp apply_compiled_edits(world, edits) do
    case World.apply_edits(world, edits) do
      {:ok, _seq} -> :ok
      {:error, _} = err -> err
    end
  end

  defp apply_compiled_liquids(_world, []), do: :ok

  defp apply_compiled_liquids(world, liquid_cells) do
    cell_modes = Enum.map(liquid_cells, &{&1, :fill})

    case World.apply_liquid_cells(world, cell_modes, 21) do
      {:ok, _seq} -> :ok
      {:error, _} = err -> err
    end
  end

  defp apply_compiled_prefabs(world, prefabs) do
    Enum.reduce_while(prefabs, :ok, fn p, :ok ->
      case World.place_prefab(world, p.definition_id, p.anchor_micro, p.orientation) do
        {:ok, _id} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:place_prefab_failed, p.id, reason}}}
      end
    end)
  end

  defp maybe_author_regions(_world, []), do: :ok

  defp maybe_author_regions(world, regions) do
    case World.author_regions(world, regions) do
      {:ok, _seq} -> :ok
      {:error, _} = err -> err
    end
  end

  defp maybe_install_beacons(_world, []), do: :ok

  defp maybe_install_beacons(world, beacons) do
    Enum.reduce_while(beacons, :ok, fn {bkey, record}, :ok ->
      case World.beacon_install(world, bkey, record) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end
end
