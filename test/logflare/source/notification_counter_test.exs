defmodule Logflare.Sources.Source.NotificationCounterTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Logflare.Sources
  alias Logflare.Sources.Counters
  alias Logflare.Sources.Source.EmailNotificationServer
  alias Logflare.Sources.Source.TextNotificationServer

  setup :verify_on_exit!

  setup do
    on_exit(fn -> Counters.delete(__MODULE__) end)
    :ok
  end

  test "email and paid texts check for new events immediately after the counter restarts" do
    token = __MODULE__

    source = %Sources.Source{
      token: token,
      notifications_every: 60_000,
      notifications: %{
        user_email_notifications: false,
        user_text_notifications: false,
        other_email_notifications: nil,
        team_user_ids_for_email: []
      }
    }

    Counters.increment(token, 100)
    {:ok, email} = EmailNotificationServer.init(source: source)

    {:ok, text} =
      TextNotificationServer.init(source: source, plan: %Logflare.Billing.Plan{name: "Paid"})

    Counters.delete(token)
    Counters.create(token)
    Counters.increment(token, 3)
    expect(Sources.Cache, :get_by_id, 2, fn ^token -> source end)

    for {server, state} <- [{EmailNotificationServer, email}, {TextNotificationServer, text}] do
      assert {:noreply, updated} = server.handle_info(:check_rate, state)
      refute updated == state
      assert {:noreply, ^updated} = server.handle_info(:check_rate, updated)
    end
  end

  test "a reset is visible even if the new total has already passed the old total" do
    token = __MODULE__
    Counters.increment(token, 10)
    before = Counters.insert_snapshot(token)
    Counters.increment(token, 2)
    assert {2, previous} = Counters.inserts_since(token, before)
    Counters.delete(token)
    Counters.increment(token, 15)
    assert {15, current} = Counters.inserts_since(token, previous)
    assert {0, ^current} = Counters.inserts_since(token, current)
  end

  test "the counter identity keeps existing counter positions and defaults" do
    token = __MODULE__
    assert {:ok, 0} = Counters.get_inserts(token)
    Counters.increment(token, 9)
    Counters.decrement(token)
    Counters.increment_bq_count(token, 2)
    Counters.increment_inserts_since_boot_count(token, 3)
    Counters.increment_total_cluster_inserts_count(token, 4)
    Counters.increment_source_changed_at_unix_ts(token, 5)

    assert {:ok, 9} = Counters.get_inserts(token)
    assert 8 = Counters.log_count(token)
    assert {:ok, 2} = Counters.get_bq_inserts(token)
    assert 3 = Counters.get_inserts_since_boot(token)
    assert 4 = Counters.get_total_cluster_inserts(token)
    assert 5 = Counters.get_source_changed_at_unix_ms(token)
  end
end
