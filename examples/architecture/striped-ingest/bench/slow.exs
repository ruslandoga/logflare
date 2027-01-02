# Producer stamp through simulated store reply. Identical single-writer policy per destination.
System.put_env("BENCH_LIBRARY", "1")
Code.require_file("head_to_head.exs", __DIR__)

defmodule Slow do
  alias Logflare.Backends.IngestEventQueue, as: Q
  alias StripedIngest.StripedBuffer, as: B

  defp reply(events, {sid, 77}) do
    if sid == 1, do: Process.sleep(5)
    now = System.monotonic_time(:microsecond)

    for event <- events do
      ^sid = event.source_id
      {event.body["metadata"]["n"], now - event.body["metadata"]["submitted"]}
    end
  end

  defp flush({:head, pid}, key) do
    {:ok, ptrs, _} = Q.pop_pending_pointers(Tuple.insert_at(key, 2, pid), 500)

    if ptrs == [] do
      []
    else
      events = Enum.map(ptrs, &Q.lookup_event(&1.tid, &1.gen_event_id))
      timings = reply(events, key)
      Enum.each(ptrs, &Q.delete_id(&1.tid, &1.gen_event_id))
      timings
    end
  end

  defp flush({:guarded, routes}, key) do
    case B.flush(routes[key], 500, 6_000_000, fn events ->
           Process.put(:timings, reply(events, key))
           :ok
         end) do
      :empty -> []
      {:ok, _} -> Process.delete(:timings)
    end
  end

  defp collect(_ctx, _key, 0, acc), do: List.flatten(acc)

  defp collect(ctx, key, remaining, acc) when remaining > 0 do
    case flush(ctx, key) do
      [] ->
        Process.sleep(1)
        collect(ctx, key, remaining, acc)

      rows ->
        collect(ctx, key, remaining - length(rows), [rows | acc])
    end
  end

  defp pct(rows) do
    values = rows |> Enum.map(&elem(&1, 1)) |> Enum.sort()
    for p <- [50, 95, 99], do: Enum.at(values, ceil(p * length(values) / 100) - 1)
  end

  defp ready(f) do
    parent = self()

    Task.async(fn ->
      :erlang.garbage_collect()
      send(parent, :ready)

      receive do
        :go -> f.()
      end
    end)
  end

  def trial(v, batches) do
    keys = for i <- 1..9, do: {i, 77}
    {ctx, tabs, _, cleanup} = Compare.init(v, keys)

    readers =
      for key = {id, _} <- keys,
          do: ready(fn -> collect(ctx, key, if(id == 1, do: 8000, else: 1000), []) end)

    writers =
      for batches <- batches do
        ready(fn ->
          Enum.each(batches, fn {k, events} ->
            t = System.monotonic_time(:microsecond)
            stamped = Enum.map(events, &put_in(&1.body["metadata"]["submitted"], t))
            Compare.write(ctx, {k, stamped})
          end)
        end)
      end

    for _ <- readers ++ writers,
        do:
          (receive do
             :ready -> :ok
           end)

    for task <- readers ++ writers, do: send(task.pid, :go)
    Task.await_many(writers, 15_000)
    [slow | fast] = Task.await_many(readers, 15_000)
    fast = List.flatten(fast)
    true = Enum.sort(Enum.map(slow ++ fast, &elem(&1, 0))) == Enum.to_list(1..16000)
    true = Enum.all?(tabs, &(:ets.info(&1, :size) == 0))
    cleanup.()
    pct(fast) ++ pct(slow)
  end

  def run do
    now = DateTime.utc_now()

    batches =
      for w <- 0..7 do
        for i <- 0..99 do
          sid = if rem(i, 2) == 0, do: 1, else: 2 + rem(div(i, 2) + w, 8)
          {{sid, 77}, for(j <- 1..20, do: Compare.event(sid, (w * 100 + i) * 20 + j, now))}
        end
      end

    for v <- [:head, :guarded], do: trial(v, batches)

    all =
      for i <- 1..9, v <- if(rem(i, 2) == 1, do: [:head, :guarded], else: [:guarded, :head]) do
        {v, trial(v, batches)} |> IO.inspect(charlists: :as_lists)
      end

    for v <- [:head, :guarded] do
      samples = for {^v, x} <- all, do: x
      medians = Enum.zip_with(samples, fn list -> Enum.at(Enum.sort(list), 4) end)
      IO.inspect({v, medians}, label: "median trial p50/95/99, fast then delayed queue (us)")
    end

    IO.puts("All 16,000 IDs matched and each table drained in every trial.")
  end
end

Slow.run()
