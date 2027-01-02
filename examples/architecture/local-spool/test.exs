Code.require_file("disk.ex", __DIR__)
ExUnit.start()

defmodule LocalSpool.DiskTest do
  use ExUnit.Case, async: true
  alias LocalSpool.Disk

  setup do
    dir =
      Path.join(
        System.tmp_dir!(),
        "local-spool-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  test "an unused directory starts empty", %{dir: dir} do
    assert [] == Disk.replay(dir, fn _, _ -> flunk("unexpected replay") end)
  end

  test "restart seals intact appends, ignores non-terminal replies and removes only on explicit ack",
       %{dir: dir} do
    file = Task.async(fn -> Disk.append(dir, %{"a" => ["row"]}) end) |> Task.await()
    assert File.exists?(file)
    assert [{_, {:pending, ["a"]}}] = Disk.replay(dir, fn "a", ["row"] -> :ok end)
    assert [ready] = File.ls!(dir)
    assert Path.extname(ready) == ".ready"

    assert [{_, :done}] =
             Disk.replay(dir, fn "a", ["row"] ->
               assert File.exists?(Path.join(dir, ready))
               :ack
             end)

    assert [] == File.ls!(dir)
    assert [] == Disk.replay(dir, fn _, _ -> flunk("acknowledged batch replayed") end)
  end

  test "torn appends and corrupt sealed bytes stay untouched while intact files drain", %{
    dir: dir
  } do
    open = Disk.append(dir, %{"x" => ["torn"]})
    {:ok, ready} = Disk.seal(Disk.append(dir, %{"x" => ["bad"]}))
    body = File.read!(open)
    torn = binary_part(body, 0, byte_size(body) - 1)
    File.write!(open, torn)
    <<prefix::binary-size(11), byte, rest::binary>> = File.read!(ready)
    corrupt = <<prefix::binary, Bitwise.bxor(byte, 1), rest::binary>>
    File.write!(ready, corrupt)
    Disk.append(dir, %{"x" => ["good"]})
    results = Disk.replay(dir, fn "x", ["good"] -> :ack end)

    assert Enum.frequencies_by(results, &elem(&1, 1)) == %{
             :done => 1,
             {:retained, :invalid_frame} => 2
           }

    assert File.read!(open) == torn
    assert File.read!(ready) == corrupt
  end

  test "after partial fan-out a second replay sends only the outstanding route", %{dir: dir} do
    {:ok, _} = Disk.seal(Disk.append(dir, %{"a" => ["row"], "b" => ["row"]}))

    run = fn unavailable ->
      Disk.replay(dir, fn key, rows ->
        send(self(), {:attempt, key, rows})
        if key == unavailable, do: :retry, else: :ack
      end)
    end

    assert [{_, {:pending, ["b"]}}] = run.("b")
    assert_received {:attempt, "a", ["row"]}
    assert_received {:attempt, "b", ["row"]}
    assert [{_, :done}] = run.(nil)
    assert_received {:attempt, "b", ["row"]}
    refute_received {:attempt, "a", _}
    assert [] == File.ls!(dir)
  end

  test "a callback crash leaves only the unacknowledged work on disk", %{dir: dir} do
    Disk.append(dir, %{"a" => ["1"], "b" => ["2"]})

    assert_raise RuntimeError, "offline", fn ->
      Disk.replay(dir, fn key, _ ->
        if Process.put(:previous, key) do
          raise "offline"
        else
          send(self(), {:done, key})
          :ack
        end
      end)
    end

    assert_received {:done, first}

    assert [{_, :done}] =
             Disk.replay(dir, fn key, _ ->
               refute key == first
               :ack
             end)

    assert [] == File.ls!(dir)
  end
end
