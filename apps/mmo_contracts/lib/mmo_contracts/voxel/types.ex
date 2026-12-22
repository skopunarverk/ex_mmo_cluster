defmodule MmoContracts.Voxel.ChunkOccupancy do
  @moduledoc """
  M1 ChunkOccupancy 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。

  `n == 16` 时 `cells` 为 4,096 B 扁平数组；`n == 128` 时支持两种等价表示：
  1. 紧凑两级稀疏格式 `<<"VXSC", macro::binary-size(4096), count::little-16, entries::binary>>`
     （每条 `514 B = <<m_idx::little-16, micro::binary-size(512)>>`，按 `m_idx` 严格升序；
     已展开的宏格在头部 4096 B 中归零，水体宏格保留 `0x80 | layers` 原码）；
  2. 2,097,152 B 扁平 `128³` 数组（向后兼容测试与旧构造方）。
  """
  import Bitwise

  @enforce_keys [:coord, :n, :scale_m, :origin_m, :cells]
  defstruct @enforce_keys

  @water_micro_code 0x81

  @doc "判断 `cells` 是否为 `VXSC` 紧凑两级稀疏 128³ 编码。"
  def compact_128?(<<"VXSC", _::binary-size(4096), _::little-16, _::binary>>), do: true
  def compact_128?(_), do: false

  @doc "按局部坐标 `{lx, ly, lz}` 读取单格增强 u8 编码（透明支持 16³ 扁平、128³ 扁平与 128³ `VXSC`）。"
  def cell_at(
        %__MODULE__{
          n: 128,
          cells: <<"VXSC", macros::binary-size(4096), count::little-16, entries::binary>>
        },
        {lx, ly, lz}
      )
      when lx >= 0 and lx < 128 and ly >= 0 and ly < 128 and lz >= 0 and lz < 128 do
    m_idx = div(lx, 8) + 16 * (div(ly, 8) + 16 * div(lz, 8))

    case find_vxsc_entry(entries, count, m_idx) do
      {:ok, micro512} ->
        :binary.at(micro512, rem(lx, 8) + 8 * (rem(ly, 8) + 8 * rem(lz, 8)))

      :not_found ->
        code = :binary.at(macros, m_idx)
        water_or_macro(code, rem(ly, 8))
    end
  end

  def cell_at(%__MODULE__{n: n, cells: cells}, {lx, ly, lz}) do
    :binary.at(cells, lx + n * (ly + n * lz))
  end

  @doc "将 `VXSC` 紧凑 128³ 字节展开为逐字节等价的 2,097,152 B 扁平 `128³` 二进制（仅用于极少数双域接缝合并或测试对拍）。"
  def unpack_dense(<<"VXSC", macros::binary-size(4096), count::little-16, entries::binary>>) do
    refined_map = parse_vxsc_entries(entries, count, %{})

    for mz <- 0..15, sz <- 0..7, into: <<>> do
      for my <- 0..15, sy <- 0..7, into: <<>> do
        for mx <- 0..15, into: <<>> do
          m_idx = mx + 16 * (my + 16 * mz)

          case Map.fetch(refined_map, m_idx) do
            {:ok, micro512} ->
              binary_part(micro512, sz * 64 + sy * 8, 8)

            :error ->
              byte = water_or_macro(:binary.at(macros, m_idx), sy)
              :binary.copy(<<byte>>, 8)
          end
        end
      end
    end
  end

  def unpack_dense(dense) when is_binary(dense), do: dense

  @doc "判断任意 `cells`（扁平或 `VXSC`）是否全零（无实心也无水体）。"
  def all_zero?(<<"VXSC", macros::binary-size(4096), count::little-16, entries::binary>>) do
    binary_all_zero?(macros) and vxsc_entries_all_zero?(entries, count)
  end

  def all_zero?(bin) when is_binary(bin), do: binary_all_zero?(bin)

  defp water_or_macro(code, sy) when code >= 128 do
    if sy < band(code, 0x7F), do: @water_micro_code, else: 0
  end

  defp water_or_macro(code, _sy), do: code

  defp find_vxsc_entry(_entries, 0, _target), do: :not_found

  defp find_vxsc_entry(entries, count, target) do
    bsearch_vxsc(entries, 0, count - 1, target)
  end

  defp bsearch_vxsc(_entries, lo, hi, _target) when lo > hi, do: :not_found

  defp bsearch_vxsc(entries, lo, hi, target) do
    mid = div(lo + hi, 2)
    off = mid * 514
    <<m_idx::little-16>> = binary_part(entries, off, 2)

    cond do
      m_idx == target -> {:ok, binary_part(entries, off + 2, 512)}
      m_idx < target -> bsearch_vxsc(entries, mid + 1, hi, target)
      true -> bsearch_vxsc(entries, lo, mid - 1, target)
    end
  end

  defp parse_vxsc_entries(<<>>, 0, acc), do: acc

  defp parse_vxsc_entries(<<m_idx::little-16, micro512::binary-size(512), rest::binary>>, n, acc)
       when n > 0 do
    parse_vxsc_entries(rest, n - 1, Map.put(acc, m_idx, micro512))
  end

  defp vxsc_entries_all_zero?(<<>>, 0), do: true

  defp vxsc_entries_all_zero?(<<_m_idx::little-16, micro512::binary-size(512), rest::binary>>, n)
       when n > 0 do
    binary_all_zero?(micro512) and vxsc_entries_all_zero?(rest, n - 1)
  end

  defp binary_all_zero?(<<>>), do: true
  defp binary_all_zero?(<<0::64, rest::binary>>), do: binary_all_zero?(rest)
  defp binary_all_zero?(<<0, rest::binary>>), do: binary_all_zero?(rest)
  defp binary_all_zero?(_), do: false
