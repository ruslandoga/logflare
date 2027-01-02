Code.require_file("cache.ex", __DIR__)
ExUnit.start()

defmodule CacheLab.Model do
  use ExUnit.Case
  alias CacheLab.Cache

  setup do
    {:ok, cache} = Cache.start_link(self())
    epoch = make_ref()
    :ok = GenServer.call(cache, {:connected, self(), epoch, "lab", 100})
    %{cache: cache, epoch: epoch, table: Cache.table(cache)}
  end

  defp commit(ctx, pos, keys) do
    GenServer.call(ctx.cache, {:commit, ctx.epoch, pos, pos - 1, pos, keys})
  end

  defp install(ctx, key, value, pos) do
    {:ok, ticket} = Cache.reserve(ctx.cache, key)
    Cache.publish(ctx.cache, ticket, {:replayed, ctx.epoch, pos, value})
  end

  test "one shared minimum does not discard hot neighbours or unrelated outstanding loads", c do
    assert {:ok, :hot} == install(c, :hot, :hot, 100)
    {:ok, ticket} = Cache.reserve(c.cache, :inflight)
    :ok = commit(c, 120, [:changed])
    assert {:hit, :hot} == Cache.read(c.table, :hot)
    assert {:ok, :ok} == Cache.publish(c.cache, ticket, {:replayed, c.epoch, 100, :ok})
    assert :unproven == install(c, :cold_neighbour, :ok, 100)
    assert :unproven == install(c, :changed, :old, 100)
    assert {:ok, :new} == install(c, :changed, :new, 120)
  end

  test "stale data is refused regardless of elapsed time, with no deleted key left behind", c do
    :ok = commit(c, 120, Enum.to_list(1..10_000))
    for _ <- 1..5, do: Cache.sweep(c.cache)
    assert :unproven == install(c, 1, :old, 119)
    assert 1 == :ets.info(c.table, :size)
    assert {:ok, nil} == install(c, 1, nil, 120)
  end

  test "expired loaders and foreign proofs cannot replace a new fill", c do
    {:ok, old} = Cache.reserve(c.cache, 1)
    :ok = Cache.sweep(c.cache)
    {:ok, new} = Cache.reserve(c.cache, 1)
    assert :retry == Cache.publish(c.cache, old, {:replayed, c.epoch, 150, :old})
    assert :unproven == Cache.publish(c.cache, new, {:replayed, make_ref(), 500, :foreign})
    assert :miss == Cache.read(c.table, 1)
  end

  test "a complete empty scope is hot while requested, then evicted without a subscription", c do
    empty = {:rules, 42}
    assert {:ok, []} == install(c, empty, [], 100)
    assert {:ok, [7]} == install(c, {:rules, 99}, [7], 100)

    for _ <- 1..3 do
      :ok = Cache.sweep(c.cache)
      assert {:hit, []} == Cache.read(c.table, empty)
    end

    assert :miss == Cache.read(c.table, {:rules, 99})
    :ok = commit(c, 110, [empty, {:rules, 99}])
    assert :miss == Cache.read(c.table, empty)
    assert :unproven == install(c, empty, [], 109)
    assert {:ok, [7]} == install(c, empty, [7], 110)
    for _ <- 1..2, do: Cache.sweep(c.cache)
    assert 1 == :ets.info(c.table, :size)
  end

  test "a broken order forces a reset", c do
    :ok = commit(c, 140, [:other])
    assert {:ok, :a} == install(c, :item, :a, 140)
    assert :reset_required == commit(c, 130, [:item])
    assert :miss == Cache.read(c.table, :item)
    assert :offline == Cache.reserve(c.cache, :item)
  end

  test "compare a per-cache minimum and fixed hash stripes for cold misses" do
    # 128,000 independent lookups. Each sees the same 64 changed keys.
    # Each replica is one commit behind. 63 of the changes are already visible.
    changes = Enum.map(1..64, &{&1, &1})

    results =
      for n <- [1, 8, 64, 256, 1024] do
        minima =
          Enum.reduce(changes, CacheLab.Floors.new(n, 0), fn {key, lsn}, acc ->
            CacheLab.Floors.advance(acc, [key], lsn)
          end)

        refused = Enum.count(1..128_000, &(CacheLab.Floors.required(minima, &1) > 63))
        assert CacheLab.Floors.required(minima, 64) == 64
        {n, refused, refused - 1}
      end

    IO.inspect(results, label: "{stripes, refused, avoidable refusals}", charlists: :as_lists)
    assert hd(results) == {1, 128_000, 127_999}
  end
end
