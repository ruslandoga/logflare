defmodule CacheLab.Floors do
  @moduledoc """
  A fixed set of minimum replay positions mapped by dependency key.
  One slot gives the simple table-wide policy.
  """
  def new(count, base), do: :array.new(count, default: base, fixed: true)
  defp index(floors, key), do: :erlang.phash2(key, :array.size(floors))
  def required(floors, key), do: :array.get(index(floors, key), floors)
  def advance(floors, :all, finish), do: new(:array.size(floors), finish)

  def advance(floors, keys, finish) do
    Enum.reduce(keys, floors, fn key, acc -> :array.set(index(acc, key), finish, acc) end)
  end
end

defmodule CacheLab.Cache do
  @moduledoc """
  One ordered pgoutput stream and one protected ETS table for a cache domain.
  Only misses and changes go through the owner. SQL runs in the caller.
  """
  use GenServer

  alias CacheLab.Floors

  def start_link(observer, slots \\ 1) when slots > 0,
    do: GenServer.start_link(__MODULE__, {observer, slots})

  def table(cache), do: GenServer.call(cache, :table)
  def reserve(cache, key), do: GenServer.call(cache, {:reserve, key})
  def publish(cache, ticket, result), do: GenServer.call(cache, {:publish, ticket, result})
  def sweep(cache), do: GenServer.call(cache, :sweep)

  def read(table, key) do
    with [{:stream, _, _, _} = stream] <- :ets.lookup(table, :stream),
         [{_, :ready, touched, value}] <- :ets.lookup(table, {:entry, key}),
         [^stream] <- :ets.lookup(table, :stream) do
      :atomics.put(touched, 1, 1)
      {:hit, value}
    else
      _ -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @impl true
  def init({observer, slots}) do
    table = :ets.new(__MODULE__, [:set, :protected, read_concurrency: true])

    {:ok,
     %{
       observer: observer,
       table: table,
       monitor: nil,
       epoch: nil,
       last: nil,
       floors: nil,
       slots: slots
     }}
  end

  @impl true
  def handle_call(:table, _, state), do: {:reply, state.table, state}

  def handle_call({:connected, pid, epoch, slot, floor}, {pid, _}, state) do
    if state.monitor, do: Process.demonitor(state.monitor, [:flush])
    :ets.delete_all_objects(state.table)
    :ets.insert(state.table, {:stream, epoch, floor, make_ref()})
    send(state.observer, {:ready, epoch, slot, floor})

    {:reply, :ok,
     %{
       state
       | monitor: Process.monitor(pid),
         epoch: epoch,
         last: floor,
         floors: Floors.new(state.slots, floor)
     }}
  end

  def handle_call({:disconnected, epoch}, _, %{epoch: epoch} = state),
    do: {:reply, :ok, reset(state)}

  def handle_call({:disconnected, _}, _, state), do: {:reply, :ok, state}

  def handle_call({:commit, epoch, xid, start, finish, keys}, _, %{epoch: epoch} = state)
      when finish > state.last and start <= finish and is_reference(epoch) do
    # Keep hits out while one transaction changes multiple keys.
    :ets.delete(state.table, :stream)

    case keys do
      :all -> :ets.delete_all_objects(state.table)
      keys -> Enum.each(keys, &:ets.delete(state.table, {:entry, &1}))
    end

    :ets.insert(state.table, {:stream, epoch, finish, make_ref()})
    send(state.observer, {:applied, xid, start, finish, keys})
    {:reply, :ok, %{state | last: finish, floors: Floors.advance(state.floors, keys, finish)}}
  end

  # The example requires an ordered feed. Do not silently discard an older
  # notification that might represent an unapplied change to another key.
  def handle_call({:commit, _, _, _, _, _}, _, state),
    do: {:reply, :reset_required, reset(state)}

  def handle_call({:marker, epoch, id, finish}, _, %{epoch: epoch, last: finish} = state) do
    send(state.observer, {:marker, id, finish})
    {:reply, :ok, state}
  end

  def handle_call({:reserve, _}, _, %{epoch: nil} = state), do: {:reply, :offline, state}

  def handle_call({:reserve, key}, _, state) do
    ticket = %{
      key: key,
      epoch: state.epoch,
      floor: Floors.required(state.floors, key),
      ref: make_ref()
    }

    if :ets.insert_new(state.table, {{:entry, key}, :loading, ticket}) do
      {:reply, {:ok, ticket}, state}
    else
      {:reply, :retry, state}
    end
  end

  def handle_call({:publish, ticket, result}, _, state) do
    k = {:entry, ticket.key}

    outcome =
      case :ets.lookup(state.table, k) do
        [{_, :loading, ^ticket}] ->
          case result do
            {:replayed, epoch, position, value}
            when epoch == state.epoch and is_integer(position) and position >= ticket.floor ->
              touched = :atomics.new(1, [])
              :atomics.put(touched, 1, 1)
              :ets.insert(state.table, {k, :ready, touched, value})
              {:ok, value}

            _ ->
              :ets.delete(state.table, k)
              :unproven
          end

        _ ->
          :retry
      end

    {:reply, outcome, state}
  end

  # Two passes without a request release an installed entry. A sweep can
  # cancel an abandoned miss. A late loader must still present its own ref.
  def handle_call(:sweep, _, state) do
    :ets.foldl(
      fn
        {k, :ready, touched, _}, _ ->
          if :atomics.exchange(touched, 1, 0) == 0, do: :ets.delete(state.table, k)

        {k, :loading, _}, _ ->
          :ets.delete(state.table, k)

        _, _ ->
          :ok
      end,
      :ok,
      state.table
    )

    {:reply, :ok, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:noreply, reset(state)}

  defp reset(state) do
    if state.monitor, do: Process.demonitor(state.monitor, [:flush])
    :ets.delete_all_objects(state.table)
    send(state.observer, {:offline, state.epoch})
    %{state | epoch: nil, last: nil, floors: nil, monitor: nil}
  end
end
