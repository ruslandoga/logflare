Code.require_file("control.ex", __DIR__)
ExUnit.start()

defmodule BackendControlTest do
  use ExUnit.Case, async: true
  alias BackendControl, as: C

  defmodule ExampleAdapter do
    def pipeline_config_keys, do: [:batch_size, :batch_timeout]
    def runtime_config_keys, do: [:read_pool_size]
  end

  test "an old completion cannot open the replacement database" do
    a = C.provision(:old)
    b = C.provision(:new)
    held = C.acknowledge(b, a.token, :ok)

    flush = fn write ->
      send(self(), :pulled)
      write.(["abc"])
    end

    for _ <- 1..12 do
      assert {:error, :provisioning} = C.drain(held, flush, fn _, _ -> flunk() end)
    end

    refute_received :pulled
    assert :ok = C.drain(C.acknowledge(b, b.token, :ok), flush, fn :new, ["abc"] -> :ok end)
    assert_received :pulled
  end

  test "one local application per subscriber with independent rule and default work" do
    for id <- 1..3 do
      C.subscriber(4, [7, 7], [99], [5, 5], &send(self(), {id, &1}))
      assert_received {^id, {:sync, 7, 4}}
      assert_received {^id, {:expire_tree, 99}}
      assert_received {^id, {:refresh_default, 5}}
    end

    refute_received _
  end

  test "cold sender, starting peer and active peer resolve current links plus rules" do
    C.committed_links(8, &send(self(), &1))
    assert_received {:reconcile, 8} = msg
    fetch = fn 8 -> %{linked: [3], rules: [4]} end
    assert C.local_links(msg, fetch, :offline) == [{:expire_links, 8}]

    assert C.local_links(msg, fetch, :starting) == [
             {:expire_links, 8},
             {:reconcile_when_started, 8}
           ]

    assert C.local_links(msg, fetch, MapSet.new([2, 4])) == [
             {:expire_links, 8},
             {:start, 3},
             {:stop, 2}
           ]
  end

  test "diff the committed configuration using adapter keys" do
    old = %{config: %{database: "old"}, name: "a"}
    assert C.change(old, %{old | name: "new"}, ExampleAdapter) == :metadata

    for {k, v, a} <- [
          {:database, "b", :replace},
          {:batch_size, 1000, :swap_batch},
          {:read_pool_size, 2, :refresh_runtime}
        ] do
      assert C.change(old, put_in(old.config[k], v), ExampleAdapter) == a
    end
  end
end
