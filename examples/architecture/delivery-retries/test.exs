Application.ensure_all_started(:telemetry)
Application.put_env(:logflare, :spool, max_spool_health_failures: 1)
Code.require_file("claims.ex", __DIR__)
Code.require_file("recovery.ex", __DIR__)
ExUnit.start()

defmodule DeliveryExample.Remote do
  def ack(test, handle) do
    send(test, {:ack, handle})
    :ok
  end
end

defmodule DeliveryExample.LifecycleTest do
  use ExUnit.Case
  alias DeliveryExample.{Claims, Http, Recovery}
  alias Logflare.Backends.IngestEventQueue, as: Queue
  alias Logflare.Backends.Spool.{Health, SpoolAck}
  alias Logflare.LogEvent
  alias DeliveryExample.Remote

  setup do
    Health.initialize()
    start_supervised!(SpoolAck)
    start_supervised!(Queue)
    key = {1, 2, self()}
    Queue.upsert_tid(key)
    %{claims: start_supervised!(Claims), key: key}
  end

  test "probes restore combined-mode spooling while direct traffic stays available" do
    Health.report_failure!(:upload)
    refute Health.healthy?(:upload)
    Health.report_failure!(:disk)
    {:ok, up} = Agent.start_link(fn -> MapSet.new() end)

    probe = fn scope ->
      fn -> if Agent.get(up, &MapSet.member?(&1, scope)), do: :ok, else: :error end
    end

    start_supervised!(
      {Recovery,
       interval: 10, timeout: 100, probes: [upload: probe.(:upload), disk: probe.(:disk)]}
    )

    for _ <- 1..100, do: assert(Recovery.route(:mem) == :direct)
    Agent.update(up, &MapSet.put(&1, :upload))
    eventually(fn -> Recovery.route(:mem) == :spool end)
    assert Recovery.route(:wal) == :direct
    Agent.update(up, &MapSet.put(&1, :disk))
    eventually(fn -> Recovery.route(:wal) == :spool end)
  end

  defp eventually(check, attempts \\ 100)
  defp eventually(check, 0), do: assert(check.())

  defp eventually(check, n) do
    unless check.() do
      Process.sleep(5)
      eventually(check, n - 1)
    end
  end

  test "HTTP and webhook results keep a real spool claim through 503 then 204", %{
    claims: claims,
    key: key
  } do
    for adapter <- [:http, :webhook] do
      SpoolAck.register(adapter, Remote, self())
      Queue.add_to_table(key, [%LogEvent{id: "event", spool_handle: adapter}])

      assert :ok =
               Http.deliver(
                 claims,
                 key,
                 adapter,
                 fn ^adapter, [event] ->
                   assert event.id == "event"
                   assert {:ok, %{count: 1}} = SpoolAck.lookup(adapter)

                   if Process.put({:tried, adapter}, true),
                     do: {:ok, %Tesla.Env{status: 204}},
                     else: {:ok, %Tesla.Env{status: 503}}
                 end,
                 2
               )

      assert Process.get({:tried, adapter})
      assert_receive {:ack, ^adapter}
      assert 0 == Claims.pending(claims)
      refute_received {:ack, ^adapter}
    end
  end

  test "repeated temporary failures abandon the receipt for redelivery, permanent 400 drops once",
       %{claims: claims, key: key} do
    for {status, outcome} <- [{503, :redeliver}, {400, :drop}] do
      SpoolAck.register(status, Remote, self())
      Queue.add_to_table(key, [%LogEvent{id: "event", spool_handle: status}])

      assert ^outcome =
               Http.deliver(
                 claims,
                 key,
                 :http,
                 fn _, _ ->
                   send(self(), :try)
                   {:ok, %{status: status}}
                 end,
                 2
               )

      assert_received :try

      if status == 400 do
        refute_received :try
        assert_receive {:ack, ^status}
      else
        assert_received :try
        refute_received :try
        assert :error = SpoolAck.lookup(status)
        refute_received {:ack, ^status}
      end
    end
  end

  test "shutdown sees a claimed direct event during the first attempt and retry", %{
    claims: claims,
    key: key
  } do
    owner = self()
    Queue.add_to_table(key, [%LogEvent{id: "held"}])

    task =
      Task.async(fn ->
        Http.deliver(claims, key, :http, fn _, _ ->
          send(owner, :blocked)

          receive do
            {:reply, status} -> {:ok, %{status: status}}
          end
        end)
      end)

    for code <- [503, 204] do
      assert_receive :blocked
      assert 0 == Queue.total_size()
      assert 1 == Claims.pending(claims)
      assert :timeout = Claims.drain(claims, 10)
      send(task.pid, {:reply, code})
    end

    assert :ok = Claims.drain(claims, 1_000)
    assert :ok = Task.await(task)
  end

  test "dead worker returns a direct claim to a live queue and stale completion cannot settle it",
       %{claims: claims, key: key} do
    Queue.add_to_table(key, [%LogEvent{id: "held"}])
    owner = self()

    pid =
      spawn(fn ->
        {:ok, token, _} = Claims.claim(claims, key, 1)
        send(owner, {:claim, token})
        Process.sleep(:infinity)
      end)

    assert_receive {:claim, token}
    Process.exit(pid, :kill)
    eventually(fn -> Queue.total_size() == 1 end)
    assert :stale = Claims.finish(claims, token, :ok)
    assert 1 == Claims.pending(claims)
  end
end
