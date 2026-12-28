defmodule Logflare.Backends.Spool.DurableBuffer.Backends.RotatingWal do
  @moduledoc """
  `DurableBuffer.Backend` that commits to a local WAL file like
  `DurableBuffer.Backend.Local`, then rotates the active file to an
  immutable sealed segment once `max_batch_bytes` is crossed and hands
  the segment to an inner `DurableBuffer.Backend` (e.g.
  `Logflare.Backends.Spool.DurableBuffer.Backends.Cloud`) for its own
  commit — the fast local commit (what `DurableBuffer.append/3` blocks
  on) never waits on that.

  A small, fixed pool of `Worker`s each own one independent inner
  backend instance (opened with their own sub-partition index, so this
  is safe even for an inner backend with sequential per-commit state).
  Rotated segments are dispatched to a random worker, bounding shipping
  parallelism to the pool size without ever letting two processes touch
  the same inner_state concurrently. Leftover sealed segments from a
  crash, and any unflushed tail left in the active file, are both
  recovered on `open/2` — `DurableBuffer.WAL.recover!/1` truncates a torn
  tail in place and returns where appending should resume, and
  `recover_sealed_segments/1` re-dispatches leftover `.sealed` files to
  workers.

  Each path belongs to one worker or awaits a retry. Replacing a worker
  clears only its assignments. When the writer count drops, partition zero
  recovers retired partitions without admitting new writes to them.

  Rotation is triggered by `max_batch_bytes`, or by `max_rotation_interval_ms`
  elapsing since the last rotation — whichever comes first. The size check
  runs inside `commit/4`, since that's already invoked on whatever cadence
  the owning `DurableBuffer.Partition` group-commits at. The time check
  additionally runs on its own `:timer.send_interval/2` tick — delivered to
  the owning process as `{:backend, :flush_tick}` and routed here via
  `handle_message/2` — so a pending tail still gets rotated and shipped once
  `max_rotation_interval_ms` elapses even after traffic stops entirely (e.g.
  draining), instead of waiting on a commit that may never come. A pending
  tail is also rotated on `close/1` (a clean shutdown), leaving only an
  unclean kill as an accepted gap.
  """

  @behaviour DurableBuffer.Backend

  require Logger

  alias DurableBuffer.WAL
  alias Logflare.Backends.Spool.DurableBuffer.Backends.RotatingWal.Worker
  alias Logflare.Backends.Spool.Health
  alias Logflare.Backends.Spool.WalPaths

  @default_max_batch_bytes 32 * 1024 * 1024
  @default_max_rotation_interval_ms 1_000

  @impl true
  def init_config(opts) do
    %{
      wal_dir: Keyword.fetch!(opts, :wal_dir),
      partitions: Keyword.get(opts, :partitions),
      retry_ms: Keyword.get(opts, :retry_ms, 1_000),
      max_batch_bytes: Keyword.get(opts, :max_batch_bytes, @default_max_batch_bytes),
      max_rotation_interval_ms:
        Keyword.get(opts, :max_rotation_interval_ms, @default_max_rotation_interval_ms),
      fsync: Keyword.get(opts, :fsync, true),
      worker_count: Keyword.get(opts, :worker_count, System.schedulers_online()),
      inner_backend: DurableBuffer.Backend.normalize(Keyword.fetch!(opts, :inner_backend))
    }
  end

  @impl true
  def open(config, partition_index) do
    File.mkdir_p!(config.wal_dir)
    path = WalPaths.active(config.wal_dir, partition_index)
    {offset, _entry_count} = WAL.recover!(path)
    {:ok, fd} = :file.open(path, [:append, :raw, :binary])
    last_rotation_at = System.monotonic_time(:millisecond)

    {:ok, flush_timer} =
      :timer.send_interval(config.max_rotation_interval_ms, {:backend, :flush_tick})

    state = %{
      config: config,
      partition_index: partition_index,
      fd: fd,
      path: path,
      offset: offset,
      pending_bytes: offset,
      assignments: %{},
      last_rotation_at: last_rotation_at,
      flush_timer: flush_timer,
      workers: start_workers(config, partition_index)
    }

    {:ok, recover_sealed_segments(state)}
  end

  @impl true
  def commit(state, batch, byte_size, _span) do
    state = replace_dead_workers(state)

    with :ok <- :file.write(state.fd, batch),
         :ok <- sync(state) do
      state = %{
        state
        | offset: state.offset + byte_size,
          pending_bytes: state.pending_bytes + byte_size
      }

      state = if should_rotate?(state), do: rotate(state), else: state

      Health.report_recovery!(:disk)
      {:ok, state}
    else
      {:error, reason} ->
        Health.report_failure!(:disk)
        {:error, reason, state}
    end
  end

  @impl true
  def handle_message(:flush_tick, state) do
    state = state |> replace_dead_workers() |> retry_due()
    state = if state.pending_bytes > 0 and should_rotate?(state), do: rotate(state), else: state
    {[], state}
  end

  def handle_message({:segment_result, pid, path, result}, state) do
    case state.assignments do
      %{^path => {:owner, ^pid, attempts}} when result == :retry ->
        delay = min(60_000, state.config.retry_ms * Integer.pow(2, min(attempts, 16)))
        due = System.monotonic_time(:millisecond) + delay
        {[], put_in(state.assignments[path], {:retry, due, attempts + 1})}

      %{^path => {:owner, ^pid, _}} ->
        {[], %{state | assignments: Map.delete(state.assignments, path)}}

      _ ->
        {[], state}
    end
  end

  @impl true
  def stream(_config, _partition_index) do
    raise "#{inspect(__MODULE__)} does not support stream/2 — consumption happens via " <>
            "the inner backend's own fan-out, not by reading this buffer back."
  end

  @impl true
  def truncate(state, _next_offset) do
    :ok = :file.close(state.fd)
    :ok = File.rm(state.path)
    {:ok, fd} = :file.open(state.path, [:append, :raw, :binary])
    {:ok, %{state | fd: fd, offset: 0, pending_bytes: 0}}
  end

  @impl true
  def close(state) do
    {:ok, :cancel} = :timer.cancel(state.flush_timer)

    # Ships whatever hasn't crossed max_batch_bytes/max_rotation_interval_ms
    # yet, so a clean shutdown doesn't leave a tail waiting on traffic that
    # may not resume for a while (an unclean kill is still an accepted gap —
    # nothing runs on the way down from that).
    state = if state.pending_bytes > 0, do: rotate(state), else: state
    :ok = :file.close(state.fd)
    Enum.each(state.workers, &Worker.stop(&1.pid))
    :ok
  end

  defp sync(%{config: %{fsync: false}}), do: :ok
  defp sync(state), do: :file.datasync(state.fd)

  defp should_rotate?(state) do
    state.pending_bytes >= state.config.max_batch_bytes or
      System.monotonic_time(:millisecond) - state.last_rotation_at >=
        state.config.max_rotation_interval_ms
  end

  # Always reopens the active file afterward, regardless of whether the
  # rename succeeded, so a failed rotation never leaves a stale, closed fd.
  defp rotate(state) do
    :file.datasync(state.fd)
    :ok = :file.close(state.fd)

    sealed_path = WalPaths.sealed(state.config.wal_dir, state.partition_index)

    state =
      case File.rename(state.path, sealed_path) do
        :ok ->
          state
          |> dispatch_to_worker(sealed_path, 0)
          |> Map.merge(%{
            offset: 0,
            pending_bytes: 0,
            last_rotation_at: System.monotonic_time(:millisecond)
          })

        {:error, reason} ->
          Logger.error("Failed to rotate WAL segment: #{inspect(reason)}")
          state
      end

    {:ok, fd} = :file.open(state.path, [:append, :raw, :binary])
    %{state | fd: fd}
  end

  defp dispatch_to_worker(state, path, attempts) do
    %{pid: pid} = Enum.random(state.workers)
    Worker.commit_segment(pid, path)
    put_in(state.assignments[path], {:owner, pid, attempts})
  end

  defp retry_due(state) do
    now = System.monotonic_time(:millisecond)

    Enum.reduce(state.assignments, state, fn
      {path, {:retry, due, attempts}}, acc when due <= now ->
        dispatch_to_worker(acc, path, attempts)

      _, acc ->
        acc
    end)
  end

  defp replace_dead_workers(state) do
    {workers, any_replaced?} =
      Enum.map_reduce(state.workers, false, fn worker, replaced? ->
        if Process.alive?(worker.pid) do
          {worker, replaced?}
        else
          Logger.warning(
            "durable_buffer_rotating_wal: worker #{worker.index} is dead, restarting it"
          )

          {start_worker(state.config, state.partition_index, worker.index), true}
        end
      end)

    if any_replaced? do
      active = MapSet.new(workers, & &1.pid)

      kept =
        Map.reject(state.assignments, fn
          {_, {:owner, pid, _}} -> not MapSet.member?(active, pid)
          _ -> false
        end)

      recover_sealed_segments(%{state | workers: workers, assignments: kept})
    else
      state
    end
  end

  defp start_workers(config, partition_index) do
    for worker_index <- 0..(config.worker_count - 1) do
      start_worker(config, partition_index, worker_index)
    end
  end

  defp start_worker(config, partition_index, worker_index) do
    {inner_module, inner_config} = config.inner_backend
    sub_partition_index = partition_index * config.worker_count + worker_index
    {:ok, pid} = Worker.start(inner_module, inner_config, sub_partition_index)
    Process.monitor(pid)
    %{index: worker_index, pid: pid}
  end

  defp recover_sealed_segments(state) do
    dir = state.config.wal_dir

    for index <- [state.partition_index | retired_partitions(state)],
        path <- Path.wildcard(WalPaths.sealed_glob(dir, index)),
        not Map.has_key?(state.assignments, path),
        reduce: state do
      acc -> dispatch_to_worker(acc, path, 0)
    end
  end

  defp retired_partitions(%{partition_index: 0, config: %{partitions: count, wal_dir: dir}})
       when is_integer(count) do
    indices =
      for name <- File.ls!(dir),
          [_, digits] <- [Regex.run(~r/^p(\d+)(?:\.wal|-.+\.sealed)$/, name)],
          index = String.to_integer(digits),
          index >= count,
          uniq: true,
          do: index

    for index <- indices do
      path = WalPaths.active(dir, index)
      {offset, _} = WAL.recover!(path)
      if offset > 0, do: File.rename!(path, WalPaths.sealed(dir, index))
      index
    end
  end

  defp retired_partitions(_state), do: []
end
