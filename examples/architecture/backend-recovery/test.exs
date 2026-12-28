Code.require_file("recovery.exs", __DIR__)
ExUnit.start()

defmodule BackendRecoveryTest do
  use ExUnit.Case, async: true
  alias BackendRecovery, as: R

  setup do
    lock = fn id, f ->
      Process.put(:locked, id)

      try do
        f.()
      after
        Process.delete(:locked)
      end
    end

    read = fn id ->
      assert Process.get(:locked) == id
      Process.get({:read, id}, {:ok, :newest})
    end

    apply_local = fn id, value ->
      assert Process.get(:locked) == id

      if Process.get(:failing) == id do
        {:error, :busy}
      else
        send(self(), {:applied, id, value})
        :ok
      end
    end

    %{io: %{lock: lock, read: read, apply: apply_local}}
  end

  test "a delayed hint reads the current value under the lock", %{io: io} do
    assert :ok = R.refresh(7, io)
    assert_received {:applied, 7, :newest}
    Process.put({:read, 7}, {:ok, nil})
    assert :ok = R.refresh(7, io)
    refute_received {:applied, 7, _}
  end

  test "a failed page and a busy worker do not lose older updates", %{io: io} do
    Process.put(:rows, for(n <- 1..101, do: {10, n}))
    Process.put(:failing, 101)

    page = fn cursor, upper, limit ->
      if cursor == {10, 100} and not Process.get(:fault, false) do
        Process.put(:fault, true)
        Process.put(:rows, Process.get(:rows) ++ [{11, 102}])
        {:error, :offline}
      else
        {:ok,
         Process.get(:rows)
         |> Enum.filter(&(&1 > cursor and elem(&1, 0) <= upper))
         |> Enum.take(limit)}
      end
    end

    io = Map.put(io, :page, page)
    initial = %R{through: 8}
    assert {:error, :offline, ^initial} = R.sweep(initial, 10, 1, 100, io)
    assert {:ok, state} = R.sweep(initial, 11, 1, 100, io)
    assert state.retries == MapSet.new([101])
    assert_received {:applied, 102, :newest}
    for id <- 1..100, do: assert_received({:applied, ^id, :newest})
    Process.delete(:failing)
    assert {:ok, %{through: 50, retries: retries}} = R.sweep(state, 50, 0, 100, io)
    assert retries == MapSet.new()
    assert_received {:applied, 101, :newest}
  end

  test "deletion requires a confirmed miss and a matching worker", %{io: io} do
    Process.put({:read, 1}, {:ok, nil})
    Process.put({:read, 2}, {:error, :offline})
    pid = self()

    io =
      Map.put(io, :stop_if_current, fn
        1, ^pid -> :stop
        1, _ -> :replaced
      end)

    assert [:stop, :unavailable, :keep, :replaced] ==
             R.check_workers([{1, pid}, {2, pid}, {3, pid}, {1, Process.whereis(:init)}], io)
  end
end
