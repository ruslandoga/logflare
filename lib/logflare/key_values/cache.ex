defmodule Logflare.KeyValues.Cache do
  @moduledoc false

  use Logflare.ContextCache

  alias Logflare.Cache.CachexOps
  alias Logflare.ContextCache
  alias Logflare.KeyValues
  alias Logflare.ContextCache.GuardedFill
  alias Logflare.KeyValues.KeyFilter
  alias Logflare.Repo

  @usage_touch_window :timer.minutes(20)
  @usage_touch_chunk 1_000
  @lookup_ttl to_timeout(day: 1)
  @lookup_ttl_jitter to_timeout(hour: 12)
  @prefetch_chunk 1_000

  def child_spec(_) do
    CachexOps.child_spec(__MODULE__,
      limit: 10_000_000,
      ttl: @lookup_ttl,
      purge_interval: to_timeout(hour: 1),
      compressed: true,
      transactions: true,
      warmer: {KeyValues.CacheWarmer, interval: :timer.hours(1)}
    )
  end

  @doc """
  A time-to-live for a cached lookup: one day plus a random part of up to 12 hours, so lookups
  cached together do not expire together.
  """
  @spec lookup_ttl() :: pos_integer()
  def lookup_ttl, do: @lookup_ttl + :rand.uniform(@lookup_ttl_jitter)

  @spec count(integer()) :: non_neg_integer()
  def count(user_id) do
    cache_key = {:count, user_id}

    Cachex.fetch(__MODULE__, cache_key, fn _key ->
      {:commit, {:cached, Repo.apply_with_replica(KeyValues, :count_key_values, [user_id])}}
    end)
    |> case do
      {:commit, {:cached, v}} -> v
      {:ok, {:cached, v}} -> v
    end
  end

  @doc """
  Returns the value for a key, or `nil` when it has none.

  Only keys the `KeyFilter` reports may exist reach the database on a miss; other misses return
  `nil` without a query or a cache entry.
  """
  @spec lookup(integer(), String.t()) :: map() | nil
  def lookup(user_id, key) do
    lookup(user_id, key, nil)
  end

  @spec lookup(integer(), String.t(), String.t() | nil) :: term() | nil
  def lookup(user_id, key, accessor_path) do
    case lookup_cached(user_id, key, accessor_path) do
      {:ok, value} ->
        value

      :miss ->
        cache_key = {:lookup, [user_id, key, nil]}

        case Cachex.fetch(__MODULE__, cache_key, fn _ ->
               ticket = GuardedFill.reserve(__MODULE__, [cache_key])
               emit_db_lookup(1)
               value = Repo.apply_with_replica(KeyValues, :lookup, [user_id, key, nil])
               publish([{cache_key, {:cached, value}}], ticket)
               {:ignore, Cachex.get!(__MODULE__, cache_key)}
             end) do
          {status, {:cached, value}} when status in [:ok, :ignore] ->
            extract(value, accessor_path)

          {:ignore, nil} ->
            nil
        end
    end
  end

  @doc "Reads the parent object without querying the database or persisting derived fields."
  @spec lookup_cached(integer(), String.t(), String.t() | nil) :: {:ok, term()} | :miss
  def lookup_cached(user_id, key, accessor_path) do
    case Cachex.get(__MODULE__, {:lookup, [user_id, key, nil]}) do
      {:ok, {:cached, value}} -> {:ok, extract(value, accessor_path)}
      {:ok, nil} -> if KeyFilter.maybe_exists?(user_id, key), do: :miss, else: {:ok, nil}
    end
  end

  defp extract(value, nil), do: value
  defp extract(value, path), do: KeyValues.extract_value(value, path)

  @doc """
  Caches the full values of the given keys, for the keys the `KeyFilter` reports may exist and
  that are not cached yet, with one database query per 1,000 keys. A key without a row is cached
  as `nil`. A key cached by another lookup while the query runs keeps that value. Each query's
  keys share one TTL.
  """
  @spec prefetch(integer(), [String.t()]) :: :ok
  def prefetch(user_id, keys) do
    keys
    |> Enum.uniq()
    |> Enum.filter(&(KeyFilter.maybe_exists?(user_id, &1) and not cached?(user_id, &1)))
    |> Enum.chunk_every(@prefetch_chunk)
    |> Enum.each(&fetch_many(user_id, &1))
  end

  defp fetch_many(user_id, keys) do
    ticket = GuardedFill.reserve(__MODULE__, Enum.map(keys, &{:lookup, [user_id, &1, nil]}))
    emit_db_lookup(length(keys))
    found = Repo.apply_with_replica(KeyValues, :lookup_many, [user_id, keys])
    entries = for key <- keys, do: {{:lookup, [user_id, key, nil]}, {:cached, found[key]}}
    publish(entries, ticket)
  end

  defp publish(entries, ticket) do
    {:ok, :ok} = GuardedFill.publish(__MODULE__, entries, ticket, expire: lookup_ttl())

    demand = for {{:lookup, [id, key, nil]}, _} <- entries, do: {{:demand, id, key}, true}
    Cachex.put_many!(__MODULE__, demand, expire: @usage_touch_window)
  end

  defp emit_db_lookup(key_count) do
    :telemetry.execute(
      [:logflare, :key_values, :cache, :db_lookup],
      %{count: key_count, queries: 1},
      %{}
    )
  end

  defp cached?(user_id, key),
    do: Cachex.exists?(__MODULE__, {:lookup, [user_id, key, nil]}) == {:ok, true}

  @doc "Records distinct keys loaded for callers in the recent demand window."
  @spec touch_recent_usages(DateTime.t()) :: {:ok, non_neg_integer()}
  def touch_recent_usages(now \\ DateTime.utc_now()) do
    query =
      Cachex.Query.build(
        where: {:>=, :modified, DateTime.to_unix(now, :millisecond) - @usage_touch_window},
        output: :key
      )

    __MODULE__
    |> Cachex.stream!(query)
    |> Stream.flat_map(fn
      {:demand, user_id, key} -> [{user_id, key}]
      _ -> []
    end)
    |> Stream.chunk_every(@usage_touch_chunk)
    |> Enum.reduce(0, fn pairs, acc ->
      KeyValues.bump_usages(pairs, now)
      acc + length(pairs)
    end)
    |> then(&{:ok, &1})
  end

  @doc """
  Deletes the cached entries for a key. With `exists: true`, from a WAL insert or update, it first
  adds the key to the `KeyFilter`.
  """
  @impl ContextCache
  def bust_by(kw) do
    maybe_add_to_filter(kw[:user_id], kw[:key], kw[:exists])
    GuardedFill.invalidate(__MODULE__, keys_to_bust(kw))
  end

  defp maybe_add_to_filter(user_id, key, true) when is_integer(user_id) and is_binary(key),
    do: KeyFilter.add(user_id, key)

  defp maybe_add_to_filter(_user_id, _key, _exists), do: :ok

  @impl ContextCache
  def keys_to_bust(kw) do
    user_id = Keyword.get(kw, :user_id)
    key = Keyword.get(kw, :key)

    entries = if user_id, do: [{:count, user_id}], else: []

    if user_id && key do
      [{:lookup, [user_id, key, nil]} | entries]
    else
      entries
    end
  end
end
