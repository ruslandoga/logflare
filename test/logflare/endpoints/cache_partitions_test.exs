defmodule Logflare.Endpoints.CachePartitionsTest do
  use ExUnit.Case, async: false

  alias Logflare.Endpoints.EndpointQuery
  alias Logflare.Endpoints.ResultsCache

  test "registration and version invalidation use the configured cluster partition count" do
    original = Application.fetch_env!(:logflare, :endpoint_cache_partitions)
    on_exit(fn -> Application.put_env(:logflare, :endpoint_cache_partitions, original) end)
    Application.put_env(:logflare, :endpoint_cache_partitions, 1)

    for id <- 1..20 do
      endpoint = %EndpointQuery{id: id}
      assert {:via, :syn, {:endpoints_0, _}} = ResultsCache.name(endpoint, %{"id" => id})

      assert [:endpoints_0, :endpoint_isolated_results] =
               ResultsCache.version_cache_scopes(ResultsCache.endpoint_cache_key(endpoint))
    end
  end
end
