defmodule Logflare.Logs.SearchQueryExecutorTest do
  use ExUnit.Case, async: true

  alias Logflare.Logs.SearchQueryExecutor

  test "the executor shuts down when its caller exits normally" do
    parent = self()

    owner =
      spawn_link(fn ->
        {:ok, pid} = SearchQueryExecutor.start_link(source: %{id: 1, token: :sample, user_id: 1})
        send(parent, {:started, pid})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:started, executor}, 1_000
    on_exit(fn -> if Process.alive?(executor), do: Process.exit(executor, :kill) end)
    ref = Process.monitor(executor)
    send(owner, :finish)
    assert_receive {:DOWN, ^ref, :process, ^executor, :shutdown}, 1_000
  end
end
