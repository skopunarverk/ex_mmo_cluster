defmodule SceneServer.Body.EphemeralStore do
  @moduledoc """
  分类：全局系统功能（隔离沙盒世界专用的内存无落盘身体存储适配器）。

  实现与 `DataService.BodyStore` 相同的 `claim/3` 与 `save/4` 契约，但绝不读写 PostgreSQL：
  - 角色进入 `account_isolation: :isolated` 世界时始终以全新身体起手（`claim/3` 返回 `{:ok, nil}`）；
  - 周期或退出保存为无副作用 `:ok`，确保沙盒内的状态与主世界角色身体真值完全隔离。
  """

  @doc "隔离世界始终返回全新空快照，不查询数据库。"
  @spec claim(integer(), non_neg_integer(), keyword()) :: {:ok, nil}
  def claim(_cid, _owner_epoch, _opts \\ []), do: {:ok, nil}

  @doc "隔离世界不落盘至主世界数据库，直接返回 `:ok`。"
  @spec save(integer(), non_neg_integer(), binary(), keyword()) :: :ok
  def save(_cid, _owner_epoch, snapshot, _opts \\ []) when is_binary(snapshot), do: :ok
end
