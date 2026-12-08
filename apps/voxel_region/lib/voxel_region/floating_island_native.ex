defmodule VoxelRegion.FloatingIslandNative do
  @moduledoc """
  分类：全局系统功能。大规模浮空岛（Galaxia 5 km 级）专用世界生成 kernel 的 DirtyCpu Rustler 边界。

  独立 crate `voxim_floating_island`，绝不修改主世界 `voxim_worldgen` 的内容身份与缓存。
  """

  # 浮空岛 crate 通过 #[path] 复用主世界表皮与噪声源码，声明外部依赖确保共享源码变更触发重建。
  @external_resource Path.expand("../../native/voxim_worldgen/src/skin.rs", __DIR__)
  @external_resource Path.expand("../../native/voxim_worldgen/src/noise.rs", __DIR__)

  use Rustler, otp_app: :voxel_region, crate: "voxim_floating_island"

  @type config ::
          {integer(), pos_integer(), non_neg_integer(), integer(), pos_integer(), float(),
           float(), non_neg_integer()}

  @type bounds :: {integer(), integer(), integer(), integer()}

  @doc "浮空岛生成 kernel 源码身份（含共享表皮与噪声原语哈希）。"
  @spec kernel_identity() :: binary()
  def kernel_identity, do: :erlang.nif_error(:nif_not_loaded)

  @doc "按 level（0..5）与 region 坐标生成 66³ 浮空岛 VXR4 raw body；DirtyCpu。"
  @spec generate_region(0..5, {integer(), integer(), integer()}, config()) :: binary()
  def generate_region(_level, _coord, _config), do: :erlang.nif_error(:nif_not_loaded)

  @doc "计算一列 66-span 的保守折叠边界 `{min_bottom, max_top, max_bottom, min_top}`；DirtyCpu。"
  @spec column_bounds(0..5, {integer(), integer()}, config()) :: bounds()
  def column_bounds(_level, _coord, _config), do: :erlang.nif_error(:nif_not_loaded)

  @doc "严格保守分类：整块均匀返回 `{:uniform, material}`，否则 `:mixed`。"
  @spec classify_region(0..5, integer(), bounds(), config()) :: {:uniform, 0..255} | :mixed
  def classify_region(_level, _ry, _bounds, _config), do: :erlang.nif_error(:nif_not_loaded)

  @doc "该列所有 `:mixed` 的 `ry`（升序）；岛外空列返回空列表。"
  @spec mixed_rows(0..5, bounds(), config()) :: [integer()]
  def mixed_rows(_level, _bounds, _config), do: :erlang.nif_error(:nif_not_loaded)

  @doc "全均匀材质 raw body，与 `generate_region` 均匀输出逐字节一致。"
  @spec uniform_body(0..5, 0..255) :: binary()
  def uniform_body(_level, _material), do: :erlang.nif_error(:nif_not_loaded)
end
