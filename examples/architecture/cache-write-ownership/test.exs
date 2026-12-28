Code.require_file("cache.exs", __DIR__)
ExUnit.start()

defmodule CacheExampleTest do
  use ExUnit.Case, async: true
  alias CacheExample.{Peer, SharedOwner, Refresh}

  test "a delayed replica result cannot overwrite or revive a local write" do
    t = :ets.new(:refresh, [:set])
    Peer.local(t, "k", :old, 10)
    [selected] = :ets.lookup(t, "k")
    Peer.local(t, "k", :new, 20)
    [fresh] = :ets.lookup(t, "k")
    assert 0 == Refresh.renew(t, selected, {:ok, :old}, 30)
    assert 0 == Refresh.renew(t, fresh, :absent, 30)
    assert 0 == Refresh.renew(t, fresh, {:ok, :old}, 30)
    assert [^fresh] = :ets.lookup(t, "k")
    assert 1 == Refresh.renew(t, fresh, {:ok, :new}, 30)
    assert [{"k", _, :new, 30}] = :ets.lookup(t, "k")
    :ets.delete(t, "k")
    assert 0 == Refresh.renew(t, selected, {:ok, :old}, 40)
  end

  test "peer transfer cannot overwrite a concurrent fill or undo an identical replacement" do
    t = :ets.new(:peer, [:set, :public])

    fill = fn k, _v ->
      Peer.local(t, k, :new, 900)
      false
    end

    assert [] == Peer.import_rows(t, [{:k, :old, 10}], 0, fill)
    assert [{:k, _, :new, 900}] = :ets.lookup(t, :k)
    installed = Peer.import_rows(t, [{:a, :v, 100}, {:b, :v, 100}], 20, fn _, _ -> false end)
    assert length(installed) == 2
    Peer.local(t, :a, :v, 120)
    Peer.abort(t, installed)
    assert [{:a, _, :v, 120}] = :ets.lookup(t, :a)
    assert :ets.lookup(t, :b) == []
  end

  test "two peers reject stale writes and reads after the old 30 second marker expires" do
    {:ok, owner} = SharedOwner.open()
    first = SharedOwner.begin_fill(owner, :k)
    assert :ok == SharedOwner.finish_fill(owner, :k, first, :old, 3_600_000)
    delayed = SharedOwner.begin_fill(owner, :k)
    SharedOwner.invalidate(owner, :k, :failed)
    assert :stale == SharedOwner.finish_fill(owner, :k, delayed, :old, 3_600_000)
    assert Task.await(Task.async(fn -> SharedOwner.read(owner, :k, 31_000) end)) == :database
    next = SharedOwner.begin_fill(owner, :k)
    assert :ok == SharedOwner.finish_fill(owner, :k, next, :fresh, 3_600_000)
    assert SharedOwner.read(owner, :k, 31_001) == {:ok, :fresh}
    Agent.stop(owner)
    assert SharedOwner.read(owner, :k, 31_002) == :database
  end
end
