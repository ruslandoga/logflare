Code.require_file("../striped_buffer.ex", __DIR__)
alias StripedIngest.StripedBuffer, as: B

defmodule Idle do
  defp owner_bytes(pid) do
    :erlang.garbage_collect(pid)
    {:memory, n} = Process.info(pid, :memory)
    n
  end

  defp median(f) do
    f.()
    timings = for _ <- 1..9, do: elem(:timer.tc(f), 0)
    Enum.at(Enum.sort(timings), 4)
  end

  def run(n, k) do
    {:ok, pid} = B.start_link(max_bytes: 4_000_000, stripes: n)
    initial = owner_bytes(pid)
    routes = for i <- 1..k, do: B.bind(pid, {i, nil}, 4096)
    binding = owner_bytes(pid)

    sweep = fn ->
      for route <- routes,
          do: :empty = B.flush(route, 500, 4096, fn _ -> raise "unexpected write" end)
    end

    full_poll = median(sweep)
    skip = median(fn -> for r <- routes, B.bytes(r) > 0, do: raise("dirty") end)
    warm = owner_bytes(pid)

    IO.inspect({k, n, full_poll, skip, initial, binding, warm},
      label: "routes, stripes, poll us, counter check us, owner bytes initial/bound/polled"
    )

    GenServer.stop(pid)
  end
end

for k <- [256, 1_000, 10_000], n <- [1, 8], do: Idle.run(n, k)
