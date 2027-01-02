defmodule DeliveryExample.Claims do
  @moduledoc """
  Serializes observations of pending and claimed work in the legacy queue.
  This prototype assumes new ingress is already stopped during drain.
  Backend I/O runs in the calling worker.
  """
  use GenServer
  alias Logflare.Backends.IngestEventQueue, as: Queue
  alias Logflare.Backends.Spool.SpoolAck

  def start_link(_), do: GenServer.start_link(__MODULE__, %{})
  def init(claims), do: {:ok, claims}
  def claim(server, key, n), do: GenServer.call(server, {:claim, key, n})
  def finish(server, token, outcome), do: GenServer.call(server, {:finish, token, outcome})
  def pending(server), do: GenServer.call(server, :pending)

  def drain(server, timeout),
    do: await_empty(server, System.monotonic_time(:millisecond) + timeout)

  defp await_empty(server, deadline) do
    cond do
      pending(server) == 0 ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      true ->
        Process.sleep(2)
        await_empty(server, deadline)
    end
  end

  def handle_call({:claim, key, n}, {worker, _}, claims) do
    case Queue.pop_pending_pointers(key, n) do
      {:ok, [], _} ->
        {:reply, :empty, claims}

      {:ok, pointers, _} ->
        token = Process.monitor(worker)
        {:reply, {:ok, token, pointers}, Map.put(claims, token, pointers)}

      error ->
        {:reply, error, claims}
    end
  end

  def handle_call(:pending, _, claims) do
    count = Queue.total_size() + Enum.sum_by(claims, fn {_, rows} -> length(rows) end)
    {:reply, count, claims}
  end

  def handle_call({:finish, token, outcome}, _, claims)
      when outcome in [:ok, :drop, :redeliver] do
    case Map.pop(claims, token) do
      {nil, _} ->
        {:reply, :stale, claims}

      {pointers, remaining} ->
        Process.demonitor(token, [:flush])
        settle(pointers, outcome)
        {:reply, :ok, remaining}
    end
  end

  def handle_info({:DOWN, token, :process, _, _}, claims) do
    {rows, remaining} = Map.pop(claims, token, [])
    # Republish pending direct work before allowing the next drain check.
    for row <- rows do
      if row.spool_handle do
        settle([row], :redeliver)
      else
        case Queue.insert_new_pointer(row) do
          :ok -> :ok
          {:error, _} -> Queue.delete_id(row.tid, row.gen_event_id)
        end
      end
    end

    {:noreply, remaining}
  end

  defp settle(pointers, :redeliver) do
    for pointer <- pointers do
      SpoolAck.abandon(pointer.spool_handle)
      Queue.delete_id(pointer.tid, pointer.gen_event_id)
    end
  end

  defp settle(pointers, _) do
    for pointer <- pointers do
      Queue.delete_id(pointer.tid, pointer.gen_event_id)
      SpoolAck.ack(pointer.spool_handle, 1)
    end

    :ok
  end
end

defmodule DeliveryExample.Http do
  @moduledoc "HTTP and webhook transport callbacks return the original Tesla result."
  alias DeliveryExample.Claims
  alias Logflare.Backends.IngestEventQueue, as: Queue

  def deliver(server, queue, adapter, request, attempts \\ 3)
      when adapter in [:http, :webhook] and attempts > 0 do
    with {:ok, token, rows} <- Claims.claim(server, queue, 250) do
      events = Enum.map(rows, &Queue.lookup_event(&1.tid, &1.gen_event_id))

      outcome =
        if nil in events, do: :redeliver, else: send_batch(adapter, request, events, attempts)

      :ok = Claims.finish(server, token, outcome)
      outcome
    end
  end

  defp send_batch(adapter, request, events, remaining) do
    case request.(adapter, events) do
      {:ok, %{status: code}} when code in 200..299 ->
        :ok

      {:ok, %{status: code}} when code in 400..499 and code not in [408, 425, 429] ->
        :drop

      _ when remaining > 1 ->
        Process.sleep(5)
        send_batch(adapter, request, events, remaining - 1)

      _ ->
        :redeliver
    end
  end
end
