defmodule VoxelRegion.SekaiNative do
  @moduledoc """
  分类：全局系统功能。Sekai 宏观图集驱动的体素局部合成 kernel 的 DirtyCpu Rustler 边界（切片 S5）。

  独立 crate `voxim_sekai_synth`，通过 `#[path]` 复用主世界 `skin.rs` / `noise.rs` / `tree_shapes.rs`，
  绝不修改主世界 `voxim_worldgen` 的内容身份与缓存。
  """

  @external_resource Path.expand("../../native/voxim_worldgen/src/skin.rs", __DIR__)
  @external_resource Path.expand("../../native/voxim_worldgen/src/noise.rs", __DIR__)
  @external_resource Path.expand("../../native/voxim_worldgen/src/tree_shapes.rs", __DIR__)

  use Rustler, otp_app: :voxel_region, crate: "voxim_sekai_synth"

  @type config ::
          {integer(), integer(), integer(), integer(), float(), pos_integer(), pos_integer()}

  @type bounds :: {integer(), integer(), integer(), integer()}
  @type tile_input :: {{integer(), integer()}, binary()}

  @doc "Sekai 合成 kernel 源码身份（含共享表皮/噪声/树形原语哈希）。"
  @spec kernel_identity() :: binary()
  def kernel_identity, do: :erlang.nif_error(:nif_not_loaded)

  @doc "按 level（0..5）、region 坐标与覆盖瓦片窗口生成 66³ VXR4 raw body；DirtyCpu。"
  @spec generate_region(0..5, {integer(), integer(), integer()}, config(), [tile_input()]) ::
          binary()
  def generate_region(_level, _coord, _config, _tiles), do: :erlang.nif_error(:nif_not_loaded)

  @doc "按覆盖瓦片窗口计算严格保守的列折叠边界 `{hmin, top_max, pmin, pmax}`；DirtyCpu。"
  @spec column_bounds(0..5, {integer(), integer()}, config(), [tile_input()]) :: bounds()
  def column_bounds(_level, _coord, _config, _tiles), do: :erlang.nif_error(:nif_not_loaded)

  @doc "严格保守分类：整块均匀返回 `{:uniform, material}`，否则 `:mixed`。"
  @spec classify_region(0..5, integer(), bounds(), config()) :: {:uniform, 0..255} | :mixed
  def classify_region(_level, _ry, _bounds, _config), do: :erlang.nif_error(:nif_not_loaded)

  @doc "该列所有 `:mixed` 的 `ry`（升序）。"
  @spec mixed_rows(0..5, bounds(), config()) :: [integer()]
  def mixed_rows(_level, _bounds, _config), do: :erlang.nif_error(:nif_not_loaded)

  @doc "全均匀材质 raw body，与 `generate_region` 均匀输出逐字节一致。"
  @spec uniform_body(0..5, 0..255) :: binary()
  def uniform_body(_level, _material), do: :erlang.nif_error(:nif_not_loaded)
end
