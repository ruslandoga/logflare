# No application boot, external services, Broadway, spool, retries, transforms or timers.
Code.compiler_options(no_warn_undefined: :all)
Code.require_file("lib/logflare/utils/guards.ex")
Code.require_file("lib/logflare/ecto/ecto_uuid_atom_t.ex")
Code.require_file("lib/logflare/backends/spool/spool_ack.ex")
Code.require_file("lib/logflare/backends/ingest_event_queue/log_event_pointer.ex")

# Compile the exact LogEvent schema and only those LogEvent and Utils functions on this path.
# Avoid unrelated source, database, and HTTP dependencies.
compile_subset = fn file, select ->
  {:defmodule, meta, [name, [do: {:__block__, block, forms}]]} =
    file |> File.read!() |> Code.string_to_quoted!()

  Code.compile_quoted(
    {:defmodule, meta, [name, [do: {:__block__, block, Enum.filter(forms, select)}]]},
    file
  )
end

compile_subset.("lib/logflare/logs/log_event.ex", fn
  {:use, _, _} -> true
  {:import, _, [{:__aliases__, _, [:Logflare, :Utils, :Guards]} | _]} -> true
  {:alias, _, [{:__MODULE__, _, _} | _]} -> true
  {:@, _, [{:primary_key, _, _}]} -> true
  {:typed_embedded_schema, _, _} -> true
  {:def, _, [{:when, _, [{:batch_byte_size, _, _} | _]} | _]} -> true
  {:def, _, [{:batch_byte_size, _, _} | _]} -> true
  _ -> false
end)

compile_subset.("lib/logflare/utils.ex", fn
  {fn_type, _, [{name, _, _} | _]}
  when fn_type in [:def, :defp] and name in [:chunked_round_robin, :next_chunk_rr] ->
    true

  _ ->
    false
end)

Code.require_file("lib/logflare/backends/ingest_event_queue.ex")
Code.require_file("../striped_buffer.ex", __DIR__)

