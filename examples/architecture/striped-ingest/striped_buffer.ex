defmodule StripedIngest.StripedBuffer do
  @moduledoc """
  Local MVP. The owner outlives collectors. A row holds one immutable input batch
  for one queue and one adapter grouping key. A collector may gather many chunks.
  Only a completed write deletes rows. ETS cannot survive the owner exiting.
  """
  use GenServer
  defstruct [:owner, :tables, :key, :limit, :queued, :cap, :used]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # Call once per destination and reuse the returned handle across producers.
  def bind(owner, key, max_bytes) when is_integer(max_bytes) and max_bytes > 0,
    do: GenServer.call(owner, {:bind, key, max_bytes})

  def bytes(route), do: :atomics.get(route.queued, 1)
  def total_bytes(route), do: :atomics.get(route.used, 1)

  def put(route, payload, receipt \\ nil) when is_binary(payload) and byte_size(payload) > 0 do
    put_batch(route, [{payload, byte_size(payload), receipt}])
  end

  # Only trusted adapters can supply precomputed sizes, including LogEvent.batch_bytes.
  # Make one reservation and one ETS call for the input batch.
  def put_batch(route, entries) when is_list(entries) and entries != [] do
    n =
      Enum.reduce(entries, 0, fn {_, size, _}, a when is_integer(size) and size > 0 ->
        a + size
      end)

    with :ok <- reserve(route.queued, route.limit, n) do
      case reserve(route.used, route.cap, n) do
        :ok ->
          i = rem(:erlang.system_info(:scheduler_id) - 1, tuple_size(route.tables))
          batch = :erlang.unique_integer([:monotonic, :positive])

          row = {{route.key, batch}, n, length(entries), entries}

          try do
            true = :ets.insert_new(elem(route.tables, i), row)
            :ok
          rescue
            ArgumentError ->
              free(route, n)
              {:error, :closed}
          end

        error ->
          :atomics.sub(route.queued, 1, n)
          error
      end
    end
  end

  # The callback runs in the collector, never in the table owner. A retryable
  # failure leaves its rows readable. Repeated delivery after an ambiguous write
  # is possible. Entries must fit the configured adapter batch limits.
  def flush(route, max_rows, max_bytes, write)
      when is_integer(max_rows) and max_rows > 0 and is_integer(max_bytes) and max_bytes > 0 do
    with {:ok, token, first} <- GenServer.call(route.owner, {:claim, route.key}, :infinity) do
      try do
        case collect(route, first, max_rows, max_bytes) do
          [] ->
            :empty

          :oversized ->
            {:error, :chunk_too_large}

          rows ->
            entries = Enum.flat_map(rows, &elem(&1, 2))

            with :ok <- write.(Enum.map(entries, &elem(&1, 0))) do
              ids = Enum.map(rows, fn {tid, {key, n}, _} -> {tid, key, n} end)
              :ok = GenServer.call(route.owner, {:finish, token, route.key, ids}, :infinity)
              {:ok, Enum.map(entries, &elem(&1, 2))}
            end
        end
      after
        GenServer.call(route.owner, {:release, token, route.key}, :infinity)
      end
    end
  end

  defp collect(route, first, max_rows, max_bytes) do
    size = tuple_size(route.tables)
    # Read only keys and lengths until each row fits the remaining byte budget.
    ms = [{{{route.key, :"$1"}, :"$2", :"$3", :_}, [], [{{:"$1", :"$2", :"$3"}}]}]

    Enum.reduce_while(0..(size - 1), {[], max_rows, max_bytes}, fn i, acc ->
      tid = elem(route.tables, rem(first + i, size))

      case :ets.select(tid, ms, elem(acc, 1)) do
        :"$end_of_table" -> {:cont, acc}
        {entries, _} -> take_entries(entries, route.key, tid, acc)
      end
    end)
    |> case do
      :oversized -> :oversized
      {rows, _, _} -> Enum.reverse(rows)
    end
  end

  defp take_entries([], _, _, acc), do: {:cont, acc}

  defp take_entries([{_, n, len} | _], _, _, {rows, count, left} = acc)
       when n > left or len > count do
    if rows == [], do: {:halt, :oversized}, else: {:halt, acc}
  end

  defp take_entries([{id, n, len} | rest], destination, tid, {rows, count, left}) do
    key = {destination, id}
    [{^key, ^n, ^len, entries}] = :ets.lookup(tid, key)
    next = {[{tid, {key, n}, entries} | rows], count - len, left - n}

    if count == len or left == n,
      do: {:halt, next},
      else: take_entries(rest, destination, tid, next)
  end

  defp reserve(counter, cap, n) do
    used = :atomics.get(counter, 1)

    cond do
      used + n > cap -> {:error, :full}
      :atomics.compare_exchange(counter, 1, used, used + n) == :ok -> :ok
      true -> reserve(counter, cap, n)
    end
  end

  defp free(route, n) do
    :atomics.sub(route.used, 1, n)
    :atomics.sub(route.queued, 1, n)
  end

  @impl true
  def init(opts) do
    count = Keyword.get(opts, :stripes, System.schedulers_online())
    cap = Keyword.fetch!(opts, :max_bytes)
    true = is_integer(count) and count > 0 and is_integer(cap) and cap > 0

    tabs =
      for _ <- 1..count,
          do:
            :ets.new(:stripe, [
              :ordered_set,
              :public,
              write_concurrency: :auto,
              read_concurrency: true
            ])

    {:ok,
     %{
       tabs: List.to_tuple(tabs),
       used: :atomics.new(1, []),
       cap: cap,
       routes: %{},
       busy: %{},
       cursor: %{}
     }}
  end

  @impl true
  def handle_call({:bind, dst, limit}, _, state) do
    key = :erlang.term_to_binary(dst)

    case state.routes[key] do
      nil ->
        route = %__MODULE__{
          owner: self(),
          tables: state.tabs,
          key: key,
          limit: limit,
          queued: :atomics.new(1, []),
          cap: state.cap,
          used: state.used
        }

        {:reply, route, put_in(state.routes[key], route)}

      %{limit: ^limit} = route ->
        {:reply, route, state}

      _ ->
        {:reply, {:error, :conflicting_limit}, state}
    end
  end

  def handle_call({:claim, key}, {pid, _}, state) do
    if Map.has_key?(state.busy, key) do
      {:reply, {:error, :busy}, state}
    else
      first = Map.get(state.cursor, key, 0)
      ref = Process.monitor(pid)
      state = put_in(state.busy[key], {pid, ref})
      state = put_in(state.cursor[key], rem(first + 1, tuple_size(state.tabs)))
      {:reply, {:ok, ref, first}, state}
    end
  end

  def handle_call({:finish, ref, key, rows}, {pid, _}, state) do
    {^pid, ^ref} = Map.fetch!(state.busy, key)

    bytes =
      Enum.reduce(rows, 0, fn {tid, {^key, _} = row, n}, acc ->
        :ets.delete(tid, row)
        acc + n
      end)

    free(state.routes[key], bytes)
    {:reply, :ok, state}
  end

  def handle_call({:release, ref, key}, {pid, _}, state) do
    {^pid, ^ref} = Map.fetch!(state.busy, key)
    Process.demonitor(ref, [:flush])
    {:reply, :ok, %{state | busy: Map.delete(state.busy, key)}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, state) do
    busy = Map.reject(state.busy, fn {_, owner} -> owner == {pid, ref} end)
    {:noreply, %{state | busy: busy}}
  end
end
