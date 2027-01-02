defmodule Logflare.Backends.Spool.DurableBuffer.Backends.WalRecoveryTest do
  use ExUnit.Case
  alias Logflare.Backends.Spool.DurableBuffer.Backends.RotatingWal
  alias Logflare.Backends.Spool.WalPaths
  alias DurableBuffer.WAL

  defmodule Sink do
    def init_config(opts), do: Map.new(opts)
    def open(config, _), do: {:ok, config}

    def commit(%{owner: owner} = state, bytes, _, _) do
      {values, _, ""} = WAL.decode_all(bytes)
      send(owner, {:commit, self(), values})

      if state.block do
        receive do
          :fail -> {:error, :offline, state}
          :ok -> {:ok, state}
        after
          2_000 -> raise "test did not answer"
        end
      else
        {:ok, state}
      end
    end
  end

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    %{dir: dir}
  end

  defp seed(path, value, tail \\ "") do
    {bytes, _} = WAL.encode(value)
    File.write!(path, [bytes, tail], [:exclusive])
  end

  test "two configured writers drain all four partitions and repaired tails through real DurableBuffer",
       %{dir: dir} do
    for i <- 0..3 do
      seed(WalPaths.active(dir, i), "tail-#{i}", <<0, 1>>)
      seed(WalPaths.sealed(dir, i), "sealed-#{i}")
    end

    opts = [
      wal_dir: dir,
      worker_count: 1,
      partitions: 2,
      max_rotation_interval_ms: 20,
      inner_backend: {Sink, owner: self(), block: false}
    ]

    start = fn ->
      DurableBuffer.start_link(
        name: __MODULE__,
        backend: {RotatingWal, opts},
        partitions: 2,
        flush_delay_ms: 1
      )
    end

    {:ok, first} = start.()

    records =
      for _ <- 1..8 do
        assert_receive {:commit, _, [value]}, 1_000
        value
      end

    assert Enum.sort(records) ==
             Enum.sort(for type <- ["tail", "sealed"], i <- 0..3, do: "#{type}-#{i}")

    assert {:ok, _} = DurableBuffer.append(__MODULE__, :new, "after")
    assert_receive {:commit, _, ["after"]}, 1_000
    Supervisor.stop(first)
    {:ok, second} = start.()
    refute_receive {:commit, _, _}, 100
    Supervisor.stop(second)
    assert [] == Path.wildcard(Path.join(dir, "*.sealed"))
    assert Enum.all?(Path.wildcard(Path.join(dir, "*.wal")), &(File.read!(&1) == ""))
  end

  defp settle(state, pid, expected) do
    assert_receive {:backend, {:segment_result, ^pid, _, ^expected} = msg}, 1_000
    {[], state} = RotatingWal.handle_message(msg, state)
    state
  end

  test "the same worker retries when the next tick reaches the due time", %{dir: dir} do
    config =
      RotatingWal.init_config(
        wal_dir: dir,
        worker_count: 1,
        retry_ms: 1,
        max_batch_bytes: 1,
        max_rotation_interval_ms: 5000,
        inner_backend: {Sink, owner: self(), block: true}
      )

    {:ok, state} = RotatingWal.open(config, 0)
    {frame, size} = WAL.encode("retry")
    {:ok, state} = RotatingWal.commit(state, frame, size, {0, 1})
    assert_receive {:commit, pid, ["retry"]}
    send(pid, :fail)
    state = settle(state, pid, :retry)
    Process.sleep(5)
    {[], state} = RotatingWal.handle_message(:flush_tick, state)
    assert_receive {:commit, ^pid, ["retry"]}
    send(pid, :ok)
    state = settle(state, pid, :uploaded)
    assert state.assignments == %{}
    assert [] == Path.wildcard(Path.join(dir, "*.sealed"))
    assert :ok = RotatingWal.close(state)
  end

  test "retry after backoff and worker replacement leave the healthy worker's file alone", %{
    dir: dir
  } do
    config =
      RotatingWal.init_config(
        wal_dir: dir,
        worker_count: 2,
        retry_ms: 10,
        max_batch_bytes: 1,
        max_rotation_interval_ms: 5_000,
        inner_backend: {Sink, owner: self(), block: true}
      )

    {:ok, state} = RotatingWal.open(config, 0)
    [w1, w2] = state.workers
    # Constrain each initial random choice to a known worker.
    {f, fs} = WAL.encode("fail")
    {h, hs} = WAL.encode("held")
    {:ok, state} = RotatingWal.commit(%{state | workers: [w1]}, f, fs, {0, 1})
    assert_receive {:commit, failed, ["fail"]}
    {:ok, state} = RotatingWal.commit(%{state | workers: [w2]}, h, hs, {0, 1})
    assert_receive {:commit, held, ["held"]}
    send(failed, :fail)
    state = settle(%{state | workers: [w1, w2]}, failed, :retry)
    ref = Process.monitor(failed)
    Process.exit(failed, :kill)
    assert_receive {:DOWN, ^ref, :process, ^failed, _}
    Process.sleep(15)
    {[], state} = RotatingWal.handle_message(:flush_tick, state)
    assert map_size(state.assignments) == 2
    send(held, :ok)
    state = settle(state, held, :uploaded)
    assert_receive {:commit, retry, ["fail"]}, 500
    send(retry, :ok)
    state = settle(state, retry, :uploaded)
    assert state.assignments == %{}
    refute_receive {:commit, _, _}, 50
    assert [] == Path.wildcard(Path.join(dir, "*.sealed"))
    assert :ok = RotatingWal.close(state)
  end
end