defmodule Compare do
  alias StripedIngest.StripedBuffer, as: Buffer
  alias Logflare.Backends.IngestEventQueue, as: Q

  @meta [
    :ingest_event_queue_mapping,
    :ingest_event_queue_generations,
    :ingest_event_queue_current_generation,
    :ingest_event_queue_recent_events,
    :ingest_event_queue_last_active
  ]
  @limit 500

  defp key(:even, sid), do: {sid, 77}
  defp key(:hot, _sid), do: {:consolidated, 77}

  def event(sid, i, now) do
    id = Ecto.UUID.generate()
    message = <<i::64, :binary.copy("m", 248)::binary>>

    body = %{
      "id" => id,
      "timestamp" => DateTime.to_unix(now, :microsecond),
      "event_message" => message,
      "metadata" => %{"n" => i}
    }

    struct!(Logflare.LogEvent,
      id: id,
      source_id: sid,
      valid: true,
      ingested_at: now,
      body: body,
      day_bucket: div(DateTime.to_unix(now), 86_400),
      batch_bytes: :erlang.external_size(body),
      accounted_bytes: 320,
      spool_handle: nil
    )
  end

  def init(:head, keys) do
    {:ok, server} = Q.start_link([])

    data =
      Enum.flat_map(keys, fn key ->
        {:ok, startup} = Q.upsert_tid(Tuple.insert_at(key, 2, nil))
        {:ok, active} = Q.upsert_tid(Tuple.insert_at(key, 2, self()))
        [startup, active, Q.current_generation_tid(key)]
      end)

    {{:head, self()}, data, @meta,
     fn ->
       GenServer.stop(server)
       for t <- data, :ets.info(t) != :undefined, do: :ets.delete(t)
     end}
  end

  def init(variant, keys) when variant in [:guarded, :one] do
    {:ok, owner} =
      Buffer.start_link(
        max_bytes: 1_000_000_000,
        stripes: if(variant == :one, do: 1, else: System.schedulers_online())
      )

    routes = Map.new(keys, fn key -> {key, Buffer.bind(owner, key, 1_000_000_000)} end)
    first = routes[hd(keys)]

    {{:guarded, routes}, Tuple.to_list(first.tables), [],
     fn ->
       0 = Buffer.total_bytes(first)
       GenServer.stop(owner)
     end}
  end

  def write({:guarded, routes}, {key, events}) do
    :ok = Buffer.put_batch(routes[key], Enum.map(events, &{&1, &1.batch_bytes, nil}))
  end

  def write({:head, _}, {key, events}), do: :ok = Q.add_to_table(key, events)

  defp observe(event, key, ids) do
    true = key == {event.source_id, 77} or key == {:consolidated, 77}
    [event.body["metadata"]["n"] | ids]
  end

  defp drain({:guarded, routes} = ctx, key, ids) do
    # One writer callback here verifies the same IDs as both other variants.
    result =
      Buffer.flush(routes[key], @limit, 6_000_000, fn events ->
        Process.put(:ids, Enum.reduce(events, ids, &observe(&1, key, &2)))
        :ok
      end)

    case result do
      :empty -> ids
      {:ok, _} -> drain(ctx, key, Process.delete(:ids))
    end
  end

  defp drain({:head, owner} = ctx, key, ids) do
    {:ok, pointers, _} = Q.pop_pending_pointers(Tuple.insert_at(key, 2, owner), @limit)

    case pointers do
      [] ->
        ids

      pointers ->
        ids =
          Enum.reduce(pointers, ids, fn ptr, acc ->
            event = Q.lookup_event(ptr.tid, ptr.gen_event_id)
            acc = observe(event, key, acc)
            :ok = Q.delete_id(ptr.tid, ptr.gen_event_id)
            acc
          end)

        drain(ctx, key, ids)
    end
  end

  # No worker startup, sending the input, or copying the result lists in the timed region.
  defp timed(jobs, work) do
    parent = self()

    tasks =
      Enum.map(jobs, fn job ->
        Task.async(fn ->
          :erlang.garbage_collect()
          send(parent, :ready)

          receive do
            :go -> :ok
          end

          output = work.(job)
          send(parent, :done)

          receive do
            :result -> output
          end
        end)
      end)

    for _ <- tasks,
        do:
          (receive do
             :ready -> :ok
           end)

    :erlang.garbage_collect()
    start = System.monotonic_time(:microsecond)
    for task <- tasks, do: send(task.pid, :go)

    for _ <- tasks,
        do:
          (receive do
             :done -> :ok
           end)

    elapsed = System.monotonic_time(:microsecond) - start
    for task <- tasks, do: send(task.pid, :result)
    {elapsed, Task.await_many(tasks, 30_000)}
  end

  defp bytes(tables),
    do: Enum.sum(for t <- tables, do: :ets.info(t, :memory)) * :erlang.system_info(:wordsize)

  def trial(variant, keys, batches, groups, expected) do
    {ctx, data, meta, cleanup} = init(variant, keys)
    empty = bytes(data ++ meta)
    {write, _} = timed(batches, fn work -> Enum.each(work, &write(ctx, &1)) end)
    full = bytes(data ++ meta)
    count = Enum.sum(for t <- data, do: :ets.info(t, :size))

    expected_rows =
      if variant == :head, do: 2 * length(expected), else: Enum.sum(Enum.map(batches, &length/1))

    ^expected_rows = count
    {read, ids} = timed(groups, fn group -> Enum.reduce(group, [], &drain(ctx, &1, &2)) end)
    ^expected = ids |> List.flatten() |> Enum.sort()
    true = Enum.all?(data, &(:ets.info(&1, :size) == 0))
    cleanup.()
    [write, read, write + read, length(data ++ meta), empty, full]
  end

  def run(workers, sources, size, repetitions) do
    now = DateTime.utc_now()

    input =
      for w <- 0..(workers - 1) do
        for s <- 0..(sources - 1) do
          sid = rem(w * 31 + s, sources) + 1
          events = for i <- 1..size, do: event(sid, (w * sources + s) * size + i, now)
          {sid, events}
        end
      end

    expected = Enum.to_list(1..(workers * sources * size))

    IO.inspect(
      {System.otp_release(), System.version(), System.schedulers_online(), workers, sources, size,
       length(expected), repetitions},
      label: "OTP, Elixir, schedulers, writers, sources, batch size, events, trials"
    )

    batch = System.get_env("BATCH", Integer.to_string(size)) |> String.to_integer()
    IO.inspect(batch, label: "actual events per append")

    for workload <- [:even, :hot] do
      keys = Enum.uniq(for sid <- 1..sources, do: key(workload, sid))
      groups = Enum.chunk_every(keys, ceil(length(keys) / workers))

      batches =
        for chunks <- input,
            do:
              for(
                {sid, events} <- chunks,
                slice <- Enum.chunk_every(events, batch),
                do: {key(workload, sid), slice}
              )

      variants = [:head, :one, :guarded]

      for v <- variants, do: trial(v, keys, batches, groups, expected)

      results =
        for i <- 1..repetitions,
            v <-
              Enum.drop(variants, rem(i - 1, length(variants))) ++
                Enum.take(variants, rem(i - 1, length(variants))) do
          sample = trial(v, keys, batches, groups, expected)
          IO.inspect({workload, i, v, sample}, charlists: :as_lists)
          {v, sample}
        end

      for v <- variants do
        samples = for {^v, sample} <- results, do: sample

        medians =
          Enum.zip_with(samples, fn vals -> Enum.at(Enum.sort(vals), div(repetitions, 2)) end)

        totals = Enum.map(samples, &Enum.at(&1, 2))

        IO.inspect({workload, v, medians, Enum.min_max(totals)},
          label: "median [write, drain, total us, tables, idle bytes, full bytes], total range us"
        )
      end
    end

    IO.puts("All sequence IDs matched exactly once and every data table drained.")
  end
end

unless System.get_env("BENCH_LIBRARY") do
  if System.get_env("SMOKE"), do: Compare.run(2, 8, 2, 1), else: Compare.run(8, 256, 20, 9)
end
