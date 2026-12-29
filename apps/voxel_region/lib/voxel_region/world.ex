defmodule VoxelRegion.World do
  alias VoxelRegion.RefinedSlots

  @moduledoc """
  Voxim R6 的 region 真值：truth = 显式 baseline source ⊕ overlay 日志。

  - **日志**：全局单调 `seq`，每条 `cell` 条目 = canonical 格的新材质 + 服务端算好的各级 reduce 结果（材质 + 表皮，
    从 L1 向上、某级材质与表皮都没变即停）。批次共享一个 seq，父格逐级去重，只规约一次。
    事务同步追加到日志后才确认。在线定时维护与显式 compact 共用一个异步前缀计算任务，
    在热提交边界冻结；World 落盘时只替换已冻结前缀，保留期间提交的后缀。启动迁移仍同步完成。
  - **真值物化**：`region_bases` 保留已提交完整区域的地形；当前 refined、instances、structure 由世界各自唯一持有。
    `overlay` 的 `{level, cell} → {material, skins}` 只保留后续逐格编辑。
    core 依次读取 overlay、区域基底、baseline；ring 从相邻 core 投影，不展开为常驻逐格增量。
  - **载荷**：`serve/1` 从当前基底和 overlay 物化区域，按当前 seq 编码；未受编辑或相邻基底影响的区域原样读 source。
    两者都进 `World.Cache` 的 `{:payload, {level, region}}` 条目（元信息 `Cache.PayloadMetadata`），与原始 prefab 字节共用
    同一个可丢弃有界 LRU（字节上限 `:payload_cache_bytes`，各级一律按最近使用淘汰）；外部运输仍为 `{bytes, header}`，条目碰到的 region 立即失效。
    冷 miss 的 baseline 生成在调用方进程里并发预备（`prepare/2`）；GenServer 冻结单区合法输入，
    请求进程负责编码，World 接纳结果时拒绝旧切点缓存，不被生成或编码阻塞。
    记住每个 region 最近一次下发的 seq/hash；旧副本与此完全吻合、后续只有稀疏条目且更省字节才回 entries。
    entries 不写回客户端磁盘，服务端保留这个旧头供重复请求校验；缺失此头、hash 不同、跨过 region 替换时回完整载荷。
  - **订阅**：`subscribe(pid, have_seq, l0_box, coarse_min_level)`：先补 have_seq 之后落在 box（外扩 1 个 region，让 ring 也跟上）
    或 level ≥ coarse_min_level 的条目，之后每条新条目按同一过滤推送 `{:voxel_log_entry_payload, bin}`。连接断了（monitor）就忘。

  正式运行由 `VoxelRegion.GeneratedStore` 在线生成；`VoxelRegion.FileStore` 只供既有 fixture 测试显式使用。
  source 失败不 fallback。
  """

  alias VoxelRegion.{Attachments, ThermalWork}
  require Logger
  import Bitwise
  import MmoContracts.Economy, only: [is_character_id: 1]
  alias VoxelRegion.{OverlayLog, Damage}
  alias VoxelRegion.{CollisionSource, FileStore, Prefab}
  alias VoxelRegion.{Access, Phase, Protection}
  alias VoxelRegion.CharacterBridge
  alias VoxelRegion.World.{CasterAccount, Forge, Mechanisms}
  alias MmoContracts.WorldProfile
  alias MmoContracts.Voxel.{Codec, Payload}
  alias VoxelRegion.World.{Admission, Cache, Clock, DecodedCache, ProfileGate, Residency, Thermal}

  alias VoxelRegion.World.{
    AttachmentOps,
    Canonical,
    Casting,
    Volley,
    Catalogs,
    Claims,
    Edits,
    HeatCommit,
    Items,
    Liquids,
    Log,
    Observation,
    Payloads,
    Prefabs,
    BlueprintActions,
    Production,
    Tools
  }

  use GenServer

  @micro VoxelRegion.Spatial.micro_resolution()
  @max_level VoxelRegion.Spatial.max_level()
  @default_cache_bytes 512 * 1024 * 1024
  # 魔法增量 1：登录下发与无报价时的报价字段。
  @name __MODULE__

  # ---- API

  def start_link(opts),
    do:
      GenServer.start_link(__MODULE__, opts,
        name: Keyword.get(opts, :name, @name),
        spawn_opt: [min_heap_size: 4_194_304, min_bin_vheap_size: 2_097_152]
      )

  def content_version(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :content_version)

  @file_snapshot_entries [
    "overlay.log.projectiles.checkpoint",
    "overlay.log",
    "overlay.log.checkpoint",
    "pages.etf",
    "prefabs"
  ]

  def seq(server \\ @name, timeout \\ 5_000),
    do: VoxelRegion.World.PageLoad.call(server, :seq, timeout)

  @doc "只读查询当前 World 绑定的 `MmoContracts.WorldProfile`（未显式配置时返回 nil）。"
  def world_profile(server \\ @name), do: VoxelRegion.World.PageLoad.call(server, :world_profile)

  @doc "只读查询当前 World 的基底来源 `{source_module, source_state}`。"
  def source(server \\ @name), do: VoxelRegion.World.PageLoad.call(server, :source)
  @doc "读取最近 512 个已提交操作；nil 建立当前起点，过旧游标返回显式缺口。"
  def interactions_since(server, cursor),
    do: VoxelRegion.World.PageLoad.call(server, {:interactions_since, {:strict, cursor}})

  @doc """
  按持久化的 World 身份与游标继续读取。身份一致且合法游标落后于保留窗时，同一次读取返回完整保留后缀和
  `gap: %{from_cursor: 游标, oldest_seq: 最早可用操作序号}`；结果的 `cursor` 是本次读取的 World 事务游标。
  身份不符返回 `:interaction_world_identity_mismatch`，非法游标返回 `:invalid_interaction_cursor`。
  """
  def interactions_since(server, cursor, world_id),
    do:
      VoxelRegion.World.PageLoad.call(server, {:interactions_since, {:resume, cursor, world_id}})

  def liquid_activity(server), do: VoxelRegion.World.PageLoad.call(server, :liquid_activity)

  @doc "窗口来源与完整XYZ盒的只读CLI报告；仅观察元数据，不决定世界物理是否演化。"
  def simulation_windows(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :simulation_windows)

  @doc "只读ready输入与本轮固定切点；冷页准备和物理时间真值仍由各自owner持有。"
  def admission_status(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :admission_status)

  @doc "依赖被明确修复后启动一次模拟IO恢复；loading只表示attempt已发出，不代表恢复完成。"
  def retry_simulation_io(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :retry_simulation_io)

  @doc "只读驻留需求、持久阻塞和generation统计，不装页或扫描逐槽。"
  def residency_status(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :residency_status)

  @doc "在World合法回合执行同一驻留维护，供release CLI直接触发与观察。"
  def maintain_residency(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :maintain_residency)

  @doc "接纳调用进程的完整窗口集合；显式空集合释放来源，不改变世界事务号。"
  def set_simulation_windows(server, boxes),
    do: VoxelRegion.World.PageLoad.call(server, {:simulation_windows, boxes})

  @doc "流异步发布窗口集合；World 接纳后以 request 回执，流无需同步等待 World。"
  def request_simulation_windows(server, boxes, request) do
    send(server, {:simulation_windows, self(), boxes, request})
    :ok
  end

  @doc "跨 WorldShard 切窗时摘除指定订阅者的 canonical 订阅与发送进程并清空其模拟窗口；可选携带回执目标与引用供切窗工作进程同步屏障。"
  def unsubscribe_canonical(server, subscriber_pid, reply_to \\ nil, ref \\ nil)
      when is_pid(subscriber_pid) do
    send(server, {:unsubscribe_canonical, subscriber_pid, reply_to, ref})
    :ok
  end

  @doc "接缝接纳以启动时固定的内容版本为界，不能按当前驻留页猜测是否有 Fine。"
  def admit_island_seam(server), do: VoxelRegion.World.PageLoad.call(server, :admit_island_seam)

  @doc "唯一 canonical authority 的 PID，供区域视图共享世界身份。"
  def authority_ref(server \\ @name) do
    # 进程身份来自 OTP 注册表，不读取世界真值；不能排在碰撞快照等重计算后面。
    case GenServer.whereis(server) do
      {name, remote} -> :erpc.call(remote, GenServer, :whereis, [name])
      pid -> pid
    end
  end

  @doc "查询当前 WorldShard 的分片元数据（`shard_id`、`shard_code`、`shard_bounds`、`max_sync_level`、`seq`、`halo_heat_ledger`、`halo_pending_liquid`）。"
  def shard_info(server \\ @name), do: VoxelRegion.World.PageLoad.call(server, :shard_info)

  @doc "登记相邻分片 Halo 对端（支持启动后动态互连）。"
  def register_halo_peer(server, peer_shard_id, peer_spec),
    do: VoxelRegion.World.PageLoad.call(server, {:register_halo_peer, peer_shard_id, peer_spec})

  @doc "跨缝热传导/热辐射通量投递（同 `flux_id` 幂等，返回 `{:ok, :applied | :replayed}`）。"
  def deliver_halo_heat_flux(server, flux_id, target_cell, delta_j, source_temp_k),
    do:
      VoxelRegion.World.PageLoad.call(
        server,
        {:halo_heat_flux, flux_id, target_cell, delta_j, source_temp_k}
      )

  @doc "发起跨缝液体质量与相态焓守恒转移（异步投递至邻片，拒收自动退回）。"
  def transfer_halo_liquid(server, peer, flux_id, from_cell, to_cell, material, units),
    do:
      VoxelRegion.World.PageLoad.call(
        server,
        {:halo_liquid_transfer_send, peer, flux_id, from_cell, to_cell, material, units}
      )

  @doc "查询某宏格当前液体 `{units, phase_energy_j}`（供守恒校验与观测）。"
  def halo_liquid_state(server, cell),
    do: VoxelRegion.World.PageLoad.call(server, {:halo_liquid_state, cell})

  @doc "发射单个有界陨石；返回结构身份，实际命中由投射物拍裁决。"
  def launch_meteor(server, spec),
    do: VoxelRegion.World.PageLoad.call(server, {:launch_meteor, spec})

  @doc "载荷缓存与生成统计，以及区域基底、稀疏增量、refined 宏格和 instance 数量；entries 指缓存条目数。"
  def stats(server \\ @name, timeout \\ 5_000),
    do: VoxelRegion.World.PageLoad.call(server, :stats, timeout)

  @doc "`POST /voxel/regions` 的整个请求 → 应答 iodata。"
  def serve(server \\ @name, request) when is_binary(request) do
    case Codec.decode_request(request) do
      {:ok, client_version, items} ->
        if Enum.all?(items, &valid_request_item?/1) do
          {cv, hits, misses} =
            VoxelRegion.World.PageLoad.call(
              server,
              {:serve_cached, client_version, items},
              60_000
            )

          if misses == [] do
            replies = for {_, idx} <- Enum.with_index(items), do: Map.fetch!(hits, idx)
            {:ok, Codec.encode_reply(cv, replies)}
          else
            # 浏览批量请求按小批准备页与来源，避免单次 32 区 HTTP 浏览拼出 170+ 页巨型装页任务长期阻塞同区玩家滑窗。
            case Enum.reduce_while(Enum.chunk_every(misses, 8), {:ok, hits}, fn batch,
                                                                                {:ok, acc} ->
                   batch_keys = Enum.map(batch, fn {_, item} -> {item.level, item.region} end)

                   case prepare(server, batch_keys, fn token ->
                          Enum.reduce_while(batch, {:ok, acc}, fn {idx, item}, {:ok, inner} ->
                            case VoxelRegion.World.PageLoad.call(
                                   server,
                                   {:serve_item, token, client_version, item},
                                   60_000
                                 ) do
                              {:ok, job} ->
                                case VoxelRegion.World.Payloads.encode_reply(job) do
                                  {:error, _} = error ->
                                    {:halt, error}

                                  {reply, cache} ->
                                    :ok =
                                      VoxelRegion.World.PageLoad.call(
                                        server,
                                        {:serve_result, token, job.cache_ref, item, cache,
                                         elem(reply, 0)},
                                        60_000
                                      )

                                    {:cont, {:ok, Map.put(inner, idx, reply)}}
                                end

                              {:error, _} = error ->
                                {:halt, error}
                            end
                          end)
                        end) do
                     {:ok, next_acc} -> {:cont, {:ok, next_acc}}
                     error -> {:halt, error}
                   end
                 end) do
              {:ok, merged} ->
                replies = for {_, idx} <- Enum.with_index(items), do: Map.fetch!(merged, idx)
                {:ok, Codec.encode_reply(cv, replies)}

              error ->
                error
            end
          end
        else
          {:error, :invalid_request}
        end

      error ->
        error
    end
  end

  defp valid_request_item?(%{level: level, region: region}) when level in 0..@max_level do
    step = 1 <<< level

    Edits.valid_region?(region, step)
  end

  defp valid_request_item?(_), do: false

  # 冷 miss 的 baseline 在调用方进程并发物化到磁盘缓存；结果不看——World 读时缺失就是 missing、损坏就是错误，语义不变。
  defp prepare(server, keys, operation) do
    # 多人加入的快照共用此 mailbox；前置查询沿用后续快照的等待时限，
    # 避免 20 人实验中正常排队被默认 5 秒超时截断。
    with {token, source, source_state, missing} <-
           VoxelRegion.World.PageLoad.call(server, {:prepare, Enum.uniq(keys)}, 300_000) do
      try do
        Logger.info(
          "voxel_source_return caller=#{inspect(self())} at_us=#{System.system_time(:microsecond)} missing=#{length(missing)}"
        )

        ensure_source(source, source_state, missing)

        with :ok <- adopt_prepared(server, token, keys, missing) do
          if is_function(operation, 1), do: operation.(token), else: operation.()
        end
      after
        GenServer.cast(server, {:release_preparation, token, self()})
      end
    end
  end

  defp adopt_prepared(_, _, _, []), do: :ok

  defp adopt_prepared(server, token, keys, _) do
    VoxelRegion.World.PageLoad.call(server, {:adopt_liquid, token, liquid_regions(keys)}, 300_000)
  end

  defp liquid_regions(keys), do: Enum.uniq(for {0, region} <- keys, do: region)

  defp ensure_source(source, source_state, missing) do
    default_concurrency = max(1, min(div(System.schedulers_online(), 2), 4))

    missing
    |> Task.async_stream(
      fn {level, region} ->
        # 重计算世界生成由各 Store 在 generate_locked 内经 ServeGate 限流；均匀区与命中磁盘缓存的检查直接放行。
        source.ensure(source_state, level, region)
      end,
      max_concurrency:
        Application.get_env(:voxel_region, :generation_concurrency, default_concurrency),
      ordered: false,
      timeout: :infinity
    )
    |> Stream.run()
  end

  # 刷新姿态可能带来新的来源键。下一轮令牌已在 World 登记后才释放上一轮。
  defp prepared_intent(server, message) do
    case intent_actor_cid(message) do
      cid when is_integer(cid) and cid > 0 ->
        CharacterBridge.call_with_ctx(server, cid, fn
          {:with_character_ctx, ^cid, ctx} ->
            wrapped = {:with_character_ctx, cid, ctx, message}
            result = VoxelRegion.World.PageLoad.call(server, {:prepare_intent, wrapped}, 300_000)
            finish_preparation(server, wrapped, result)

          :local ->
            result = VoxelRegion.World.PageLoad.call(server, {:prepare_intent, message}, 300_000)
            finish_preparation(server, message, result)
        end)

      _ ->
        result = VoxelRegion.World.PageLoad.call(server, {:prepare_intent, message}, 300_000)
        finish_preparation(server, message, result)
    end
  end

  defp intent_actor_cid({tag, actor, _req})
       when tag in [:tool_intent, :production_intent, :blueprint_action_intent],
       do: CharacterBridge.extract_cid(actor)

  defp intent_actor_cid(_), do: nil

  defp finish_preparation(
         server,
         message,
         {:prepare, token, source, view, needs, missing, undecoded}
       ) do
    result =
      try do
        ensure_source(source, view, missing)
        decoded = decode_sources(source, view, undecoded)

        VoxelRegion.World.PageLoad.call(
          server,
          {:prepared_intent, needs, message, decoded},
          300_000
        )
      after
        GenServer.cast(server, {:release_preparation, token, self()})
      end

    finish_preparation(server, message, result)
  end

  defp finish_preparation(_, _, result), do: result

  # 来源载荷按内容版本不可变：L1+ 归约要读的冷区域在调用方解码，World 只接纳结果；读不到的仍由 World 按原语义处理。
  defp decode_sources(source, source_state, keys) do
    keys
    |> Task.async_stream(
      fn {level, region} = key ->
        # source.read 在闸外执行（冷生成由 Store 自限流），避免与 ServeGate 嵌套死锁；仅重解码占闸。
        with {:ok, bytes, _header} <- source.read(source_state, level, region),
             {:ok, payload} <- VoxelRegion.ServeGate.run(fn -> Payload.decode(bytes) end),
             do: {:decoded, key, payload}
      end,
      ordered: false,
      timeout: :infinity
    )
    |> Enum.flat_map(fn
      {:ok, {:decoded, key, payload}} -> [{key, payload}]
      _ -> []
    end)
  end

  @doc "运维的单格原始编辑（主体 `:operator`，不受保护区约束）：`{:ok, seq}`（no-op 时是当前 seq）/ `{:error, reason}`。"
  def apply_edit(server \\ @name, coord, material),
    do: apply_edit(server, :operator, coord, material)

  @doc """
  以指定主体做单格原始编辑；谁能做、能改哪些格由 `VoxelRegion.Access` 判定（玩家角色一律拒绝）。
  无权的主体在装页准备之前就拒绝：注定被拒的请求不读页、不触发来源生成。
  """
  def apply_edit(server, principal, {_, _, _} = coord, material)
      when is_integer(material) and material >= 0 and material <= 255 do
    cond do
      not Edits.valid_edit_coord?(coord) ->
        {:error, :invalid_coordinate}

      (denied = Access.authorize(principal, :raw_edit)) != :ok ->
        denied

      true ->
        prepare(server, Edits.edit_keys([coord]), fn ->
          VoxelRegion.World.PageLoad.call(
            server,
            {:apply_edit, principal, coord, material},
            60_000
          )
        end)
    end
  end

  @doc "按角色地块权限在空宏格内落体，返回本次实际写入序号；与运维原始编辑隔离。"
  def place_core(server, actor, coord, material) do
    if Edits.valid_edit_coord?(coord) do
      principal = Access.character_principal(actor)

      prepare(server, Edits.edit_keys([coord]), fn ->
        VoxelRegion.World.PageLoad.call(server, {:place_core, principal, coord, material}, 60_000)
      end)
    else
      {:error, :invalid_coordinate}
    end
  end

  # 读整张属性表的维护入口：有前缀时先装全部有行的页（M2b），等装页而不用 5 s 默认超时。
  def publish_properties(server, path) do
    catalog = Damage.load(path)

    with :ok <- CharacterBridge.check_catalog_items_compatible(server, catalog) do
      VoxelRegion.World.PageLoad.call(server, {:publish_properties, catalog}, 300_000)
    end
  end

  @doc "全局系统作者入口：从明确的旧目录升级可玩参数，保留实例存量并记录热参考重标。"
  def publish_parameters(server, path, expected_digest) do
    catalog = Damage.load(path)

    with :ok <- CharacterBridge.check_catalog_items_compatible(server, catalog) do
      VoxelRegion.World.PageLoad.call(
        server,
        {:publish_parameters, catalog, expected_digest},
        300_000
      )
    end
  end

  @doc "只测试作者入口：从资产导出的实验参数启动有限供能热源；不开放给 Gate 玩家意图。"
  def thermal_experiment(server, path) do
    with {:ok, raw} <- File.read(path),
         {:ok, experiment} <- Jason.decode(raw),
         :ok <- validate_thermal_experiment(experiment) do
      VoxelRegion.World.PageLoad.call(server, {:thermal_experiment, experiment}, 300_000)
    end
  end

  defp validate_thermal_experiment(%{
         "classification" => "Test-only",
         "power_w" => power_w,
         "energy_j" => energy_j,
         "source_macro" => [x, y, z]
       })
       when is_number(power_w) and power_w > 0 and is_number(energy_j) and energy_j > 0 and
              is_integer(x) and is_integer(y) and is_integer(z),
       do: :ok

  defp validate_thermal_experiment(_), do: {:error, :invalid_thermal_experiment}

  defp valid_thermal_config?(config) do
    is_number(config["ambient_kelvin"]) and config["ambient_kelvin"] > 0 and
      is_number(config["environment_w_per_m2_k"]) and config["environment_w_per_m2_k"] > 0 and
      is_number(config["tolerance_kelvin"]) and config["tolerance_kelvin"] > 0 and
      Catalogs.radiation_config?(config) and VoxelRegion.Climate.valid?(config)
  end

  defp valid_thermal_target?(state, %{granularity: 0, material: material}) do
    case Map.get(state.properties.materials, material) do
      %{"heat_capacity_per_macro" => c} when is_number(c) and c > 0 -> true
      _ -> false
    end
  end

  defp valid_thermal_target?(_state, _target), do: false

  @doc "只测试作者入口：一次安装有限液盆初态，先于玩家操作，不作补给源。"
  def liquid_experiment(server, path) do
    with {:ok, raw} <- File.read(path),
         {:ok, data} <- Jason.decode(raw),
         {:ok, edits} <- parse_liquid_experiment(data) do
      prepare(server, Edits.edit_keys(Enum.map(edits, &elem(&1, 0))), fn ->
        VoxelRegion.World.PageLoad.call(server, {:liquid_experiment, edits}, 300_000)
      end)
    end
  end

  defp parse_liquid_experiment(%{"deposits" => deposits}) when is_list(deposits) do
    Enum.reduce_while(deposits, {:ok, []}, fn
      %{"macro" => [x, y, z], "material" => material}, {:ok, acc}
      when is_integer(x) and is_integer(y) and is_integer(z) and is_integer(material) ->
        cell = {x, y, z}

        if Edits.valid_edit_coord?(cell),
          do: {:cont, {:ok, [{cell, material} | acc]}},
          else: {:halt, {:error, :invalid_liquid_experiment}}

      _, _ ->
        {:halt, {:error, :invalid_liquid_experiment}}
    end)
    |> case do
      {:ok, edits} -> {:ok, Enum.reverse(edits)}
      error -> error
    end
  end

  defp parse_liquid_experiment(_), do: {:error, :invalid_liquid_experiment}

  @doc """
  全局系统作者入口：一笔事务写入受保护区域 `[%{holder, min: {x, z}, max: {x, z}}]`（闭区间宏格，y 不限），
  holder 为 `:reserved`、`{:character, cid}`、`{:guild, org_id}` 或 `{:order, org_id}`，可选 `lifecycle: :active | :frozen_grace`；
  与既有区域或彼此重叠时整体拒绝。不经 Gate 暴露。
  """
  def author_regions(server, regions) do
    if valid_author_regions?(regions),
      do: VoxelRegion.World.PageLoad.call(server, {:author_regions, regions}, 300_000),
      else: {:error, :invalid_region}
  end

  @doc """
  全局系统角色意图（Sov-3）：持 `:claim_guild_plot` 权限的公会成员在允许分区内以公会名义圈定 32 m 对齐的 `{:guild, guild_id}` 保护区。
  """
  def claim_guild_region(server, actor, min_xz, max_xz, opts \\ []) do
    VoxelRegion.World.PageLoad.call(
      server,
      {:claim_guild_region, actor, min_xz, max_xz, opts},
      300_000
    )
  end

  @doc """
  全局系统角色意图：全服统一 32 m × 32 m 归属单位拼接认领（支持个人 `:character` 与公会 `:guild` 一次认领任意非方形单位格集合）。
  可选 authorizer 回调与世界原有政策同时生效，任一拒绝即不提交。
  """
  def claim_units(server, actor, holder_kind, unit_coords, opts \\ []) do
    VoxelRegion.World.PageLoad.call(
      server,
      {:claim_units, actor, holder_kind, unit_coords, opts},
      300_000
    )
  end

  @doc "全局系统角色意图：按 32 m 标准归属单位释放已持有的单格或多格领地（冻结宽限期禁止普通释放）。"
  def release_units(server, actor, holder_kind, unit_coords) do
    VoxelRegion.World.PageLoad.call(
      server,
      {:release_units, actor, holder_kind, unit_coords},
      300_000
    )
  end

  @doc """
  全局系统维护（Sov-5）：将命中指定矩形集合或区域 ID 的活跃玩家/公会保护区切入 `:frozen_grace` 冻结宽限期；
  系统保留区（`:reserved`）与中立公共行会飞地（`{:order, _}`）永不冻结。
  """
  def freeze_protection_regions(server, targets, opts \\ []) when is_list(targets) do
    VoxelRegion.World.PageLoad.call(
      server,
      {:freeze_protection_regions, targets, opts},
      300_000
    )
  end

  @doc "全局系统维护（Sov-5）：将 `:frozen_grace` 保护区解冻恢复为 `:active`（新主权方续租 / 补缴欠费）。"
  def unfreeze_protection_region(server, region_id) do
    VoxelRegion.World.PageLoad.call(server, {:unfreeze_protection_region, region_id}, 300_000)
  end

  @doc "全局系统只读查询（Sov-5）：计算处于 `:frozen_grace` 的保护区紧凑 3D 导出盒（供 `parcel_export/2` 打包 VXPL）。"
  def inspect_frozen_box(server, region_id, opts \\ []) do
    VoxelRegion.World.PageLoad.call(server, {:inspect_frozen_box, region_id, opts}, 300_000)
  end

  @doc "全局系统维护（Sov-5）：在 VXPL 安全入库后将冻结地块恢复自然基线并释放保护区占用。"
  def release_frozen_region(server, region_id, box, opts \\ []) do
    VoxelRegion.World.PageLoad.call(
      server,
      {:release_frozen_region, region_id, box, opts},
      300_000
    )
  end

  defp valid_author_regions?(regions) when is_list(regions) and regions != [] do
    Enum.all?(regions, fn
      %{holder: holder, min: {min_x, min_z}, max: {max_x, max_z}} = r
      when is_integer(min_x) and is_integer(min_z) and is_integer(max_x) and is_integer(max_z) ->
        lifecycle = Map.get(r, :lifecycle, :active)

        (holder == :reserved or
           match?({:character, cid} when is_integer(cid) and cid > 0, holder) or
           match?({:guild, org_id} when is_integer(org_id) and org_id > 0, holder) or
           match?({:order, org_id} when is_integer(org_id) and org_id > 0, holder)) and
          lifecycle in [:active, :frozen_grace] and
          min_x <= max_x and min_z <= max_z

      _ ->
        false
    end)
  end

  defp valid_author_regions?(_), do: false

  @doc "角色余额与空间序号在同一次 World 调用中读取。"
  def material_balances(server, cid),
    do: VoxelRegion.World.PageLoad.call(server, {:material_balances, cid}, 300_000)

  @doc """
  全局系统功能（只读）：角色此刻能吃一份、能合成一次的材料——进食（action 5）与合成（action 4）的可行性门槛由 World
  只定义一次（`VoxelRegion.World.Production.consumable/3`、`craftable/3`），提交与本查询用同一组判定，调用方不再自己镜像。
  返回 `%{seq:, eat: [%{material:, name:, units:}], craft: [%{material:, name:, inputs: [%{material:, units:}], units:}]}`
  （材料号升序；`name` 是目录 `display_name` 或 nil；进食 `units` 是一份，合成 `inputs` 按配方原序、`units` 是一次的产物）。
  只读内存里的余额与目录，不装页；等待时限同本模块其它只读目录入口（`PageLoad.call/3` 的缺省）。
  执行时 World 仍按提交那一刻重新裁决。
  """
  def production_options(server, cid) do
    CharacterBridge.call_with_ctx(server, cid, fn
      {:with_character_ctx, ^cid, ctx} ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:with_character_ctx, cid, ctx, {:production_options, cid}}
        )

      :local ->
        VoxelRegion.World.PageLoad.call(server, {:production_options, cid})
    end)
  end

  @doc """
  全局系统功能（只读）：`cells` 里角色 `cid` 不能改的宏格（在保护区内、区域不归它持有），保持输入顺序。判定与写意图提交时
  同一个函数（`VoxelRegion.Access.writable?/3`，主体 `{:character, cid}`）；保护区常驻内存，不装页。
  调用方：NPC 路线查询（`NpcServer.Route`）判断哪些格敲不动、放不了；执行时 World 仍按提交那一刻重新裁决。
  """
  def protected_cells(server, cid, cells),
    do: VoxelRegion.World.PageLoad.call(server, {:protected_cells, cid, cells})

  @doc "授权供料经同一领域计算初始化焓与完整度，按角色及来源幂等。"
  def material_supply(server, cid, supply_id, quantities) do
    VoxelRegion.World.PageLoad.call(
      server,
      {:material_supply, cid, supply_id, quantities},
      300_000
    )
  end

  @doc "返回当前已接纳属性目录的发布原文。"
  def property_catalog_bytes(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :property_catalog_bytes)

  @doc "只读解析成品消耗规格，供角色持有方预检。"
  def inspect_consumable(server, item_id, slots),
    do: VoxelRegion.World.PageLoad.call(server, {:inspect_consumable, item_id, slots})

  @doc "原子消费一件物品并生成身体收据；提供预检规格时拒绝已换版的设计。"
  def consume_item(server, cid, item_id, slots, expected \\ nil) do
    case CharacterBridge.mode(server) do
      {:pg, meta} ->
        CharacterBridge.consume_item(meta, cid, item_id, slots, expected)

      :local ->
        VoxelRegion.World.PageLoad.call(server, {:consume_item, cid, item_id, slots, expected})
    end
  end

  @doc "读取权威装备面板；在线 Gate 可随查询订阅库存失效。"
  def equipment_state(server, cid, gate \\ nil) do
    case CharacterBridge.mode(server) do
      {:pg, meta} -> CharacterBridge.equipment_state(meta, cid, gate)
      :local -> VoxelRegion.World.PageLoad.call(server, {:equipment_state, cid, gate})
    end
  end

  @doc "装备已持有的规范堆叠，不扣库。"
  def equip_item(server, cid, slot, item_id, slots) do
    case CharacterBridge.mode(server) do
      {:pg, meta} ->
        CharacterBridge.equipment_change(meta, cid, {:equip, slot, item_id, slots})

      :local ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:equipment_change, cid, {:equip, slot, item_id, slots}}
        )
    end
  end

  @doc "卸下指定槽位。"
  def unequip_item(server, cid, slot) do
    case CharacterBridge.mode(server) do
      {:pg, meta} ->
        CharacterBridge.equipment_change(meta, cid, {:unequip, slot})

      :local ->
        VoxelRegion.World.PageLoad.call(server, {:equipment_change, cid, {:unequip, slot}})
    end
  end

  @doc "清空角色装备。"
  def unequip_all(server, cid) do
    case CharacterBridge.mode(server) do
      {:pg, meta} -> CharacterBridge.equipment_change(meta, cid, :clear)
      :local -> VoxelRegion.World.PageLoad.call(server, {:equipment_change, cid, :clear})
    end
  end

  @doc "读取指定宏格的权威保护区持有者，野外返回 nil。"
  def protection_holder(server, cell),
    do: VoxelRegion.World.PageLoad.call(server, {:protection_holder, cell})

  @doc "查询攻守双方所在格是否受秩序飞地停战保护。"
  def enclave_truce?({:enclaves, tid}, from, to),
    do: Protection.enclave_truce?(:ets.lookup_element(tid, :combat_protection, 2), from, to)

  def enclave_truce?(server, from, to),
    do: VoxelRegion.World.PageLoad.call(server, {:enclave_truce?, from, to})

  @doc "Scene 装配时取得只读飞地索引，提交时不回调等待 Player 的 World 邮箱。"
  def combat_view(server), do: GenServer.call(server, :combat_view)

  @doc "全局系统功能（玩法闭环 P2）：查询角色当前持有的全部物品堆叠（含派生名与物性统计）。"
  def item_balances(server \\ @name, cid) do
    case CharacterBridge.mode(server) do
      {:pg, meta} -> CharacterBridge.item_balances(meta, cid)
      :local -> VoxelRegion.World.PageLoad.call(server, {:item_balances, cid})
    end
  end

  @doc "全局系统功能（玩法闭环 P2）：制作物品（校验槽选材、热锻台确认温度与材料余额，原子扣料加件）。"
  def craft_item(server \\ @name, actor, request) do
    case CharacterBridge.mode(server) do
      {:pg, meta} ->
        with {:ok, current} <- Tools.current_actor(actor),
             do: CharacterBridge.craft_item(meta, server, current, request)

      :local ->
        VoxelRegion.World.PageLoad.call(server, {:craft_item, actor, request}, 300_000)
    end
  end

  @doc "全局系统功能（玩法闭环 P2）：异步读条制作预检（Player 与测试统一入口）。"
  def prepare_craft(server \\ @name, key, actor, request),
    do: CharacterBridge.prepare_channel(server, :craft, key, actor, request)

  @doc "在预检选定的锻台上接入一件冷坯，热提交完成后给角色回 forge_ready。"
  def start_forge(server, key, actor, request) do
    send(server, {:start_forge, key, actor, request})
    :ok
  end

  @doc "中断本次热锻，已交换的显热留在原热账中。"
  def cancel_forge(server, key) do
    send(server, {:cancel_forge, key})
    :ok
  end

  @doc "全局系统功能（玩法闭环 P2）：异步读条制作提交（Player 与测试统一入口）。"
  def commit_craft(server \\ @name, key, actor, request),
    do: CharacterBridge.commit_channel(server, :craft, key, actor, request)

  @doc "异步读条开始统一入口（`:craft` / `:sort` / `:beacon`）。"
  def prepare_channel(server \\ @name, kind, key, actor, request),
    do: CharacterBridge.prepare_channel(server, kind, key, actor, request)

  @doc "异步读条提交统一入口（`:craft` / `:sort` / `:beacon`）。"
  def commit_channel(server \\ @name, kind, key, actor, request),
    do: CharacterBridge.commit_channel(server, kind, key, actor, request)

  @doc "地脉透视按权威脚点扫描基础矿格，忽略客户端传入的中心。"
  def prospect(server, actor, _client_origin \\ nil) do
    with {:ok, current} <- Tools.current_actor(actor) do
      VoxelRegion.World.PageLoad.call(
        server,
        {:prospect, current.cid, current.feet}
      )
    end
  end

  @doc "全局系统功能（玩法闭环 P3）：由蓝图原发布者设置免费公开或维尔收费授权策略。"
  def set_prefab_license(server \\ @name, actor, prefab_id, mode, price) do
    case CharacterBridge.mode(server) do
      {:pg, meta} ->
        CharacterBridge.set_prefab_license(meta, server, actor, prefab_id, mode, price)

      :local ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:set_prefab_license, actor, prefab_id, mode, price}
        )
    end
  end

  @doc "全局系统功能（玩法闭环 P3）：只读查询某蓝图的授权模式、价格及角色是否已获授权。"
  def prefab_license_status(server \\ @name, prefab_id, cid) do
    case CharacterBridge.mode(server) do
      {:pg, _meta} -> CharacterBridge.prefab_license_status(server, prefab_id, cid)
      :local -> VoxelRegion.World.PageLoad.call(server, {:prefab_license_status, prefab_id, cid})
    end
  end

  @doc """
  全局系统作者入口：按显式宏格列表以 `:operator` 身份批量设置有限液体（满容量或排干归零），
  复用唯一 `Liquids.commit_liquid/4` 链路（数量、相态焓、日志、边界剪枝唤醒）；不经 Gate 暴露。
  """
  def apply_liquid_cells(server \\ @name, cell_modes, material \\ 21)

  def apply_liquid_cells(server, [], material) when is_integer(material) do
    VoxelRegion.World.PageLoad.call(server, {:apply_liquid_cells, [], material}, 300_000)
  end

  def apply_liquid_cells(server, cell_modes, material)
      when is_list(cell_modes) and is_integer(material) do
    prepare(server, Edits.edit_keys(Enum.map(cell_modes, &elem(&1, 0))), fn ->
      VoxelRegion.World.PageLoad.call(
        server,
        {:apply_liquid_cells, cell_modes, material},
        300_000
      )
    end)
  end

  @doc """
  只测试作者注水入口（与 `material_supply/4` 同类，不经 Gate、不进分发）：从 seed 宏格六邻洪泛液体可进入的开放格
  （空气、同种液体、地面花草；y ≤ level_y、液体计算域内、不跨受保护区域持有者，且角色可在其中建造），全部灌满到单格容量。
  按实际注入量从角色库存扣 material（库存相态焓随量搬入），不足整笔拒绝 `:insufficient_material`；洪泛超过
  `opts[:max_cells]`（默认 4096）拒绝 `:liquid_fill_too_large`。一笔正常液体提交（数量、相态、余额、日志）；
  同角色同 key 只执行一次，重试返回原回执 `{:ok, %{seq, material, units, cells}}`。
  `opts[:timeout]` 控制本次裁决等待（默认 300 秒）；超时仅取消未接纳的装页等待，已提交结果仍按 key 查询。
  """
  def liquid_fill(server, cid, key, material, seed, level_y, opts \\ []) do
    prepare(server, Edits.edit_keys([seed]), fn ->
      msg = {:liquid_fill, cid, key, material, seed, level_y, Keyword.get(opts, :max_cells, 4096)}
      timeout = Keyword.get(opts, :timeout, 300_000)

      if is_integer(cid) and cid > 0 do
        CharacterBridge.call_with_ctx(server, cid, fn
          {:with_character_ctx, ^cid, ctx} ->
            VoxelRegion.World.PageLoad.call(server, {:with_character_ctx, cid, ctx, msg}, timeout)

          :local ->
            VoxelRegion.World.PageLoad.call(server, msg, timeout)
        end)
      else
        VoxelRegion.World.PageLoad.call(server, msg, timeout)
      end
    end)
  end

  @doc """
  只测试 GM 施工工具（`VoxelRegion.World.Gm`，不进分发，部署显式开启才可用）：op 为 `:clear`（%{box, precision, instances}）、
  `:fill`（%{box, material, precision}）、`:liquid_fill`（%{seed, level_y, material}）、`:drain`（%{box, material 可省}）、`:move_instance`
  （%{instance, anchor, orientation}）、`:recolor`（%{from, to, box 或 cells}，未细化无归属无附件的实体宏格原位换料）。
  每次一笔正常 World 提交；同 key 只执行一次，返回 `{:ok, 回执}`。
  """
  def gm(server \\ @name, key, op, args)

  def gm(server, key, :move_instance, args) do
    case VoxelRegion.World.PageLoad.call(server, {:gm_prepare, key, args}, 300_000) do
      {:done, result} ->
        result

      {:ready, id} ->
        with {:ok, geometry} <- prefab_geometry(server, id),
             do:
               VoxelRegion.World.PageLoad.call(
                 server,
                 {:gm, key, :move_instance, args, geometry},
                 300_000
               )
    end
  end

  def gm(server, key, op, args) do
    keys =
      case op do
        op when op in [:clear, :fill] ->
          Edits.edit_keys(VoxelRegion.World.Gm.macros(args))

        :recolor ->
          case VoxelRegion.World.Gm.recolor_cells(args) do
            {:ok, cells} -> Edits.edit_keys(cells)
            {:error, _} -> []
          end

        :liquid_fill ->
          Edits.edit_keys([args.seed])

        _ ->
          []
      end

    prepare(server, keys, fn ->
      VoxelRegion.World.PageLoad.call(server, {:gm, key, op, args}, 300_000)
    end)
  end

  @doc """
  全局系统维护：导出半开宏格盒 `{lo, hi}` 的完整 L0 地块（`VoxelRegion.World.Parcel`）。
  只经 release rpc 调用；返回 `{:ok, parcel}` 或拒绝原因。
  """
  def parcel_export(server \\ @name, box) do
    with {:ok, parcel, ids} <-
           VoxelRegion.World.PageLoad.call(server, {:parcel_export, box}, :infinity),
         {:ok, definitions} <-
           VoxelRegion.World.PageLoad.call(
             server,
             {:prefab_request, {:definitions, ids}},
             300_000
           ),
         do: {:ok, %{parcel | definitions: definitions}}
  end

  @doc """
  全局系统维护：把地块整体平移整米 delta 后装入本世界，一笔正常提交；同 key 只装一次，返回 `{:ok, 回执}`。
  可选 `opts[:expected_base_fingerprint]` 在同一提交点原子校验目标盒当前内容指纹（CAS，忽略盒外活动）。
  维护安装不允许触及保护区。在线重摆仅由 PlotProtection 传入 vault_holder，提交时校验全域归属。
  """
  def parcel_install(server \\ @name, key, parcel, delta, opts \\ []) do
    case VoxelRegion.World.PageLoad.call(server, {:parcel_prepare, key}) do
      {:done, {:ok, receipt}} ->
        if Keyword.get(opts, :return_post_state, false) do
          {:ok, Map.put(receipt, :replayed, true)}
        else
          {:ok, receipt}
        end

      {:done, result} ->
        result

      :ready ->
        with {:ok, definitions} <-
               VoxelRegion.World.PageLoad.call(
                 server,
                 {:prefab_request, {:import, parcel.definitions}},
                 300_000
               ),
             do:
               VoxelRegion.World.PageLoad.call(
                 server,
                 {:parcel_install, key, parcel, delta, definitions, opts},
                 :infinity
               )
    end
  end

  @doc """
  全局系统维护：主世界高空航道三维稀疏障碍拆除（`VoxelRegion.World.AirwayClearance`）。
  浮空岛落位新锚点前由调度器以 `:operator` 权限调用；同 `key` 幂等防重，返回 `{:ok, 回执}`。
  只经编排层或维护入口调用，不接 Gate。
  """
  def clear_airway(server \\ @name, key, island, step, opts \\ []),
    do: VoxelRegion.World.PageLoad.call(server, {:clear_airway, key, island, step, opts}, 300_000)

  @doc """
  全局系统维护：安装一座传送信标的记录（`VoxelRegion.World.Beacons`）。record = `%{id, name, core, landing}`：
  core 为核心内一个微格坐标、须已是锚心石；landing 为落点探针（米）。同 key 只装一次，返回 `{:ok, 回执}`。
  信标几何经 prefab／地块入口先放好；本入口只写记录。维护窗口内经 release rpc 调用，不接 Gate。
  """
  def beacon_install(server \\ @name, key, record),
    do: VoxelRegion.World.PageLoad.call(server, {:beacon_install, key, record}, 300_000)

  @doc "全局系统功能：角色的信标目录（全部信标，各带是否已调谐），供 Gate 下发 0x87。多 WorldShard 时自动聚合主世界全部分片信标。"
  def beacon_directory(server \\ @name, cid) do
    servers = VoxelRegion.ShardRouter.all_shard_servers(server)

    if length(servers) <= 1 do
      single_shard_beacon_directory(server, cid)
    else
      servers
      |> Enum.flat_map(&single_shard_beacon_directory(&1, cid))
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(& &1.id)
    end
  end

  defp single_shard_beacon_directory(server, cid) do
    CharacterBridge.call_with_ctx(server, cid, fn
      {:with_character_ctx, ^cid, ctx} ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:with_character_ctx, cid, ctx, {:beacon_directory, cid}},
          300_000
        )

      :local ->
        VoxelRegion.World.PageLoad.call(server, {:beacon_directory, cid}, 300_000)
    end)
  end

  @doc "全局系统维护（Hello 69）：按 key 幂等安装物理服务锚点（核心格须为实心非空气体素）。"
  def service_anchor_install(server \\ @name, key, record),
    do: VoxelRegion.World.PageLoad.call(server, {:service_anchor_install, key, record}, 300_000)

  @doc "全局系统功能（Hello 69）：查询本世界全部完好（核心非空气）物理服务锚点目录。"
  def service_anchor_directory(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :service_anchor_directory, 300_000)

  @doc "在同一 World 调用读取目录并订阅锚点失效通知，订阅随接收进程退出而释放。"
  def service_anchor_directory(server, subscriber) when is_pid(subscriber),
    do: VoxelRegion.World.PageLoad.call(server, {:service_anchor_directory, subscriber}, 300_000)

  @doc "全局系统功能（F4）：校验本世界源信标完好且在交互距离内，供跨世界信标编排复用。"
  def beacon_check_source(server \\ @name, actor, beacon_id),
    do: VoxelRegion.World.PageLoad.call(server, {:beacon_check_source, actor, beacon_id}, 300_000)

  @doc "全局系统功能（F4）：校验本世界目的信标完好及调谐态，供跨世界信标编排复用。"
  def beacon_check_destination(server \\ @name, cid, beacon_id, opts \\ []) do
    CharacterBridge.call_with_ctx(server, cid, fn
      {:with_character_ctx, ^cid, ctx} ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:with_character_ctx, cid, ctx, {:beacon_check_destination, cid, beacon_id, opts}},
          300_000
        )

      :local ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:beacon_check_destination, cid, beacon_id, opts},
          300_000
        )
    end)
  end

  @doc """
  只读查询指定局部脚下坐标是否为有热容的未细分整宏格，并按本世界保护区判定角色写权；
  供浮空岛等外部实体域向主世界施法提供真实落脚点与本域保护裁决（不跨 World 提交事务）。
  """
  def footing_at(server, actor, {_, _, _} = local_feet),
    do: VoxelRegion.World.PageLoad.call(server, {:footing_at, actor, local_feet}, 60_000)

  @doc "全局系统功能：本次 World 回调内的指定角色余额与格占用投影；detail=:micro 增加细化格精确坐标，不读取热/液体模拟状态。"
  def material_snapshot(server, characters, cells, detail \\ :summary)
      when detail in [:summary, :micro] do
    prepare(server, Enum.uniq(Enum.map(cells, &{0, Canonical.region_of(&1)})), fn ->
      message =
        if detail == :summary,
          do: {:material_snapshot, characters, cells},
          else: {:material_snapshot, characters, cells, detail}

      VoxelRegion.World.PageLoad.call(server, message, 300_000)
    end)
  end

  @doc """
  全局系统功能：指定范围属性和有限液体数量取空间 seq，角色材料与相态在本回调内一次读取。
  box 沿既有 canonical 的 region 半开范围；不生成区域、不初始化模拟、不返回配置或缓存。
  thermal_accounting 是整个世界累计结算账；做守恒比较的调用方必须独占该世界。
  `timeout` 是本次调用的等待时限；超时只取消未接纳的装页等待，保持结果未知语义。
  """
  def simulation_snapshot(server, characters, box, timeout \\ 300_000),
    do: VoxelRegion.World.PageLoad.call(server, {:simulation_snapshot, characters, box}, timeout)

  @doc "读取一批已由感知入口限距的 canonical 射线；共享 World seq，不修改世界事务。独立附件未采样。"
  def sight_snapshot(server, origin, rays),
    do: VoxelRegion.World.PageLoad.call(server, {:sight_snapshot, origin, rays}, 300_000)

  @doc "按存活预制件实例的定义执行单格作业。"
  def blueprint_action_intent(server, actor, request) do
    if MmoContracts.BlueprintActions.intent?(request),
      do: prepared_intent(server, {:blueprint_action_intent, actor, request}),
      else: {:error, :invalid_blueprint_action}
  end

  @doc "普通角色查询或付费建造，复用世界事务。"
  def production_intent(server, actor, request) do
    if request.action == 4 or Edits.valid_edit_coord?(request.coord),
      do: prepared_intent(server, {:production_intent, actor, request}),
      else: {:error, :invalid_coordinate}
  end

  @doc "全局系统功能：附件经已鉴权角色进入原子世界事务。"
  def attachment_intent(server, actor, request) do
    slots = Attachments.footprint(request.kind, request.axis, request.anchor, request.size)
    cells = Attachments.macros(slots)

    if Enum.all?(cells, &Edits.valid_edit_coord?/1) do
      case VoxelRegion.World.PageLoad.call(server, {:tool_range, request.tool_id}, 300_000) do
        {:error, _} = error ->
          error

        range ->
          prepare(server, Tools.tool_regions(actor, range) ++ Edits.edit_keys(cells), fn ->
            cid = CharacterBridge.extract_cid(actor)

            if is_integer(cid) and cid > 0 do
              CharacterBridge.call_with_ctx(server, cid, fn
                {:with_character_ctx, ^cid, ctx} ->
                  VoxelRegion.World.PageLoad.call(
                    server,
                    {:with_character_ctx, cid, ctx, {:attachment_intent, actor, request}},
                    300_000
                  )

                :local ->
                  VoxelRegion.World.PageLoad.call(
                    server,
                    {:attachment_intent, actor, request},
                    300_000
                  )
              end)
            else
              VoxelRegion.World.PageLoad.call(
                server,
                {:attachment_intent, actor, request},
                300_000
              )
            end
          end)
      end
    else
      {:error, :invalid_coordinate}
    end
  end

  def tool_intent(server, actor, request) do
    started = System.monotonic_time(:microsecond)
    result = prepared_intent(server, {:tool_intent, actor, request})

    Logger.info(
      "voxel_tool_call request_id=#{request.request_id} node=#{node()} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
    )

    result
  end

  @doc "Global system：读取现有作者工具定义，人物作用不借用体素 HP 参数。"
  def tool_definition(server, id),
    do: VoxelRegion.World.PageLoad.call(server, {:tool_definition, id})

  @doc "异步停止旧 Player 的身体接触；同一 World 发出的既有 body_heat 先于 body_detached 到达。"
  def body_detach(server, cid, pid, ref), do: send(server, {:body_detach, cid, pid, ref})

  @doc "动量切片 3c（C4）：角色 owner 单向回报静止结构接触载荷（法向冲量、支撑拍数与体重）。"
  def structure_contact_load(server, cid, ref, loads) when is_map(loads),
    do: send(server, {:structure_contact_load, cid, ref, loads})

  @doc "人物工具作用的世界授权：复核遮挡与频率，同次返回装备倍率，探测返回中性倍率。"
  def body_tool(server, actor, request, distance) do
    prepare(server, Tools.tool_regions(actor, distance), fn ->
      cid = CharacterBridge.extract_cid(actor)

      if is_integer(cid) and cid > 0 do
        CharacterBridge.call_with_ctx(server, cid, fn
          {:with_character_ctx, ^cid, ctx} ->
            VoxelRegion.World.PageLoad.call(
              server,
              {:with_character_ctx, cid, ctx, {:body_tool, actor, request, distance}},
              300_000
            )

          :local ->
            VoxelRegion.World.PageLoad.call(
              server,
              {:body_tool, actor, request, distance},
              300_000
            )
        end)
      else
        VoxelRegion.World.PageLoad.call(server, {:body_tool, actor, request, distance}, 300_000)
      end
    end)
  end

  @doc """
  全局系统功能（魔法 v2，切片 3–4）：施法意图（0x82，程序为 IR v2）。action 0 = 报价（不改世界，回 0x83 v2 全字段）；
  1 = 施放。返回 `{:ok, %{seq, outcome, fail_step, caster}}`（outcome：nil 建成 / `:interrupted_omega` / `:interrupted_energy`，
  第 k 步中断也是一笔已提交事务，`fail_step` = k、建成为 0；切片 6 起前摇进行到第 k ≥ 1 步时被取消或打断，outcome 为
  `:interrupted_cancelled | :interrupted_moved | :interrupted_disrupted | :interrupted_wounded`，第一笔注能前取消或打断回
  `{:error, 同一原因}`）或 `{:error, reason}`（不扣能量、不改世界；数值检查违规为 `{:rejects, [检查名]}`，
  射线落空为 `:no_target`，报价超频为 `:quote_rate`；切片 7 的准入拒绝为 `:structure_quota`、`:flight_quota`、`:region_budget`，
  见 `VoxelRegion.World.MagicAdmission`）。结构建成后由热提交逐拍
  步进（`VoxelRegion.World.Structures`）。
  施放通过立即校验后先进入前摇，本调用在结算完成后才返回；前摇中同一施法者再施放立即返回 `{:error, :cast_too_soon}`。
  流程与结算口径见 `VoxelRegion.World.Casting`。
  """
  def spell_intent(server, actor, request) do
    VoxelRegion.World.PageLoad.call(server, {:spell_intent, actor, request}, 300_000)
  end

  @doc "只读查询当前角色眼点沿给定方向的本片首面，不锁定目标或消耗施法冷却。"
  def remote_surface_query(server, actor, request) do
    VoxelRegion.World.PageLoad.call(server, {:remote_surface_query, actor, request}, 300_000)
  end

  @doc """
  全局系统功能（魔法 v2 切片 7，决策稿 Q7-1）：玩家施法者在场变化，由角色 owner（Player）在会话就绪时推 `:present`、
  会话解除时推 `:absent`；调用进程即登记的会话 owner（World 监视它，退出即移出）。异步、无回复：在场只影响分区拥挤时的
  准入份额（`VoxelRegion.World.MagicAdmission`），World 不向 Scene 拉取（设计 §5.6）。NPC 不推送、不计入在场。
  """
  def caster_presence(server, cid, status) when status in [:present, :absent],
    do: send(server, {:caster_presence, cid, self(), status})

  @doc """
  全局系统功能：Player 持久化完 `food_cursors` 后回执 World 退休 `seq <= cursor_seq` 的进食收据，
  避免长期运行中 `food_receipts` 只增不减。异步、幂等。
  """
  def ack_food_receipts(server, cid, cursor_seq)
      when is_integer(cursor_seq) and cursor_seq > 0 do
    case CharacterBridge.mode(server) do
      {:pg, _meta} -> CharacterBridge.ack_food_receipts(cid, cursor_seq)
      :local -> send(server, {:food_receipt_ack, cid, cursor_seq})
    end
  end

  @doc "全局系统功能（魔法增量 1）：施法者状态（登录时下发一次）；世界未配置魔法目录时 `{:error, :magic_unavailable}`。"
  def caster_state(server, cid),
    do: VoxelRegion.World.PageLoad.call(server, {:caster_state, cid}, 300_000)

  @doc "仅供服务端 Player 在权威入场或跨图落地时投递。与身体同步保持同一发送方顺序。"
  def caster_map_entry(server, cid, episode_id, gate, identity) when is_pid(gate) do
    send(server, {:caster_map_entry, cid, episode_id, gate, identity})
  end

  @doc """
  全局系统功能：已加载魔法目录的 digest（目录文件字节的 sha256，0x82 请求的 catalog_digest 与它比对）；未配置魔法目录时
  nil。只读。玩家客户端从同一发布文件自算这个值；NPC Body 的执行进程在施放投递前用它填请求（能力库设计稿 §7.8）。
  """
  def magic_digest(server), do: VoxelRegion.World.PageLoad.call(server, :magic_digest, 300_000)

  @doc """
  全局系统功能（Hello 50 云端法术书）：校验咒语程序字节与当前魔法目录 digest 及 IR v2 / 签名合法性。
  只读，不读页、不修改世界状态。
  """
  @spec validate_spell_program(GenServer.server(), binary(), binary()) ::
          :ok | {:error, :magic_unavailable | :stale_magic_catalog | :invalid_program}
  def validate_spell_program(server, catalog_digest, program) do
    VoxelRegion.World.PageLoad.call(
      server,
      {:validate_spell_program, catalog_digest, program},
      300_000
    )
  end

  @doc """
  全局系统功能：由 World 有序出口发送登录施法者状态，和报价、结算及身体变化共用同一发送者。
  已加载魔法目录且该角色尚无施法者账时，先提交一笔开户一次性充能事务（`World.Casting.open_account/2`），
  所以这是写入口；只读查询用 `caster_state/2`。
  """
  def send_caster_state(server, cid, request_id, recipient),
    do:
      VoxelRegion.World.PageLoad.call(
        server,
        {:send_caster_state, cid, request_id, recipient},
        300_000
      )

  @doc "B6 玩家燃烧意图，复用 DamageInput 的目标、会话、射程与速率校验。"
  def combustion_intent(server, actor, request), do: tool_intent(server, actor, request)

  @doc """
  战斗重构 Phase 2：野怪重型冲击（如冲锋/吐息）对单个宏格的统一材料完整度入口。
  - 有产权/主权保护地块一律经 `Access` + `Protection` 拒绝（`{:error, :protected_region | :protected_region_frozen}`），零损伤；
  - 无主野外格复用 `VoxelRegion.Damage.amount/3` 扣减完整度，归零破毁且不发放采掘物料。
  """
  def wild_impact(server, mob_id, {_x, _y, _z} = macro_cell, impact_spec)
      when is_integer(mob_id) and is_map(impact_spec) do
    VoxelRegion.World.PageLoad.call(server, {:wild_impact, mob_id, macro_cell, impact_spec})
  end

  @doc "权威机构交互与会话订阅。"
  def mechanism_intent(server, actor, request),
    do: VoxelRegion.World.PageLoad.call(server, {:mechanism_intent, actor, request})

  @doc "读取全体活动机构的当前连续位姿和能量。"
  def mechanism_snapshot(server), do: VoxelRegion.World.PageLoad.call(server, :mechanism_snapshot)

  @doc "由角色权威通知机构订阅窗口切换。"
  def update_mechanism_window(server, gate, identity, box),
    do: send(server, {:mechanism_window, gate, identity, box})

  @doc "只读机构能源收支，含已退役装置。"
  def mechanism_accounting(server),
    do: VoxelRegion.World.PageLoad.call(server, :mechanism_accounting)

  @doc "从角色上下文或服务端指定的付款人绑定有限功率供能。"
  def mechanism_supply_link(server, actor, id, watts),
    do: VoxelRegion.World.PageLoad.call(server, {:mechanism_supply, actor, id, {:link, watts}})

  @doc "删除指定付款人的持久供能绑定。"
  def mechanism_supply_unlink(server, cid, id),
    do: VoxelRegion.World.PageLoad.call(server, {:mechanism_supply, cid, id, :unlink})

  def place_prefab(server \\ @name, definition_id, anchor, orientation) do
    with {:ok, geometry} <- prefab_geometry(server, definition_id),
         {:ok, _, macros} <-
           VoxelRegion.World.Prefabs.definition_cells(geometry, anchor, orientation) do
      keys = Payloads.region_keys(Enum.map(Mechanisms.preparation(geometry, macros), &{0, &1}))

      prepare(server, keys, fn ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:place_prefab, definition_id, anchor, orientation, geometry},
          300_000
        )
      end)
    end
  end

  @doc "玩家Prefab操作只准备所需id几何，最终身份/权限/余额仍由World裁决。"
  def prefab_intent(server, actor, kind, request) do
    with {:ok, geometry} <-
           if(kind == :voxel_prefab_remove_v1,
             do: {:ok, nil},
             else: prefab_geometry(server, request.definition_id)
           ) do
      cells =
        case kind do
          :voxel_prefab_place_v1 ->
            with {:ok, _, macros} <-
                   VoxelRegion.World.Prefabs.definition_cells(
                     geometry,
                     request.anchor,
                     request.orientation
                   ),
                 do: {:ok, macros}

          :voxel_prefab_remove_v1 ->
            instance_cells(server, request.instance_id)

          :voxel_prefab_replace_v1 ->
            VoxelRegion.World.PageLoad.call(
              server,
              {:replacement_cells, request.instance_id, geometry},
              300_000
            )
        end

      commit = fn ->
        cid = CharacterBridge.extract_cid(actor)

        auth_res =
          if kind in [:voxel_prefab_place_v1, :voxel_prefab_replace_v1] and
               match?({:pg, _}, CharacterBridge.mode(server)) do
            CharacterBridge.authorize_prefab_placement(server, actor, request.definition_id)
          else
            :ok
          end

        with :ok <- auth_res do
          if is_integer(cid) and cid > 0 do
            CharacterBridge.call_with_ctx(server, cid, fn
              {:with_character_ctx, ^cid, ctx} ->
                VoxelRegion.World.PageLoad.call(
                  server,
                  {:with_character_ctx, cid, ctx,
                   {:prefab_intent, actor, kind, request, geometry}},
                  300_000
                )

              :local ->
                VoxelRegion.World.PageLoad.call(
                  server,
                  {:prefab_intent, actor, kind, request, geometry},
                  300_000
                )
            end)
          else
            VoxelRegion.World.PageLoad.call(
              server,
              {:prefab_intent, actor, kind, request, geometry},
              300_000
            )
          end
        end
      end

      case cells do
        {:ok, cells} ->
          cells = Mechanisms.preparation(geometry, cells)
          prepare(server, Payloads.region_keys(Enum.map(cells, &{0, &1})), commit)

        # 预查格只决定要准备哪些页，不是裁决：实例已不存在时（如已成功拆除的同一请求重发）
        # 仍交 World 按 build_sessions 幂等重放或给出它自己的权威错误，不在 wrapper 先行拒绝。
        {:error, _} ->
          commit.()
      end
    else
      {:error, :definition_not_found} -> {:error, :unknown_prefab}
      error -> error
    end
  end

  @doc "城市规划出口 B 角色规范施工单元提交：按 `{project_id, plan_rev, unit_id}` 幂等结算并同笔持久化完工回执。"
  def city_unit_intent(server \\ @name, actor, key, unit)

  def city_unit_intent(server, actor, key, %{kind: :prefab} = unit) do
    with {:ok, geometry} <- prefab_geometry(server, unit.definition_id),
         {:ok, cells, _} <-
           VoxelRegion.World.Prefabs.definition_cells(
             geometry,
             unit.anchor_micro,
             unit.orientation
           ) do
      prepare(server, prefab_keys(cells), fn ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:city_unit_intent, actor, key, unit, geometry},
          300_000
        )
      end)
    end
  end

  def city_unit_intent(server, actor, key, %{kind: :edits, edits: edits} = unit) do
    coords = Enum.map(edits, &elem(&1, 0))

    if Enum.all?(coords, &Edits.valid_edit_coord?/1) do
      prepare(server, Edits.edit_keys(coords), fn ->
        VoxelRegion.World.PageLoad.call(
          server,
          {:city_unit_intent, actor, key, unit, nil},
          300_000
        )
      end)
    else
      {:error, :invalid_coordinate}
    end
  end

  def city_unit_intent(_server, _actor, _key, _unit), do: {:error, :invalid_city_unit}

  @doc "查询指定 `{project_id, plan_rev}` 在本 World 中全部已持久化完工回执，返回 `%{unit_id => receipt}`。"
  def city_unit_receipts(server \\ @name, project_id, plan_rev) do
    VoxelRegion.World.PageLoad.call(server, {:city_unit_receipts, project_id, plan_rev})
  end

  def remove_prefab(server \\ @name, instance_id),
    do: VoxelRegion.World.PageLoad.call(server, {:remove_prefab, instance_id}, 300_000)

  @doc "加载系统定义，按新清单更新可选根，保留旧定义供已放置实例引用。"
  def publish_prefabs(server \\ @name, path) do
    with {:ok, catalog, ids, roots} <- VoxelRegion.Prefab.Catalog.open_with_roots(path, nil) do
      VoxelRegion.World.PageLoad.call(server, {:publish_prefabs, {catalog, ids, roots}}, 300_000)
    end
  end

  @doc "按内容发布玩家蓝图，NPC 名称可空。系统定义不能由玩家认领。"
  def publish_prefab(server, actor, bytes, name \\ "") do
    with :ok <- Prefab.check_name(name),
         {:ok, id, geometry} <- compile_prefab(server, bytes),
         {:ok, ^id} = ok <-
           VoxelRegion.World.PageLoad.call(
             server,
             {:publish_prefab, actor, {id, bytes, geometry}, name},
             300_000
           ) do
      CharacterBridge.on_prefab_published(server, actor, id)
      ok
    end
  end

  def prefab_catalog(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :prefab_catalog)

  @doc "按id读取原VXPD字节，保留旧版本与内容身份。"
  def prefab_definition(server, id),
    do: VoxelRegion.World.PageLoad.call(server, {:prefab_request, {:definition, id}}, 300_000)

  @doc "按id准备本请求完整几何；目录不长期保存该结果。"
  def prefab_geometry(server, id),
    do: VoxelRegion.World.PageLoad.call(server, {:prefab_request, {:geometry, id}}, 300_000)

  @doc "只装草稿实际子闭包并沿原发布预算编译。"
  def compile_prefab(server, bytes),
    do: VoxelRegion.World.PageLoad.call(server, {:prefab_request, {:compile, bytes}}, 300_000)

  @doc "只装草稿实际子闭包并保留原预览诊断。"
  def preview_prefab(server, bytes),
    do: VoxelRegion.World.PageLoad.call(server, {:prefab_request, {:preview, bytes}}, 300_000)

  @doc "全局系统功能（D3-2）：按清单顺序列出系统根（cid 0），再按首次发布序列出玩家定义。"
  def published_prefabs(server \\ @name) do
    published_prefab_metadata(server)
    |> Enum.reduce_while([], fn row, rows ->
      case prefab_definition(server, row.id) do
        {:ok, bytes} -> {:cont, [{row.publisher, row.name, bytes} | rows]}
        error -> {:halt, error}
      end
    end)
    |> case do
      rows when is_list(rows) -> Enum.reverse(rows)
      error -> error
    end
  end

  @doc "发布元信息的薄投影，保留原顺序；不读取任何定义正文。"
  def published_prefab_metadata(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :published_prefab_metadata)

  def material_catalog(server \\ @name),
    do: VoxelRegion.World.PageLoad.call(server, :material_catalog)

  def replace_prefab(server \\ @name, instance_id, definition_id) do
    with {:ok, geometry} <- prefab_geometry(server, definition_id),
         {:ok, cells} <-
           VoxelRegion.World.PageLoad.call(
             server,
             {:replacement_cells, instance_id, geometry},
             300_000
           ) do
      cells = Mechanisms.preparation(geometry, cells)

      prepare(server, Payloads.region_keys(Enum.map(cells, &{0, &1})), fn ->
        VoxelRegion.World.PageLoad.call(server, {:replace_prefab, instance_id, geometry}, 300_000)
      end)
    end
  end

  def replacement_cells(server, instance_id, definition_id) do
    with {:ok, geometry} <- prefab_geometry(server, definition_id),
         do:
           VoxelRegion.World.PageLoad.call(
             server,
             {:replacement_cells, instance_id, geometry},
             300_000
           )
  end

  def prefab_cells(server, id, anchor, orientation) do
    with {:ok, geometry} <- prefab_geometry(server, id),
         {:ok, cells, _} <-
           VoxelRegion.World.Prefabs.definition_cells(geometry, anchor, orientation),
         do: {:ok, cells}
  end

  # 只带 id：内存里没有时经定位表装页（M2b），与其他装页入口同一等待时限。
  def instance_cells(server, id),
    do: VoxelRegion.World.PageLoad.call(server, {:instance_cells, id}, 300_000)

  defp prefab_keys(cells) do
    cells
    |> Prefabs.footprint_macros()
    |> Enum.map(&{0, &1})
    |> Payloads.region_keys()
    |> Enum.uniq()
  end

  def subscribe(server \\ @name, pid, have_seq, {{_, _, _}, {_, _, _}} = box, coarse_min_level) do
    VoxelRegion.World.PageLoad.call(server, {:subscribe, pid, have_seq, box, coarse_min_level})
  end

  def entries_after(server \\ @name, seq),
    do: VoxelRegion.World.PageLoad.call(server, {:entries_after, seq})

  @doc "返回 `seq` 之后仍保留在当前活跃前缀尾部的有序不可变 `CanonicalDelta`（供非流送 Scene 跨区移交补尾）。"
  def canonical_deltas_after(server \\ @name, seq) when is_integer(seq) and seq >= 0,
    do: VoxelRegion.World.PageLoad.call(server, {:canonical_deltas_after, seq})

  @doc "预备 canonical L0 来源，在同一 World 回合冻结观察切点并订阅后续全部事务；快照由发送进程组装。"
  def canonical_snapshot_and_subscribe(
        world_ref,
        l0_box,
        subscriber_pid,
        request_ref,
        include_chunks \\ true,
        opts \\ []
      ) do
    started = System.monotonic_time(:microsecond)

    Logger.info(
      "voxel_window_stage stage=prepare_start request=#{inspect(request_ref)} pid=#{inspect(self())} at_us=#{System.system_time(:microsecond)}"
    )

    prepare(world_ref, Enum.map(CollisionSource.regions(l0_box), &{0, &1}), fn token ->
      Logger.info(
        "voxel_window_stage stage=prepare_done request=#{inspect(request_ref)} pid=#{inspect(self())} at_us=#{System.system_time(:microsecond)} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
      )

      VoxelRegion.World.PageLoad.call(
        world_ref,
        {:canonical_snapshot, l0_box, subscriber_pid, request_ref, include_chunks, opts, token},
        300_000
      )
    end)
  end

  @doc "运维的多格原始编辑（主体 `:operator`）：原子提交，每级父格去重后规约。"
  def apply_edits(server \\ @name, edits), do: apply_edits(server, :operator, edits)

  @doc """
  以指定主体做多格原始编辑；授权见 `VoxelRegion.Access`（创世 NPC 传 `{:genesis, cid}`）。
  无权的主体在装页准备之前就拒绝（同 `apply_edit/4`）。
  """
  def apply_edits(server, principal, edits) do
    valid =
      Enum.all?(edits, fn
        {{_, _, _} = coord, _material} -> Edits.valid_edit_coord?(coord)
        _ -> false
      end)

    cond do
      not valid ->
        {:error, :invalid_coordinate}

      (denied = Access.authorize(principal, :raw_edit)) != :ok ->
        denied

      true ->
        prepare(server, Edits.edit_keys(Enum.map(edits, &elem(&1, 0))), fn ->
          VoxelRegion.World.PageLoad.call(server, {:apply_edits, principal, edits}, 300_000)
        end)
    end
  end

  @doc "压实完整前缀；覆盖调用时的事务序号且落盘后才回复，期间World继续处理后缀提交。"
  def compact(server \\ @name), do: VoxelRegion.World.PageLoad.call(server, :compact, 300_000)

  @doc """
  在 World 单线程消息回合内导出文件日志一致性快照（仅支持 `OverlayLog.File` 后端）。

  调用方应先完成 `compact/1`；本调用等待写回进程完成 `collect/4` 屏障后，在无并发追加写的状态下复制
  `overlay.log`、`overlay.log.checkpoint`、`pages.etf` 与 `prefabs/` 到 `target_dir`，返回 `{:ok, %{seq, files}}`。
  非文件日志后端显式返回 `{:error, :unsupported_log_backend}`。
  """
  @spec export_file_snapshot(GenServer.server(), Path.t()) ::
          {:ok, %{seq: non_neg_integer(), files: [String.t()]}} | {:error, term()}
  def export_file_snapshot(server \\ @name, target_dir) when is_binary(target_dir) do
    VoxelRegion.World.PageLoad.call(server, {:export_file_snapshot, target_dir}, 300_000)
  end

  @doc """
  离线/停机态将 `world_dir` 下的文件日志可变状态清空并按需从 `snapshot_dir` 恢复。

  调用方须先停止对应的 `VoxelRegion.World` 进程；`snapshot_dir` 为 `nil` 或不存在时仅清空可变文件，
  使世界重启后回退到干净基线模板。所有持久化文件名清单仅由 `VoxelRegion.World` 内部唯一维护。
  """
  @spec restore_file_snapshot(Path.t(), Path.t() | nil) ::
          {:ok, boolean()} | {:error, term()}
  def restore_file_snapshot(world_dir, snapshot_dir \\ nil) when is_binary(world_dir) do
    with :ok <- clear_file_snapshot_entries(world_dir) do
      if is_binary(snapshot_dir) and File.dir?(snapshot_dir) do
        case copy_snapshot_entries(snapshot_dir, world_dir) do
          {:ok, _} -> {:ok, true}
          {:error, reason} -> {:error, {:snapshot_restore_failed, reason}}
        end
      else
        {:ok, false}
      end
    end
  end

  @doc """
  全局系统维护：停服后一次性重建粗层，独占数据库与新 baseline 目录。

  仅供 release eval／离线工具调用；不启动 World、网络或模拟，不增加事务序号。
  opts 与 start_link/1 的存储、目录选项一致。新 L1–L5 baseline 须预先烘齐；
  返回重建统计。调用方必须保证没有其他 World 使用同一个日志库。
  """
  def rebuild_coarse(opts) do
    Task.async(fn ->
      {:ok, state} = restore(opts)

      # 离线重建读整个世界：有前缀时先装全部有行的页（同进程，装页入口与在线相同）。
      state = load_all(state)
      if state.checkpoint_timer, do: Process.cancel_timer(state.checkpoint_timer)
      VoxelRegion.World.CoarseRebuild.run(%{state | checkpoint_timer: nil})
    end)
    |> Task.await(:infinity)
  end

  defp load_all(%{resident: :all} = state), do: state

  defp load_all(%{log: {backend, handle}} = state) do
    pages =
      for {level, region, segment} <- backend.page_keys(handle),
          uniq: true,
          do:
            if(segment in VoxelRegion.World.Pages.fragment_codes(),
              do: {0, region},
              else: {level, region}
            )

    %{VoxelRegion.World.PageLoad.load_sync(state, [], pages, []) | resident: :all}
  end

  # ---- GenServer

  # 在线启动与离线维护共用同一个完整日志恢复入口；恢复本身不迁移真值、不唤醒模拟。
  defp restore(opts) do
    with {:ok, world_profile} <-
           resolve_world_profile(Keyword.get(opts, :world_profile), Keyword.get(opts, :world_id)),
         {:ok, shard_id, shard_bounds} <-
           resolve_shard_bounds(Keyword.get(opts, :shard_bounds), Keyword.get(opts, :shard_id)) do
      source = Keyword.get(opts, :source, FileStore)

      case source.open(opts) do
        {:ok, source_state} ->
          cv = source.content_version(source_state)
          world_dir = source.world_dir(source_state)

          author_catalog =
            Keyword.get(
              opts,
              :prefab_catalog_path,
              Application.get_env(:voxel_region, :prefab_catalog_path)
            )

          runtime_catalog = Path.join(world_dir, "prefabs")

          # 启动准备进程只捕获两个路径；完整解析／展开在其堆内结束，World仅接纳轻描述。
          {:ok, prefabs, system_ids, system_roots, published} =
            Task.async(fn ->
              with {:ok, catalog, ids, roots} <-
                     VoxelRegion.Prefab.Catalog.open_with_roots(author_catalog, runtime_catalog) do
                published = VoxelRegion.Prefab.Catalog.publications(runtime_catalog, catalog, ids)
                {:ok, catalog, ids, roots, published}
              end
            end)
            |> Task.await(:infinity)

          # 正式启动用 DataService 表（application.ex）；不起数据库的测试默认文件后端。
          log = Keyword.get(opts, :log, OverlayLog.File)

          cache_limit =
            Keyword.get(
              opts,
              :payload_cache_bytes,
              Application.get_env(:voxel_region, :payload_cache_bytes, @default_cache_bytes)
            )

          decoded_limit =
            Keyword.get(
              opts,
              :decoded_cache_bytes,
              Application.get_env(
                :voxel_region,
                :decoded_cache_bytes,
                DecodedCache.default_limit_bytes()
              )
            )

          # 缓存容量由Cache维护；二进制GC阈值沿用VM策略，不由缓存预算抬高回收下限。
          account_mode = CasterAccount.mode(world_profile)

          clock = Keyword.get(opts, :clock, {Clock, nil})
          server_clock = Keyword.get(opts, :server_clock, {MmoContracts.ServerTime, nil})

          state = %{
            clock: clock,
            # 发给客户端的施放／拟态时刻与 Scene 移动时间回复同一条线（MmoContracts.ServerTime）；测试可注入单调时钟。
            server_clock: server_clock,
            mechanism_epoch_us:
              MmoContracts.ServerTime.server_us(server_clock) -
                1000 * Clock.monotonic(%{clock: clock}),
            circuit_component_limit: VoxelRegion.World.CircuitAdmission.configure(opts),
            world_profile: world_profile,
            world_id:
              if(world_profile != nil,
                do: world_profile.world_id,
                else: Keyword.get(opts, :world_id, "qinglan")
              ),
            voxel_edit_guard_fn:
              if(
                world_profile != nil and
                  not WorldProfile.module_enabled?(world_profile, :sovereignty),
                do: nil,
                else:
                  Keyword.get(
                    opts,
                    :voxel_edit_guard_fn,
                    Application.get_env(:voxel_region, :voxel_edit_guard_fn)
                  )
              ),
            on_voxels_committed_fn:
              if(
                world_profile != nil and
                  not WorldProfile.module_enabled?(world_profile, :sovereignty),
                do: nil,
                else:
                  Keyword.get(
                    opts,
                    :on_voxels_committed_fn,
                    Application.get_env(:voxel_region, :on_voxels_committed_fn)
                  )
              ),
            source: source,
            source_state: source_state,
            cv: cv,
            # 本 World 实例的 singleflight 作用域与按区域内容失效递增的版本号（SSOT：Payloads.cache_delete/2）。
            coalesce_id: make_ref(),
            payload_epoch: %{},
            decoded: %{},
            decoded_lru: DecodedCache.new(decoded_limit),
            region_bases: %{},
            snapshots: MapSet.new(),
            cache: Cache.new(cache_limit),
            served_headers: %{},
            overlay: %{},
            refined: %{},
            # refined 的派生索引（部件 => 宏格、L0 区域 => 该区 refined 子表），由 Canonical.put_refined/3 随 refined 维护，不持久化。
            refined_owners: %{},
            refined_regions: %{},
            refined_region_owners: %{},
            attachments: %{},
            # attachments 的派生索引（L0 区域 => 锚点在该区的槽 / 附件 id 计数），由 Canonical.put_attachments/drop_attachments 维护，不持久化。
            attachment_regions: %{},
            attachment_region_aids: %{},
            attachment_serial: 0,
            attachment_owners: %{},
            # Global system: finite quantity is canonical state, never reconstructed from rendering.
            liquid_units: %{},
            # liquid_units 的派生索引（L0 区域 => 该区数量子表），由 Canonical.put_liquid/2 维护，不持久化。
            liquid_regions: %{},
            liquid_active: MapSet.new(),
            # 已核对过没有待接纳液体格的区域载荷字节（Liquids.adopt_liquid_sources/2 的派生备忘，不持久化）。
            liquid_adopted: %{},
            liquid_falls: %{},
            liquid_timer: nil,
            # 下一未完成液体自然步的单调到期毫秒；等待装页/写回不清除。
            liquid_due: nil,
            # Test-only first-slice domain; the demo supplies its closed experimental bounds.
            liquid_bounds:
              if(
                world_profile != nil and not WorldProfile.module_enabled?(world_profile, :liquid),
                do: nil,
                else:
                  Keyword.get(
                    opts,
                    :liquid_bounds,
                    Application.get_env(:voxel_region, :liquid_bounds)
                  )
              ),
            damage: %{},
            epochs: %{},
            tool_sessions: %{},
            thermal: Catalogs.load_thermal_environment(opts),
            thermal_work: ThermalWork.new(),
            # 下一未完成热自然步的单调到期毫秒；只有自然稳态才清除，等待不重置。
            thermal_due: nil,
            # 待到期节拍的定时器；nil 表示没有（休眠，或进行中的提交完成时再排）。
            thermal_timer: nil,
            # 最近一次零功率热提交之后的事务号：此后没有新事务时，电路种子本身不再推进热提交。
            thermal_quiet_seq: nil,
            # 进行中的分步热提交；nil 表示两次提交之间。
            thermal_run: nil,
            # 飞行中结构的墙钟飞行驱动（魔法 v2 切片 5，`World.Projectiles`）：人物采样后端（生产为
            # `WorldServer.Movement.Projectile`；nil 时只求地形、不采样人物）、50 ms 投射物拍的定时器与在途采样任务。
            projectile_backend:
              cond do
                world_profile != nil and not WorldProfile.module_enabled?(world_profile, :magic) ->
                  nil

                world_profile != nil and world_profile.kind != :mmo ->
                  Keyword.get(opts, :projectile_backend)

                true ->
                  Keyword.get(
                    opts,
                    :projectile_backend,
                    Application.get_env(:voxel_region, :projectile_backend)
                  )
              end,
            projectile_timer: nil,
            projectile_task: nil,
            material_balances: %{},
            # 余额单位为 mJ。共享账户只在回合内展开，本地账户随日志和检查点持久化。
            caster_mode: account_mode,
            caster_snapshot: %{},
            caster_energy: %{},
            caster_entries: %{},
            # 灵炁场 S1（`VoxelRegion.AnimaField`）：偏离静息的宏格记录（cell => %{a_j, at_us}）是权威真值，按 16³ 子块进页、随日志／检查点持久化；
            # 场账（field_taken_mj / field_loss_radiated_mj / field_background_j）进全局行。没有记录的格即静息量。
            anima: %{},
            anima_ledger: %{},
            # Scene 每秒报来的施法者相干度系数（cid => {identity, factor}）；identity 只界定派生状态推送的去重范围。
            # 相干度 = 目录相干度 × 它（`coherence/2`）；派生、不持久化，未报过按 1.0。
            caster_coherence: %{},
            # 在线施法者的最新 0x83 推送目标（cid => {gate, identity}），供灵炁场自然吐纳及时推送客户端；派生、不持久化。
            caster_recipients: %{},
            # 上报 body_coherence 的 Player 进程监视器（cid => {pid, monitor}），保证平衡态 NPC / Ready 前崩溃也能清理且不误伤新会话。
            caster_monitors: %{},
            # 灵炁场自然吐纳上次结算时刻（cid => server_us），控制 5 s 提交节流；派生、不持久化。
            passive_anima_at: %{},
            # 身体闭环 H2：死亡掉落概率（用户 2026-09-27 定：先留接口、不掉任何东西，默认 0；`death_drop/3`）。
            death_drop_probability: Keyword.get(opts, :death_drop_probability, 0.0),
            # 施法间隔会话（按 Player 进程，断开即忘，不持久化），与工具会话同一 GCRA。
            spell_sessions: %{},
            # 施放前摇（Voxim Docs/Magic.md §13.6）：待施放（cid => 广播记录、调用方与开始时捕获的施法者、
            # 意图、程序、报价），每施法者至多一条；不持久化，冷重启即丢（未扣能）。
            pending_casts: %{},
            volleys: %{},
            # 报价限频（决策稿 P7）：cid => 最近 1 s 内已接纳报价的 World 单调时刻（ms），每施法者至多目录限额个；不持久化。
            quote_admissions: %{},
            # 魔法 v2 切片 7：在场的玩家施法者（cid => %{pid, monitor}），只由 Scene 推送（`caster_presence/3`），World 监视推送者，
            # 进程退出即移出；派生、不持久化（`World.MagicAdmission`）。
            magic_presence: %{},
            # 魔法增量 4：Scene 每秒报来的身体接触（cid => 几何、皮肤温度与本次接触边），派生、不持久化；
            # 过期（2.5 s 未续报）即丢。身体真值在 Scene（SceneServer.Body）。
            bodies: %{},
            # 单件热锻随角色动作存活，不把未扣料的临时工件写进存档。
            forges: [],
            # 动量切片 3c（C4）：已向 canonical 订阅者与 Replica 发布的静止接触结构碰撞体快照，派生、不持久化。
            published_contact_solids: %{},
            magic: Catalogs.load_magic(opts),
            material_supplies: %{},
            # 物品堆叠余额（{cid, {item_id, normalized_slots}} => count）；随角色实体行持久化。
            item_balances: %{},
            equipped_loadouts: %{},
            equipment_gates: %{},
            # 角色施法冷却只在当前 World 的单调时钟内有效。
            prospect_ready_at: %{},
            # 蓝图商业授权表（prefab_id => %{owner, mode, price, holders}）；离线沙盒本地状态。
            prefab_licenses: %{},
            # PG 桥接回合标志：为 true 时不向 voxel_overlay_log 落盘已外迁角色资产字段。
            # 模式在启动时固定，连接退出时禁止切换到本地空账。
            character_mode: account_mode,
            character_ctx: nil,
            external_character_assets: false,
            # 只测试 GM 工具开关（World.Gm）：部署显式开启才为 true；不持久化。
            gm_tools: Keyword.get(opts, :gm_tools, VoxelRegion.World.Gm.enabled?()),
            # 合成账（R8-04）：材料 => 合成造成的累计净单位变化；随日志／检查点持久化。
            craft_ledger: %{},
            # 食物账（身体闭环 H1）：材料 => 被吃掉的累计单位（物质离开世界进入身体）；随日志／检查点持久化。
            food_ledger: %{},
            food_receipts: %{},
            # 溯源：花材料放下的 macro 格 => 放置者 cid。作者入口写的格、天然地形、液体流动改的格都无主；格一被别的编辑改动就清掉。
            placed_by: %{},
            macro_owners: %{},
            # macro_owners 的派生索引（L0 区域 => 该区子表 / 归属计数、归属 => 宏格），由 Canonical.put_macro_owner/3 维护，不持久化。
            macro_owner_regions: %{},
            macro_region_owners: %{},
            macro_owner_cells: %{},
            # 受保护区域（全局系统）：唯一真值，随日志/检查点持久化；物理边界与意图许可都只读它。
            protection: Protection.new(),
            # 可选世界级认领准入策略（F4 浮空岛主城禁认领半径 / 限公会成员认领；主世界默认 nil 不限制）。
            claim_policy:
              if(
                world_profile != nil and
                  not WorldProfile.module_enabled?(world_profile, :sovereignty),
                do: nil,
                else: Keyword.get(opts, :claim_policy)
              ),
            # 传送信标（全局系统）：信标记录与角色调谐，随日志/检查点持久化（World.Beacons）。
            beacons: %{},
            beacon_attunements: %{},
            # 物理服务锚点（全局系统 Hello 69）：市集行情台、冒险者委托板等物理载体记录，随日志/检查点持久化。
            service_anchors: %{},
            service_anchor_subs: %{},
            # 开发期部署开关：全员视为已调谐全部信标；不持久化。
            beacons_all_attuned:
              Keyword.get(opts, :beacons_all_attuned, VoxelRegion.World.Beacons.all_attuned?()),
            # 认领工具的待定第一角（玩家适配）：按 Player 进程保存，断开即忘，不持久化。
            claim_corners: %{},
            phase_inventory: %{},
            material_units_per_micro: 1,
            build_sessions: %{},
            production_materials:
              Keyword.get(
                opts,
                :production_materials,
                Application.get_env(:voxel_region, :production_materials, [])
              ),
            properties: Catalogs.load_properties(opts),
            structure: %{},
            instances: %{},
            prefab_dir: Path.join(world_dir, "prefabs"),
            published: published,
            system_prefab_ids: system_ids,
            system_prefab_roots: system_roots,
            prefabs: prefabs,
            fine_source:
              if(
                source != VoxelRegion.FloatingIslandStore and
                  Enum.any?(Prefab.Fine.ids(), &MapSet.member?(system_ids, &1)),
                do: Prefab.Fine.source_digest()
              ),
            movable_parts: %{},
            movable_active: [],
            movable_timer: nil,
            movable_subs: %{},
            movable_frame: 0,
            mechanisms: %{},
            mechanism_ledger: %{},
            mechanism_subs: %{},
            mechanism_sessions: %{},
            mechanism_frame: 0,
            mechanism_due: nil,
            prefab_requests: %{},
            prefab_source_bytes: 0,
            overlay_regions: %{},
            # 页索引与攒下的脏单元（M2a，`World.Pages`），派生、不持久化。
            pages: VoxelRegion.World.Pages.new(),
            page_dirty: MapSet.new(),
            # 本笔写入口碰过的身份（覆盖页集合按根重算，`Pages.remember/2` 取走）。
            owners_touched: MapSet.new(),
            # 驻留集（`:all`为全量迁移哨兵）、持久页索引（唯一写者维护）、P1退休推进的页代数及装页任务；有限观察不改变活动资格。
            resident: :all,
            persisted_pages: nil,
            retire_epoch: 0,
            page_load: VoxelRegion.World.PageLoad.new(),
            residency: Residency.new(opts),
            # structure 的 `(level, L0 页)` 片段索引、L1–L5 树冠片段与附件 id 的区域计数（M2b 派生，可由驻留真值重算）。
            structure_pages: %{},
            canopy: %{},
            aid_regions: %{},
            seq: 0,
            interaction_history: [],
            interaction_floor: 0,
            entries: %{},
            # 只供离线粗层重建（`CoarseRebuild`）沿用旧检查点函数；在线持久化走页表切点（`page_store`）。
            checkpoint_timer: nil,
            checkpoints: 0,
            # M2a 页表切点与写回进程（`World.PageCut`）；`published` 由恢复路径填。
            page_store: VoxelRegion.World.PageCut.new(nil, opts),
            entry_regions: %{},
            subs: %{},
            canonical_subs: %{},
            canonical_feeds: %{},
            canonical_snapshots: %{},
            canonical_deltas: [],
            # 仅 World 可写的受保护 ETS 表：一次性交接窗口冻结视图给 CanonicalFeed，消除多轮 GenServer.call 邮箱排队。
            snapshot_ets:
              :ets.new(:voxel_world_snapshots, [:set, :protected, read_concurrency: true]),
            simulation_windows: %{},
            # 只存本轮依赖ready的不可变输入；冷请求仍在PageLoad，不阻塞无关ready输入。
            input_ready: :queue.new(),
            input_current: nil,
            input_scheduled: false,
            shard_id: shard_id,
            shard_bounds: shard_bounds,
            max_sync_level:
              Keyword.get(opts, :max_sync_level, if(shard_bounds != nil, do: 3, else: @max_level)),
            coarse_aggregator: Keyword.get(opts, :coarse_aggregator),
            halo: VoxelRegion.World.Halo.new(opts),
            log: {log, open_log_handle(log, world_dir, cv, shard_id, shard_bounds)}
          }

          {:ok,
           state |> restore_pages() |> CharacterBridge.clear_assets() |> enforce_profile_modules()}

        {:error, :no_world} ->
          {:stop, {:no_world, Keyword.get(opts, :root)}}

        {:error, reason} ->
          {:stop, {:source_open_failed, reason}}
      end
    else
      {:error, {:invalid_shard_bounds, reason}} ->
        {:stop, {:invalid_shard_bounds, reason}}

      {:error, reason} ->
        {:stop, {:invalid_world_profile, reason}}
    end
  end

  defp open_log_handle(OverlayLog.Db, world_dir, cv, shard_id, shard_bounds) do
    OverlayLog.Db.open(world_dir, cv,
      shard_id: shard_id,
      shard_bounds: VoxelRegion.ShardBounds.to_store_bounds(shard_bounds)
    )
  end

  defp open_log_handle(log, world_dir, cv, _shard_id, _shard_bounds),
    do: log.open(world_dir, cv)

  defp resolve_shard_bounds(nil, nil), do: {:ok, "default", nil}

  defp resolve_shard_bounds(nil, shard_id) when is_binary(shard_id) and byte_size(shard_id) > 0,
    do: {:ok, shard_id, nil}

  defp resolve_shard_bounds(nil, _), do: {:error, {:invalid_shard_bounds, :invalid_shard_id}}

  defp resolve_shard_bounds(%VoxelRegion.ShardBounds{} = bounds, shard_id) do
    if shard_id != nil and shard_id != bounds.shard_id do
      {:error, {:invalid_shard_bounds, :shard_id_mismatch}}
    else
      {:ok, bounds.shard_id, bounds}
    end
  end

  defp resolve_shard_bounds(spec, shard_id) when is_map(spec) or is_list(spec) do
    attrs =
      spec
      |> Map.new()
      |> then(fn m -> if shard_id != nil, do: Map.put_new(m, :shard_id, shard_id), else: m end)

    case VoxelRegion.ShardBounds.new(attrs) do
      {:ok, bounds} -> {:ok, bounds.shard_id, bounds}
      {:error, reason} -> {:error, {:invalid_shard_bounds, reason}}
    end
  end

  defp resolve_shard_bounds(_, _), do: {:error, {:invalid_shard_bounds, :invalid_shard_bounds}}

  defp resolve_world_profile(nil, _world_id), do: {:ok, nil}

  defp resolve_world_profile(%WorldProfile{} = profile, opt_world_id) do
    with {:ok, valid} <- WorldProfile.validate(profile) do
      if opt_world_id != nil and opt_world_id != valid.world_id,
        do: {:error, :world_id_mismatch},
        else: {:ok, valid}
    end
  end

  defp resolve_world_profile(_, _), do: {:error, :invalid_profile}

  # 重放快照或切片日志后再次强制收敛已关闭模块状态，防止旧日志复活被禁用的热、机构或保护区。
  defp enforce_profile_modules(%{world_profile: nil} = state), do: state

  defp enforce_profile_modules(%{world_profile: %WorldProfile{} = profile} = state) do
    state =
      if WorldProfile.module_enabled?(profile, :thermal),
        do: state,
        else: %{state | thermal: nil, thermal_work: ThermalWork.new()}

    state =
      if WorldProfile.module_enabled?(profile, :sovereignty),
        do: state,
        else: %{state | protection: Protection.new()}

    if WorldProfile.module_enabled?(profile, :mechanisms),
      do: state,
      else: %{state | mechanisms: %{}, mechanism_due: nil}
  end

  @impl true
  def init(opts) do
    case restore(opts) do
      {:ok, state} ->
        state = Catalogs.environment_tolerance(state, Catalogs.load_thermal_environment(opts))
        # 施法的热只经有限热源进世界：有魔法目录的世界必须有热环境。
        true = state.magic == nil or state.thermal != nil

        # 持久化的结构记录一次校验换回运行值（魔法 v2 切片 4c，Q4-7）；须先于本回合任何写日志的事务。
        state =
          state |> VoxelRegion.World.Structures.restore() |> VoxelRegion.World.Halo.restore()

        :ets.insert(state.snapshot_ets, {:combat_protection, state.protection})

        state =
          if state.world_profile != nil and
               not WorldProfile.module_enabled?(state.world_profile, :mechanisms),
             do: state,
             else: Mechanisms.restore(state)

        state =
          if state.seq == 0,
            do: %{state | material_units_per_micro: Damage.material_units(state.properties)},
            else: state

        # 已有余额必须显式迁移，不能把旧整数静默解释成新量子。
        true = state.material_units_per_micro == Damage.material_units(state.properties)

        if state.fine_source do
          for id <- Prefab.Fine.ids(), Map.has_key?(state.prefabs, id) do
            {:ok, _} =
              VoxelRegion.World.Fine.quantities(
                state.prefabs[id].summary.fine,
                state.material_units_per_micro
              )
          end
        end

        state = Catalogs.restore_damage_catalog(state)

        unless Catalogs.items_compatible?(state.item_balances, state.properties),
          do: raise(ArgumentError, "存档物品与属性目录不兼容")

        state = state |> HeatCommit.migrate_component_damage() |> migrate_world_state()

        # 未迁移 / 全新世界（尚无已发布前缀，内存即全部真值）：全量派生 structure 与树冠片段，全部非空单元都要写，首个切点即迁移（m2a §7）。
        # 索引在规范化（旧 g=1 行并成整件行等）之后从全量状态重建，规范化的结果随首个切点写出。
        # 有前缀（M2b）：structure / 树冠随页片段装入，不全量重算；整件几何汇总在窗口快照时按盒准备。
        state =
          if state.page_store.published == nil do
            {state, _, _} = Payloads.refresh_structure(state, Map.keys(state.refined))
            state = VoxelRegion.World.Canopy.refresh_all(state)
            state = VoxelRegion.World.Pages.rebuild(state)

            %{
              state
              | page_dirty: VoxelRegion.World.Pages.units(state),
                page_store: %{state.page_store | wanted: true}
            }
          else
            state
          end

        # 首次 Fine 写入前发布格式门，旧程序即使只见日志后缀也无法打开此世界。
        state =
          if state.fine_source && is_nil(state.page_store.published) &&
               elem(state.log, 0) != OverlayLog.Ephemeral do
            units = VoxelRegion.World.Pages.with_activity(MapSet.to_list(state.page_dirty))
            VoxelRegion.World.PageCut.publish_now(state)

            persisted =
              Enum.into(VoxelRegion.World.Pages.units_pages(state, units), state.persisted_pages)

            %{
              state
              | page_dirty: MapSet.new(),
                persisted_pages: persisted,
                page_store: %{state.page_store | published: state.seq, wanted: false}
            }
          else
            state
          end

        state =
          state
          |> VoxelRegion.World.PageCut.start_writer()
          |> VoxelRegion.World.PageCut.maybe_open()

        # 重启时后缀可能已很长（上次写回卡住）：按恢复后的积压定级，接纳从第一条请求起生效。
        state = VoxelRegion.World.PageCut.assess(state)
        state = Thermal.rebuild_work(state) |> VoxelRegion.World.MovableParts.recover()

        Logger.info(
          "voxel_region world #{FileStore.hex(state.cv)} ready, seq=#{state.seq}, resident=#{resident_count(state)}, " <>
            "root=#{state.source.world_dir(state.source_state)}"
        )

        state = Liquids.schedule_liquid(state)
        state = Thermal.wake(state)
        # 旧存档拟态一次散解（决策稿 Q4-6）；之后运行时不再有拟态。
        state = VoxelRegion.World.SemblanceMigration.migrate(state)

        # 冷重启时仍在飞行的结构以 live 3 散解（决策稿 W5-5）；冻结的人物命中交付照常重投。
        state =
          state
          |> VoxelRegion.World.Projectiles.settle_restored()
          |> VoxelRegion.World.Projectiles.wake()

        # 动量切片 3c（C4）：启动恢复完成后初始化已发布静止接触碰撞体表，避免首笔提交产生重复 :set。
        state = %{
          state
          | published_contact_solids: Observation.contact_solids(state)
        }

        CharacterBridge.register(self(), state)
        {:ok, state}

      error ->
        error
    end
  end

  # 积压硬上限（m2a §5.3）：会产生新提交的调用在任何裁决、扣账、创建身份或消费意图状态之前拒绝，经各入口既有的
  # `{:error, reason}` 回执（客户端为 `ResultFrame.error`）。工具 / 施法的 action 0 只查询、不提交，照常服务。
  # 进行中的动作（已接纳的施法、信标读条、热 / 液体步进）走到自己的提交边界；回落由写回确认恢复（`PageCut.assess/1`）。
  @commit_calls [
    :movable_part_intent,
    :launch_meteor,
    :place_core,
    :mechanism_intent,
    :mechanism_supply,
    :apply_edit,
    :apply_edits,
    :tool_intent,
    :blueprint_action_intent,
    :production_intent,
    :attachment_intent,
    :prefab_intent,
    :place_prefab,
    :remove_prefab,
    :replace_prefab,
    :spell_intent,
    :material_supply,
    :craft_item,
    :claim_craft,
    :set_prefab_license,
    :consume_item,
    :equipment_change,
    :liquid_fill,
    :apply_liquid_cells,
    :gm,
    :parcel_install,
    :beacon_install,
    :service_anchor_install,
    :author_regions,
    :claim_guild_region,
    :claim_units,
    :release_units,
    :freeze_protection_regions,
    :unfreeze_protection_region,
    :release_frozen_region,
    :liquid_experiment,
    :thermal_experiment,
    :publish_properties,
    :publish_parameters,
    :prepare,
    :adopt_liquid,
    :prepare_intent,
    :prepared_intent
  ]

  defguardp mechanism_read?(message)
            when is_tuple(message) and elem(message, 0) == :mechanism_intent and
                   :erlang.map_get(:action, elem(message, 2)) in [:subscribe, :unsubscribe]

  defguardp backlog_rejects?(message, state)
            when state.page_store.level == :hard and is_tuple(message) and
                   elem(message, 0) in @commit_calls and
                   not mechanism_read?(message) and
                   not (elem(message, 0) in [:tool_intent, :spell_intent] and
                          :erlang.map_get(:action, elem(message, 2)) == 0)

  # 热提交进行中，原生热域可能有尚未写回的节点：调用先写回属性记录（唯一真值），读到的与逐步写回时相同。
  # 豁免的消息整条处理链都不读写属性记录（区域载荷、工具目录、版本号），不必写回；身体接触只读脚格温度，
  # 由 Thermal.body_contacts 直接读原生侧当前值。
  @unflushed [
    :serve_cached,
    :serve_item,
    :serve_result,
    :tool_definition,
    :content_version,
    :seq,
    :world_profile,
    :body_coherence,
    :caster_presence,
    :food_receipt_ack,
    :body_contact,
    :structure_contact_load,
    :interactions_since,
    :window_payloads,
    :window_geometry,
    :window_finished,
    :simulation_windows
  ]

  # 装页任务与 World 的往来（M2b `World.PageLoad`）：不过闸、不写回热域。
  @page_calls [
    :page_need,
    :page_adopt,
    :page_stage,
    :page_commit,
    :page_yield,
    :window_payloads,
    :window_geometry,
    :window_finished,
    :simulation_windows,
    :prefab_inputs,
    :prefab_loaded,
    :prefab_known
  ]

  # 统一授权的执行点：每个请求先经 `VoxelRegion.Access.admit/1` 与 `World.ProfileGate.admit/2`，再进入接纳与装页。
  @impl true
  def handle_call(:combat_view, _, state), do: {:reply, {:enclaves, state.snapshot_ets}, state}

  def handle_call({:page_request, request, message}, from, state),
    do: admit_call(state, message, from, request)

  def handle_call(message, from, state), do: admit_call(state, message, from, nil)

  defp prepare_call(state, {:launch_meteor, spec}) do
    with {:ok, launch} <- VoxelRegion.World.Meteor.prepare(state, spec),
         do: {:ok, {:launch_meteor, launch}}
  end

  defp prepare_call(_, message), do: {:ok, message}

  defp admit_call(state, message, from, request) do
    with :ok <- Access.admit(message),
         :ok <- ProfileGate.admit(state.world_profile, message),
         {:ok, message} <- prepare_call(state, message),
         {:ok, state} <- admit_query(state, message) do
      input = Admission.input({:call, message, from}, Clock.monotonic(state), request)
      gate_input(input, state, 0) |> continue_callback()
    else
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_cast({:page_cancel, request}, state) do
    {:noreply,
     cancel_input(state, request)
     |> Residency.request()
     |> Residency.maintain()
     |> schedule_inputs()}
  end

  def handle_cast({:release_preparation, token, caller}, state) do
    {:noreply,
     state
     |> Residency.referenced(VoxelRegion.World.PageLoad.preparation_needs(state, caller, token))
     |> VoxelRegion.World.PageLoad.release_preparation(token, caller)
     |> Residency.request()
     |> Residency.maintain()
     |> schedule_inputs()}
  end

  # 只在初次进入 World 时占用查询额度，冷页重放不重复计费。
  defp admit_query(state, {:remote_surface_query, actor, request}),
    do: Casting.admit_surface_query(state, actor, request)

  defp admit_query(state, _), do: {:ok, state}

  # Access 已鉴权。重放不进入装页、来源准备或液体事务；真正提交仍由生产会话复核。
  defp blueprint_replay(state, {:with_character_ctx, _cid, _ctx, message}),
    do: blueprint_replay(state, message)

  defp blueprint_replay(state, {:prepare_intent, message}), do: blueprint_replay(state, message)

  defp blueprint_replay(state, {:prepared_intent, _, message, _}),
    do: blueprint_replay(state, message)

  defp blueprint_replay(state, {:blueprint_action_intent, actor, request}),
    do: Production.build_replay(state, actor, request)

  defp blueprint_replay(_, _), do: nil

  # 冷准备不占ready队列；同action/body的held直到真正接纳、失败或取消才释放。
  defp gate_input({:input, context, entry} = input, state, attempt) do
    alias VoxelRegion.World.PageLoad
    message = Admission.message(input)
    key = PageLoad.order_key(message)
    failure = PageLoad.failure(state)

    cond do
      reply = blueprint_replay(state, message) ->
        finish_input(input, reply)

      physical_input?(message) and not confirmed_input?(message) and failure != nil ->
        reject_simulation_input(
          input,
          state,
          failure.reason,
          not (attempt == 0 and PageLoad.held?(state, key))
        )

      match?({:call, _, _}, entry) and backlog_rejects?(message, state) ->
        finish_input(input, {:reply, {:error, :persist_backlog}, state})

      match?({:call, _, _}, entry) and is_tuple(message) and elem(message, 0) in @page_calls ->
        {:call, _, from} = entry
        call(message, from, state)

      attempt == 0 and PageLoad.held?(state, key) ->
        {:noreply, PageLoad.enqueue(state, key, input)}

      true ->
        # 已拒绝或仍在等候前序动作的输入不做施法准备。冷页重放复用首次装页的有效输入。
        input =
          case attempt == 0 && Casting.prepare_input(state, message) do
            false -> input
            ^message -> input
            prepared -> {:input, context, put_elem(entry, 1, prepared)}
          end

        case PageLoad.gate(state, Admission.preparing(input), attempt) do
          {:ready, state} ->
            if physical_input?(message),
              do: ready_input(input, state),
              else: run_input(input, state)

          {:deferred, state} ->
            {:noreply, PageLoad.hold(state, key)}
        end
    end
  end

  defp call(message, from, %{thermal_work: %{domain: %{pending: true}}} = state)
       when not (is_tuple(message) and elem(message, 0) in @unflushed) and
              message not in @unflushed,
       do:
         call(
           message,
           from,
           Thermal.flush(state, if(is_tuple(message), do: elem(message, 0), else: message))
         )

  defp call({:with_character_ctx, cid, :current, inner}, from, state),
    do: CharacterBridge.run(state, cid, &call(inner, from, &1))

  defp call({:page_need, keys, exact, ids}, _from, state) do
    {reply, state} = VoxelRegion.World.PageLoad.resolve_need(state, keys, exact, ids)
    {:reply, reply, state}
  end

  defp call({:page_need, keys, exact, ids, task}, _from, state) do
    {reply, state} = VoxelRegion.World.PageLoad.resolve_need(state, keys, exact, ids, task)
    {:reply, reply, VoxelRegion.World.PageLoad.reserve(state, task, reply)}
  end

  # 分批暂存（每批一个有上界的回合）、整树闭合后一次标驻留、撞上别的任务暂存页时让出（M2b 统筹第四轮）。
  defp call({:page_stage, task, keys, units, ready}, _from, state) do
    started = System.monotonic_time(:microsecond)
    {state, loaded, ready} = VoxelRegion.World.PageLoad.stage(state, task, keys, units, ready)

    Logger.info(
      "voxel_page_stage pages=#{length(keys)} units=#{length(units)} ready=#{length(ready)} " <>
        "us=#{System.monotonic_time(:microsecond) - started}"
    )

    state = Thermal.touch_loaded(state, loaded)
    state = if ready == [], do: state, else: Liquids.schedule_liquid(state)
    state = if keys != [], do: VoxelRegion.World.Residency.relieve_pressure(state), else: state

    {:reply, {:ok, length(loaded)}, state}
  end

  defp call({:page_commit, task}, _from, state) do
    started = System.monotonic_time(:microsecond)
    {reply, state} = VoxelRegion.World.PageLoad.commit(state, task)

    Logger.info(
      "voxel_page_commit reply=#{if reply == :ok, do: :ok, else: :more} us=#{System.monotonic_time(:microsecond) - started}"
    )

    {:reply, reply, Liquids.schedule_liquid(state)}
  end

  defp call({:page_yield, task, other}, _from, state),
    do: {:reply, :ok, VoxelRegion.World.PageLoad.yield(state, task, other)}

  defp call({:page_adopt, tokens, rows, located}, _from, state) do
    started = System.monotonic_time(:microsecond)
    {state, follow, loaded} = VoxelRegion.World.PageLoad.adopt(state, tokens, rows, located)

    Logger.info(
      "voxel_page_adopt pages=#{length(tokens)} rows=#{length(rows)} us=#{System.monotonic_time(:microsecond) - started}"
    )

    {:reply, follow, state |> Thermal.touch_loaded(loaded) |> Liquids.schedule_liquid()}
  end

  defp call(:page_resident_all, _from, state), do: {:reply, :ok, %{state | resident: :all}}

  defp call(:content_version, _from, state), do: {:reply, state.cv, state}
  defp call(:seq, _from, state), do: {:reply, state.seq, state}
  defp call(:world_profile, _from, state), do: {:reply, state.world_profile, state}

  defp call(:shard_info, _from, state) do
    info = %{
      shard_id: state.shard_id,
      shard_code: if(state.shard_bounds, do: state.shard_bounds.shard_code, else: 0),
      shard_bounds: state.shard_bounds,
      max_sync_level: state.max_sync_level,
      seq: state.seq,
      halo_heat_ledger: state.halo.heat_ledger,
      committed_handoffs: VoxelRegion.World.Halo.commits(state),
      pending_projectiles: Map.keys(state.halo.pending_projectiles),
      prepared_projectiles: Map.keys(state.halo.prepared_projectiles),
      halo_pending_liquid: state.halo.pending_liquid,
      structures_count: map_size(VoxelRegion.World.Structures.all(state))
    }

    {:reply, info, state}
  end

  defp call({:register_halo_peer, peer_id, peer_spec}, _from, state) do
    {:reply, :ok, VoxelRegion.World.Halo.register(state, peer_id, peer_spec)}
  end

  defp call({:halo_heat_flux, flux_id, target_cell, delta_j, source_temp_k}, _from, state) do
    {reply, next} =
      VoxelRegion.World.Halo.apply_heat_flux(state, flux_id, target_cell, delta_j, source_temp_k)

    {:reply, reply, next}
  end

  defp call(
         {:halo_liquid_transfer_send, peer, flux_id, from_cell, to_cell, material, units},
         _from,
         state
       ) do
    {reply, next} =
      VoxelRegion.World.Halo.send_liquid_transfer(
        state,
        peer,
        flux_id,
        from_cell,
        to_cell,
        material,
        units
      )

    {:reply, reply, next}
  end

  defp call({:halo_liquid_state, cell}, _from, state) do
    {:reply, VoxelRegion.World.Halo.liquid_cell_state(state, cell), state}
  end

  defp call({:halo_projectile_border, cells}, _from, state) do
    {occupancy, state} = VoxelRegion.World.Halo.read_border(state, cells)
    {:reply, {:ok, occupancy}, state}
  end

  defp call({:launch_meteor, launch}, _from, state) do
    VoxelRegion.World.Meteor.launch(state, launch)
  end

  defp call(:residency_status, _from, state), do: {:reply, Residency.observe(state), state}

  defp call(:maintain_residency, _from, state) do
    state = Residency.maintain_immediate(state)
    {:reply, Residency.observe(state), state}
  end

  defp call(:simulation_windows, _from, state),
    do: {:reply, VoxelRegion.World.SimulationWindows.observe(state.simulation_windows), state}

  defp call(:admission_status, _from, state),
    do:
      {:reply,
       Map.put(
         Admission.observe(state.input_ready),
         :held_sequences,
         map_size(state.page_load.held)
       ), state}

  defp call(:retry_simulation_io, _from, state) do
    {reply, state} = VoxelRegion.World.PageLoad.retry(state)
    {:reply, reply, state}
  end

  defp call({:simulation_windows, boxes}, {source, _}, state) do
    {reply, state} = accept_simulation_windows(state, source, boxes)
    {:reply, reply, state}
  end

  defp call({:interactions_since, cursor}, _from, state),
    do: {:reply, VoxelRegion.World.Interactions.since(state, cursor), state}

  defp call(:liquid_activity, _from, state),
    do:
      {:reply,
       %{active_cells: MapSet.size(state.liquid_active), scheduled: state.liquid_timer != nil},
       state}

  defp call(:source, _from, state), do: {:reply, {state.source, state.source_state}, state}

  defp call({:prepare, keys}, {caller, _} = from, state) do
    started = System.monotonic_time(:microsecond)
    at = System.system_time(:microsecond)
    # 已物化载荷可直接供 payload_bytes 读取；预备不再重复触碰来源磁盘。
    # decoded() 的来源需求仍独立判断，载荷缓存不升格为世界真值。
    missing =
      Enum.filter(keys, &(Edits.needs_source?(state, &1) and not Payloads.cached?(state, &1)))

    Logger.info(
      "voxel_source_prepare caller=#{inspect(caller)} at_us=#{at} elapsed_us=#{System.monotonic_time(:microsecond) - started} keys=#{length(keys)} missing=#{length(missing)}"
    )

    # 已驻留时本次 owner 调用即可完成接纳，避免排到下一轮热提交之后。
    adopt_started = System.monotonic_time(:microsecond)

    result =
      if missing == [],
        do: Liquids.adopt_liquid_regions_with_checked(state, liquid_regions(keys)),
        else: {state, MapSet.new()}

    finished = System.monotonic_time(:microsecond)

    Logger.info(
      "voxel_source_prepare_done caller=#{inspect(caller)} keys=#{length(keys)} missing=#{length(missing)} " <>
        "lookup_us=#{adopt_started - started} adopt_us=#{finished - adopt_started} total_us=#{finished - started}"
    )

    case result do
      {:pages_missing, missing_coarse, committed} ->
        defer_input(committed, {:call, {:prepare, keys}, from}, missing_coarse)

      {:error, reason, committed} ->
        {:reply, {:error, reason}, committed}

      {state, verified} ->
        token = make_ref()
        state = VoxelRegion.World.PageLoad.prepare(state, token, caller, {keys, [], []}, verified)
        source_view = VoxelRegion.GeneratedStore.project_view(state.source_state, missing)
        {:reply, {token, state.source, source_view, missing}, state}
    end
  end

  defp call({:adopt_liquid, regions}, from, state),
    do: call({:adopt_liquid, nil, regions}, from, state)

  defp call({:adopt_liquid, token, regions}, {caller, _} = from, state) do
    case Liquids.adopt_liquid_regions_with_checked(state, regions) do
      {:pages_missing, missing_coarse, committed} ->
        defer_input(committed, {:call, {:adopt_liquid, token, regions}, from}, missing_coarse)

      {:error, reason, committed} ->
        {:reply, {:error, reason}, committed}

      {state, verified} ->
        state =
          if token != nil,
            do: VoxelRegion.World.PageLoad.mark_prepared_liquid(state, token, caller, verified),
            else: state

        {:reply, :ok, state}
    end
  end

  defp call({:prepare_intent, {:with_character_ctx, _cid, _ctx, inner} = wrapped}, from, state) do
    case Tools.intent_keys(state, inner) do
      {:ok, keys} ->
        prepare_intent(
          state,
          from,
          wrapped,
          {[], [], VoxelRegion.World.Closure.intent_ids(inner)},
          Enum.uniq(keys)
        )

      error ->
        {:reply, error, state}
    end
  end

  defp call({:prepare_intent, message}, from, state) do
    case Tools.intent_keys(state, message) do
      {:ok, keys} ->
        prepare_intent(
          state,
          from,
          message,
          {[], [], VoxelRegion.World.Closure.intent_ids(message)},
          Enum.uniq(keys)
        )

      error ->
        {:reply, error, state}
    end
  end

  defp call({:prepared_intent, {keys, _, _} = needs, message, decoded}, from, state) do
    state =
      Enum.reduce(decoded, state, fn {key, payload}, acc ->
        if Edits.needs_source?(acc, key),
          do: DecodedCache.put(acc, key, payload),
          else: acc
      end)

    case Liquids.adopt_liquid_regions(state, liquid_regions(keys)) do
      {:pages_missing, missing_coarse, committed} ->
        defer_input(
          committed,
          {:call, {:prepared_intent, needs, message, decoded}, from},
          missing_coarse
        )

      {:error, reason, committed} ->
        {:reply, {:error, reason}, committed}

      state ->
        prepared_action(state, from, message, needs)
    end
  end

  defp call({:publish_properties, catalog}, _, state) do
    view = CharacterBridge.catalog_view(state)

    if Enum.all?(view.phase_inventory, fn {{_, m}, _} ->
         state.properties != nil and Map.has_key?(state.properties.materials, m) and
           Map.has_key?(catalog.materials, m)
       end) and Catalogs.publish_compatible?(view, catalog) do
      case Catalogs.publish_property_catalog(state, catalog, state.thermal, state.damage, %{
             attachments: state.attachments,
             slots: [],
             tombstones: []
           }) do
        {:reply, reply, next} ->
          CharacterBridge.register(self(), next)
          {:reply, reply, next}
      end
    else
      {:reply, {:error, :property_version_in_use}, state}
    end
  end

  defp call({:publish_parameters, catalog, expected_digest}, _, state) do
    cond do
      state.properties.digest != expected_digest ->
        {:reply, {:error, :property_version_mismatch}, state}

      not VoxelRegion.ParameterEvolution.compatible?(state.properties, catalog) or
          not Catalogs.items_compatible?(state.item_balances, catalog) ->
        {:reply, {:error, :property_version_in_use}, state}

      true ->
        thermal =
          VoxelRegion.ParameterEvolution.thermal_reference(
            state.thermal,
            state.damage,
            state.properties,
            catalog,
            &Canonical.finite_volume(state, &1)
          )

        {damage, thermal} =
          VoxelRegion.ParameterEvolution.combustion(
            state.damage,
            thermal,
            state.properties,
            catalog
          )

        damage =
          VoxelRegion.ParameterEvolution.rescale_hardness(
            damage,
            state.properties,
            catalog
          )

        # R8-04 增量 2：目录撤下的设备工具在同一笔发布事务里迁移成材料面（D8）。
        migration =
          VoxelRegion.ParameterEvolution.retire_devices(
            damage,
            state.attachments,
            thermal,
            state.properties,
            catalog
          )

        Catalogs.publish_property_catalog(
          state,
          catalog,
          migration.thermal,
          migration.damage,
          migration
        )
    end
  end

  # D3：在原热账上累加。已有热账（环境资产、迁移、燃烧、电路、拟态……）逐键保留，时钟与各账从当前值继续；
  # 配置只覆盖实验文件给出的键（未给出的如气候区沿用原环境）。实验换了环境温度或气候区时，
  # 存量热行的显热参考按 ParameterEvolution.ambient_reference 重标进参数重标账，账仍闭合。
  # 新热源与同格未放完的热源合并（余量、功率相加），和其他有限热源一样只在放出时记入供热账。
  # 没有热环境时从空热账开始。电路零功率阈值随原环境配置继承（D1），实验文件不必再写。
  defp call({:thermal_experiment, experiment}, _, state) do
    base = state.thermal || Catalogs.empty_thermal(experiment)
    config = Map.merge(base.config, experiment)

    if valid_thermal_config?(config) do
      micro = experiment["source_macro"] |> Enum.map(&(&1 * @micro)) |> List.to_tuple()
      {target, state} = Canonical.target_at(micro, state)

      if valid_thermal_target?(state, target) do
        source = %{
          target: target,
          power_w: experiment["power_w"],
          remaining_j: experiment["energy_j"]
        }

        sources =
          Map.update(base.sources, Damage.macro(target), source, fn old ->
            %{
              source
              | power_w: old.power_w + source.power_w,
                remaining_j: old.remaining_j + source.remaining_j
            }
          end)

        reference = ~w(ambient_kelvin climate_zones)

        base =
          if Map.take(config, reference) == Map.take(base.config, reference),
            do: base,
            else:
              VoxelRegion.ParameterEvolution.ambient_reference(
                base,
                config,
                state.damage,
                state.properties,
                &Canonical.finite_volume(state, &1)
              )

        thermal = %{base | config: config, sources: sources, active: true}
        state = HeatCommit.thermal_commit(Thermal.rebuild_work(%{state | thermal: thermal}), [])
        {:reply, :ok, state}
      else
        {:reply, {:error, :invalid_thermal_target}, state}
      end
    else
      {:reply, {:error, :invalid_thermal_config}, state}
    end
  end

  # NPC 观察射线：一次 owner 调用读同一 seq，不写事务。
  defp call({:sight_snapshot, origin, rays}, _, state) do
    {hits, state} =
      Enum.map_reduce(rays, state, fn {direction, range}, s ->
        case Damage.trace(origin, direction, range, s, &Canonical.target_at/2) do
          {:error, :no_target, s} ->
            {nil, s}

          {:ok, target, distance, s} ->
            {%{
               target: target,
               distance_m: distance,
               properties: Canonical.property_state(s, target)
             }, s}
        end
      end)

    {:reply, %{seq: state.seq, hits: hits, attachments: :not_sampled}, state}
  end

  # 一次 owner 调用提供一致投影；物化缓存仍可丢弃。
  defp call({:material_snapshot, characters, cells}, from, state),
    do: call({:material_snapshot, characters, cells, :summary}, from, state)

  defp call({:material_snapshot, characters, cells, detail}, _, state) do
    # 只读体素采样（NPC look/survey/find_route）：与 :serve_item 同口径，查询结束后不把瞬时解码页永久滞留在 state.decoded / decoded_lru。
    decoded_before = state.decoded
    decoded_lru_before = state.decoded_lru

    {occupancy, state} =
      Enum.map_reduce(cells, state, fn cell, s ->
        {:ok, {material, _}, s} = Canonical.cell_value(s, 0, cell)
        refined = Map.get(s.refined, cell, RefinedSlots.empty())
        fine_slots = VoxelRegion.World.Fine.solid_slots_at(s, cell)
        sub_slots = Map.merge(RefinedSlots.to_map(refined), fine_slots)
        has_sub? = map_size(sub_slots) > 0

        slots =
          sub_slots
          |> Map.values()
          |> Enum.group_by(fn {m, owner} -> {m, owner} end)
          |> Enum.map(fn {{m, {birth, occurrence} = owner}, values} ->
            # placed_by：放下这个实例的角色 cid（实例记录里的同一份溯源；作者放置或旧实例为 nil）。
            %{
              material: m,
              instance: [birth, occurrence],
              count: length(values),
              placed_by: Map.get(Map.get(s.instances, owner, %{}), :placed_by)
            }
          end)

        row = %{
          cell: Tuple.to_list(cell),
          material: material,
          refined: has_sub?,
          slots: slots,
          placed_by: Canonical.chunk_get(s.placed_by, cell)
        }

        row =
          if detail == :micro and has_sub? do
            Map.put(
              row,
              :micro_cells,
              for(
                {slot, {m, owner}} <- Enum.sort(sub_slots),
                do: %{micro: Prefab.micro_coord(cell, slot), material: m, instance: owner}
              )
            )
          else
            row
          end

        {row, s}
      end)

    assets = CharacterBridge.snapshots_for_cids(state, characters)
    balances = Observation.balance_projection(assets.material_balances, characters)

    snapshot = %{
      seq: state.seq,
      catalog:
        if(state.properties, do: Base.encode16(state.properties.digest, case: :lower), else: nil),
      capacity_units: Canonical.liquid_capacity(state),
      material_balances: balances,
      phase_inventory:
        Map.filter(assets.phase_inventory, fn {{cid, _}, _} -> cid in characters end),
      craft_ledger: state.craft_ledger,
      food_ledger: state.food_ledger,
      probe_occupancy: occupancy
    }

    {:reply, snapshot, %{state | decoded: decoded_before, decoded_lru: decoded_lru_before}}
  end

  defp call({:simulation_snapshot, characters, box}, _, state) do
    in_box = &VoxelRegion.PropertyObservation.contains?(&1, box)
    state = Observation.prepare_component_cache(state, box)
    properties = Observation.property_snapshot(state, box)
    assets = CharacterBridge.snapshots_for_cids(state, characters)

    snapshot =
      Map.merge(properties, %{
        seq: state.seq,
        material_balances: Observation.balance_projection(assets.material_balances, characters),
        liquid_quantities: Map.filter(state.liquid_units, fn {cell, _} -> in_box.(cell) end),
        phase_inventory:
          Map.filter(assets.phase_inventory, fn {{cid, _}, _} -> cid in characters end),
        thermal_accounting: Observation.thermal_accounting(state.thermal, in_box),
        forge_workpieces: Forge.snapshot(state.forges, characters, in_box),
        anima_accounting: Observation.anima_accounting(state, in_box)
      })

    {:reply, snapshot, state}
  end

  # 只测试作者供给入口；不可由 Gate 玩家消息调用。
  defp call({:liquid_experiment, edits}, _, state) do
    cond do
      not Liquids.liquid_enabled?(state) ->
        {:reply, {:error, :liquid_disabled}, state}

      not Enum.all?(edits, fn {cell, _} -> Liquids.liquid_inside?(cell, state.liquid_bounds) end) ->
        {:reply, {:error, :liquid_out_of_bounds}, state}

      true ->
        changes =
          for {cell, m} <- edits,
              Phase.liquid?(m) or Canonical.phase_material?(state, m) or
                Map.has_key?(state.liquid_units, cell),
              into: %{},
              do:
                {cell,
                 if(Phase.liquid?(m) or Canonical.phase_material?(state, m),
                   do: Canonical.liquid_capacity(state),
                   else: 0
                 )}

        values =
          for {cell, m} <- edits,
              Canonical.phase_material?(state, m),
              into: %{},
              do:
                {cell,
                 Phase.quantize(
                   {Phase.energy(
                      %{material: m},
                      1.0,
                      state.properties.materials[m],
                      Canonical.ambient_at(state, cell)
                    ), Canonical.liquid_capacity(state)}
                 )}

        # 一次作者初态沿原事务保存独立参考账，不能算成模拟供热。
        thermal = VoxelRegion.World.Phases.authored(state.thermal, values)

        case Edits.apply_batch(%{state | thermal: thermal}, :operator, edits, false, %{
               liquid_changes: changes,
               phase_values: values
             }) do
          {:ok, next} -> {:reply, {:ok, next.seq}, next}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end
    end
  end

  defp call({:author_regions, regions}, _, state) do
    {delta, _} =
      regions
      |> Enum.with_index(1)
      |> Enum.map_reduce(state.protection, fn {r, n}, p ->
        region =
          %{
            holder: r.holder,
            min: r.min,
            max: r.max,
            created_seq: state.seq + 1,
            created_by: nil
          }
          |> then(fn base ->
            case Map.get(r, :lifecycle) do
              :frozen_grace -> Map.put(base, :lifecycle, :frozen_grace)
              _ -> base
            end
          end)

        {{{state.seq + 1, n},
          if(Protection.overlaps?(p, r.min, r.max), do: :overlap, else: region)},
         Protection.apply(p, %{{state.seq + 1, n} => region})}
      end)

    if Enum.any?(delta, &(elem(&1, 1) == :overlap)),
      do: {:reply, {:error, :region_overlap}, state},
      else: Claims.commit_protection(state, state, :operator, Map.new(delta))
  end

  defp call({:claim_guild_region, actor, min_xz, max_xz, opts}, _, state) do
    Claims.claim_guild_region(state, state, actor, min_xz, max_xz, opts)
  end

  defp call({:claim_units, actor, holder_kind, unit_coords, opts}, _, state) do
    Claims.claim_units(state, state, actor, holder_kind, unit_coords, opts)
  end

  defp call({:release_units, actor, holder_kind, unit_coords}, _, state) do
    Claims.release_units(state, state, actor, holder_kind, unit_coords)
  end

  defp call({:freeze_protection_regions, targets, opts}, _, state) do
    Claims.freeze_regions(state, state, targets, opts)
  end

  defp call({:unfreeze_protection_region, region_id}, _, state) do
    Claims.unfreeze_region(state, state, region_id)
  end

  defp call({:inspect_frozen_box, region_id, opts}, _, state) do
    Claims.inspect_frozen_box(state, region_id, opts)
  end

  defp call({:release_frozen_region, region_id, box, opts}, _, state) do
    Claims.release_frozen_region(state, region_id, box, opts)
  end

  defp call({:remote_surface_query, actor, request}, _, state),
    do: Casting.remote_surface_query(state, actor, request)

  defp call(:magic_digest, _, state), do: {:reply, state.magic && state.magic.digest, state}

  defp call({:validate_spell_program, _catalog_digest, _program}, _, %{magic: nil} = state) do
    {:reply, {:error, :magic_unavailable}, state}
  end

  defp call({:validate_spell_program, catalog_digest, program}, _, %{magic: magic} = state) do
    reply =
      cond do
        catalog_digest != magic.digest ->
          {:error, :stale_magic_catalog}

        not is_binary(program) ->
          {:error, :invalid_program}

        true ->
          case VoxelRegion.Magic.Program.diagnose_ir(program, magic) do
            {:ok, _decoded} -> :ok
            {:error, _reason} -> {:error, :invalid_program}
          end
      end

    {:reply, reply, state}
  end

  defp call({:caster_state, cid}, _, state) do
    {:reply, caster_view(CasterAccount.load(state, [cid]), cid), state}
  end

  # 玩家施法者状态出口（QUIC 接纳与显式请求）：先开户（无键时一次性充能并提交），再按开户后的账发状态。
  defp call({:send_caster_state, cid, request_id, {gate, identity} = recipient}, _from, state) do
    # 施法快照可先于首次登记写入相干度。只有留场明确撤销了接收方，才拒绝同代迟到请求。
    case {state.caster_coherence[cid], Map.fetch(state.caster_recipients, cid)} do
      {{%{session_epoch: epoch}, _}, _} when epoch > identity.session_epoch ->
        {:reply, {:error, :stale_owner}, state}

      {{^identity, _}, {:ok, nil}} ->
        {:reply, {:error, :invalid_session}, state}

      _ when is_pid(gate) ->
        CasterAccount.run(state, [cid], &open_caster(&1, cid, request_id, recipient))
    end
  end

  defp call({:spell_intent, actor, request}, from, state) do
    case Tools.current_actor(actor) do
      {:ok, current} ->
        Casting.prepare_spell(
          state,
          from,
          Map.put(current, :action_key, {actor.identity, request.client_intent_seq}),
          request
        )

      error ->
        {:reply, error, state}
    end
  end

  defp call({:tool_range, id}, _, state), do: {:reply, Tools.tool_range(state, id), state}

  defp call({:tool_definition, id}, _, state),
    do: {:reply, Map.fetch(state.properties.tools, id), state}

  defp call({:body_tool, actor, request, distance}, _, state) do
    tool = Map.fetch!(state.properties.tools, request.tool_id)
    previous = VoxelRegion.World.Tools.tool_session(state, actor.player, request.tool_id)
    interval = ceil(tool["interval_seconds"] * 1_000_000)
    # 同一工具和地形攻击共用 GCRA，不能交替打人／挖地规避频率。
    with {:ok, scale} <-
           if(request.action == 0,
             do: {:ok, 1.0},
             else: Items.combat_impact_scale(state, actor, request.tool_id)
           ),
         true <- distance <= tool["range_macro"],
         {false, _} <-
           VoxelRegion.World.Tools.body_occluded?(state, actor.eye, request.direction, distance),
         {:ok, session} <-
           if(request.action == 0,
             do: {:ok, nil},
             else:
               Damage.admit_attack(
                 previous,
                 request.client_intent_seq,
                 actor.received_us,
                 interval,
                 actor.tick_us,
                 actor.identity
               )
           ) do
      if session == nil do
        {:reply, {:ok, scale}, state}
      else
        unless Map.has_key?(state.tool_sessions, actor.player), do: Process.monitor(actor.player)

        {:reply, {:ok, scale},
         VoxelRegion.World.Tools.put_tool_session(state, actor.player, request.tool_id, session)}
      end
    else
      false -> {:reply, {:error, :out_of_reach}, state}
      {true, _} -> {:reply, {:error, :occluded}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp call({:material_balances, cid}, _, state) do
    assets = CharacterBridge.snapshots_for_cids(state, [cid])
    view = %{state | material_balances: assets.material_balances}

    {:reply, Enum.map(state.production_materials, &Production.balance_state(view, cid, &1)),
     state}
  end

  defp call({:production_options, cid}, _, state),
    do: {:reply, Production.feasible(state, cid), state}

  defp call({:protected_cells, cid, cells}, _, state),
    do:
      {:reply, Enum.reject(cells, &Access.writable?({:character, cid}, state.protection, [&1])),
       state}

  defp call({:material_supply, cid, _, _}, _, state) when not is_character_id(cid),
    do: {:reply, {:error, :invalid_character_id}, state}

  defp call({:material_supply, cid, supply_id, quantities}, _, state) do
    key = {cid, supply_id}

    case Map.fetch(state.material_supplies, key) do
      {:ok, %{quantities: ^quantities} = receipt} ->
        {:reply, {:ok, receipt.seq}, state}

      {:ok, _} ->
        {:reply, {:error, :material_supply_conflict}, state}

      :error ->
        valid =
          is_binary(supply_id) and byte_size(supply_id) > 0 and
            is_map(quantities) and map_size(quantities) > 0 and
            Enum.all?(quantities, fn {material, units} ->
              material in state.production_materials and is_integer(units) and units > 0 and
                (not Canonical.phase_material?(state, material) or state.thermal != nil)
            end)

        if valid do
          CharacterBridge.run(state, cid, &Production.supply_materials(&1, key, quantities))
        else
          {:reply, {:error, :invalid_material_supply}, state}
        end
    end
  end

  defp call({:protection_holder, cell}, _, state),
    do: {:reply, {:ok, Protection.holder(state.protection, cell)}, state}

  defp call({:enclave_truce?, from, to}, _, state),
    do: {:reply, Protection.enclave_truce?(state.protection, from, to), state}

  defp call({:inspect_consumable, id, slots}, _, s),
    do: {:reply, Items.inspect_consumable(s, id, slots), s}

  defp call({:consume_item, cid, id, slots, expected}, _, s),
    do: Items.consume_item(s, cid, id, slots, expected)

  defp call({:equipment_state, cid, gate}, _, state), do: Items.equipment_state(state, cid, gate)
  defp call({:equipment_change, cid, op}, _, state), do: Items.change(state, cid, op)

  defp call({:item_balances, cid}, _, state),
    do: {:reply, Items.list_for_character(state, cid), state}

  defp call({:check_craft_station, actor, request}, _, state),
    do: Items.check_craft_station(state, actor, request)

  defp call({:claim_craft, actor, request}, _, state),
    do: Items.claim_craft(state, actor, request)

  defp call({:channel_prepare, :sort, actor, request}, _, state),
    do: {:reply, VoxelRegion.World.Production.sort_windup(state, actor, request), state}

  defp call({:channel_prepare, :beacon, actor, request}, _, state) do
    {result, next} = VoxelRegion.World.Beacons.prepare(state, actor, request)
    {:reply, result, next}
  end

  defp call({:channel_commit, :sort, actor, request}, _, state) do
    case VoxelRegion.World.Production.sort(state, actor, request) do
      {:ok, next} -> {:reply, {:ok, next.seq}, next}
      error -> {:reply, error, state}
    end
  end

  defp call({:channel_commit, :beacon, actor, request}, _, state) do
    {result, next} = VoxelRegion.World.Beacons.commit_travel(state, actor, request)
    {:reply, result, next}
  end

  defp call({:prefab_license_owner, prefab_id}, _, state),
    do: {:reply, Items.prefab_license_owner(state, prefab_id), state}

  defp call({:prefab_closure, prefab_id}, _, state),
    do: {:reply, Items.prefab_closure(state, prefab_id), state}

  defp call({:craft_item, actor, request}, _, state) do
    case Tools.current_actor(actor) do
      {:ok, actor} -> Items.craft_item(state, actor, request)
      error -> {:reply, error, state}
    end
  end

  defp call({:prospect, cid, area}, _, state), do: Items.prospect(state, cid, area)

  defp call({:set_prefab_license, actor, prefab_id, mode, price}, _, state) do
    case Tools.current_actor(actor) do
      {:ok, actor} -> Items.set_prefab_license(state, actor.cid, prefab_id, mode, price)
      error -> {:reply, error, state}
    end
  end

  defp call({:prefab_license_status, prefab_id, cid}, _, state),
    do: {:reply, Items.prefab_license_status(state, prefab_id, cid), state}

  defp call({:gm_prepare, key, args}, _from, state),
    do: {:reply, VoxelRegion.World.Gm.prepare_move(state, key, args), state}

  defp call({:gm, key, :move_instance, args, geometry} = message, from, state),
    do:
      VoxelRegion.World.Gm.run(state, key, :move_instance, args, geometry)
      |> missing_pages(message, from)

  defp call({:gm, key, op, args} = message, from, state),
    do: VoxelRegion.World.Gm.run(state, key, op, args) |> missing_pages(message, from)

  defp call({:parcel_export, box}, _, state) do
    {result, state} = VoxelRegion.World.Parcel.export(state, box)
    {:reply, result, state}
  end

  defp call({:parcel_prepare, key}, _, state),
    do: {:reply, VoxelRegion.World.Parcel.preparation(state, key), state}

  defp call({:parcel_install, key, parcel, delta, definitions}, _, state),
    do: VoxelRegion.World.Parcel.install(state, key, parcel, delta, definitions, [])

  defp call({:parcel_install, key, parcel, delta, definitions, opts}, _, state),
    do: VoxelRegion.World.Parcel.install(state, key, parcel, delta, definitions, opts)

  defp call({:beacon_install, key, record}, _, state),
    do: VoxelRegion.World.Beacons.install(state, key, record)

  defp call({:service_anchor_install, key, record}, _, state),
    do: VoxelRegion.World.ServiceAnchors.install(state, key, record)

  defp call({:service_anchor_directory, pid}, from, state) when is_pid(pid) do
    call(:service_anchor_directory, from, VoxelRegion.World.ServiceAnchors.subscribe(state, pid))
  end

  defp call(:service_anchor_directory, _, state) do
    {entries, state} = VoxelRegion.World.ServiceAnchors.directory(state)
    {:reply, entries, state}
  end

  defp call({:clear_airway, key, island, step, opts}, _, state),
    do: VoxelRegion.World.AirwayClearance.clear(state, key, island, step, opts)

  defp call({:beacon_directory, cid}, _, state),
    do: {:reply, VoxelRegion.World.Beacons.directory(state, cid), state}

  defp call({:beacon_check_source, actor, beacon_id}, _, state) do
    {result, state} = VoxelRegion.World.Beacons.check_source(state, actor, beacon_id)
    {:reply, result, state}
  end

  defp call({:beacon_check_destination, cid, beacon_id, opts}, _, state) do
    {result, state} = VoxelRegion.World.Beacons.check_destination(state, cid, beacon_id, opts)
    {:reply, result, state}
  end

  defp call({:footing_at, actor, {fx, fy, fz} = local_feet}, _, state) do
    cell = {floor(fx), floor(fy + 0.5) - 1, floor(fz)}
    state = Edits.ensure_sources(state, [cell])

    case Canonical.foot_target(state, %{feet: local_feet}) do
      {:ok, foot, state} ->
        writable =
          Access.writable?(Access.character_principal(actor), state.protection, [
            Damage.macro(foot)
          ])

        {:reply, {:ok, %{material: foot.material, writable: writable}}, state}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp call({:liquid_fill, cid, key, material, seed, level_y, max_cells} = message, from, state) do
    case Map.fetch(state.material_supplies, {cid, {:liquid_fill, key}}) do
      {:ok, receipt} ->
        {:reply, {:ok, receipt}, state}

      :error ->
        case Liquids.liquid_fill_commit(state, cid, key, material, seed, level_y, max_cells) do
          {:ok, receipt, next} -> {:reply, {:ok, receipt}, next}
          {:error, reason} -> {:reply, {:error, reason}, state} |> missing_pages(message, from)
        end
    end
  end

  defp call({:blueprint_action_intent, _, _} = message, from, state),
    do: call({:prepare_intent, message}, from, state)

  defp call({:production_intent, actor, request} = message, from, state) do
    with {:ok, current} <- Tools.current_actor(actor),
         true <- state.production_materials != [],
         :ready <- posed(state, message, from, {:production_intent, current, request}) do
      Production.build_target(state, current, request) |> missing_pages(message, from)
    else
      {:deferred, _} = deferred -> deferred
      false -> {:reply, {:error, :production_unavailable}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp call({:attachment_intent, actor, request} = message, from, state) do
    with {:ok, current} <- Tools.current_actor(actor),
         true <- state.properties != nil,
         :ready <- posed(state, message, from, {:attachment_intent, current, request}) do
      AttachmentOps.attachment_target(state, current, request) |> missing_pages(message, from)
    else
      {:deferred, _} = deferred -> deferred
      false -> {:reply, {:error, :production_unavailable}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp call({:wild_impact, mob_id, macro_cell, impact_spec}, _from, state) do
    Tools.apply_wild_impact(state, mob_id, macro_cell, impact_spec)
  end

  defp call({:tool_intent, actor, request} = message, from, state) do
    started = System.monotonic_time(:microsecond)
    before = state
    tool = Map.fetch!(state.properties.tools, request.tool_id)

    result =
      case tool_actor(actor, request) do
        {:error, reason} ->
          {:reply, {:error, reason}, before}

        {:ok, actor} ->
          refreshed = System.monotonic_time(:microsecond)

          # 普通工具用刷新姿态，范围即时段用Scene冻结姿态；均按实际裁决姿态复核闭包，缺页装齐重放。
          case posed(state, message, from, {:tool_intent, actor, request}) do
            {:deferred, _} = deferred -> deferred
            :ready -> tool_owner(before, state, actor, request, tool, started, refreshed)
          end
      end

    Logger.info(
      "voxel_tool_owner_done request_id=#{request.request_id} node=#{node()} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
    )

    result
  end

  defp call({:publish_prefabs, {catalog, ids, roots}}, _from, state) do
    cond do
      Enum.any?(Map.keys(catalog), &Prefab.Fine.official?/1) ->
        {:reply, {:error, :fine_unsupported}, state}

      Enum.any?(state.published, &MapSet.member?(ids, &1.id)) ->
        {:reply, {:error, :prefab_source_conflict}, state}

      true ->
        {:reply, :ok,
         %{
           state
           | prefabs: Map.merge(state.prefabs, catalog),
             system_prefab_ids: MapSet.union(state.system_prefab_ids, ids),
             system_prefab_roots: roots
         }}
    end
  end

  defp call(:mechanism_accounting, _, state),
    do: {:reply, VoxelRegion.World.MechanismEnergy.accounting(state), state}

  defp call({:mechanism_supply, actor, id, op}, _, state),
    do: Mechanisms.supply(state, actor, id, op)

  defp call(:mechanism_snapshot, _, state), do: {:reply, Mechanisms.snapshot(state), state}

  defp call({:movable_part_intent, actor, r, definitions}, _, state),
    do: VoxelRegion.World.MovableParts.intent(state, actor, r, definitions)

  defp call({:mechanism_intent, actor, request}, _, state),
    do: Mechanisms.intent(state, actor, request)

  defp call(:prefab_catalog, _, state),
    do: {:reply, VoxelRegion.Prefab.Catalog.public(state.prefabs), state}

  defp call({:prefab_request, operation}, from, state) do
    {:input, context, _} = state.input_current
    VoxelRegion.World.Definitions.start(state, from, context.request_ref, operation)
  end

  defp call({:prefab_inputs, token, roots}, {pid, _}, state) do
    {reply, state} = VoxelRegion.World.Definitions.inputs(state, token, pid, roots)
    {:reply, reply, state}
  end

  defp call({:prefab_loaded, token, id, bytes}, {pid, _}, state) do
    {reply, state} = VoxelRegion.World.Definitions.loaded(state, token, pid, id, bytes)
    {:reply, reply, state}
  end

  defp call({:prefab_known, token, ids}, {pid, _}, state),
    do: {:reply, VoxelRegion.World.Definitions.known(state, token, pid, ids), state}

  defp call(:published_prefab_metadata, _, state),
    do: {:reply, state.system_prefab_roots ++ state.published, state}

  defp call(:property_catalog_bytes, _, %{properties: nil} = state),
    do: {:reply, {:error, :property_catalog_unavailable}, state}

  defp call(:property_catalog_bytes, _, state),
    do: {:reply, {:ok, state.properties.raw_bytes}, state}

  defp call(:material_catalog, _, state), do: {:reply, state.properties, state}

  defp call({:publish_prefab, actor, {id, bytes, geometry}, name}, _, state) do
    with {:ok, actor} <- Tools.current_actor(actor),
         true <-
           not MapSet.member?(state.system_prefab_ids, id) or {:error, :system_prefab_immutable},
         :ok <- Mechanisms.validate(state, geometry),
         {:ok, cache} <- Cache.put(state.cache, {:prefab, id}, bytes, id),
         {:ok, published} <- Prefabs.persist_prefab(state, actor.cid, name, id, bytes) do
      descriptor =
        VoxelRegion.Prefab.Catalog.descriptor(
          id,
          Path.join(state.prefab_dir, Base.encode16(id, case: :lower) <> ".vxpd"),
          byte_size(bytes),
          geometry
        )

      {:reply, {:ok, id},
       %{
         state
         | prefabs: Map.put(state.prefabs, id, descriptor),
           published: published,
           cache: cache
       }}
    else
      {:error, reason, _cache} -> {:reply, {:error, {:definition_cache, reason}}, state}
      error -> {:reply, error, state}
    end
  end

  defp call({:instance_cells, id}, _from, state) do
    cells = Prefabs.owner_cells(state, id)
    {:reply, if(cells == [], do: {:error, :instance_not_found}, else: {:ok, cells}), state}
  end

  defp call({:replacement_cells, target, geometry}, _from, state) do
    result =
      with {:ok, instance} <- Prefabs.fetch_instance(state, target),
           {:ok, _cells, macros} <-
             Prefabs.definition_cells(geometry, instance.anchor, instance.orientation) do
        {:ok, Enum.uniq(Prefabs.owner_cells(state, target) ++ macros)}
      end

    {:reply, result, state}
  end

  defp call(
         {:place_prefab, _id, anchor, orientation, %{summary: %{fine: _}} = geometry},
         _from,
         state
       ),
       do: VoxelRegion.World.Fine.place(state, geometry, anchor, orientation, :author)

  defp call({:place_prefab, _id, anchor, orientation, geometry}, _from, state) do
    Prefabs.place_tree(state, state, geometry, anchor, orientation, {0, 0}, 0, [])
  end

  defp call({:prefab_intent, actor, kind, request, geometry} = message, from, state) do
    with {:ok, actor} <- Tools.current_actor(actor) do
      request = Map.put(request, :prefab_operation, kind)
      previous = Map.get(state.build_sessions, actor.gate)

      cond do
        previous != nil and previous.request == request ->
          {:reply, previous.result, state}

        previous != nil and request.client_intent_seq <= previous.request.client_intent_seq ->
          {:reply, {:error, :replayed_build}, state}

        true ->
          {:reply, reply, next} =
            with :ok <-
                   if(kind in [:voxel_prefab_place_v1, :voxel_prefab_replace_v1],
                     do: Items.authorize_prefab_use(state, actor.cid, request.definition_id),
                     else: :ok
                   ),
                 :ok <-
                   Access.authorize_cells(
                     Access.character_principal(actor),
                     state.protection,
                     Prefabs.prefab_intent_cells(state, kind, request, geometry),
                     :character_intent
                   ) do
              payers =
                if match?(%{definition: %{mechanism: m}} when is_map(m), geometry),
                  do: [actor.cid],
                  else: []

              CasterAccount.run(
                state,
                payers,
                &Prefabs.player_prefab(&1, actor, kind, request, geometry)
              )
            else
              error -> {:reply, error, state}
            end

          if match?({:error, {:pages_missing, _}}, reply) do
            missing_pages({:reply, reply, next}, message, from)
          else
            unless previous != nil, do: Process.monitor(actor.gate)

            next = %{
              next
              | build_sessions:
                  Map.put(next.build_sessions, actor.gate, %{request: request, result: reply})
            }

            {:reply, reply, next}
          end
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp call({:city_unit_intent, actor, key, unit, geometry}, _from, state) do
    VoxelRegion.World.CityConstruction.execute(state, actor, key, unit, geometry)
  end

  defp call({:city_unit_receipts, project_id, plan_rev}, _from, state) do
    {:reply, VoxelRegion.World.CityConstruction.receipts(state, project_id, plan_rev), state}
  end

  defp call({:remove_prefab, id}, _from, state) do
    case Map.fetch(state.instances, id) do
      :error ->
        {:reply, {:error, :instance_not_found}, state}

      {:ok, %{fine: _}} ->
        {:reply, {:error, :fine_unsupported}, state}

      {:ok, _} ->
        ids = Prefabs.subtree_ids(state, id)
        cells = Prefabs.subtree_cells(state, ids)
        {next, settlement} = Prefabs.clear_subtree_with_fine(state, ids, cells)
        Prefabs.prefab_reply(state, next, :operator, cells, settlement)
    end
  end

  defp call({:replace_prefab, target, definition}, _from, state) do
    with {:ok, instance} <- Prefabs.fetch_instance(state, target),
         :ok <- Prefabs.replaceable(state, instance),
         true <-
           not (Map.has_key?(instance, :fine) or Map.has_key?(definition.summary, :fine)) ||
             {:error, :fine_unsupported} do
      ids = Prefabs.subtree_ids(state, target)
      cells = Prefabs.subtree_cells(state, ids)
      {next, settlement} = Prefabs.clear_subtree_with_fine(state, ids, cells)

      Prefabs.place_tree(
        state,
        next,
        definition,
        instance.anchor,
        instance.orientation,
        Map.get(instance, :parent_id, {0, 0}),
        Map.get(instance, :component_slot, 0),
        cells,
        nil,
        settlement
      )
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp call(:admit_island_seam, _, state),
    do: {:reply, VoxelRegion.World.Fine.seam(state), state}

  defp call(:stats, _from, state) do
    stats =
      Cache.stats(state.cache)
      |> Map.merge(VoxelRegion.World.PageCut.backlog(state))
      |> Map.merge(%{
        scope: %{
          canonical_data:
            if(state.resident == :all, do: "loaded_persistent_state", else: "resident_pages"),
          cache: "process_local",
          runtime: "world",
          disk: "not_counted"
        },
        simulation_io: VoxelRegion.World.PageLoad.observe(state),
        residency: Residency.observe(state),
        simulation_progress: %{
          thermal: Thermal.progress(state),
          liquid: VoxelRegion.World.Liquids.progress(state),
          projectiles: VoxelRegion.World.Projectiles.progress(state)
        },
        magic_admission: VoxelRegion.World.MagicAdmission.observe(state),
        entries: Cache.stats(state.cache).namespaces.payload.entries,
        shared_cache: Cache.stats(state.cache),
        prefab_residency: %{
          definitions: map_size(state.prefabs),
          preparing: map_size(state.prefab_requests),
          source_inflight_bytes: state.prefab_source_bytes,
          cache: Cache.stats(state.cache).namespaces.prefab
        },
        retained_transactions: map_size(state.entries),
        circuit_component_limit: state.circuit_component_limit,
        checkpoint_scheduled:
          state.page_store.timer != nil or state.page_store.cut != nil or state.page_store.wanted,
        published_seq: state.page_store.published,
        dirty_units: MapSet.size(state.page_dirty),
        checkpoints: state.checkpoints,
        resident_pages: resident_count(state),
        page_loads: map_size(state.page_load.tasks),
        page_waiters: map_size(state.page_load.callers),
        lru_bytes: Cache.stats(state.cache).namespaces.payload.value_bytes,
        resident_bytes: 0,
        cache_limit: Cache.stats(state.cache).limit_bytes,
        overlay_cells: map_size(state.overlay),
        overlay_regions: map_size(state.overlay_regions),
        snapshot_regions: MapSet.size(state.snapshots),
        decoded_regions: map_size(state.decoded),
        decoded_bytes: state.decoded_lru.bytes,
        decoded_cache: DecodedCache.stats(state.decoded_lru),
        thermal_domain: VoxelRegion.ThermalDomain.stats(state.thermal_work.domain),
        region_bases: map_size(state.region_bases),
        refined_macros: map_size(state.refined),
        attachment_slots: map_size(state.attachments),
        attachment_bytes: :erlang.external_size(state.attachments),
        instances: map_size(state.instances),
        damaged_targets: map_size(state.damage),
        damage_state_bytes: :erlang.external_size(state.damage),
        property_digest:
          if(state.properties, do: Base.encode16(state.properties.digest, case: :lower)),
        generated: state.source.generated(state.source_state)
      })

    {:reply, stats, state}
  end

  defp call({:serve_cached, client_version, items}, _from, state) do
    started = System.monotonic_time(:microsecond)
    {{cv, hits, misses} = reply, state} = Payloads.serve_cached(state, client_version, items)

    if map_size(hits) > 0 do
      Logger.info(
        "voxel_serve_cached hits=#{map_size(hits)} misses=#{length(misses)} cv=#{cv} us=#{System.monotonic_time(:microsecond) - started}"
      )
    end

    {:reply, reply, state}
  end

  defp call({:serve_item, token, client_version, item}, _from, state) do
    started = System.monotonic_time(:microsecond)

    # 浏览请求只保留最终载荷缓存，期间解码的源数据随本区域释放。
    {job, served} = Payloads.serve_item(state, client_version, item)

    {ref, served} =
      case job.input do
        input
        when is_tuple(input) and
               elem(input, 0) in [
                 :coalesce,
                 :encode,
                 :encode_with_bases,
                 :read_source,
                 :decode_and_encode
               ] ->
          VoxelRegion.World.PageLoad.capture_payload(served, token, {item.level, item.region})

        _ ->
          {nil, served}
      end

    Logger.info(
      "voxel_serve_prepare level=#{item.level} region=#{inspect(item.region)} " <>
        "hit=#{Payloads.cached?(state, {item.level, item.region})} us=#{System.monotonic_time(:microsecond) - started}"
    )

    {:reply, {:ok, Map.put(job, :cache_ref, ref)},
     %{served | decoded: state.decoded, decoded_lru: state.decoded_lru}}
  end

  defp call({:serve_result, _token, _ref, _item, nil, :missing}, _from, state),
    do: {:reply, :ok, state}

  defp call({:serve_result, token, ref, item, {bytes, header}, kind}, _from, state) do
    key = {item.level, item.region}

    # 凭证只随该区域（含 ring／细节）的既有内容失效撤销；无关热属性提交不废弃合法字节。
    checked_liquid = VoxelRegion.World.PageLoad.prepared_liquid_checked(state, token)
    {current, state} = VoxelRegion.World.PageLoad.finish_payload(state, token, key, ref)

    state =
      if current and not Payloads.cached?(state, key) do
        state = Payloads.cache_put(state, key, bytes, header)

        case key do
          {0, region} ->
            if MapSet.member?(checked_liquid, region) and
                 Map.has_key?(state.liquid_adopted, region),
               do: Payloads.mark_liquid_checked(state, region),
               else: state

          _ ->
            state
        end
      else
        state
      end

    # entries 沿用原来已知的客户端基底；完整响应才发布新的可核对头。
    state =
      if kind == :entries,
        do: state,
        else: %{
          state
          | served_headers: Map.put(state.served_headers, key, {header.seq, header.hash})
        }

    {:reply, :ok, state}
  end

  defp call({:place_core, principal, coord, material}, _from, state) do
    with :ok <- Access.authorize(principal, :character_intent),
         true <-
           (MmoContracts.VoxelMaterialCatalog.valid_id?(material) and
              MmoContracts.VoxelMaterialCatalog.blocks_movement?(material)) ||
             {:error, :invalid_material},
         :ok <- Access.authorize_cells(principal, state.protection, [coord], :character_intent),
         {:ok, {0, _}, read} <- Canonical.cell_value(state, 0, coord),
         false <- Map.has_key?(read.refined, coord),
         {:ok, entry, next} <- Edits.do_apply_edit(read, principal, coord, material) do
      {:reply, {:ok, entry.seq}, next}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
      {:error, :missing, _} -> {:reply, {:error, :missing_region}, state}
      _ -> {:reply, {:error, :occupied}, state}
    end
  end

  # 原始编辑：主体是否可写这些格由提交入口的写集检查判定（`Log.append_journal/3`），这里不另算格。
  defp call({:apply_edit, principal, coord, material}, from, state) do
    result =
      with {:ok, state} <- Liquids.raw_liquid_edit(state, [{coord, material}]),
           do: Edits.do_apply_edit(state, principal, coord, material)

    case result do
      {:ok, :noop, state} ->
        Log.acknowledge_noop(state, from)
        {:reply, {:ok, state.seq}, state}

      {:ok, entry, state} ->
        {:reply, {:ok, entry.seq}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # 游标早于已发布前缀：其后的历史已退休，显式拒绝，调用方改走 `canonical_snapshot_and_subscribe`（m2a §6.3，评审 R6）。
  defp call({:subscribe, _pid, have_seq, _box, _min_level}, _from, state)
       when state.page_store.published != nil and have_seq < state.page_store.published,
       do: {:reply, {:error, :cursor_expired}, state}

  defp call({:subscribe, pid, have_seq, box, min_level}, _from, state) do
    unless Map.has_key?(state.subs, pid), do: Process.monitor(pid)
    filter = {box, min_level}

    state.entries
    |> Enum.filter(fn {seq, _entry} -> seq > have_seq end)
    |> Enum.sort_by(fn {seq, _} -> seq end)
    |> Enum.each(fn {_, entry} -> Observation.send_filtered(pid, entry, filter) end)

    {:reply, :ok, %{state | subs: Map.put(state.subs, pid, filter)}}
  end

  # 供测试与诊断读历史：纯属性事务与检查点在内存只留投影字段，正文从持久日志补回。
  defp call({:canonical_deltas_after, since}, _from, state) do
    published = state.page_store.published || 0

    reply =
      cond do
        since >= state.seq ->
          []

        since < published ->
          {:error, :before_world_prefix}

        true ->
          state.canonical_deltas
          |> Enum.take_while(&(&1.transaction_seq > since))
          |> Enum.reverse()
      end

    {:reply, reply, state}
  end

  defp call({:entries_after, seq}, _from, state)
       when state.page_store.published != nil and seq < state.page_store.published,
       do: {:reply, {:error, :cursor_expired}, state}

  defp call({:entries_after, seq}, _from, %{log: {backend, handle}} = state) do
    retained =
      state.entries
      |> Enum.filter(fn {s, _} -> s > seq end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    bodies =
      if Enum.any?(retained, &Log.projection?/1),
        do: Map.new(for(txn <- backend.replay(handle), txn.seq > seq, do: {txn.seq, txn})),
        else: %{}

    {:reply,
     Enum.map(retained, &if(Log.projection?(&1), do: Map.fetch!(bodies, &1.seq), else: &1)),
     state}
  end

  # 同回合冻结输入并登记订阅；编码与属性汇总均由同一个发送进程完成，后续增量排在快照标记之后。
  defp call({:canonical_snapshot, box, pid, request, include_chunks, opts, token}, from, state) do
    checked_liquid = VoxelRegion.World.PageLoad.prepared_liquid_checked(state, token)
    state = VoxelRegion.World.PageLoad.release_preparation(state, token, elem(from, 0))
    call_canonical_snapshot(box, pid, request, include_chunks, opts, checked_liquid, from, state)
  end

  defp call({:canonical_snapshot, box, pid, request, include_chunks, token}, from, state)
       when not is_list(token) do
    checked_liquid = VoxelRegion.World.PageLoad.prepared_liquid_checked(state, token)
    state = VoxelRegion.World.PageLoad.release_preparation(state, token, elem(from, 0))
    call_canonical_snapshot(box, pid, request, include_chunks, [], checked_liquid, from, state)
  end

  defp call({:canonical_snapshot, box, pid, request, include_chunks, opts}, from, state)
       when is_list(opts) do
    call_canonical_snapshot(box, pid, request, include_chunks, opts, MapSet.new(), from, state)
  end

  defp call({:window_payloads, token, payloads}, {feed, _}, state) do
    state =
      case Map.get(state.canonical_snapshots, token) do
        %{feed: ^feed} = job -> accept_window_payloads(state, job, payloads)
        _ -> state
      end

    {:reply, :ok, state}
  end

  defp call({:window_finished, token, result, payloads}, {feed, _}, state) do
    case Map.pop(state.canonical_snapshots, token) do
      {nil, _} ->
        {:reply, :ok, state}

      {%{feed: ^feed} = job, jobs} ->
        delete_snapshot_views(state, token)

        state =
          if result == :ok,
            do: accept_window_payloads(state, job, payloads),
            else: state

        state =
          if result == :ok,
            do: state,
            else: %{
              state
              | canonical_subs: Map.delete(state.canonical_subs, job.subscriber),
                canonical_feeds: Map.delete(state.canonical_feeds, job.subscriber)
            }

        GenServer.reply(job.from, result)
        {:reply, :ok, %{state | canonical_snapshots: jobs}}
    end
  end

  defp call({:window_geometry, token, rows}, {feed, _}, state) do
    state =
      case Map.get(state.canonical_snapshots, token) do
        %{feed: ^feed, geometry_inputs: inputs} ->
          VoxelRegion.World.WindowSnapshot.accept_geometry(state, inputs, rows)

        _ ->
          state
      end

    {:reply, :ok, state}
  end

  defp call({:apply_edits, principal, edits}, from, state) do
    result =
      with {:ok, read} <- Liquids.raw_liquid_edit(state, edits),
           do: Edits.apply_batch(read, principal, edits)

    case result do
      {:ok, next_state} ->
        if next_state.seq == state.seq, do: Log.acknowledge_noop(next_state, from)
        {:reply, {:ok, next_state.seq}, next_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp call({:apply_liquid_cells, [], _material}, _from, state) do
    {:reply, {:ok, state.seq}, state}
  end

  defp call({:apply_liquid_cells, cell_modes, material}, _from, state) do
    cond do
      not Liquids.liquid_enabled?(state) ->
        {:reply, {:error, :liquid_disabled}, state}

      not Phase.liquid?(material) ->
        {:reply, {:error, :invalid_liquid_material}, state}

      true ->
        capacity = Canonical.liquid_capacity(state)
        bounds = state.liquid_bounds

        oob_fills =
          for {cell, mode} <- cell_modes,
              mode == :fill or (is_integer(mode) and mode > 0),
              not Liquids.liquid_inside?(cell, bounds),
              do: cell

        refined_fills =
          for {cell, mode} <- cell_modes,
              mode == :fill or (is_integer(mode) and mode > 0),
              Liquids.liquid_inside?(cell, bounds),
              Map.has_key?(state.refined, cell),
              do: cell

        cond do
          oob_fills != [] ->
            {:reply, {:error, {:liquid_out_of_bounds, Enum.sort(oob_fills)}}, state}

          refined_fills != [] ->
            {:reply, {:error, {:liquid_refined_conflict, Enum.sort(refined_fills)}}, state}

          true ->
            changes =
              for {cell, mode} <- cell_modes,
                  Liquids.liquid_inside?(cell, bounds),
                  not Map.has_key?(state.refined, cell),
                  into: %{} do
                case mode do
                  :fill -> {cell, capacity}
                  :drain -> {cell, 0}
                  q when is_integer(q) and q >= 0 -> {cell, min(q, capacity)}
                end
              end

            if map_size(changes) == 0 do
              {:reply, {:ok, state.seq}, state}
            else
              case Liquids.commit_liquid(state, :operator, changes, %{liquid_material: material}) do
                {:ok, next_state} -> {:reply, {:ok, next_state.seq}, next_state}
                {:error, reason} -> {:reply, {:error, reason}, state}
              end
            end
        end
    end
  end

  defp call(:compact, from, state) do
    case Mechanisms.freeze(state) do
      {:ok, next} -> {:noreply, VoxelRegion.World.PageCut.compact(next, from)}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp call({:export_file_snapshot, target_dir}, _from, state) do
    case state.log do
      {OverlayLog.File, log_path} ->
        writer = get_in(state, [:page_store, :writer])

        if is_pid(writer) and Process.alive?(writer) do
          :ok = VoxelRegion.World.PageWriter.sync(writer)
        end

        world_dir = Path.dirname(log_path)
        {:reply, copy_file_snapshot(world_dir, target_dir, state.seq), state}

      _ ->
        {:reply, {:error, :unsupported_log_backend}, state}
    end
  end

  defp call_canonical_snapshot(
         box,
         pid,
         request,
         include_chunks,
         opts,
         checked_liquid,
         from,
         state
       ) do
    started = System.monotonic_time(:microsecond)

    Logger.info(
      "voxel_window_stage stage=world_start request=#{inspect(request)} pid=#{inspect(self())} at_us=#{System.system_time(:microsecond)}"
    )

    unless Map.has_key?(state.canonical_subs, pid), do: Process.monitor(pid)

    feed =
      Map.get_lazy(state.canonical_feeds, pid, fn ->
        VoxelRegion.CanonicalFeed.start(pid, self())
      end)

    token = make_ref()

    deferred = Keyword.get(opts, :defer_properties, false)
    collision_opts = if deferred, do: Keyword.put(opts, :include_properties, false), else: opts

    {property_view, geometry_inputs} =
      cond do
        deferred ->
          VoxelRegion.World.WindowSnapshot.freeze_properties_view(state, box, opts)

        Keyword.get(opts, :include_properties, true) ->
          {nil, VoxelRegion.World.WindowSnapshot.geometry_inputs(state, box)}

        true ->
          {nil, %{}}
      end

    collision_view =
      VoxelRegion.World.WindowSnapshot.freeze_view(state, box, collision_opts)
      |> Map.put(:food_receipts, CharacterBridge.pending_food(state))

    :ets.insert(state.snapshot_ets, {{token, :collision}, collision_view})

    if property_view != nil,
      do: :ets.insert(state.snapshot_ets, {{token, :properties}, property_view})

    job = %{
      subscriber: pid,
      feed: feed,
      from: from,
      payload_keys: MapSet.new(CollisionSource.regions(box), &{0, &1}),
      liquid_checked: checked_liquid,
      geometry_inputs: geometry_inputs
    }

    send(
      feed,
      {:snapshot, token, state.snapshot_ets, request, box, include_chunks,
       Canonical.liquid_capacity(state), opts}
    )

    Logger.info(
      "voxel_window_stage stage=world_send request=#{inspect(request)} pid=#{inspect(self())} at_us=#{System.system_time(:microsecond)} elapsed_us=#{System.monotonic_time(:microsecond) - started}"
    )

    {:noreply,
     %{
       state
       | canonical_subs: Map.put(state.canonical_subs, pid, box),
         canonical_feeds: Map.put(state.canonical_feeds, pid, feed),
         canonical_snapshots: Map.put(state.canonical_snapshots, token, job)
     }}
  end

  defp tool_actor(actor, %{granularity: 6}) do
    # 即时段的源/目标几何共同冻结在Scene采样时；装页后只复核源身份，不混入另一时刻的位置。
    with {:ok, current} <- Tools.current_actor(actor) do
      if current.life_generation == actor.life_generation,
        do: {:ok, Map.merge(current, Map.take(actor, [:eye, :position, :yaw, :sim_tick]))},
        else: {:error, :stale_life}
    end
  end

  defp tool_actor(actor, _request), do: Tools.current_actor(actor)

  defp tool_owner(before, state, actor, %{granularity: 6} = request, tool, _started, _refreshed),
    do: VoxelRegion.World.AreaTool.run(before, state, actor, request, tool)

  # 战斗招式只走 g=6 判定区，不经精确射线落到地形／构件／附件（设计 §6.4）。
  defp tool_owner(
         before,
         _state,
         _actor,
         _request,
         %{"target_mode" => mode},
         _started,
         _refreshed
       )
       when mode != "precise",
       do: {:reply, {:error, :invalid_tool}, before}

  defp tool_owner(before, state, actor, request, tool, started, refreshed) do
    Logger.info(
      "voxel_tool_owner request_id=#{request.request_id} node=#{node()} started_us=#{started} refresh_us=#{refreshed - started}"
    )

    resolved =
      if request.action == 0 do
        Tools.tool_target(state, actor, request, tool)
      else
        match_fn = fn target ->
          Tools.same_tool_target?(target, request) and
            not (tool["action"] == "circuit.toggle" and target.granularity == 2 and
                   target.micro != request.micro)
        end

        case Tools.resolve_tool_target(state, actor, request, tool, match_fn) do
          {:ok, target, _eye, next_state} -> {:ok, target, next_state}
          other -> other
        end
      end

    case resolved do
      {:error, reason, _} ->
        {:reply, {:error, reason}, before}

      {:ok, target, state} ->
        target = Canonical.property_state(state, target)

        cond do
          request.action == 0 ->
            reply = Observation.public_property(%{target | request_id: request.request_id})

            {reply, state} =
              if Map.get(request, :reaction_preview, false),
                do: VoxelRegion.World.ReactionSupply.preview(state, reply),
                else: {reply, state}

            {:reply, {:ok, reply}, state}

          Phase.liquid?(target.material) and tool["action"] not in ["phase.cool", "phase.heat"] ->
            {:reply, {:error, :use_liquid_tool}, before}

          # R8-07：散体格只能舀取（工具 11），镐采与拆解都不接受；点燃、认领等非损伤工具照常。
          Canonical.loose_cell?(state, target) and String.starts_with?(tool["action"], "damage") ->
            {:reply, {:error, :use_liquid_tool}, before}

          # 叶损伤按owner，开关却按微格存状态：B的声明不能因同leaf而授权射线实际命中的A。
          not Tools.same_tool_target?(target, request) or
              (tool["action"] == "circuit.toggle" and target.granularity == 2 and
                 target.micro != request.micro) ->
            {:reply, {:error, :stale_target}, state}

          # 受保护区域许可（先于玩法原因报出）：认领工具自身的规则在其适配里裁决；信标调谐不改世界，不受区域限制。
          tool["action"] not in ["protection.claim", "beacon.use"] and
              Access.authorize_cells(
                Access.character_principal(actor),
                state.protection,
                Claims.target_cells(state, target),
                :character_intent
              ) != :ok ->
            {:reply, {:error, :protected_region}, state}

          true ->
            Tools.attack_target(before, state, actor, request, target, tool)
        end
    end
  end

  defp prepare_intent(state, from, message, {prepared, exact, ids}, added) do
    {:input, context, _} = state.input_current
    needs = {prepared ++ added, Enum.uniq(exact ++ context.page_dependencies), ids}

    missing =
      Enum.filter(added, &(Edits.needs_source?(state, &1) and not Payloads.cached?(state, &1)))

    # 编辑链上的 L1+ 区域：载荷可能已缓存，但归约读的是解码后的来源。
    undecoded = for {level, _} = key <- added, level > 0, Edits.needs_source?(state, key), do: key

    if missing == [] and undecoded == [] do
      call({:prepared_intent, needs, message, []}, from, state)
    else
      token = make_ref()
      state = VoxelRegion.World.PageLoad.prepare(state, token, elem(from, 0), needs)
      view = VoxelRegion.GeneratedStore.project_view(state.source_state, missing ++ undecoded)
      {:reply, {:prepare, token, state.source, view, needs, missing, undecoded}, state}
    end
  end

  # 准备中角色可移动。每轮只追加新键，已发现的动态页随原意图重放。
  defp prepared_action(state, from, {:with_character_ctx, cid, :current, inner}, needs),
    do: CharacterBridge.run(state, cid, &prepared_action(&1, from, inner, needs))

  defp prepared_action(
         state,
         from,
         {:blueprint_action_intent, actor, request} = message,
         {keys, _, _} = needs
       ) do
    replay = {:prepared_intent, needs, message, []}

    with {:ok, current} <- Tools.current_actor(actor),
         {:ok, final} <- Tools.intent_keys(state, {:blueprint_action_intent, current, request}) do
      case Enum.uniq(final) -- keys do
        [] ->
          BlueprintActions.run(state, current, request) |> missing_pages(replay, from)

        added ->
          case VoxelRegion.World.PageLoad.missing_keys(state, {added, [], []}) do
            [] -> prepare_intent(state, from, message, needs, added)
            missing -> defer_input(state, {:call, replay, from}, missing)
          end
      end
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp prepared_action(state, from, message, _needs), do: call(message, from, state)

  # 裁决用的最终快照（刷新后的姿态等）的闭包复核：全部驻留即 `:ready`，否则挂起原消息装页，装齐重放（父稿 P4 接纳复核）。
  defp posed(%{resident: :all}, _message, _from, _final), do: :ready

  defp posed(state, message, from, final) do
    case VoxelRegion.World.PageLoad.missing_keys(
           state,
           VoxelRegion.World.Closure.needs(state, final)
         ) do
      [] -> :ready
      keys -> defer_input(state, {:call, message, from}, keys)
    end
  end

  # 裁决中途发现缺页（动态洪泛伸进冷页）：挂起原消息装页、装齐后从头重新裁决，不当空气继续（父稿 P4）。
  defp missing_pages({:reply, {:error, {:pages_missing, keys}}, state}, message, from),
    do:
      defer_input(state, {:call, message, from}, Enum.uniq(VoxelRegion.World.Pages.expand(keys)))

  defp missing_pages(reply, _message, _from), do: reply

  # Player / Scene 发来、要读页的异步消息（M2b）：过读取闭包的闸，缺页即挂起、装完重放。
  # 施法授权带最终姿态，结算重新求射线：同样过闸（评审 A2）。
  @paged_infos [
    :movable_due,
    :halo_projectile_prepare,
    :prepare_cast,
    :quote_cast,
    :authorize_cast,
    :check_cast,
    :prepare_beacon,
    :commit_beacon,
    :prepare_craft,
    :start_forge,
    :commit_craft,
    :prepare_sort,
    :commit_sort,
    :body_contact,
    :body_death,
    :burst_shockwave_candidates
  ]

  @impl true
  def handle_info({:player_spell_request, request, from, message}, state) do
    case ProfileGate.admit(state.world_profile, message) do
      :ok ->
        input = Admission.async_input(message, from, Clock.monotonic(state), request)
        gate_input(input, state, 0) |> continue_callback()

      error ->
        GenServer.reply(from, error)
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason} = message, state) do
    result =
      if VoxelRegion.World.PageLoad.caller?(state, ref) do
        {:noreply, cancel_input(state, ref)}
      else
        case VoxelRegion.World.PageLoad.finish(state, ref, reason) do
          :unknown ->
            case VoxelRegion.World.Definitions.down(state, ref, reason) do
              {:handled, next} -> {:noreply, next}
              :unknown -> info(message, state)
            end

          {entries, attempt, state} ->
            {:noreply, Enum.reduce(entries, state, &redo(&1, attempt, reason, &2))}
        end
      end

    result =
      case result do
        {:reply, reply, state} -> {:reply, reply, Residency.request(state)}
        {:noreply, state} -> {:noreply, Residency.request(state)}
      end

    continue_callback(result)
  end

  def handle_info(message, state) do
    tag = if is_tuple(message), do: elem(message, 0), else: message

    # `:thermal_step` 属于进行中的分步热提交，步间不能退休热页；仅在回合边界请求驻留维护，避免装页或热演化期间高频空转。
    state =
      if tag in [
           :thermal_tick,
           :thermal_commit,
           :liquid_tick,
           :liquid_commit,
           :projectile_tick
         ] or
           projectile_result?(message, state), do: Residency.request(state), else: state

    gated_info(message, state, 0) |> continue_callback()
  end

  defp gated_info(message, state, attempt) do
    if physical_input?(message) or VoxelRegion.World.PageLoad.order_key(message) != nil or
         (is_tuple(message) and elem(message, 0) in @paged_infos),
       do: gate_input(Admission.input({:info, message}, Clock.monotonic(state)), state, attempt),
       else: info(message, state)
  end

  defp info({:movable_window, gate, identity, box, actor}, state),
    do: {:noreply, VoxelRegion.World.MovableSync.window(state, gate, identity, box, actor)}

  defp info({:mechanism_window, gate, identity, box}, state),
    do: {:noreply, Mechanisms.update_window(state, gate, identity, box)}

  # 机构是定时模拟。装页失败必须保留可显式重试的模拟请求，不能走普通消息重放。
  defp info({:mechanism_tick, due} = message, %{mechanism_due: due} = state) do
    waiting = %{state | mechanism_due: nil}

    if state.page_store.level in [:mid, :hard] do
      {:noreply, VoxelRegion.World.PageCut.pause(waiting)}
    else
      case VoxelRegion.World.PageLoad.request(
             state,
             VoxelRegion.World.Closure.needs(state, message)
           ) do
        {:ready, state} -> {:noreply, Mechanisms.tick(state, due)}
        {:loading, next} -> {:noreply, %{next | mechanism_due: nil}}
        {:failed, _, _} -> {:noreply, halt_simulation_io(waiting)}
      end
    end
  end

  defp info({:mechanism_tick, _}, state), do: {:noreply, state}

  defp info({:prefab_ready, token, result}, state),
    do: {:noreply, VoxelRegion.World.Definitions.finish(state, token, result)}

  # 同上：热提交自己的节拍与步消息之外，其他消息都先写回原生热域的变化。
  defp info(message, %{page_load: %{sim: %{status: :failed}}} = state)
       when message in [:thermal_tick, :thermal_commit, :liquid_commit, :projectile_tick] or
              (is_tuple(message) and
                 elem(message, 0) in [:thermal_tick, :thermal_step, :liquid_tick]),
       do: {:noreply, halt_simulation_io(state)}

  defp info(message, %{thermal_work: %{domain: %{pending: true}}} = state)
       when message != :thermal_tick and
              not (is_tuple(message) and
                     elem(message, 0) in [:thermal_step, :thermal_tick | @unflushed]),
       do:
         info(
           message,
           Thermal.flush(state, if(is_tuple(message), do: elem(message, 0), else: message))
         )

  defp info({:movable_due, seq}, state),
    do: {:noreply, VoxelRegion.World.MovableParts.settle(state, seq)}

  defp info({:timeout, ref, :page_cut}, %{page_store: %{timer: ref}} = state),
    do: {:noreply, VoxelRegion.World.PageCut.want(put_in(state.page_store.timer, nil))}

  defp info({:timeout, _stale, :page_cut}, state), do: {:noreply, state}

  # 工作集窗口到期（`Residency` τ）：只请求一次维护，退休与否仍由当前需求闭包决定。
  defp info({:timeout, ref, :residency_idle}, state), do: {:noreply, Residency.wake(state, ref)}

  # 积压中上限（m2a §5.3）：不开始新的投射物 / 液体 / 热步进（进行中的已走到提交边界）；`PageCut.assess/1` 回落时恢复调度。
  defp info(:projectile_tick, state) when state.page_store.level in [:mid, :hard],
    do: {:noreply, VoxelRegion.World.PageCut.pause(%{state | projectile_timer: nil})}

  defp info(:thermal_tick, %{thermal_run: nil} = state)
       when state.page_store.level in [:mid, :hard],
       do: {:noreply, state |> Thermal.fired() |> VoxelRegion.World.PageCut.pause()}

  # 积压硬上限：新施法、新信标读条都会产生新提交，在裁决前拒绝（同 `@commit_calls`）。死亡掉落不在此列：它是已确认死亡的后果、
  # 不是新的玩家意图，频率有限，被拒即没有重试通道（物品永久丢失），硬上限下照常提交（m2a §5.3）。
  defp info({:prepare_cast, key, actor, _request, from}, state)
       when state.page_store.level == :hard do
    send(actor.player, {:cast_failed, key})
    GenServer.reply(from, {:error, :persist_backlog})
    {:noreply, state}
  end

  defp info({:prepare_beacon, key, actor, _request}, state)
       when state.page_store.level == :hard do
    send(actor.player, {:beacon_prepared, key, {:error, :persist_backlog}})
    {:noreply, state}
  end

  defp info({:prepare_craft, key, actor, _request}, state) when state.page_store.level == :hard do
    send(actor.player, {:craft_prepared, key, {:error, :persist_backlog}})
    {:noreply, state}
  end

  defp info({:prepare_sort, key, actor, _request}, state) when state.page_store.level == :hard do
    send(actor.player, {:sort_prepared, key, {:error, :persist_backlog}})
    {:noreply, state}
  end

  defp info(message, state)
       when message == :page_pump or
              (is_tuple(message) and
                 elem(message, 0) in [:page_begun, :page_ack, :page_published, :page_failed]),
       do: {:noreply, VoxelRegion.World.PageCut.handle(state, message)}

  # 投射物拍（魔法 v2 切片 5）：先把进行中的热提交走完（结构值不被两处同时改），再开始一轮采样。
  defp info(:projectile_tick, state) do
    state = drain_thermal(state)
    {:noreply, VoxelRegion.World.Projectiles.poll(%{state | projectile_timer: nil})}
  end

  defp info({ref, results}, %{projectile_task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = drain_thermal(state)
    {:noreply, VoxelRegion.World.Projectiles.accept(%{state | projectile_task: nil}, results)}
  end

  defp info(:liquid_commit, state), do: liquid_tick(state, nil)
  defp info({:liquid_tick, due}, %{liquid_due: due} = state), do: {:noreply, drive_inputs(state)}
  defp info({:liquid_tick, _stale}, state), do: {:noreply, state}

  # 魔法增量 4：Scene 的 Player 每秒报一次身体（脚位、身高、半径、皮肤温度与热容、体表面积、局部接触组织块的温度 / 热容 /
  # 与皮肤的导热）；本次算出的接触边留到下一次热提交使用。无接触且组织块与皮肤已在容差内平衡即注销。无热环境的世界忽略。
  defp info({:body_contact, cid, pid, body}, %{thermal: thermal} = state) when thermal != nil do
    {request, body} = Map.pop(body, :condensation)
    {contacts, immersed, sole, state} = Thermal.body_contacts(state, body, {pid, request})

    bodies =
      if contacts == [] and abs(body.tissue_k - body.skin_k) <= thermal.config["tolerance_kelvin"] do
        Thermal.detach_body(state.bodies, cid)
      else
        {bodies, monitor} =
          case Map.get(state.bodies, cid) do
            %{pid: ^pid, monitor: monitor} -> {state.bodies, monitor}
            _ -> {Thermal.detach_body(state.bodies, cid), Process.monitor(pid)}
          end

        {:input, context, _} = state.input_current

        Map.put(
          bodies,
          cid,
          Map.merge(body, %{
            pid: pid,
            monitor: monitor,
            contacts: contacts,
            immersed: immersed,
            sole: sole,
            at: context.arrival_ms
          })
        )
      end

    state =
      %{state | bodies: bodies}
      |> Thermal.wake()
      |> Casting.passive_anima_absorb(cid, body.feet)

    {:noreply, state}
  end

  defp info({:body_contact, cid, _pid, %{feet: feet}}, state),
    do: {:noreply, Casting.passive_anima_absorb(state, cid, feet)}

  defp info({:body_contact, _cid, _pid, _body}, state), do: {:noreply, state}

  # 动量切片 3c（C4）：Scene Player 批量回报静止结构单向接触载荷，只累入临时待结算表并唤醒热拍，不改写体素。
  defp info({:structure_contact_load, cid, _ref, loads}, %{thermal: thermal} = state)
       when thermal != nil and is_map(loads) do
    {state, matched?} = VoxelRegion.World.Structures.record_contact_load(state, cid, loads)
    {:noreply, if(matched?, do: Thermal.wake(state), else: state)}
  end

  defp info({:structure_contact_load, _cid, _ref, _loads}, state), do: {:noreply, state}

  # 全局系统功能：Scene seal/退出等待此 fence，先吸收旧 owner 已收到的热量，再交接身体。
  # 热内核每步同步回传；后续步从当前 bodies 取节点。迟到的旧 PID 不得摘掉新 Scene 的接触或新会话的施法缓存。
  defp info({:body_detach, cid, pid, ref}, state) do
    state = Volley.cancel(state, cid, :body_detach, pid)

    {bodies, detached?} =
      case Map.get(state.bodies, cid) do
        %{pid: ^pid} -> {Thermal.detach_body(state.bodies, cid), true}
        _ -> {state.bodies, false}
      end

    state = %{state | bodies: bodies}
    state = maybe_clear_caster_cache(state, cid, pid, detached?)

    send(pid, {:body_detached, ref})
    {:noreply, state}
  end

  defp info({:caster_map_entry, cid, episode, gate, identity}, state) do
    if ProfileGate.module_disabled?(state, :magic) do
      {:noreply, state}
    else
      case state.caster_coherence[cid] do
        {%{session_epoch: epoch}, _} when epoch > identity.session_epoch -> {:noreply, state}
        _ -> {:noreply, Casting.map_entry(state, cid, episode, {gate, identity})}
      end
    end
  end

  # 身体系数变化沿既有 0x83 推送本人；request 0 只刷新状态，报价与支出仍属于各自请求。
  # 拒绝旧 session_epoch 覆盖新会话缓存，并监视上报者 pid 以确保平衡态 NPC 或 Ready 前崩溃亦能自动清理。
  defp info({:body_coherence, cid, factor, gate, identity}, state),
    do: info({:body_coherence, cid, nil, factor, gate, identity}, state)

  defp info({:body_coherence, cid, pid, factor, gate, identity}, state) do
    stale_recipient? =
      case state.caster_recipients[cid] do
        {_, %{session_epoch: epoch}} when epoch > identity.session_epoch -> true
        _ -> false
      end

    stale? =
      stale_recipient? or
        case Map.get(state.caster_coherence, cid) do
          {%{session_epoch: existing_epoch}, _} when existing_epoch > identity.session_epoch ->
            true

          _ ->
            false
        end

    if stale? do
      {:noreply, state}
    else
      value = {identity, factor}
      changed = Map.get(state.caster_coherence, cid) != value
      monitors = track_caster_monitor(state.caster_monitors, cid, pid)

      state = %{
        state
        | caster_coherence: Map.put(state.caster_coherence, cid, value),
          caster_recipients:
            Map.put(state.caster_recipients, cid, if(is_pid(gate), do: {gate, identity})),
          caster_monitors: monitors
      }

      if changed and is_pid(gate) and state.magic != nil do
        Casting.publish_caster_state(
          {gate, identity},
          0,
          Casting.caster_status(CasterAccount.load(state, [cid]), cid)
        )
      end

      {:noreply, state}
    end
  end

  # 魔法 v2 切片 7：在场集合只读写派生状态，不读写属性记录（所以在 @unflushed 里）。
  defp info({:caster_presence, cid, pid, status}, state) do
    state = if status == :absent, do: Volley.cancel(state, cid, :absent, pid), else: state
    {:noreply, VoxelRegion.World.MagicAdmission.presence(state, cid, pid, status)}
  end

  # 进食收据退休回执：角色持久完 food_cursors 后通知 World 以墓碑事务清理历史收据。
  defp info({:food_receipt_ack, cid, cursor_seq}, state),
    do: {:noreply, Production.ack_food_receipts(state, cid, cursor_seq)}

  # 身体闭环 H2：角色死亡（Scene 送来脚位），按 `death_drop/3` 裁决掉落并记账。
  defp info({:body_death, cid, feet}, state) do
    CharacterBridge.run(state, cid, fn current ->
      {result, next} = Production.death_drop(current, cid, feet)

      Logger.info(
        "voxel_death_drop " <>
          Enum.map_join(Map.put(result, :cid, cid), " ", fn {k, v} -> "#{k}=#{inspect(v)}" end)
      )

      {:noreply, Liquids.schedule_liquid(next)}
    end)
  end

  # 全局系统：Player 是唯一前摇/授权 owner，World 仅保存待支付的领域负载。
  defp info({:quote_cast, actor, request, from}, state) do
    {:reply, result, next} = Casting.prepare_spell(state, from, actor, request)
    Casting.publish_cast_reply(actor, request, result)
    GenServer.reply(from, result)
    {:noreply, next}
  end

  defp info(
         {:burst_shockwave_candidates, id, burst, caster_cid, scope, mech_budget_mj,
          shield_obstacles, candidates},
         state
       ) do
    backend = state.projectile_backend

    eligible =
      Enum.filter(candidates, fn target ->
        target.id == caster_cid or
          ((caster_cid == 0 or scope != nil) and
             MmoContracts.Harm.in_scope?(target.scope, burst.center, target.position))
      end)

    occluded_fn = fn origin, dir, dist, st ->
      if shield_occluded?(origin, dir, dist, shield_obstacles) do
        {true, st}
      else
        Tools.body_occluded?(st, origin, dir, dist)
      end
    end

    {plan, state} =
      VoxelRegion.Magic.Momentum.burst_targets(
        burst.center,
        burst.radius_m,
        burst.energy_mj,
        eligible,
        occluded_fn,
        state,
        mech_budget_mj: mech_budget_mj
      )

    Logger.info(
      "voxel_burst_shockwave sid=#{inspect(id)} cid=#{caster_cid} center=#{inspect(burst.center)} " <>
        "radius_m=#{Float.round(burst.radius_m, 3)} energy_mj=#{burst.energy_mj} " <>
        "mech_budget_mj=#{plan.mech_budget_mj} delivered_mj=#{plan.delivered_mj} " <>
        "fallback_mj=#{plan.fallback_mj} targets=#{length(plan.deliveries)} shields=#{length(shield_obstacles)}"
    )

    # 未分配给人物目标的预留机械份额先供给体素跨尺度统一爆破断裂（与人物冲击波互斥记账，零双重造能），
    # 剩余未消耗额再退回灵炁辐射账并随同笔事务落盘，避免冷重启丢退款；
    # 已交付分项仅在目标真实接纳回执到达时记账，避免拒绝后与 fallback 重复统计。
    state =
      if state.thermal != nil and plan.fallback_mj > 0 do
        apply_burst_voxel_fracture_and_refund(state, burst, caster_cid, plan.fallback_mj)
      else
        state
      end

    if VoxelRegion.World.Structures.backend_exported?(backend, :deliver, 1) do
      world_pid = self()

      for d <- plan.deliveries do
        hit = %{
          key: {:burst_shockwave, state.cv, id, d.target.id},
          actor: %{
            cid: caster_cid,
            combat_scope: scope,
            controller: burst.controller,
            position: burst.center,
            identity: nil
          },
          target: d.target,
          impulse_ns: d.impulse_ns,
          source_kind: 0,
          energy_j: d.energy_j,
          impact_time_us: burst.t0_us,
          position: burst.center
        }

        Task.start(fn ->
          res = backend.deliver(hit)
          send(world_pid, {:burst_shockwave_result, id, d.target.id, d.energy_mj, res})
        end)
      end
    end

    {:noreply, state}
  end

  defp info({:burst_shockwave_result, _id, _target_id, energy_mj, result}, state) do
    accepted? = match?({:ok, receipt} when is_map(receipt), result)

    # 显式拒绝（非 map 回执且非瞬态 retry）把对应预留机械能退回环境辐射账并落盘；瞬态 retry 不退款。
    refund? = not accepted? and result != {:retry, :target_unavailable}

    state =
      cond do
        accepted? and energy_mj > 0 and state.thermal != nil ->
          %{
            state
            | thermal: Thermal.ledger(state.thermal, :burst_mech_delivered_j, energy_mj / 1000)
          }

        refund? and energy_mj > 0 and state.thermal != nil ->
          thermal =
            state.thermal
            |> refund_burst_mech_to_radiation(energy_mj)
            |> Thermal.ledger(:burst_mech_fallback_j, energy_mj / 1000)

          HeatCommit.thermal_commit(%{state | thermal: thermal}, [], %{})

        true ->
          state
      end

    {:noreply, state}
  end

  defp info({:prepare_cast, key, actor, request, from}, state) do
    case Casting.prepare_spell(state, from, Map.put(actor, :action_key, key), request) do
      {:noreply, next} ->
        {:noreply, next}

      {:reply, result, next} ->
        # 直接 spell_intent 调用没有 Player 前摇，只有异步角色入口需清理准备态。
        if elem(from, 0) == actor.player, do: send(actor.player, {:cast_failed, key})
        GenServer.reply(from, result)
        {:noreply, next}
    end
  end

  defp info({:volley_moved, cid, pid, key}, state) do
    case state.volleys[cid] do
      %{pending: %{actor: %{action_key: ^key}}} ->
        {:noreply, Volley.cancel(state, cid, :moved, pid)}

      _ ->
        {:noreply, state}
    end
  end

  defp info({:volley_dead, cid, pid, key, life}, state),
    do: cancel_volley(state, cid, pid, key, life, :body_death)

  defp info({:volley_disconnected, cid, pid, key, life}, state),
    do: cancel_volley(state, cid, pid, key, life, :disconnected)

  defp info({:volley_step, cid, token}, state), do: {:noreply, Volley.prepare(state, cid, token)}

  defp info({:volley_pose_timeout, cid, token}, state),
    do: Volley.accept(state, cid, token, {:error, :context_timeout})

  defp info({:volley_pose_reply, cid, token, reply}, state) do
    case Volley.accept(state, cid, token, reply) do
      {:ready, pose, next} -> gated_info({:volley_step_ready, cid, token, pose}, next, 0)
      {:noreply, _} = result -> result
    end
  end

  defp info({:volley_step_ready, cid, token, pose}, state),
    do: {:noreply, Casting.volley_step(state, cid, {token, pose})}

  defp info({:authorize_cast, key, actor, request}, state) do
    case Casting.authorized_pending(state, key, actor) do
      nil ->
        {:noreply, state}

      pending ->
        # 授权快照来自角色 owner，同一消息携带姿态与 Body；不再同步回调 Player。
        Process.demonitor(pending.monitor, [:flush])
        pending = Casting.refresh_pending(pending, actor, request)

        next = %{
          state
          | pending_casts: Map.delete(state.pending_casts, actor.cid),
            caster_coherence:
              Map.put(state.caster_coherence, actor.cid, {actor.identity, actor.coherence_factor})
        }

        {reply, next} = Casting.settle_cast(next, pending, nil)
        Casting.publish_cast_reply(pending.actor, pending.request, reply)
        GenServer.reply(pending.from, reply)
        {:noreply, next}
    end
  end

  # 第 k 步检查（设计 v2.11 W1）：前摇开始时预判出第 k 步中断，Player 在 t_k 发来当前快照；World 用当时的值只重判
  # 第 1..k 步。仍中断即在首个失败步结算并回 :ended，全部通过回 :continue（Player 为剩余前摇重设计时器）。
  # 计时器只归 Player（落地稿 D7），World 只回判定结果；待施放已不存在时也回 :ended，Player 据此收尾动作槽。
  defp info({:check_cast, key, actor, request}, state) do
    case Casting.authorized_pending(state, key, actor) do
      nil ->
        send(actor.player, {:cast_checked, key, :ended})
        {:noreply, state}

      pending ->
        pending = Casting.refresh_pending(pending, actor, request)

        state = %{
          state
          | caster_coherence:
              Map.put(state.caster_coherence, actor.cid, {actor.identity, actor.coherence_factor})
        }

        case Casting.settle_cast(state, pending, pending.checkpoint) do
          {:continue, next} ->
            send(actor.player, {:cast_checked, key, :continue})

            {:noreply,
             %{
               next
               | pending_casts:
                   Map.put(next.pending_casts, actor.cid, %{pending | checkpoint: nil})
             }}

          {reply, next} ->
            Process.demonitor(pending.monitor, [:flush])
            next = %{next | pending_casts: Map.delete(next.pending_casts, actor.cid)}
            Casting.publish_cast_reply(pending.actor, pending.request, reply)
            GenServer.reply(pending.from, reply)
            send(actor.player, {:cast_checked, key, :ended})
            {:noreply, next}
        end
    end
  end

  # 前摇取消与打断（切片 6，决策稿 §6.1）：Player 给出原因与进行中的步号 k（k = 0 免费，k ≥ 1 按第 k 步中断结账）。
  defp info({:cancel_cast, key, reason, k}, state),
    do: {:noreply, Casting.cancel_pending_cast(state, key, reason, k)}

  # 传送信标：Player 是读条 owner；World 只在开始与结束各校验一次，结果异步回给 Player（不回调 Player，避免互等）。
  defp info({:prepare_beacon, key, actor, request}, state) do
    {result, state} = VoxelRegion.World.Beacons.prepare(state, actor, request)
    send(actor.player, {:beacon_prepared, key, result})
    {:noreply, state}
  end

  defp info({:commit_beacon, key, actor, request}, state) do
    {result, state} = VoxelRegion.World.Beacons.commit_travel(state, actor, request)
    send(actor.player, {:beacon_committed, key, result})
    {:noreply, state}
  end

  # 徒手分选（Items 增量 1）：同信标，Player 是读条 owner；开始只校验并回读条秒数，结束重新校验、整笔提交并回事务 seq。
  defp info({:prepare_craft, key, actor, request}, state) do
    send(actor.player, {:craft_prepared, key, Items.craft_windup(state, actor, request)})
    {:noreply, state}
  end

  defp info({:start_forge, key, actor, request}, state) do
    {:reply, result, state} = Items.check_craft_station(state, actor, request)

    with {:ok, plan} <- result, {:ok, next} <- Forge.start(state, key, actor, plan) do
      {:noreply, Thermal.wake(next)}
    else
      {:error, reason} ->
        Forge.reject(actor.player, key, reason)
        {:noreply, state}
    end
  end

  defp info({:cancel_forge, key}, state), do: {:noreply, Forge.cancel(state, key)}

  defp info({:commit_craft, key, actor, request}, state) do
    {:reply, result, next} = Items.craft_item(state, actor, Map.put(request, :forge_key, key))
    send(actor.player, {:craft_committed, key, result})
    {:noreply, next}
  end

  defp info({:prepare_sort, key, actor, request}, state) do
    send(
      actor.player,
      {:sort_prepared, key, VoxelRegion.World.Production.sort_windup(state, actor, request)}
    )

    {:noreply, state}
  end

  defp info({:commit_sort, key, actor, request}, state) do
    {result, state} =
      case VoxelRegion.World.Production.sort(state, actor, request) do
        {:ok, next} -> {{:ok, next.seq}, next}
        error -> {error, state}
      end

    send(actor.player, {:sort_committed, key, result})
    {:noreply, state}
  end

  # 定时提交按内核步分成多条消息推进，步间先处理已排队的工具、建造和查询调用；整段仍作为一笔热事务提交。
  # 无可推进的状态时休眠：不再排下一拍，直到事务或身体接触唤醒（R8-05）。
  defp info({:thermal_tick, due}, %{thermal_due: due} = state),
    do: {:noreply, drive_inputs(Thermal.fired(state))}

  defp info({:thermal_tick, _stale}, state), do: {:noreply, state}

  defp info(:thermal_tick, %{thermal_run: nil} = state) do
    # 热域读种子格的邻格与视线伙伴（M2b）：有未驻留页时本拍不开提交，装完由装页任务唤醒（父稿 P4“该步暂停”）。
    case VoxelRegion.World.PageLoad.request(state, &Thermal.seed_keys/1) do
      {:ready, state} ->
        state = state |> Thermal.fired() |> Thermal.begin(state.thermal_due)
        {:noreply, if(state.thermal_run, do: step_thermal(state), else: Thermal.rest(state))}

      {:loading, state} ->
        {:noreply, Thermal.fired(state)}

      {:failed, _failure, state} ->
        {:noreply, halt_simulation_io(state)}
    end
  end

  # 进行中的提交完成时才排下一次；此时到期的节拍不另起提交。
  defp info(:thermal_tick, state), do: {:noreply, Thermal.fired(state)}

  defp info({:thermal_step, ref}, %{thermal_run: %{ref: ref}} = state) do
    # 同 drain_thermal：每步前查驻留，缺页即暂停在步前（运行保持进行中），装齐后由 `:wake` 续步。
    case VoxelRegion.World.PageLoad.request(state, &Thermal.seed_keys/1) do
      {:ready, state} -> {:noreply, step_thermal(state)}
      {:loading, state} -> {:noreply, put_in(state.page_load.paused, ref)}
      {:failed, _failure, state} -> {:noreply, halt_simulation_io(state)}
    end
  end

  defp info({:thermal_step, _ref}, state), do: {:noreply, state}

  # 显式强制热步与 `:liquid_commit` 同为经 PageLoad／Admission 挂闸的物理输入：步前读取集缺页时原输入挂起、装齐后重放，
  # 不另起第二条等待路径。接纳后先完成进行中的定时提交，不把两段模拟混入同一事务；该提交途中又遇装页暂停时，
  # 本输入挂到同一模拟装页上重放，装齐后续完原提交再开始本次强制步，不静默吞掉。本次强制步自身开始后遇装页暂停，
  # 由 `:wake` 续完同一步。
  defp info(:thermal_commit, state) do
    state = drain_thermal(state)

    cond do
      VoxelRegion.World.PageCut.at_least?(state, :mid) ->
        {:noreply,
         state
         |> VoxelRegion.World.PageCut.pause()
         |> VoxelRegion.World.PageCut.maybe_open()
         |> Thermal.wake()}

      state.thermal_run != nil and match?(%{status: :loading}, state.page_load.sim) ->
        {:input, _context, entry} = state.input_current
        {keys, exact, _ids} = state.page_load.sim.request
        defer_input(state, entry, Enum.uniq(VoxelRegion.World.Pages.expand(keys) ++ exact))

      true ->
        state = if state.thermal_run, do: state, else: state |> Thermal.begin() |> drain_thermal()
        {:noreply, state |> VoxelRegion.World.PageCut.maybe_open() |> Thermal.wake()}
    end
  end

  defp info({:DOWN, _ref, :process, pid, _reason}, state) do
    state = Forge.down(state, pid)

    state = %{
      state
      | equipment_gates: Map.reject(state.equipment_gates, fn {_, {gate, _}} -> gate == pid end)
    }

    state =
      state
      |> Residency.referenced(VoxelRegion.World.PageLoad.preparation_needs(state, pid))
      |> VoxelRegion.World.PageLoad.release_preparations(pid)
      |> Residency.request()

    state = VoxelRegion.World.MagicAdmission.down(state, pid)

    state =
      Enum.reduce(state.volleys, state, fn {cid, _}, acc ->
        Volley.cancel(acc, cid, :player_down, pid)
      end)

    {windows, changed} = VoxelRegion.World.SimulationWindows.remove(state.simulation_windows, pid)

    if changed,
      do:
        Logger.info(
          "voxel_simulation_windows source=#{inspect(pid)} reason=down sources=#{map_size(windows)} windows=0"
        )

    state =
      if changed,
        do: %{state | simulation_windows: windows},
        else: state

    # 发送进程与订阅者都由 World 监视：退出即释放冻结引用，并让尚未完成的调用显式失败。
    {abandoned, jobs} =
      Enum.split_with(state.canonical_snapshots, fn {_, job} ->
        job.subscriber == pid or job.feed == pid
      end)

    for {token, job} <- abandoned do
      delete_snapshot_views(state, token)
      GenServer.reply(job.from, {:error, :canonical_feed_down})
    end

    if feed = Map.get(state.canonical_feeds, pid), do: Process.exit(feed, :shutdown)
    failed = for {subscriber, feed} <- state.canonical_feeds, feed == pid, do: subscriber

    for subscriber <- failed,
        do: send(subscriber, {:canonical_source_error, :canonical_feed_down})

    state = %{
      state
      | canonical_snapshots: Map.new(jobs),
        canonical_subs: Map.drop(state.canonical_subs, failed),
        canonical_feeds: Map.drop(state.canonical_feeds, failed)
    }

    state =
      Enum.reduce(state.pending_casts, state, fn {_, pending}, acc ->
        if pending.actor.player == pid,
          do: Casting.cancel_pending_cast(acc, pending.actor.action_key, :invalid_session),
          else: acc
      end)

    detached = for {cid, body} <- state.bodies, body.pid == pid, do: cid
    monitored_casters = for {cid, {^pid, _ref}} <- state.caster_monitors, do: cid

    state =
      Enum.reduce(monitored_casters, state, fn cid, acc ->
        maybe_clear_caster_cache(acc, cid, pid, false)
      end)

    state = %{
      state
      | subs: Map.delete(state.subs, pid),
        service_anchor_subs: Map.delete(state.service_anchor_subs, pid),
        canonical_subs: Map.delete(state.canonical_subs, pid),
        canonical_feeds: Map.delete(state.canonical_feeds, pid),
        tool_sessions: Map.delete(state.tool_sessions, pid),
        spell_sessions: Map.delete(state.spell_sessions, pid),
        claim_corners: Map.delete(state.claim_corners, pid),
        movable_subs: Map.delete(state.movable_subs, pid),
        mechanism_subs: Map.delete(state.mechanism_subs, pid),
        mechanism_sessions: Map.delete(state.mechanism_sessions, pid),
        build_sessions: Map.delete(state.build_sessions, pid)
    }

    # 会话/订阅立即失效；已成立身体接触的物理摘离仍按同body的ready边界生效。
    state =
      Enum.reduce(detached, state, fn cid, state ->
        replay(
          Admission.input({:info, {:body_detach, cid, pid, make_ref()}}, Clock.monotonic(state)),
          state
        )
      end)

    {:noreply, state}
  end

  defp info({:simulation_windows, source, boxes, request}, state) do
    {reply, state} = accept_simulation_windows(state, source, boxes)
    send(source, {:simulation_windows_result, request, reply})
    {:noreply, state}
  end

  defp info({:unsubscribe_canonical, pid, reply_to, ref}, state) do
    {abandoned, jobs} =
      Enum.split_with(state.canonical_snapshots, fn {_, job} -> job.subscriber == pid end)

    for {token, job} <- abandoned do
      delete_snapshot_views(state, token)
      GenServer.reply(job.from, {:error, :canonical_cancelled})
    end

    if feed = Map.get(state.canonical_feeds, pid), do: Process.exit(feed, :kill)
    {_reply, state} = accept_simulation_windows(state, pid, [])

    if is_pid(reply_to), do: send(reply_to, {:unsubscribed_canonical, ref})

    {:noreply,
     %{
       state
       | canonical_snapshots: Map.new(jobs),
         canonical_subs: Map.delete(state.canonical_subs, pid),
         canonical_feeds: Map.delete(state.canonical_feeds, pid)
     }}
  end

  defp info(:input_continue, state),
    do: {:noreply, drive_inputs(%{state | input_scheduled: false})}

  defp info({:halo_region_update, from_shard_id, l0_region, cells_map}, state) do
    {:noreply,
     VoxelRegion.World.Halo.apply_region_update(state, from_shard_id, l0_region, cells_map)}
  end

  defp info({:halo_heat_flux, flux_id, target_cell, delta_j, source_temp_k}, state) do
    {_reply, next} =
      VoxelRegion.World.Halo.apply_heat_flux(state, flux_id, target_cell, delta_j, source_temp_k)

    {:noreply, next}
  end

  defp info(
         {:halo_liquid_transfer, flux_id, from_pid, from_cell, to_cell, material, units,
          enthalpy_j},
         state
       ) do
    next =
      VoxelRegion.World.Halo.receive_liquid_transfer(
        state,
        flux_id,
        from_pid,
        from_cell,
        to_cell,
        material,
        units,
        enthalpy_j
      )

    {:noreply, next}
  end

  defp info({:halo_liquid_ack, flux_id, result}, state) do
    {:noreply, VoxelRegion.World.Halo.ack_liquid_transfer(state, flux_id, result)}
  end

  defp info({:halo_projectile_down, ref, :process, _, reason}, state) do
    {:noreply, VoxelRegion.World.Halo.down(state, ref, reason)}
  end

  defp info({:halo_projectile_query, key}, state),
    do: {:noreply, VoxelRegion.World.Halo.query(state, key)}

  defp info({:halo_projectile_decision, key, target}, state),
    do: {:noreply, VoxelRegion.World.Halo.decision(state, key, target)}

  defp info({:halo_projectile_abort, key}, state),
    do: {:noreply, VoxelRegion.World.Halo.finish(state, key, :abort)}

  defp info({:halo_projectile_confirm, key, target}, state),
    do: {:noreply, VoxelRegion.World.Halo.confirm(state, key, target)}

  defp info({:halo_projectile_retire, src, through}, state),
    do: {:noreply, VoxelRegion.World.Halo.retire(state, src, through)}

  defp info({:halo_projectile_prepare, key, source, cell, entry}, state) do
    {:noreply, VoxelRegion.World.Halo.prepare(state, key, source, cell, entry)}
  end

  defp info({:halo_projectile_ack, key, result}, state) do
    {:noreply, VoxelRegion.World.Halo.decide(state, key, result)}
  end

  defp info({:halo_projectile_commit, key}, state) do
    {:noreply, VoxelRegion.World.Halo.finish(state, key, :commit)}
  end

  defp info({:retry_death_drop, input}, state), do: {:noreply, replay(input, state, 1)}

  defp info(_msg, state), do: {:noreply, state}

  defp cancel_volley(state, cid, pid, key, life, reason) do
    case state.volleys[cid] do
      %{life: ^life, pending: %{actor: %{action_key: ^key, player: ^pid}}} ->
        {:noreply, Volley.cancel(state, cid, reason)}

      _ ->
        {:noreply, state}
    end
  end

  defp apply_burst_voxel_fracture_and_refund(
         %{properties: nil} = state,
         _burst,
         _caster_cid,
         fallback_mj
       ) do
    thermal =
      state.thermal
      |> refund_burst_mech_to_radiation(fallback_mj)
      |> Thermal.ledger(:burst_mech_fallback_j, fallback_mj / 1000)

    HeatCommit.thermal_commit(%{state | thermal: thermal}, [], %{})
  end

  defp apply_burst_voxel_fracture_and_refund(state, burst, caster_cid, fallback_mj) do
    blast_principal =
      if is_integer(caster_cid) and caster_cid > 0,
        do: {:character, caster_cid},
        else: :system

    fracture_radius_m = min(burst.radius_m, VoxelRegion.World.Bursts.radius_m(fallback_mj))

    blast =
      VoxelRegion.World.DamageDistribution.blast_targets(
        state,
        blast_principal,
        burst.center,
        fracture_radius_m,
        fallback_mj / 1000.0
      )

    state = blast.state

    if blast.rows == [] do
      thermal =
        state.thermal
        |> refund_burst_mech_to_radiation(fallback_mj)
        |> Thermal.ledger(:burst_mech_fallback_j, fallback_mj / 1000)

      HeatCommit.thermal_commit(%{state | thermal: thermal}, [], %{})
    else
      voxel_spent_mj = min(fallback_mj, round(blast.energy_consumed_j * 1000.0))
      unspent_mj = max(0, fallback_mj - voxel_spent_mj)

      thermal =
        state.thermal
        |> refund_burst_mech_to_radiation(unspent_mj)
        |> then(fn th ->
          if unspent_mj > 0,
            do: Thermal.ledger(th, :burst_mech_fallback_j, unspent_mj / 1000),
            else: th
        end)

      {pruned_micros, pruned_fine} =
        VoxelRegion.World.DebrisPruner.prune_after_removals(
          state,
          blast_principal,
          blast.dead_micros,
          blast.dead_fine_bricks
        )

      all_micros =
        Enum.uniq(Enum.map(blast.dead_micros, & &1.micro) ++ Enum.map(pruned_micros, & &1.micro))

      all_fine = blast.dead_fine_bricks ++ pruned_fine
      macros = Enum.map(blast.dead_macros, &{&1, 0})

      next_damage =
        Enum.reduce(blast.rows, state.damage, fn r, acc ->
          Map.put(acc, VoxelRegion.Damage.key(r), r)
        end)

      next_state = %{state | damage: next_damage, thermal: thermal}

      if macros == [] and all_micros == [] and all_fine == [] do
        HeatCommit.thermal_commit(next_state, blast.rows, %{})
      else
        # 不把旧 thermal 放进 settlement，由 Edits.apply_batch 在 Tools.damage_geometry 结算移除热/燃料后统一写入最终 state.thermal。
        settlement =
          %{property_states: blast.rows}
          |> then(&if(all_micros != [], do: Map.put(&1, :removed_micros, all_micros), else: &1))
          |> then(&if(all_fine != [], do: Map.put(&1, :fine_removed_bricks, all_fine), else: &1))

        case Liquids.commit_liquid(next_state, :system, %{}, settlement, macros) do
          {:ok, committed} ->
            committed

          {:error, reason} ->
            Logger.error(
              "voxel_burst_fracture_rejected seq=#{state.seq} reason=#{inspect(reason)}"
            )

            refund_thermal =
              state.thermal
              |> refund_burst_mech_to_radiation(fallback_mj)
              |> Thermal.ledger(:burst_mech_fallback_j, fallback_mj / 1000)

            HeatCommit.thermal_commit(%{state | thermal: refund_thermal}, [], %{})
        end
      end
    end
  end

  defp refund_burst_mech_to_radiation(thermal, 0), do: thermal

  defp refund_burst_mech_to_radiation(thermal, mj) when mj > 0 do
    thermal
    |> Map.update(:structure_mech_work_mj, -mj, &(&1 - mj))
    |> Map.update(:anima_radiated_mj, mj, &(&1 + mj))
  end

  defp shield_occluded?(_origin, _dir, _dist, []), do: false

  defp shield_occluded?({ox, oy, oz} = origin, {dx, dy, dz}, dist, obstacles) do
    dest = {ox + dx * dist, oy + dy * dist, oz + dz * dist}

    Enum.any?(obstacles, fn %{center: c, half: h} = obs ->
      VoxelRegion.Magic.Semblance.segment_obb_interval(origin, dest, c, h, Map.get(obs, :rot)) !=
        nil
    end)
  end

  defp track_caster_monitor(monitors, _cid, nil), do: monitors

  defp track_caster_monitor(monitors, cid, pid) when is_pid(pid) do
    case Map.get(monitors, cid) do
      {^pid, _ref} ->
        monitors

      {_other_pid, ref} ->
        Process.demonitor(ref, [:flush])
        Map.put(monitors, cid, {pid, Process.monitor(pid)})

      nil ->
        Map.put(monitors, cid, {pid, Process.monitor(pid)})
    end
  end

  defp maybe_clear_caster_cache(state, cid, pid, detached?) do
    # 退出/摘离的 pid 必须先无条件移除自己持有的 caster_monitors，防止重叠会话按任意顺序双双退出时
    # 已死进程残留在 caster_monitors 里阻塞另一侧释放缓存。
    {owns_monitor?, monitors} =
      case Map.get(state.caster_monitors, cid) do
        {^pid, ref} ->
          Process.demonitor(ref, [:flush])
          {true, Map.delete(state.caster_monitors, cid)}

        _ ->
          {false, state.caster_monitors}
      end

    state = %{state | caster_monitors: monitors}

    other_owner? =
      match?(%{pid: other} when other != pid, Map.get(state.magic_presence, cid)) or
        match?(%{pid: other} when other != pid, Map.get(state.bodies, cid)) or
        match?({other, _} when other != pid, Map.get(monitors, cid))

    if not other_owner? and
         (detached? or owns_monitor? or match?(%{pid: ^pid}, Map.get(state.magic_presence, cid)) or
            (not Map.has_key?(state.bodies, cid) and not Map.has_key?(state.magic_presence, cid) and
               not Map.has_key?(monitors, cid))) do
      %{
        state
        | passive_anima_at: Map.delete(state.passive_anima_at, cid),
          caster_coherence: Map.delete(state.caster_coherence, cid),
          caster_recipients: Map.delete(state.caster_recipients, cid)
      }
    else
      state
    end
  end

  # 投射物采样结果（`Projectiles.poll/1` 的任务回复）要按飞行弦段读世界：同样过闸。
  defp projectile_result?({ref, _results}, %{projectile_task: %Task{ref: ref}}), do: true
  defp projectile_result?(_message, _state), do: false

  # 装页任务结束：正常即重放挂起的消息（重新过闸），异常即对挂起的调用显式回错（不当空气）；模拟的装页唤醒调度。
  # 模拟装页完整结束才续原步；失败保留due/run/paused并显式停止，依赖修复后的公共retry只开启一次新attempt。
  defp redo(:wake, _attempt, reason, state) do
    if reason == :normal do
      state = put_in(state.page_load.paused, nil)
      if state.thermal_run, do: send(self(), {:thermal_step, state.thermal_run.ref})

      state
      |> Thermal.wake()
      |> Liquids.schedule_liquid()
      |> VoxelRegion.World.Projectiles.wake()
      |> Mechanisms.wake()
      |> VoxelRegion.World.MovableParts.wake()
    else
      state |> halt_simulation_io() |> reject_waiting_simulation_inputs(reason)
    end
  end

  defp redo({:input, _context, _entry} = input, attempt, :normal, state),
    do: replay(input, state, attempt + 1)

  defp redo(
         {:input, _context, {:info, {:body_death, cid, feet}}} = input,
         _attempt,
         reason,
         state
       ) do
    # 死亡掉落是已确认后果；原重试继续同一输入身份，同body后继不能越过尚未落地的前驱。
    Logger.error(
      "voxel_death_drop_retry cid=#{cid} feet=#{inspect(feet)} error=#{inspect(reason)} retry_ms=1000"
    )

    Process.send_after(self(), {:retry_death_drop, Admission.preparing(input)}, 1_000)
    state
  end

  defp redo({:input, _context, entry} = input, _attempt, reason, state) do
    result =
      case entry do
        {:call, _message, _from} -> {:reply, {:error, {:page_load_failed, reason}}, state}
        {:info, message} -> {:noreply, page_failed(message, {:page_load_failed, reason}, state)}
      end

    deliver_result(input, finish_input(input, result))
  end

  defp redo(entry, attempt, reason, state),
    do: redo(Admission.input(entry, Clock.monotonic(state)), attempt, reason, state)

  defp page_failed({:halo_projectile_prepare, key, source, _, _}, error, state) do
    VoxelRegion.World.Halo.reject(state, key, source, error)
  end

  defp page_failed({:volley_step_ready, cid, token, pose}, error, state) do
    if Volley.next(state, cid, {token, pose}), do: Volley.cancel(state, cid, error), else: state
  end

  defp page_failed({:prepare_cast, key, actor, _request, from}, error, state) do
    send(actor.player, {:cast_failed, key})
    GenServer.reply(from, {:error, error})
    state
  end

  defp page_failed({:quote_cast, _actor, _request, from}, error, state) do
    GenServer.reply(from, {:error, error})
    state
  end

  # 授权时待施放已建立：按取消收尾（不扣能，调用方收到错误）。
  defp page_failed({:authorize_cast, key, _actor, _request}, error, state),
    do: Casting.cancel_pending_cast(state, key, error)

  # 第 k 步检查同理按取消收尾，并告知 Player 这次施放已结束（它正等检查结果）。
  defp page_failed({:check_cast, key, actor, _request}, error, state) do
    state = Casting.cancel_pending_cast(state, key, error)
    send(actor.player, {:cast_checked, key, :ended})
    state
  end

  defp page_failed({:prepare_beacon, key, actor, _request}, error, state) do
    send(actor.player, {:beacon_prepared, key, {:error, error}})
    state
  end

  defp page_failed({:commit_beacon, key, actor, _request}, error, state) do
    send(actor.player, {:beacon_committed, key, {:error, error}})
    state
  end

  defp page_failed({:prepare_craft, key, actor, _request}, error, state) do
    send(actor.player, {:craft_prepared, key, {:error, error}})
    state
  end

  defp page_failed({:start_forge, key, actor, _request}, error, state) do
    Forge.reject(actor.player, key, error)
    state
  end

  defp page_failed({:commit_craft, key, actor, _request}, error, state) do
    send(actor.player, {:craft_committed, key, {:error, error}})
    state
  end

  defp page_failed({:prepare_sort, key, actor, _request}, error, state) do
    send(actor.player, {:sort_prepared, key, {:error, error}})
    state
  end

  defp page_failed({:commit_sort, key, actor, _request}, error, state) do
    send(actor.player, {:sort_committed, key, {:error, error}})
    state
  end

  # 身体接触每秒续报，下一次报告即重来；其余消息不带业务回复。
  # 投射物采样：放掉这次结果（与进度不符的旧结果同样处理），任务位清空、下一拍重新采样，不让死任务封住飞行。
  defp page_failed({ref, _results}, _error, %{projectile_task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    VoxelRegion.World.Projectiles.wake(%{state | projectile_task: nil})
  end

  defp page_failed(_message, _error, state), do: state

  defp replay(entry, state, attempt \\ 0)

  defp replay({:input, _context, _entry} = input, state, attempt),
    do: deliver_result(input, gate_input(input, state, attempt))

  defp replay(entry, state, attempt),
    do: replay(Admission.input(entry, Clock.monotonic(state)), state, attempt)

  # 输入分类以实际副作用为准：prepare可能接纳来源液体；余额供给不改变当前物理输入。
  # 显式液体／热步也是到达的输入；缺页时运输原输入，不能只唤醒尚未到期的自然due。
  defp physical_input?({:with_character_ctx, _, _, inner}), do: physical_input?(inner)

  defp physical_input?(message) when message in [:liquid_commit, :thermal_commit], do: true

  defp physical_input?({tag, _, %{action: 0}}) when tag in [:tool_intent, :spell_intent],
    do: false

  defp physical_input?(message) when mechanism_read?(message), do: false

  defp physical_input?(message) when is_tuple(message) do
    tag = elem(message, 0)

    tag in ((@commit_calls --
               [
                 :material_supply,
                 :equipment_change,
                 :consume_item,
                 :set_prefab_license,
                 :grant_prefab_license
               ]) ++
              [
                :prepare,
                :adopt_liquid,
                :movable_due,
                :prepare_intent,
                :prepared_intent,
                :halo_projectile_prepare,
                :body_tool,
                :body_contact,
                :body_detach,
                :body_death,
                :prepare_cast,
                :volley_step_ready,
                :authorize_cast,
                :check_cast,
                :prepare_beacon,
                :commit_beacon,
                :prepare_craft,
                :start_forge,
                :commit_craft,
                :prepare_sort,
                :commit_sort
              ]) or is_reference(tag)
  end

  defp physical_input?(_), do: false

  # 已确认的死亡后果和关节落定不能因当前 IO 故障丢弃，保留原唯一上下文。
  defp confirmed_input?({:movable_due, _}), do: true
  defp confirmed_input?({:body_death, _, _}), do: true
  defp confirmed_input?(_), do: false

  defp reject_simulation_input({:input, _, entry} = input, state, reason, release_order? \\ true) do
    message = Admission.message(input)
    error = {:simulation_input_failed, reason}
    Logger.error("voxel_input_failed kind=#{Admission.kind(message)} reason=#{inspect(error)}")

    result =
      case entry do
        {:call, _, _} -> {:reply, {:error, error}, state}
        {:info, _} -> {:noreply, page_failed(message, error, state)}
      end

    # 失败闸拒绝未排到同key头的新输入时，不能释放其前驱（尤其已确认死亡后果）的held。
    if release_order?, do: finish_input(input, result, :rejected), else: result
  end

  defp reject_waiting_simulation_inputs(state, reason) do
    {kept, rejected} =
      Enum.split_with(:queue.to_list(state.input_ready), &confirmed_input?(Admission.message(&1)))

    state = %{state | input_ready: :queue.from_list(kept)}

    Enum.reduce(rejected, state, fn input, state ->
      deliver_result(input, reject_simulation_input(input, state, reason))
    end)
  end

  defp halt_simulation_io(state) do
    state = Forge.stop_all(state, :thermal_unavailable)

    for timer <- [state.thermal_timer, state.liquid_timer, state.projectile_timer],
        timer != nil,
        do: Clock.cancel_timer(state, timer)

    %{state | thermal_timer: nil, liquid_timer: nil, projectile_timer: nil}
  end

  defp continue_callback({:reply, reply, state}),
    do: {:reply, reply, state |> Residency.maintain() |> schedule_inputs()}

  defp continue_callback({:noreply, state}),
    do: {:noreply, state |> Residency.maintain() |> schedule_inputs()}

  defp ready_input(input, state) do
    {:input, previous, _} = input

    duplicate =
      confirmed_input?(Admission.message(input)) and
        Enum.any?(:queue.to_list(state.input_ready), fn {:input, existing, _} ->
          existing.id == previous.id
        end)

    if duplicate, do: {:noreply, state}, else: queue_ready_input(input, state)
  end

  defp queue_ready_input(input, state) do
    {:input, context, _} = input = Admission.ready(input, Clock.monotonic(state))
    message = Admission.message(input)
    log_level = if keepalive_input?(message), do: :debug, else: :info

    Logger.log(
      log_level,
      "voxel_input_ready id=#{inspect(context.id)} kind=#{Admission.kind(message)} round=#{context.ready_round} cutoff_ms=#{context.ready_cutoff_ms}"
    )

    if :queue.is_empty(state.input_ready) and
         Admission.next_step(state, context.ready_cutoff_ms) == nil do
      run_input(input, state)
    else
      state =
        case Admission.from(input) do
          nil -> state
          from -> VoxelRegion.World.PageLoad.track(state, from, context.request_ref)
        end

      state = VoxelRegion.World.PageLoad.hold(state, VoxelRegion.World.PageLoad.order_key(input))
      {:noreply, %{state | input_ready: :queue.in(input, state.input_ready)} |> schedule_inputs()}
    end
  end

  defp run_input({:input, _, entry} = input, state) do
    state = %{state | input_current: input}

    result =
      case entry do
        {:call, message, from} ->
          if backlog_rejects?(message, state),
            do: {:reply, {:error, :persist_backlog}, state},
            else: call(message, from, state)

        {:info, message} ->
          info(message, state)
      end

    case result do
      {:deferred, next} -> {:noreply, %{next | input_current: nil}}
      result -> finish_input(input, result)
    end
  end

  defp finish_input(input, result, outcome \\ :accepted)

  defp finish_input(input, {:reply, reply, state}, outcome),
    do:
      {:reply, reply,
       complete_input(input, state, if(match?({:error, _}, reply), do: :rejected, else: outcome))}

  defp finish_input(input, {:noreply, state}, outcome),
    do: {:noreply, complete_input(input, state, outcome)}

  defp complete_input({:input, context, _} = input, state, outcome) do
    message = Admission.message(input)
    keepalive? = keepalive_input?(message)

    if context.ready_cutoff_ms != nil do
      log_level = if keepalive?, do: :debug, else: :info

      Logger.log(
        log_level,
        "voxel_input_#{outcome} id=#{inspect(context.id)} kind=#{Admission.kind(message)} round=#{context.ready_round} cutoff_ms=#{context.ready_cutoff_ms} seq=#{state.seq}"
      )
    end

    state = %{state | input_current: nil}

    state =
      if not keepalive? and
           (physical_input?(message) or VoxelRegion.World.PageLoad.order_key(message) != nil or
              VoxelRegion.World.PageLoad.input_dependencies(state, input) != :none),
         do: Residency.request(state),
         else: state

    state =
      if from = Admission.from(input),
        do: VoxelRegion.World.PageLoad.accepted(state, from),
        else: state

    {queued, state} =
      VoxelRegion.World.PageLoad.release(state, VoxelRegion.World.PageLoad.order_key(input))

    Enum.reduce(queued, state, &replay/2)
  end

  defp keepalive_input?(message) do
    is_tuple(message) and
      elem(message, 0) in [
        :body_contact,
        :body_coherence,
        :caster_presence,
        :structure_contact_load
      ]
  end

  defp deliver_result(input, {:reply, reply, state}) do
    GenServer.reply(Admission.from(input), reply)
    state
  end

  defp deliver_result(_input, {:noreply, state}), do: state

  defp defer_input(%{input_current: {:input, context, original}} = state, entry, keys) do
    # 动态缺页由内层发现，重新接纳必须保留角色身份与已准备的来源，不能重放裸消息。
    entry =
      case {state.character_ctx, entry} do
        {%{cid: cid}, {:call, {:prepared_intent, needs, inner, decoded}, from}} ->
          {:call, {:prepared_intent, needs, {:with_character_ctx, cid, :current, inner}, decoded},
           from}

        {%{}, _} ->
          original

        _ ->
          entry
      end

    input = {:input, %{context | ready_cutoff_ms: nil}, entry}
    {:deferred, VoxelRegion.World.PageLoad.defer(%{state | input_current: nil}, input, keys)}
  end

  defp cancel_input(state, identity) do
    {from, queued, state} = VoxelRegion.World.PageLoad.cancel(state, identity)
    state = VoxelRegion.World.Definitions.cancel(state, from)

    {removed, kept} =
      Enum.split_with(
        :queue.to_list(state.input_ready),
        &(from != nil and Admission.from(&1) == from)
      )

    state = %{state | input_ready: :queue.from_list(kept)}

    {ready_queued, state} =
      Enum.reduce(removed, {[], state}, fn input, {all, state} ->
        {next, state} =
          VoxelRegion.World.PageLoad.release(state, VoxelRegion.World.PageLoad.order_key(input))

        {all ++ next, state}
      end)

    Enum.reduce(ready_queued ++ queued, state, &replay/2)
  end

  defp input_cutoff(state) do
    case :queue.peek(state.input_ready) do
      {:value, {:input, context, _}} -> context.ready_cutoff_ms
      :empty -> Clock.monotonic(state)
    end
  end

  defp schedule_inputs(%{input_scheduled: true} = state), do: state
  defp schedule_inputs(%{thermal_run: run} = state) when run != nil, do: state

  defp schedule_inputs(state) do
    step = Admission.next_step(state, input_cutoff(state))

    waiting =
      state.page_load.sim != nil or (step != nil and state.page_store.level in [:mid, :hard])

    if not waiting and (step != nil or not :queue.is_empty(state.input_ready)) do
      send(self(), :input_continue)
      %{state | input_scheduled: true}
    else
      state
    end
  end

  defp drive_inputs(state) do
    if failure = VoxelRegion.World.PageLoad.failure(state),
      do: state |> halt_simulation_io() |> reject_waiting_simulation_inputs(failure.reason),
      else: drive_ready_inputs(state)
  end

  defp drive_ready_inputs(state) do
    case Admission.next_step(state, input_cutoff(state)) do
      :thermal ->
        advance_thermal_input(state)

      :liquid ->
        {:noreply, state} = liquid_tick(state, state.liquid_due)
        state

      nil ->
        case :queue.out(state.input_ready) do
          {:empty, _} ->
            state

          {{:value, {:input, context, _} = input}, queue} ->
            state = %{state | input_ready: queue}

            # 追旧步可能改变闭包；只在实际接纳边界复核，重新缺页退出本轮ready。
            case VoxelRegion.World.PageLoad.gate(
                   state,
                   Admission.preparing(input),
                   context.ready_round
                 ) do
              {:ready, state} -> deliver_result(input, run_input(input, state))
              {:deferred, state} -> state
            end
        end
    end
  end

  defp advance_thermal_input(state)
       when state.page_store.level in [:mid, :hard] and state.thermal_run == nil,
       do: state |> Thermal.fired() |> VoxelRegion.World.PageCut.pause()

  defp advance_thermal_input(state) do
    case VoxelRegion.World.PageLoad.request(state, &Thermal.seed_keys/1) do
      {:failed, _failure, state} ->
        halt_simulation_io(state)

      {:loading, state} ->
        state = Thermal.fired(state)

        if state.thermal_run,
          do: put_in(state.page_load.paused, state.thermal_run.ref),
          else: state

      {:ready, state} ->
        if state.thermal_run == nil do
          Logger.info("voxel_physics_step owner=thermal due_ms=#{inspect(state.thermal_due)}")
        end

        state =
          if state.thermal_run,
            do: state,
            else: state |> Thermal.fired() |> Thermal.begin(state.thermal_due)

        if state.thermal_run, do: step_thermal(state), else: Thermal.rest(state)
    end
  end

  defp liquid_tick(state, _due) when state.page_store.level in [:mid, :hard] do
    if state.liquid_timer, do: Clock.cancel_timer(state, state.liquid_timer)
    {:noreply, VoxelRegion.World.PageCut.pause(%{state | liquid_timer: nil})}
  end

  defp liquid_tick(state, due) do
    if state.liquid_timer, do: Clock.cancel_timer(state, state.liquid_timer)
    active = state.liquid_active

    # 步进读活动格的邻格（M2b）：有未驻留页时本步不推进，装完由装页任务唤醒调度（父稿 P4“该步暂停”）。
    case VoxelRegion.World.PageLoad.request(state, &VoxelRegion.World.Liquids.seed_keys/1) do
      {:ready, state} ->
        if due != nil, do: Logger.info("voxel_physics_step owner=liquid due_ms=#{due}")

        state =
          Liquids.advance_liquid(%{state | liquid_active: MapSet.new()}, active)
          |> Liquids.commit_active()

        {:noreply, VoxelRegion.World.Liquids.completed(state, due)}

      {:loading, state} ->
        {:noreply, %{state | liquid_timer: nil}}

      {:failed, _failure, state} ->
        {:noreply, halt_simulation_io(state)}
    end
  end

  defp accept_simulation_windows(state, source, boxes) do
    case VoxelRegion.World.SimulationWindows.normalize(boxes) do
      {:ok, boxes} ->
        {windows, changed} =
          VoxelRegion.World.SimulationWindows.put(state.simulation_windows, source, boxes)

        if changed,
          do:
            Logger.info(
              "voxel_simulation_windows source=#{inspect(source)} reason=update sources=#{map_size(windows)} windows=#{length(boxes)}"
            )

        next =
          if changed,
            do: Residency.request(%{state | simulation_windows: windows}),
            else: state

        {:ok, next}

      {:error, reason} = error ->
        Logger.warning("voxel_simulation_windows source=#{inspect(source)} reason=#{reason}")
        {error, state}
    end
  end

  defp step_thermal(state) do
    case Thermal.tick(state) do
      {:more, state} ->
        send(self(), {:thermal_step, state.thermal_run.ref})
        state

      {:done, state, commit} ->
        state
        |> HeatCommit.commit_thermal(commit)
        |> VoxelRegion.World.PageCut.maybe_open()
        |> Thermal.wake()

      {:needs_pages, keys, state} ->
        wait_thermal_pages(state, keys)
    end
  end

  # 图准备只交接同一自然段所需页，装页owner不推进模型时间。
  defp wait_thermal_pages(state, keys) do
    case VoxelRegion.World.PageLoad.request(state, keys) do
      {:loading, state} ->
        put_in(state.page_load.paused, state.thermal_run.ref)

      {:failed, _failure, state} ->
        halt_simulation_io(state)

      {:ready, state} ->
        send(self(), {:thermal_step, state.thermal_run.ref})
        state
    end
  end

  defp drain_thermal(%{thermal_run: nil} = state), do: state

  # 每个内核步前都按当前热域查驻留（M2b，父稿 P4“有模拟资格但未驻留的页：该步暂停、请求装页、装齐后再推进”）：
  # 缺页即停在这一步之前，提交不结束、不写任何部分通量；装页任务结束后由 `:wake` 续步。
  defp drain_thermal(state) do
    case VoxelRegion.World.PageLoad.request(state, &Thermal.seed_keys/1) do
      {:failed, _failure, state} ->
        halt_simulation_io(state)

      {:loading, state} ->
        put_in(state.page_load.paused, state.thermal_run.ref)

      {:ready, state} ->
        case Thermal.tick(state) do
          {:more, state} -> drain_thermal(state)
          {:done, state, commit} -> HeatCommit.commit_thermal(state, commit)
          {:needs_pages, keys, state} -> wait_thermal_pages(state, keys)
        end
    end
  end

  # 仅在线目录已接纳后执行。旧行无后缀时须用真实提交越过已发布前缀，否则硬限会挡住首笔写入。
  defp migrate_world_state(state) do
    legacy = state.pages.legacy_world_state
    {pruned, removed} = Items.prune(state, Map.keys(state.equipped_loadouts))

    state =
      if removed != %{} or (legacy and state.seq == state.page_store.published) do
        next = %{pruned | seq: state.seq + 1}
        txn = %{seq: next.seq, entries: [], coarse: [], equipped_loadouts: removed}
        :ok = Log.append_log(state, next, txn, :system)
        Log.remember_entry(next, txn)
      else
        state
      end

    if legacy do
      %{
        state
        | pages: %{state.pages | legacy_world_state: false},
          page_store: %{state.page_store | wanted: true}
      }
    else
      state
    end
  end

  # 恢复（m2a §6.2 / §7，M2b §2.5）：有已发布前缀时只读全局行、实体行、日志后缀与活动索引，后缀涉及的页（与身份的整树）和活动页经装页入口装入，
  # 再重放后缀；前缀为 0（全新世界，库里没有可见页段）时内存即全部真值。没有前缀（未迁移或全新世界）时清掉未发布残留、
  # 按旧路径全量回放，首个切点写出全部页。
  defp restore_pages(%{log: {backend, handle}} = state) do
    alias VoxelRegion.World.{PageLoad, Pages}

    case backend.load_head(handle, Pages.activity_code()) do
      %{prefix: nil} ->
        :ok = backend.clear_unpublished(handle, nil)
        %{state | persisted_pages: MapSet.new()} |> Log.replay_log()

      %{prefix: 0} = head ->
        %{state | persisted_pages: MapSet.new()}
        |> Pages.install_globals(head.globals)
        |> Pages.install_world_state(head.world_state)
        |> Log.replay_txns(head.txns)
        |> VoxelRegion.World.Canopy.refresh_all()
        |> put_in([:page_store, :published], 0)

      head ->
        started = System.monotonic_time(:microsecond)
        persisted = Pages.persisted_keys(backend.page_keys(handle))

        state =
          %{state | resident: MapSet.new(), persisted_pages: persisted}
          |> Pages.install_globals(head.globals)
          |> Pages.install_world_state(head.world_state)

        active =
          for %{region: region, payload: payload} <- head.activity,
              Pages.decode(payload),
              do: {0, region}

        {keys, ids} =
          Enum.reduce(head.txns, {[], []}, fn txn, {k, i} ->
            {k2, i2} = Pages.txn_needs(txn)
            {k2 ++ k, i2 ++ i}
          end)

        # 后缀写到的 L0 页重放后要重算树冠片段（片段不进日志）：连同粗层祖页扩 26 邻页装入（与编辑闭包相同）；活动页同样扩邻页（模拟读邻格）。
        touched = for {0, page} <- Enum.uniq(keys), do: page

        # 活动页同样带粗层祖页：恢复后第一步模拟提交就会逐级归约（评审 A2 / F1）。
        seeds = Pages.with_ancestors(active ++ for(page <- touched, do: {0, page}))
        state = PageLoad.load_sync(state, Enum.uniq(seeds), Enum.uniq(keys), Enum.uniq(ids))
        loaded = System.monotonic_time(:microsecond)

        state =
          state |> Log.replay_txns(head.txns) |> VoxelRegion.World.Canopy.refresh_pages(touched)

        Logger.info(
          "voxel_page_restore prefix=#{head.prefix} suffix=#{length(head.txns)} active=#{length(active)} " <>
            "resident=#{resident_count(state)} load_us=#{loaded - started} replay_us=#{System.monotonic_time(:microsecond) - loaded}"
        )

        put_in(state.page_store.published, head.prefix)
    end
  end

  defp delete_snapshot_views(state, token) do
    :ets.delete(state.snapshot_ets, {token, :collision})
    :ets.delete(state.snapshot_ets, {token, :properties})
  end

  # 只拒绝构建期间被原载荷失效入口撤销的区域；无关事务不能让整窗缓存永远无法回填。
  defp accept_window_payloads(state, job, payloads) do
    checked_liquid = Map.get(job, :liquid_checked, MapSet.new())

    Enum.reduce(payloads, state, fn {key, {bytes, header}}, acc ->
      if MapSet.member?(job.payload_keys, key) and VoxelRegion.World.Pages.resident?(acc, key) and
           not Payloads.cached?(acc, key) do
        acc = Payloads.cache_put(acc, key, bytes, header)

        case key do
          {0, region} ->
            if MapSet.member?(checked_liquid, region) and Map.has_key?(acc.liquid_adopted, region),
              do: Payloads.mark_liquid_checked(acc, region),
              else: acc

          _ ->
            acc
        end
      else
        acc
      end
    end)
  end

  defp resident_count(%{resident: :all}), do: :all
  defp resident_count(%{resident: resident}), do: MapSet.size(resident)

  defp copy_file_snapshot(world_dir, target_dir, seq) do
    with :ok <- File.mkdir_p(target_dir),
         {:ok, copied} <- copy_snapshot_entries(world_dir, target_dir) do
      {:ok, %{seq: seq, files: copied}}
    end
  end

  defp clear_file_snapshot_entries(world_dir) do
    Enum.reduce_while(@file_snapshot_entries, :ok, fn rel, :ok ->
      path = Path.join(world_dir, rel)

      if File.exists?(path) do
        case File.rm_rf(path) do
          {:ok, _} -> {:cont, :ok}
          {:error, reason, _} -> {:halt, {:error, {:clear_world_file_failed, rel, reason}}}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp copy_snapshot_entries(world_dir, target_dir) do
    Enum.reduce_while(@file_snapshot_entries, {:ok, []}, fn rel, {:ok, acc} ->
      src = Path.join(world_dir, rel)
      dst = Path.join(target_dir, rel)

      cond do
        File.dir?(src) ->
          case File.cp_r(src, dst) do
            {:ok, _} -> {:cont, {:ok, [rel | acc]}}
            {:error, reason, _file} -> {:halt, {:error, {:snapshot_copy_failed, rel, reason}}}
          end

        File.regular?(src) ->
          case File.cp(src, dst) do
            :ok -> {:cont, {:ok, [rel | acc]}}
            {:error, reason} -> {:halt, {:error, {:snapshot_copy_failed, rel, reason}}}
          end

        true ->
          {:cont, {:ok, acc}}
      end
    end)
    |> case do
      {:ok, copied} -> {:ok, Enum.reverse(copied)}
      error -> error
    end
  end

  @impl true
  def terminate(_reason, state) do
    CharacterBridge.unregister(self())
    VoxelRegion.World.Definitions.stop(state)
    VoxelRegion.World.PageCut.stop_writer(state)
  end

  @impl true
  def code_change(:region_bases, state, _extra), do: {:ok, Map.put_new(state, :region_bases, %{})}

  defp caster_view(%{magic: nil}, _), do: {:error, :magic_unavailable}
  defp caster_view(state, cid), do: {:ok, Casting.caster_status(state, cid)}

  defp open_caster(state, cid, request_id, recipient) do
    state = %{state | caster_recipients: Map.put(state.caster_recipients, cid, recipient)}

    case Casting.open_account(state, cid) do
      {:ok, state} ->
        result = caster_view(state, cid)

        case result do
          {:ok, caster} -> Casting.publish_caster_state(recipient, request_id, caster)
          {:error, _} -> :ok
        end

        {:reply, result, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @doc "结构干预、供能与释放剂量在当前 World 的保护版本上裁决，不回调本进程。"
  def structure_permitted?(state, :sovereignty, from, to) do
    with backend when not is_nil(backend) <- state.projectile_backend,
         {x, _, z} = dest <- combat_cell(to),
         false <- Protection.enclave_truce?(state.protection, combat_cell(from), dest) do
      backend.structure_permitted?(state.world_id, {x, z})
    else
      _ -> false
    end
  end

  def structure_permitted?(_, scope, from, to), do: MmoContracts.Harm.permitted?(scope, from, to)

  defp combat_cell({x, y, z}), do: {floor(x), floor(y), floor(z)}

  @doc "角色操作可动部件或更新门禁，按连接意图序号防重。"
  def movable_part_intent(server, actor, request) do
    alias VoxelRegion.World.PageLoad

    if MmoContracts.MovableParts.intent?(request) do
      run = fn defs -> PageLoad.call(server, {:movable_part_intent, actor, request, defs}) end

      case run.(nil) do
        {:prepare_movable, ids} ->
          with {:ok, bytes} <-
                 PageLoad.call(server, {:prefab_request, {:definitions, ids}}, 300_000),
               do:
                 run.(
                   Map.new(bytes, fn {id, raw} ->
                     {:ok, leaf} = Prefab.decode(raw)
                     {id, leaf}
                   end)
                 )

        reply ->
          reply
      end
    else
      {:error, :invalid_message}
    end
  end

  @doc "只读探针使用的可动件观察订阅。正式 Player 通过 canonical 时间线接收。"
  def update_movable_window(server, gate, identity, box, actor),
    do: send(server, {:movable_window, gate, identity, box, actor})

  @doc "从冻结的 canonical 切点为当前会话生成可动件提示和过渡。"
  defdelegate movable_sync(previous, current, actor, identity, frame, seq),
    to: VoxelRegion.World.MovableSync,
    as: :message

  @doc "固定窗跨 Scene 补尾按目标 L0 窗口选择提交时保存的可动件差异。"
  defdelegate window_tail(deltas, box), to: VoxelRegion.World.Observation
end
