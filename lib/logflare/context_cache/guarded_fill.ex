defmodule Logflare.ContextCache.GuardedFill do
  @moduledoc """
  Serializes invalidation with publication, keeping database work outside Cachex transactions.
  Concurrent reads share the current version for a key. Removing or evicting it cancels publication.
  """

  def reserve(cache, keys) do
    pending = Enum.map(keys, &{:pending, &1})

    {:ok, versions} =
      Cachex.transaction(cache, pending, fn worker ->
        Map.new(pending, fn key ->
          version = Cachex.get!(worker, key) || make_ref()
          Cachex.put!(worker, key, version, expire: to_timeout(minute: 5))
          {key, version}
        end)
      end)

    versions
  end

  def invalidate(cache, keys) do
    Cachex.transaction(cache, keys ++ Enum.map(keys, &{:pending, &1}), fn worker ->
      Enum.reduce(keys, 0, fn key, count ->
        Cachex.del!(worker, {:pending, key})
        if Cachex.take!(worker, key) == nil, do: count, else: count + 1
      end)
    end)
  end

  def publish(cache, entries, ticket, options) do
    {refresh?, options} = Keyword.pop(options, :refresh, false)
    keys = Enum.map(entries, &elem(&1, 0))

    Cachex.transaction(cache, keys ++ Enum.map(keys, &{:pending, &1}), fn worker ->
      ready =
        Enum.filter(entries, fn {key, _value} ->
          if Cachex.get!(worker, {:pending, key}) == Map.fetch!(ticket, {:pending, key}) do
            Cachex.del!(worker, {:pending, key})
            refresh? or Cachex.get!(worker, key) == nil
          else
            false
          end
        end)

      if ready != [], do: true = Cachex.put_many!(worker, ready, options)
      :ok
    end)
  end
end