end

defmodule MmoContracts.Voxel.SolidCollider do
  @moduledoc "结构运动学碰撞体（Hello 55）：唯一权威结构 id (seq, n)、米制中心/半尺寸与运动学轨迹（:static / :linear / :revolute）。"
  @enforce_keys [:seq, :n, :center_m, :half_m]
  defstruct @enforce_keys ++
              [
                motion_kind: :static,
                vel_mps: {0.0, 0.0, 0.0},
                arm_m: {0.0, 0.0, 0.0},
                axis: {0.0, 1.0, 0.0},
                angle0_rad: 0.0,
                omega_rad_s: 0.0,
                t0_us: 0,
                t1_us: 0
              ]
end

defmodule MmoContracts.Voxel.SolidOp do
  @moduledoc "结构运动学碰撞体增量操作（Hello 55）：op 为 :remove (0) 或 :set (1)。"
  @enforce_keys [:op, :seq, :n]
  defstruct @enforce_keys ++
              [
                center_m: nil,
                half_m: nil,
                motion_kind: :static,
                vel_mps: {0.0, 0.0, 0.0},
                arm_m: {0.0, 0.0, 0.0},
                axis: {0.0, 1.0, 0.0},
                angle0_rad: 0.0,
                omega_rad_s: 0.0,
                t0_us: 0,
                t1_us: 0
              ]
end

defmodule MmoContracts.Voxel.CanonicalSnapshot do
  @moduledoc "M1 CanonicalSnapshot 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。`solid_casters` 为服务端内部 `{seq, n} => caster_cid` 归因映射，不下发客户端。"
  @enforce_keys [
    :content_version,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :regions,
    :chunks
  ]
  defstruct @enforce_keys ++ [solids: [], solid_casters: %{}, shard_id: 0]
end

defmodule MmoContracts.Voxel.CanonicalDelta do
  @moduledoc "M1 CanonicalDelta 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2。`solid_casters` 为服务端内部 `{seq, n} => caster_cid` 归因映射，不下发客户端。"
  @enforce_keys [:transaction_seq, :transaction, :chunks]
  defstruct @enforce_keys ++ [solid_ops: [], solid_casters: %{}, shard_id: 0]
end

