defmodule Logflare.Sources.CountersTest do
  use ExUnit.Case, async: true

  alias Logflare.Sources.Counters

  test "create/1 preserves counts recorded before and between calls" do
    token = __MODULE__
    on_exit(fn -> Counters.delete(token) end)

    Counters.increment(token, 3)
    assert {:ok, ^token} = Counters.create(token)
    Counters.increment_bq_count(token, 7)
    assert {:ok, ^token} = Counters.create(token)

    assert {:ok, 3} = Counters.get_inserts(token)
    assert {:ok, 7} = Counters.get_bq_inserts(token)
  end
end
