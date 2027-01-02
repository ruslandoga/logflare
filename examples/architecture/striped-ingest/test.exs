Code.require_file("striped_buffer.ex", __DIR__)
Code.require_file("writer.ex", __DIR__)
Code.require_file("ingest.ex", __DIR__)
ExUnit.start()

defmodule StripedIngest.StripedBufferTest do
  use ExUnit.Case, async: true
  alias StripedIngest.StripedBuffer, as: Buffer
  defp all(route), do: Buffer.flush(route, 100, 100, fn _ -> :ok end)

  setup do
    owner = start_supervised!({Buffer, max_bytes: 24, stripes: 4})
    a = Buffer.bind(owner, {{:consolidated, 7}, :log, 900}, 20)
    b = Buffer.bind(owner, {42, nil}, 12)
    %{a: a, b: b, owner: owner}
  end

  test "payload tables stay fixed as logical destinations grow", %{a: a, owner: pid} do
    for n <- 1..1000, do: assert(Buffer.bind(pid, {n, n}, 30).tables == a.tables)
    assert tuple_size(a.tables) == 4
    assert :ets.info(elem(a.tables, 0), :owner) == pid
  end

  test "one shared byte limit with independent route budgets", %{a: a, b: b} do
    :ok = Buffer.put(a, String.duplicate("a", 20))
    assert Buffer.put(a, "z") == {:error, :full}
    assert Buffer.put(b, "12345") == {:error, :full}
    :ok = Buffer.put(b, "1234")
    assert Buffer.total_bytes(a) == 24
    assert {:ok, [nil]} = all(a)
    assert Buffer.total_bytes(a) == 4
    assert Buffer.bytes(b) == 4
  end

  test "partial fan-out only retries failed destinations, preserving receipts", %{a: a, b: b} do
    for queue <- [a, b], do: :ok = Buffer.put(queue, "log", :shared_receipt)
    assert {:ok, [:shared_receipt]} = all(a)
    assert {:error, :down} = Buffer.flush(b, 5, 100, fn ["log"] -> {:error, :down} end)
    assert :empty = all(a)
    assert {:ok, [:shared_receipt]} = all(b)
    assert :empty = all(b)
    assert Buffer.total_bytes(b) == 0
  end

  test "a flush excludes other collectors, but other queues and new appends proceed", %{
    a: a,
    b: b
  } do
    :ok = Buffer.put(a, "old", 1)
    :ok = Buffer.put(b, "second", 2)
    parent = self()

    task =
      Task.async(fn ->
        Buffer.flush(a, 8, 20, fn ["old"] ->
          send(parent, :sending)

          receive do
            :resume -> :ok
          end
        end)
      end)

    assert_receive :sending, 1000
    assert Buffer.bytes(a) == 3
    assert {:error, :busy} = all(a)
    assert {:ok, [2]} = all(b)
    :ok = Buffer.put(a, "late", 3)
    send(task.pid, :resume)
    assert {:ok, [1]} = Task.await(task)
    assert {:ok, [3]} = all(a)
  end

  test "collector death retains selected work", %{a: a} do
    :ok = Buffer.put(a, "payload", :id)
    parent = self()

    {worker, ref} =
      spawn_monitor(fn ->
        Buffer.flush(a, 1, 24, fn _ ->
          send(parent, :selected)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :selected, 1000
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 1000
    assert eventually_flush(a, 100) == {:ok, [:id]}
    assert :empty == all(a)
  end

  defp eventually_flush(route, left) do
    case all(route) do
      {:error, :busy} when left > 0 ->
        Process.sleep(1)
        eventually_flush(route, left - 1)

      result ->
        result
    end
  end

  test "row limits and byte limits apply across the whole flush", %{a: a} do
    for n <- 1..5, do: :ok = Buffer.put(a, "log", n)
    assert {:error, :chunk_too_large} = Buffer.flush(a, 1, 2, fn _ -> flunk() end)
    assert {:ok, ids1} = Buffer.flush(a, 5, 7, fn ["log", "log"] -> :ok end)
    assert {:ok, ids2} = Buffer.flush(a, 1, 20, fn ["log"] -> :ok end)
    assert {:ok, ids3} = all(a)
    assert Enum.sort(ids1 ++ ids2 ++ ids3) == [1, 2, 3, 4, 5]
  end

  test "raised writes release the lease", %{a: a} do
    :ok = Buffer.put(a, "a")
    assert_raise RuntimeError, fn -> Buffer.flush(a, 1, 20, fn _ -> raise "write" end) end
    assert {:ok, [nil]} = all(a)
  end

  test "concurrent admission stays bounded", %{a: a} do
    admitted =
      1..80
      |> Task.async_stream(fn n -> {n, Buffer.put(a, "x", n)} end, max_concurrency: 20)
      |> Enum.flat_map(fn
        {:ok, {id, :ok}} -> [id]
        {:ok, {_, {:error, :full}}} -> []
      end)

    assert length(admitted) == 20
    assert {:ok, ids} = all(a)
    assert Enum.sort(ids) == Enum.sort(admitted)
    assert Buffer.total_bytes(a) == 0
  end

  test "rotate the starting stripe even with a busy first stripe", %{a: a} do
    for {tid, i} <- Enum.with_index(Tuple.to_list(a.tables)) do
      for _ <- 1..2, do: :ok = Buffer.put(%{a | tables: {tid}}, "x", i)
    end

    for i <- 0..3 do
      assert {:ok, [^i]} = Buffer.flush(a, 1, 100, fn _ -> :ok end)
    end

    assert {:ok, [0, 1, 2, 3]} = all(a)
  end

  test "no partial admission and match-spec symbols cannot cross routes", %{owner: owner, a: a} do
    b = Buffer.bind(owner, :_, 3)
    :ok = Buffer.put(a, "a", 1)
    assert {:error, :full} = Buffer.put_batch(b, [{"ab", 2, 2}, {"cd", 2, 3}])
    assert :empty = all(b)
    assert {:ok, [1]} = all(a)
    assert Buffer.total_bytes(a) == 0
  end

  test "input batches stay intact, with limits on events and bytes", %{a: route} do
    for n <- [1, 3] do
      :ok = Buffer.put_batch(route, [{"x", 1, n}, {"xx", 2, n + 1}])
    end

    assert {:error, :chunk_too_large} = Buffer.flush(route, 1, 8, fn _ -> flunk() end)
    assert {:ok, a} = Buffer.flush(route, 3, 8, fn ["x", "xx"] -> :ok end)
    assert Buffer.bytes(route) == 3
    assert {:ok, b} = Buffer.flush(route, 6, 3, fn ["x", "xx"] -> :ok end)
    assert Enum.sort([a, b]) == [[1, 2], [3, 4]]
    assert Buffer.total_bytes(route) == 0
  end
end

defmodule StripedIngest.IngestTest do
  use ExUnit.Case, async: true
  alias StripedIngest.{Ingest, Writer, StripedBuffer}

  setup context do
    owner =
      start_supervised!({StripedBuffer, stripes: Map.get(context, :stripes, 4), max_bytes: 1_000})

    bq = Writer.bind(owner, {71, 22}, queue_bytes: 50, batch_rows: 2, batch_bytes: 8)

    ch =
      Writer.bind(owner, {{:consolidated, 9}, :log, 20123},
        queue_bytes: 4,
        batch_rows: 4,
        batch_bytes: 20
      )

    %{bq: bq, ch: ch, owner: owner}
  end

  defp save(key, rows) do
    send(self(), {:write, key, rows})
    :ok
  end

  test "a full destination and a failed write resume independently without transforming again", %{
    bq: bq,
    ch: ch
  } do
    transform = fn raw ->
      send(self(), {:transform, raw})
      if raw == "-", do: :drop, else: {:ok, String.upcase(raw)}
    end

    receipt =
      ["aa", "-", "bb", "cc"]
      |> Ingest.submit(transform, fn _ -> [bq, ch, ch] end)

    assert [{^ch, [[_]], :full}] = receipt.waiting
    assert 5 == map_size(receipt.pending)
    assert StripedBuffer.bytes(ch.buffer) == 4
    assert StripedBuffer.bytes(bq.buffer) == 6
    refute Ingest.complete?(receipt)

    failed = Writer.flush(ch, fn _, _ -> {:error, :offline} end)
    assert {:error, :offline} = failed
    assert receipt == Ingest.settle(receipt, failed)
    assert StripedBuffer.bytes(ch.buffer) == 4

    receipt =
      receipt
      |> Ingest.settle(Writer.flush(bq, &save/2))
      |> Ingest.settle(Writer.flush(bq, &save/2))

    assert :empty = Writer.flush(bq, &save/2)
    assert Map.values(receipt.pending) == [ch.key, ch.key]
    receipt = receipt |> Ingest.settle(Writer.flush(ch, &save/2)) |> Ingest.retry()
    assert [] == receipt.waiting
    assert 1 == map_size(receipt.pending)
    refute Ingest.complete?(receipt)
    receipt = Ingest.settle(receipt, Writer.flush(ch, &save/2))
    assert Ingest.complete?(receipt)
    assert 0 == StripedBuffer.total_bytes(ch.buffer)

    for input <- ["aa", "-", "bb", "cc"], do: assert_received({:transform, ^input})
    refute_received {:transform, _}

    for %{key: key} <- [bq, ch] do
      assert_received {:write, ^key, ["AA", "BB"]}
      assert_received {:write, ^key, ["CC"]}
    end

    refute_received {:write, _, _}
  end

  @tag stripes: 1
  test "a collector combines compatible requests and tokens settle only their own receipts", %{
    bq: bq
  } do
    submit = fn body ->
      [body] |> Ingest.submit(&{:ok, &1}, fn _ -> [bq] end)
    end

    a = submit.("aa")
    b = submit.("bbb")
    c = submit.("cccc")
    assert {:ok, [_, _]} = outcome = Writer.flush(bq, &save/2)
    assert_received {:write, _, ["aa", "bbb"]}
    assert Ingest.complete?(Ingest.settle(a, outcome))
    assert Ingest.complete?(Ingest.settle(b, outcome))
    assert Ingest.settle(c, outcome) == c
    assert Ingest.complete?(Ingest.settle(c, Writer.flush(bq, &save/2)))
  end

  test "row and byte caps are enforced before insertion, even for oversized rows", %{
    bq: bq,
    ch: ch
  } do
    receipt =
      ["aaaaa", "bbbb"] |> Ingest.submit(&{:ok, &1}, fn _ -> [ch, bq] end)

    assert [{_, "aaaaa", :invalid_size}] = receipt.rejected
    assert {:ok, [_]} = Writer.flush(ch, &save/2)
    assert_received {:write, _, ["bbbb"]}
    assert {:ok, [_]} = Writer.flush(bq, &save/2)
    assert {:ok, [_]} = Writer.flush(bq, &save/2)
    assert :empty = Writer.flush(bq, &save/2)
    assert StripedBuffer.total_bytes(bq.buffer) == 0
  end

  test "ClickHouse groups by destination, event type and day while BigQuery groups by source", %{
    owner: owner
  } do
    bind = fn key ->
      Writer.bind(owner, key, queue_bytes: 500, batch_rows: 10, batch_bytes: 500)
    end

    rows = [{1, :log, 9}, {1, :log, 10}, {2, :log, 9}, {2, :trace, 9}]

    destinations = fn {source, type, day} ->
      [bind.({source, 3}), bind.({{:consolidated, 7}, type, day})]
    end

    receipt = rows |> Ingest.submit(&{:ok, &1}, destinations)
    keys = rows |> Enum.flat_map(destinations) |> Enum.uniq_by(& &1.key)
    assert 5 == length(keys)

    settled =
      Enum.reduce(keys, receipt, fn route, acc ->
        Ingest.settle(acc, Writer.flush(route, &save/2))
      end)

    assert Ingest.complete?(settled)
    assert_received {:write, {{:consolidated, 7}, :log, 9}, [{1, :log, 9}, {2, :log, 9}]}
    assert_received {:write, {1, 3}, [{1, :log, 9}, {1, :log, 10}]}
  end

  test "a malformed input and an unroutable event stay visible after every accepted copy settles",
       %{bq: bq} do
    transform = fn
      :bad -> {:error, :malformed}
      row -> {:ok, row}
    end

    route = fn
      "none" -> []
      "valid" -> [bq]
    end

    receipt = Ingest.submit([:bad, "none", "valid"], transform, route)
    receipt = Ingest.settle(receipt, Writer.flush(bq, &save/2))
    assert_received {:write, _, ["valid"]}
    assert map_size(receipt.pending) == 0
    assert {nil, :bad, :malformed} in receipt.rejected
    assert {nil, "none", :no_destination} in receipt.rejected
    refute Ingest.complete?(receipt)
  end
end
