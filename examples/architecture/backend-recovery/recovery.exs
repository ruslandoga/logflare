defmodule BackendRecovery do
  defstruct [:through, retries: MapSet.new()]

  def refresh(id, io) do
    io.lock.(id, fn ->
      case io.read.(id) do
        {:ok, nil} -> :ok
        {:ok, current} -> io.apply.(id, current)
        {:error, _} = error -> error
      end
    end)
  end

  def sweep(state, upper, lookback, page_size, io) when page_size > 0 do
    lower = state.through - lookback
    pending = retry(state.retries, state.retries, io)
    scan({lower, 0}, upper, page_size, %{state | retries: pending}, io)
  end

  defp scan(cursor, upper, limit, state, io) do
    case io.page.(cursor, upper, limit) do
      {:ok, []} ->
        {:ok, %{state | through: upper}}

      {:ok, rows} ->
        next = List.last(rows)

        if next > cursor and elem(next, 0) <= upper do
          ids = Enum.map(rows, &elem(&1, 1))
          pending = retry(ids, state.retries, io)
          scan(next, upper, limit, %{state | retries: pending}, io)
        else
          {:error, :invalid_page, state}
        end

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp retry(ids, remaining, io) do
    Enum.reduce(ids, remaining, fn id, acc ->
      case refresh(id, io) do
        :ok -> MapSet.delete(acc, id)
        {:error, _} -> MapSet.put(acc, id)
      end
    end)
  end

  def check_workers(workers, io) do
    for {id, pid} <- workers do
      io.lock.(id, fn ->
        case io.read.(id) do
          {:ok, nil} -> io.stop_if_current.(id, pid)
          {:ok, _} -> :keep
          {:error, _} -> :unavailable
        end
      end)
    end
  end
end
