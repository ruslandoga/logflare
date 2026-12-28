# All counters, collector locks, keys and ETS operations use the MVP implementation.
Code.require_file("../striped_buffer.ex", __DIR__)
alias StripedIngest.StripedBuffer, as: B

defmodule Overlap do
  def produce(w, routes, metrics) do
    for i <- 1..1_000 do
      dest = if rem(i, 10) == 0, do: 1 + rem(div(i, 10) + w, 31), else: 0

      batch =
        for j <- 1..4 do
          id = {w, i, j, dest}
          {id, 128, id}
        end

      push(elem(routes, dest), batch, metrics)
    end
  end

  defp push(route, batch, stats) do
    case B.put_batch(route, batch) do
      :ok ->
        :ok

      {:error, :full} ->
        :atomics.add(stats, 1, 1)
        Process.sleep(1)
        push(route, batch, stats)
    end
  end

  def collect(routes, flag, stats, seen) do
    # Once every writer has finished, require a complete empty pass before returning.
    done = :atomics.get(flag, 1) == 1

    next =
      Enum.reduce(routes, seen, fn {route, queue}, acc ->
        case B.flush(route, 64, 8192, fn rows ->
               true = length(rows) <= 64 and Enum.all?(rows, &(elem(&1, 3) == queue))

               case rem(:atomics.add_get(stats, 2, 1), 13) do
                 0 -> {:error, :transient}
                 _ -> :ok
               end
             end) do
          {:ok, ids} ->
            [ids | acc]

          {:error, :transient} ->
            :atomics.add(stats, 3, 1)
            acc

          {:error, :busy} ->
            :atomics.add(stats, 4, 1)
            acc

          :empty ->
            acc
        end
      end)

    cond do
      done and Enum.all?(routes, fn {r, _} -> B.bytes(r) == 0 end) -> next
      true -> collect(routes, flag, stats, next)
    end
  end

  def run(n) do
    {:ok, owner} = B.start_link(max_bytes: 65_536, stripes: n)
    routes = for q <- 0..31, do: B.bind(owner, {:destination, q}, 32_768)
    tuple = List.to_tuple(routes)
    flag = :atomics.new(1, [])
    stats = :atomics.new(4, [])
    # Two competing collectors per logical destination.
    readers =
      for group <- Enum.chunk_every(Enum.with_index(routes), 8),
          _ <- 1..2,
          do: Task.async(fn -> collect(group, flag, stats, []) end)

    writers = for w <- 1..8, do: Task.async(fn -> produce(w, tuple, stats) end)
    Task.await_many(writers, 60_000)
    :atomics.put(flag, 1, 1)
    ids = readers |> Task.await_many(60_000) |> List.flatten()
    expected = for w <- 1..8, i <- 1..1000, j <- 1..4, do: {w, i, j}
    ^expected = ids |> Enum.map(fn {w, i, j, _} -> {w, i, j} end) |> Enum.sort()
    0 = B.total_bytes(hd(routes))
    true = Enum.all?(Tuple.to_list(hd(routes).tables), &(:ets.info(&1, :size) == 0))
    true = :atomics.get(stats, 3) > 0
    GenServer.stop(owner)

    IO.inspect(
      {n, length(ids), :atomics.get(stats, 1), :atomics.get(stats, 3), :atomics.get(stats, 4)},
      label: "stripes, receipts, admission retries, failed callbacks, busy claims"
    )
  end
end

for n <- [1, System.schedulers_online()], do: Overlap.run(n)
