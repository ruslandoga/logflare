defmodule Logflare.ContextCache.GuardedFillTest do
  use ExUnit.Case
  alias Logflare.ContextCache.GuardedFill

  setup do
    start_supervised!({Cachex, [__MODULE__, [transactions: true]]})
    :ok
  end

  test "Invalidated reservations cannot publish old objects or empty lists" do
    for key <- [{:lookup, [1, "org", nil]}, {:list_by_source_id, [2]}] do
      other = {:lookup, [7, "org", nil]}
      ticket = GuardedFill.reserve(__MODULE__, [key, other])
      assert {:ok, 0} = GuardedFill.invalidate(__MODULE__, [key])

      assert {:ok, :ok} =
               GuardedFill.publish(
                 __MODULE__,
                 [{key, {:cached, []}}, {other, {:cached, 1}}],
                 ticket,
                 []
               )

      assert Cachex.get!(__MODULE__, key) == nil
      assert Cachex.take!(__MODULE__, other) == {:cached, 1}
    end
  end

  test "two requests for one key share a version until invalidated" do
    key = {:lookup, [1, "k", nil]}
    v = GuardedFill.reserve(__MODULE__, [key])
    assert GuardedFill.reserve(__MODULE__, [key]) == v
    assert {:ok, 0} = GuardedFill.invalidate(__MODULE__, [key])
    assert GuardedFill.reserve(__MODULE__, [key]) != v
  end

  test "a concurrent write wins, even if an earlier fill finishes later" do
    key = {:lookup, [1, "k", nil]}
    ticket = GuardedFill.reserve(__MODULE__, [key])
    Cachex.put!(__MODULE__, key, {:cached, "fresh"})
    GuardedFill.publish(__MODULE__, [{key, {:cached, "stale"}}], ticket, [])
    assert Cachex.get!(__MODULE__, key) == {:cached, "fresh"}
  end
end
