defmodule Logflare.RecordUsages.ShutdownWorkerTest do
  use Logflare.DataCase, async: false

  import ExUnit.CaptureLog

  alias Logflare.OauthAccessTokens.OauthAccessToken
  alias Logflare.RecordUsages
  alias Logflare.RecordUsages.Cache
  alias Logflare.RecordUsages.RecordUsage
  alias Logflare.RecordUsages.ShutdownWorker

  setup do
    on_exit(fn ->
      {:ok, _} = Supervisor.restart_child(Logflare.Supervisor, ShutdownWorker)
    end)
  end

  test "supervised shutdown persists the latest timestamp" do
    token = insert(:access_token)
    timestamp = ~U[2026-01-01 00:00:19Z]
    Cache.record({OauthAccessToken, token.id}, DateTime.to_unix(timestamp) - 19)
    Cache.record({OauthAccessToken, token.id}, DateTime.to_unix(timestamp))

    assert :ok = Supervisor.terminate_child(Logflare.Supervisor, ShutdownWorker)
    assert Repo.get_by!(RecordUsage, oauth_access_token_id: token.id).last_used_at == timestamp
    assert Cache.snapshot() == []
  end

  test "a stalled flush cannot extend the shutdown timeout" do
    parent = self()

    stub(RecordUsages, :flush, fn ->
      send(parent, {:flushing, self()})
      Process.sleep(:infinity)
    end)

    started_at = System.monotonic_time(:millisecond)

    assert capture_log(fn ->
             shutdown =
               Task.async(fn ->
                 Supervisor.terminate_child(Logflare.Supervisor, ShutdownWorker)
               end)

             assert_receive {:flushing, flush_task}, 1_000
             ref = Process.monitor(flush_task)
             assert Task.await(shutdown, 12_000) == :ok
             assert_receive {:DOWN, ^ref, :process, ^flush_task, _reason}
           end) =~ "Record usage shutdown flush timed out after 10000ms"

    assert System.monotonic_time(:millisecond) - started_at < 12_000
  end

  test "failed shared flush logs the failure without blocking shutdown" do
    token = insert(:access_token)
    RecordUsages.record(OauthAccessToken, token.id)
    snapshot = Cache.snapshot()
    stub(RecordUsages, :flush, fn -> raise "database unavailable" end)

    assert capture_log(fn ->
             assert :ok = Supervisor.terminate_child(Logflare.Supervisor, ShutdownWorker)
           end) =~ "Record usage shutdown flush failed"

    assert Repo.get_by(RecordUsage, oauth_access_token_id: token.id) == nil
    assert Cache.snapshot() == snapshot
  end
end
