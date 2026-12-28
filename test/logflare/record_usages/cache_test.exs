defmodule Logflare.RecordUsages.CacheTest do
  use ExUnit.Case, async: false

  alias Logflare.RecordUsages.Cache
  alias Logflare.User

  setup do
    Cache.reset()
    on_exit(&Cache.reset/0)
  end

  test "concurrent updates keep one maximum per resource without queueing on the owner" do
    owner = Process.whereis(Cache)
    :sys.suspend(owner)

    try do
      1..1_000
      |> Task.async_stream(fn timestamp -> Cache.record({User, 1}, timestamp) end)
      |> Enum.each(fn result -> assert result == {:ok, :ok} end)

      Cache.record({User, 1}, 12)
      Cache.record({User, 2}, 7)
      assert Map.new(Cache.snapshot()) == %{{User, 1} => 1_000, {User, 2} => 7}
      assert {:message_queue_len, 0} = Process.info(owner, :message_queue_len)
      assert %{rows: 2, bytes: bytes} = Cache.stats()
      assert bytes > 0
    after
      :sys.resume(owner)
    end
  end

  test "acknowledging a snapshot twice cannot delete a later write" do
    Cache.record({User, 1}, 12)
    Cache.record({User, 2}, 7)
    batch = Cache.snapshot()
    Cache.record({User, 1}, 13)
    :ok = Cache.acknowledge(batch)
    Cache.record({User, 2}, 9)
    :ok = Cache.acknowledge(batch)
    assert Map.new(Cache.snapshot()) == %{{User, 1} => 13, {User, 2} => 9}
  end
end