defmodule MmoContracts.Voxel.CollisionApplied do
  @moduledoc "M1 CollisionApplied 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 73 尾部追加 shard_id。"
  @enforce_keys [:identity, :collision_revision, :transaction_seq, :apply_tick, :changed_chunks]
  defstruct @enforce_keys ++ [solid_ops: [], shard_id: 0]
end

defmodule MmoContracts.Voxel.CanonicalBootstrap do
  @moduledoc "M1 CanonicalBootstrap 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 73 尾部追加 shard_id。"
  @enforce_keys [
    :identity,
    :content_version,
    :collision_revision,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :travel_min_m,
    :travel_max_exclusive_m,
    :regions
  ]
  defstruct @enforce_keys ++ [solids: [], shard_id: 0]
end

defmodule MmoContracts.Voxel.TimelineFence do
  @moduledoc "M1 TimelineFence 不可变契约值；字段顺序与单位见 Voxim Docs/M1/plan.md §2；Hello 73 尾部追加 shard_id。"
  @enforce_keys [:identity, :server_tick, :transaction_seq, :collision_revision]
  defstruct @enforce_keys ++ [shard_id: 0]
end

defmodule MmoContracts.Voxel.CollisionWindow do
  @moduledoc "完整移动碰撞窗口在 apply_tick 原子替换；N 仍是分片 WorldShard 事务水位；Hello 73 尾部追加 shard_id。"
  @enforce_keys [
    :identity,
    :apply_tick,
    :content_version,
    :collision_revision,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :travel_min_m,
    :travel_max_exclusive_m,
    :regions
  ]
  defstruct @enforce_keys ++ [solids: [], shard_id: 0]
end

defmodule MmoContracts.Voxel.Relocate do
  @moduledoc """
  全局系统功能（身体闭环 H2，Hello 31）：服务端对本人移动状态的一次不连续改写（复活回会话出生点）。
  语义：`apply_tick − 1` 时刻的状态换成 `state`，`apply_tick` 起按原输入从它推进；客户端据此重放预测。
  流送会话里它紧接在同一 `apply_tick` 的 CollisionWindow 之前（新窗口覆盖出生点），非流送会话单独发出。
  """
  @enforce_keys [:identity, :apply_tick, :state]
  defstruct @enforce_keys ++ [flags: 1]
end

defmodule MmoContracts.Voxel.PropertyBatch do
  @moduledoc "全局系统功能：同一窗口与提交点的完整属性快照或状态增量。"
  @enforce_keys [
    :identity,
    :transaction_seq,
    :l0_min,
    :l0_max_exclusive,
    :complete,
    :hp_enabled,
    :digest,
    :thermal_enabled,
    :ambient_kelvin,
    :epochs,
    :states
  ]
  # 协议 19：受保护区域记录（`Voxel.Codec.encode_protection/1`）；完整批次为窗口内全部区域，增量批次为本事务的变化。
  # 魔法 v2（Hello 46）：结构记录 v2（`Voxel.Codec.encode_structures/1`，每条 160 B），完整批次为窗口内全部存在中的结构，
  # 增量批次为本事务的变化（含删除与终止事件 live 2–6）。
  # 施放前摇（协议 27）：待施放记录（`Voxel.Codec.encode_casts/1`），完整批次为窗口内全部待施放，增量批次为本事务的变化。
  # 结构状态增量（Hello 46，`Voxel.Codec.encode_structure_states/1`，每条 20 B）：只在增量批次出现。
  # 能量爆发（Hello 49，`Voxel.Codec.encode_bursts/1`，每条 69 B）：瞬时事件，只在产生它的那笔事务的增量批次出现。
  # Hello 61：`preencoded_payload` 仅用于进程内预编码直通（`{:raw, tail}` 或 `{:zlib, raw_bytes, compressed}`），
  # 不作为线字段；解码结果恒为 nil。
  defstruct @enforce_keys ++
              [
                protection: <<>>,
                structures: <<>>,
                casts: <<>>,
                volleys: <<>>,
                structure_states: <<>>,
                bursts: <<>>,
                shard_id: 0,
                preencoded_payload: nil
              ]
end
