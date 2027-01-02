defmodule Logflare.Rules.CacheWarmer do
  alias Logflare.ContextCache.GuardedFill
  require Logger
  alias Logflare.Repo
  alias Logflare.Rules.Cache
  alias Logflare.Sources.Source

  import Ecto.Query

  use Cachex.Warmer

  @impl true
  def execute(_state) do
    sources =
      Repo.with_replica(fn ->
        from(s in Source,
          where: s.log_events_updated_at >= ago(2, "hour"),
          order_by: {:desc, s.log_events_updated_at},
          limit: 500,
          select: s.id
        )
        |> Repo.all()
      end)

    if sources != [] do
      keys = for id <- sources, do: {:list_by_source_id, [id]}
      ticket = GuardedFill.reserve(Cache, keys)

      # Load the complete list from the primary, including sources with zero rules.
      entries =
        Repo.with_primary(fn ->
          from(s in Source, where: s.id in ^sources, preload: :rules)
          |> Repo.all()
          |> Enum.map(&{{:list_by_source_id, [&1.id]}, {:cached, &1.rules}})
        end)

      {:ok, :ok} = GuardedFill.publish(Cache, entries, ticket, refresh: true)
    end

    :ignore
  rescue
    error ->
      Logger.error("Error warming Rules.Cache: #{Exception.message(error)}")
      :ignore
  end
end
