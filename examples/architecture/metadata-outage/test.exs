Code.require_file("outage.exs", __DIR__)
ExUnit.start()

defmodule MetadataOutageTest do
  use ExUnit.Case, async: true
  alias MetadataOutage, as: O

  test "a missing or broken metadata lookup cannot interrupt a mixed batch" do
    ids = %{source_id: 7, backend_id: 2}

    for lookup <- [
          fn -> {:error, :offline} end,
          fn -> exit(:offline) end,
          fn -> raise "offline" end
        ] do
      io = %{
        confirm: fn rows ->
          send(self(), {:confirmed, rows})
          :ok
        end,
        retry: fn rows ->
          send(self(), {:retry, rows})
          :ok
        end,
        lookup: fn ->
          assert_received {:retry, [2]}
          lookup.()
        end,
        report: fn n, tags ->
          send(self(), {:count, n, tags})
          :ok
        end
      }

      assert :ok = O.finish(ids, [1], [2], io)
      assert_received {:confirmed, [1]}
      assert_received {:count, 1, ^ids}
      refute_received {:retry, _}
    end
  end

  test "a delivery failure is still visible" do
    io = %{confirm: fn _ -> :ok end, retry: fn _ -> {:error, :full} end}
    assert {:error, :full} = O.finish(%{}, [1], [2], io)
  end

  test "the final read must complete before the budget runs out" do
    now = fn -> Process.get(:time, 0) end
    sleep = fn ms -> Process.put(:time, now.() + ms) end

    for {delay, expected} <- [{19_000, :ok}, {20_000, :ok}, {22_000, :timeout}] do
      Process.put(:time, 0)

      read = fn ms ->
        assert ms == 20_000
        sleep.(delay)
        :ok
      end

      assert expected == O.await_read(20_000, read, now, sleep)
    end

    Process.put(:time, 19780)

    read = fn ms ->
      assert ms == 20_000 - now.()
      {:error, :database_unavailable}
    end

    assert :timeout == O.await_read(20_000, read, now, sleep)
    assert now.() == 20_000
  end
end
