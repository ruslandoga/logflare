Code.require_file("notification_clock.ex", __DIR__)
ExUnit.start()

defmodule NotificationClockTest do
  use ExUnit.Case, async: true

  defp start_clock(targets) do
    owner = self()
    counter = start_supervised!({Agent, fn -> {:old, 100} end})
    supervisor = start_supervised!(Task.Supervisor)

    clock =
      start_supervised!(
        {NotificationClock,
         read: fn ->
           send(owner, :read)
           Agent.get(counter, & &1)
         end,
         targets: targets,
         interval: 60_000,
         supervisor: supervisor}
      )

    assert_receive :read
    {clock, counter}
  end

  defp send_tick(clock, counter, point) do
    Agent.update(counter, fn _ -> point end)
    send(clock, :tick)
    assert_receive :read
    :sys.get_state(clock)
    refute_received :read
  end

  defp await_pending(clock, count, attempts \\ 200)
  defp await_pending(_clock, _count, 0), do: flunk("outstanding task count did not settle")

  defp await_pending(clock, count, attempts) do
    if map_size(:sys.get_state(clock).running) != count do
      Process.sleep(5)
      await_pending(clock, count, attempts - 1)
    end
  end

  test "one read serves every destination while a blocked webhook cannot delay email" do
    owner = self()

    {clock, counter} =
      start_clock(%{
        email: fn count ->
          send(owner, {:email, count})
          :ok
        end,
        webhook: fn count ->
          send(owner, {:webhook, count, self()})

          receive do
            :release -> :ok
          end
        end
      })

    send_tick(clock, counter, {:old, 103})
    assert_receive {:email, 3}
    assert_receive {:webhook, 3, first}
    await_pending(clock, 1)
    send_tick(clock, counter, {:old, 105})
    assert_receive {:email, 2}
    await_pending(clock, 1)
    refute_received {:webhook, _, _}
    send(first, :release)
    await_pending(clock, 0)

    send_tick(clock, counter, {:old, 105})
    assert_receive {:webhook, 2, second}
    refute_received {:email, _}
    send(second, :release)
    await_pending(clock, 0)
  end

  test "one failed destination retries while the successful one stays quiet" do
    owner = self()

    {clock, counter} =
      start_clock(%{
        slack: fn count ->
          send(owner, {:slack, count})
          :ok
        end,
        email: fn count ->
          send(owner, {:email, count})
          :error
        end
      })

    send_tick(clock, counter, {:new, 2})
    await_pending(clock, 0)
    assert_received {:slack, 2}
    assert_received {:email, 2}
    send_tick(clock, counter, {:new, 2})
    await_pending(clock, 0)
    assert_received {:email, 2}
    refute_received {:slack, _}
  end
end
