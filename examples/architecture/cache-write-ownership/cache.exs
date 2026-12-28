defmodule CacheExample.Peer do
  @moduledoc """
  All writers use a fresh identity per write, even for the same value and TTL.
  Transfer callbacks keep only their own installed rows for an abort.
  """
  def local(table, key, value, expires) do
    true = :ets.insert(table, {key, make_ref(), value, expires})
    :ok
  end

  def import_rows(table, candidates, now, stale?) do
    for {key, value, ttl} <- candidates,
        value not in [nil, []],
        is_integer(ttl) and ttl > 0,
        not stale?.(key, value),
        row = {key, make_ref(), value, now + ttl},
        :ets.insert_new(table, row),
        validate(table, row, stale?),
        do: row
  end

  defp validate(table, {key, _, value, _} = row, stale?) do
    if stale?.(key, value) do
      abort(table, [row])
      false
    else
      true
    end
  end

  def abort(table, installed), do: Enum.each(installed, &:ets.delete_object(table, &1))
end

defmodule CacheExample.SharedOwner do
  @moduledoc """
  The owner serializes the current generation and data. Peers do not cache
  generation tokens for reads. A failed cleanup leaves an unreachable old value.
  """
  def open, do: Agent.start_link(fn -> %{} end)

  def begin_fill(owner, key) do
    Agent.get_and_update(owner, fn state ->
      {epoch, _} = row = Map.get(state, key, {make_ref(), nil})
      {epoch, Map.put(state, key, row)}
    end)
  end

  def finish_fill(owner, key, epoch, value, expires) do
    Agent.get_and_update(owner, fn state ->
      case state[key] do
        {^epoch, _} ->
          next = make_ref()
          {:ok, Map.put(state, key, {next, {next, value, expires}})}

        _ ->
          {:stale, state}
      end
    end)
  end

  def invalidate(owner, key, cleanup) do
    Agent.update(owner, fn state ->
      {_, old} = Map.get(state, key, {nil, nil})
      Map.put(state, key, {make_ref(), if(cleanup == :failed, do: old)})
    end)
  end

  def read(owner, key, now) do
    Agent.get(owner, fn state ->
      case state[key] do
        {epoch, {epoch, value, deadline}} when deadline > now -> {:ok, value}
        _ -> :database
      end
    end)
  catch
    :exit, _ -> :database
  end
end

defmodule CacheExample.Refresh do
  @moduledoc """
  Renew only the exact row originally selected, including its write identity.
  A missing replica row may be stale and therefore cannot prove deletion.
  """
  def renew(table, {key, ref, value, _} = selected, {:ok, value}, deadline) do
    :ets.select_replace(table, [
      {{key, :_, :_, :_}, [{:"=:=", :"$_", {:const, selected}}],
       [{:const, {key, ref, value, deadline}}]}
    ])
  end

  def renew(_, _, _, _), do: 0
end
