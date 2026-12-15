defmodule WorldGenesis.ParseHelpers do
  @moduledoc """
  全局系统功能（World Genesis）：各创世域共用的纯函数基础字段解析工具。
  """

  @doc "同时兼容字符串键与原子键读取 map 字段。"
  @spec fetch(map(), String.t(), atom(), term()) :: term()
  def fetch(map, str_key, atom_key, default) do
    cond do
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      true -> default
    end
  end

  @doc "判断是否非空字符串（去除首尾空白后长度 > 0）。"
  @spec non_empty_string?(term()) :: boolean()
  def non_empty_string?(v), do: is_binary(v) and byte_size(String.trim(v)) > 0

  @doc "校验列表并逐项解析，遇首个错误即终止返回。"
  @spec parse_list(term(), (term() -> {:ok, term()} | {:error, term()}), term()) ::
          {:ok, [term()]} | {:error, term()}
  def parse_list(list, fun, _field) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, parsed} -> {:cont, {:ok, [parsed | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  def parse_list(_, _fun, field), do: {:error, {:invalid_field, field}}

  @doc "检查列表元素按指定键是否唯一。"
  @spec unique_keys([map()], atom(), atom()) :: :ok | {:error, {atom(), term()}}
  def unique_keys(items, key, reason) do
    Enum.reduce_while(items, MapSet.new(), fn item, seen ->
      value = Map.fetch!(item, key)

      if MapSet.member?(seen, value),
        do: {:halt, {:error, {reason, value}}},
        else: {:cont, MapSet.put(seen, value)}
    end)
    |> case do
      {:error, _} = error -> error
      _ -> :ok
    end
  end

  @doc "解析 3D 浮点坐标（支持 3 元列表或 3 元组）。"
  @spec parse_vec3(term()) :: {float(), float(), float()} | :invalid
  def parse_vec3([x, y, z]) when is_number(x) and is_number(y) and is_number(z),
    do: {x * 1.0, y * 1.0, z * 1.0}

  def parse_vec3({x, y, z}) when is_number(x) and is_number(y) and is_number(z),
    do: {x * 1.0, y * 1.0, z * 1.0}

  def parse_vec3(_), do: :invalid

  @doc "解析 3D 整型坐标。"
  @spec parse_int_vec3(term()) :: {integer(), integer(), integer()} | :invalid
  def parse_int_vec3([x, y, z]) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {x, y, z}

  def parse_int_vec3({x, y, z}) when is_integer(x) and is_integer(y) and is_integer(z),
    do: {x, y, z}

  def parse_int_vec3(_), do: :invalid

  @doc "解析 2D 整型 XZ 坐标。"
  @spec parse_int_vec2(term()) :: {integer(), integer()} | :invalid
  def parse_int_vec2([x, z]) when is_integer(x) and is_integer(z), do: {x, z}
  def parse_int_vec2({x, z}) when is_integer(x) and is_integer(z), do: {x, z}
  def parse_int_vec2(_), do: :invalid

  @doc "校验可选布尔值。"
  @spec check_optional_bool(term(), atom()) :: :ok | {:error, {:invalid_field, atom()}}
  def check_optional_bool(nil, _field), do: :ok
  def check_optional_bool(v, _field) when is_boolean(v), do: :ok
  def check_optional_bool(_, field), do: {:error, {:invalid_field, field}}

  @doc "校验非空字符串列表。"
  @spec check_string_list(term(), atom()) :: :ok | {:error, term()}
  def check_string_list(list, _field) when is_list(list) do
    if Enum.all?(list, &non_empty_string?/1), do: :ok, else: {:error, :invalid_string_list}
  end

  def check_string_list(_, field), do: {:error, {:invalid_field, field}}

  @doc "构造统一格式的 Preflight 问题条目。"
  @spec issue(atom(), String.t(), String.t()) :: %{code: atom(), path: String.t(), message: String.t()}
  def issue(code, path, message), do: %{code: code, path: path, message: message}

  @doc "判断进程或注册名是否存活。"
  @spec alive_server?(term()) :: boolean()
  def alive_server?(pid) when is_pid(pid), do: Process.alive?(pid)
  def alive_server?(name) when is_atom(name), do: Process.whereis(name) != nil
  def alive_server?(_), do: false
end
