ExUnit.start()

defmodule Setup do
  @moduledoc """
  Model one tenant's persisted marker and rows. The caller records :seeding
  before the first resource and passes the same defaults on each retry.
  """

  def resume(state, defaults, stop_after \\ nil)
  def resume(%{marker: :complete} = state, _, _), do: {:ok, state}
  def resume(%{marker: :unknown} = state, _, _), do: {:review, state}

  def resume(%{marker: :seeding} = state, defaults, stop_after) do
    Enum.reduce_while(defaults, {:ok, state}, fn {kind, name, data}, {:ok, acc} ->
      key = {kind, name}
      updated = %{acc | rows: Map.put_new(acc.rows, key, data)}
      if key == stop_after, do: {:halt, {:interrupted, updated}}, else: {:cont, {:ok, updated}}
    end)
    |> case do
      {:ok, seeded} -> {:ok, %{seeded | marker: :complete}}
      interrupted -> interrupted
    end
  end
end

defmodule SetupTest do
  use ExUnit.Case

  @sources ~w(cloudflare.logs.prod postgres.logs deno-relay-logs deno-subhosting-events
              gotrue.logs.prod realtime.logs.prod storage.logs.prod.2 postgREST.logs.prod
              pgbouncer.logs.prod)
  @endpoints ~w(logs.all usage.api-counts)
  @defaults Enum.map(@sources, &{:source, &1, :initial}) ++
              Enum.map(@endpoints, &{:endpoint, &1, :initial})

  test "a restart after each individual write fills every missing default" do
    fresh = %{marker: :seeding, rows: %{}}
    expected = Map.new(@defaults, fn {kind, name, data} -> {{kind, name}, data} end)

    for {{kind, name, _}, index} <- Enum.with_index(@defaults, 1) do
      assert {:interrupted, saved} = Setup.resume(fresh, @defaults, {kind, name})
      assert saved.marker == :seeding
      assert map_size(saved.rows) == index
      assert saved.rows[{kind, name}] == :initial
      assert {:ok, ready} = Setup.resume(saved, @defaults)
      assert ready == %{marker: :complete, rows: expected}
      assert {:ok, ^ready} = Setup.resume(ready, @defaults)
    end
  end

  test "resuming keeps custom rows and edits to defaults" do
    edits = %{{:source, "custom"} => :mine, {:endpoint, "logs.all"} => :edited}
    assert {:ok, ready} = Setup.resume(%{marker: :seeding, rows: edits}, @defaults)
    assert map_size(ready.rows) == length(@defaults) + 1
    assert Map.take(ready.rows, Map.keys(edits)) == edits
  end

  test "a deletion after completion survives another startup" do
    {:ok, ready} = Setup.resume(%{marker: :seeding, rows: %{}}, @defaults)
    edited = %{ready | rows: Map.delete(ready.rows, {:source, "postgres.logs"})}
    assert {:ok, ^edited} = Setup.resume(edited, @defaults)
  end

  test "an older installation with no reliable setup history needs review" do
    existing = %{marker: :unknown, rows: %{{:source, "custom"} => :mine}}
    assert {:review, ^existing} = Setup.resume(existing, @defaults)
  end
end
