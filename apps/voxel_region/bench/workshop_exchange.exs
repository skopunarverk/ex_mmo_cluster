defmodule VoxelRegion.WorkshopExchange do
  @moduledoc """
  只测试。UE 与 WSL 在同一台主机的独占目录中串行交接 JSON，服务端不监听网络。

  服务端从本机配置取得可信上层目录，独占创建本轮子目录，发布 ready.json。
  UE 可以先启动，须等到就绪才能用同目录临时文件替换 request.json。每次只保留
  一个待办，请求的 revision 为递增正整数，UE 只消费对应编号的 response.json。
  两端均须先关闭临时文件，再用 rename 替换正式文件。

  写入普通文件 stop.json 请求正常退出。服务端完成当前请求后撤下就绪标志，
  留下最后的交接记录，不会复用旧目录。请求上限 256 KiB，回复上限 8 MiB。
  """

  @defaults [timeout_ms: 600_000, max_requests: 1200, poll_ms: 25]
  @request_limit 256 * 1024
  @response_limit 8 * 1024 * 1024

  @doc """
  处理本轮请求，返回处理数、最后版本与结束原因。单次运行可设 max_requests: 1。
  默认最多 1200 份请求，25 ms 轮询，十分钟总时限含处理函数执行时间。
  处理函数接收含原始 revision 的字符串键映射，返回 {:ok, map} 或 {:error, reason}。
  """
  @spec serve(Path.t(), String.t(), (map() -> {:ok, map()} | {:error, term()}), keyword()) ::
          {:ok,
           %{
             processed: non_neg_integer(),
             last_revision: non_neg_integer(),
             reason: :stop | :limit | :timeout
           }}
          | {:error, term()}
  def serve(root, run_id, handler, opts \\ []) do
    with :ok <- validate(root, run_id, handler),
         {:ok, settings} <- settings(opts),
         :ok <- File.mkdir_p(root),
         {:ok, _} <- directory(root),
         dir = Path.join(root, run_id),
         :ok <- create(dir),
         {:ok, identity} <- directory(dir) do
      session =
        Map.merge(settings, %{
          dir: dir,
          identity: identity,
          handler: handler,
          deadline: now() + settings.timeout_ms
        })

      ready = Path.join(dir, "ready.json")

      with :ok <- publish(ready, Jason.encode!(%{run_id: run_id, ready: true})) do
        try do
          loop(session, 0, 0)
        after
          if directory(dir) == {:ok, identity}, do: File.rm!(ready)
        end
      end
    end
  rescue
    error in File.Error -> {:error, {:file, error.reason}}
  end

  defp validate(root, id, handler) do
    cond do
      not is_binary(id) or not Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, id) ->
        {:error, :invalid_run_id}

      not is_binary(root) or root == "" or not is_function(handler, 1) ->
        {:error, :invalid_arguments}

      true ->
        :ok
    end
  end

  defp settings(opts) do
    with true <- Keyword.keyword?(opts),
         {:ok, args} <- Keyword.validate(opts, @defaults),
         %{timeout_ms: t, poll_ms: p, max_requests: n} = cfg <- Map.new(args),
         true <- t in 1..600_000 and is_integer(p) and p > 0 and is_integer(n) and n > 0 do
      {:ok, cfg}
    else
      _ -> {:error, :invalid_options}
    end
  end

  defp create(dir) do
    case File.mkdir(dir) do
      {:error, :eexist} -> {:error, :run_exists}
      result -> result
    end
  end

  defp directory(dir) do
    case File.lstat(dir) do
      {:ok, %{type: :directory, major_device: dev, inode: ino}} -> {:ok, {dev, ino}}
      {:ok, _} -> {:error, :unsafe_path}
      error -> error
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp loop(s, count, last) do
    cond do
      now() >= s.deadline ->
        finish(:timeout, count, last)

      count >= s.max_requests ->
        finish(:limit, count, last)

      directory(s.dir) != {:ok, s.identity} ->
        {:error, :run_replaced}

      true ->
        case pending(s.dir) do
          :stop ->
            finish(:stop, count, last)

          {:ok, %{"revision" => rev} = request} when rev > last ->
            bytes = handle(s, request, rev)

            with true <- directory(s.dir) == {:ok, s.identity},
                 :ok <- publish(Path.join(s.dir, "response.json"), bytes) do
              loop(s, count + 1, rev)
            else
              false -> {:error, :run_replaced}
              error -> error
            end

          {:error, _} = error ->
            error

          _ ->
            Process.sleep(max(0, min(s.poll_ms, s.deadline - now())))
            loop(s, count, last)
        end
    end
  end

  defp finish(reason, count, last),
    do: {:ok, %{reason: reason, processed: count, last_revision: last}}

  defp pending(dir) do
    case regular(Path.join(dir, "stop.json")) do
      {:ok, _} -> :stop
      :missing -> request(Path.join(dir, "request.json"))
      error -> error
    end
  end

  defp regular(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} -> {:ok, size}
      {:ok, _} -> {:error, :unsafe_path}
      {:error, :enoent} -> :missing
      error -> error
    end
  end

  # UE 可在查询文件信息后替换请求，故打开后也限制读取长度。
  defp request(path) do
    with {:ok, size} when size <= @request_limit <- regular(path),
         {:ok, bytes} <-
           File.open!(path, [:read, :raw, :binary], &:file.read(&1, @request_limit + 1)),
         true <- byte_size(bytes) <= @request_limit do
      case Jason.decode(bytes) do
        {:ok, %{"revision" => n} = data} when is_integer(n) and n > 0 -> {:ok, data}
        {:ok, _} -> {:error, :invalid_revision}
        {:error, _} -> {:error, :invalid_json}
      end
    else
      {:ok, _} -> {:error, :request_too_large}
      false -> {:error, :request_too_large}
      :eof -> {:error, :invalid_json}
      result -> result
    end
  end

  # 每次至多一个任务。超时仅结束本次服务自己创建的处理任务。
  defp handle(s, request, revision) do
    task = Task.async(fn -> reply(s.handler, request, revision) end)

    case Task.yield(task, max(0, s.deadline - now())) do
      {:ok, bytes} ->
        bytes

      nil ->
        Task.shutdown(task, 0)
        failure(revision, :timeout)
    end
  end

  defp reply(handler, request, revision) do
    case handler.(request) do
      {:ok, map} when is_map(map) and not is_struct(map) ->
        result =
          map
          |> Map.drop([:ok, "ok", :revision, "revision"])
          |> Map.merge(%{"ok" => true, "revision" => revision})

        case Jason.encode(result, maps: :strict) do
          {:ok, bytes} when byte_size(bytes) <= @response_limit -> bytes
          {:ok, _} -> failure(revision, :response_too_large)
          {:error, _} -> failure(revision, :invalid_response)
        end

      {:error, reason} ->
        failure(revision, reason)

      _ ->
        failure(revision, :invalid_response)
    end
  catch
    _, _ -> failure(revision, :handler_failed)
  end

  defp failure(revision, reason) do
    tag = if is_tuple(reason) and tuple_size(reason) > 0, do: elem(reason, 0), else: reason
    code = if is_atom(tag), do: Atom.to_string(tag), else: "rejected"
    Jason.encode!(%{ok: false, revision: revision, error: code})
  end

  # 跟随 BaselineShard 的同目录原子替换约定，失败保留前一份已完成的回复。
  defp publish(path, bytes) do
    tmp = path <> ".tmp"

    with {:ok, fd} <- File.open(tmp, [:write, :exclusive, :raw, :binary]) do
      result = :file.write(fd, bytes)
      closed = :file.close(fd)

      with :ok <- result, :ok <- closed, :ok <- File.rename(tmp, path) do
        :ok
      else
        error ->
          File.rm!(tmp)
          error
      end
    end
  end
end
