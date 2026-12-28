{:ok, _} = Application.ensure_all_started(:postgrex)
IO.puts("Postgrex #{Application.spec(:postgrex, :vsn)}")
for file <- ~w(cache.ex feed.ex standby.ex), do: Code.require_file(file, __DIR__)
ExUnit.start()

defmodule CacheLab.LiveTest do
  use ExUnit.Case
  alias CacheLab.{Cache, Feed, Standby}
  @opts [hostname: "127.0.0.1", username: "postgres", database: "postgres"]

  defp sql(conn, query, params \\ []), do: Postgrex.query!(conn, query, params).rows
  defp eventually(fun, n \\ 250)
  defp eventually(_, 0), do: flunk("condition never became true")

  defp eventually(fun, n) do
    unless fun.() do
      Process.sleep(20)
      eventually(fun, n - 1)
    end
  end

  defp catch_up(replica, floor) do
    eventually(fn ->
      [[lsn]] = sql(replica, "SELECT pg_last_wal_replay_lsn()::text")
      {:ok, pos} = Postgrex.ReplicationConnection.decode_lsn(lsn)
      pos >= floor
    end)
  end

  defp fill(cache, reader, key) do
    {:ok, ticket} = Cache.reserve(cache, key)
    Cache.publish(cache, ticket, Standby.load(reader, ticket))
  end

  test "keepalive cannot acknowledge an unprocessed commit" do
    {:ok, state} = Feed.init(self())
    state = %{state | applied: 80, xid: 7}
    {:noreply, [feedback], ^state} = Feed.handle_data(<<?k, 900::64, 0::64, 1>>, state)
    assert <<?r, 80::64, 80::64, 80::64, _::64, 0>> = feedback
  end

  test "a replacement database connection samples replay again" do
    epoch = make_ref()
    reader = Standby.connect([port: 5433] ++ @opts, epoch)
    ticket = %{key: {42, 42}, epoch: epoch, floor: 1}
    assert {:replayed, ^epoch, _, nil} = Standby.load(reader, ticket)
    [[pid]] = sql(reader.conn, "SELECT pg_backend_pid()")
    {:ok, admin} = Postgrex.start_link([port: 5433] ++ @opts)
    assert [[true]] == sql(admin, "SELECT pg_terminate_backend($1, 2000)", [pid])
    eventually(fn -> :atomics.get(reader.samples, 1) == 0 end)
    assert {:replayed, ^epoch, _, nil} = Standby.load(reader, ticket)
    assert Standby.probes(reader) == 2
  end

  test "the feed fences late, lagged and disconnected fills, including missing rows" do
    {:ok, primary} = Postgrex.start_link(@opts)
    {:ok, cache} = Cache.start_link(self(), 64)
    table = Cache.table(cache)
    assert :offline == Cache.reserve(cache, {1, 123})
    {:ok, feed} = Feed.start_link([reconnect_backoff: 100] ++ @opts, cache)
    assert_receive {:ready, epoch, slot, base}, 5000
    reader = Standby.connect([port: 5433] ++ @opts, epoch)
    replica = reader.conn
    catch_up(replica, base)
    assert {:ok, "keep"} == fill(cache, reader, {1, 234})
    assert {:ok, "other"} == fill(cache, reader, {2, 123})
    assert {:ok, nil} == fill(cache, reader, {1, 400})

    assert Standby.probes(reader) == 1
    IO.puts("Three cold reads shared one replay query.")
    {:ok, late} = Cache.reserve(cache, {1, 123})
    assert {:replayed, ^epoch, _, "old"} = old = Standby.load(reader, late)
    sql(replica, "SELECT pg_wal_replay_pause()")
    eventually(fn -> sql(replica, "SELECT pg_get_wal_replay_pause_state()") == [["paused"]] end)
    sql(primary, "BEGIN")
    sql(primary, "UPDATE kv SET payload='new' WHERE tenant=1 AND k=123")
    sql(primary, "INSERT INTO kv VALUES(1,400,'insert')")
    sql(primary, "COMMIT")
    assert_receive {:applied, xid, start, finish, keys}, 5000
    assert is_integer(xid) and base < start and start < finish
    assert Enum.sort(keys) == [{1, 123}, {1, 400}]
    assert :retry == Cache.publish(cache, late, old)
    assert :unproven == fill(cache, reader, {1, 123})
    # A cold key that shares a bucket is conservatively rejected. Another
    # bucket can still read safely from this same paused replica.
    touched = Enum.map(keys, &:erlang.phash2(&1, 64))
    collision = Enum.find(500..9999, &(:erlang.phash2({1, &1}, 64) in touched))
    unrelated = Enum.find(500..9999, &(:erlang.phash2({1, &1}, 64) not in touched))
    assert is_integer(collision) and is_integer(unrelated)
    assert :unproven == fill(cache, reader, {1, collision})
    assert {:ok, nil} == fill(cache, reader, {1, unrelated})
    assert :miss == Cache.read(table, {1, 400})
    assert {:hit, "keep"} == Cache.read(table, {1, 234})
    assert {:hit, "other"} == Cache.read(table, {2, 123})
    assert [["old"]] == sql(replica, "SELECT payload FROM kv WHERE tenant=1 AND k=123")
    IO.puts("Discarded delayed fill and refused lagged replica. Preserved other tenant and key.")
    sql(replica, "SELECT pg_wal_replay_resume()")
    catch_up(replica, finish)
    assert {:ok, "new"} == fill(cache, reader, {1, 123})
    assert {:ok, "insert"} == fill(cache, reader, {1, 400})
    assert {:ok, nil} == fill(cache, reader, {2, 401})
    sql(primary, "UPDATE kv SET tenant=2,k=401 WHERE tenant=1 AND k=400")
    assert_receive {:applied, _, _, moved, [{1, 400}, {2, 401}]}, 5000
    assert :miss == Cache.read(table, {1, 400})
    assert :miss == Cache.read(table, {2, 401})
    catch_up(replica, moved)
    {:ok, pending} = Cache.reserve(cache, {2, 401})
    fetched = Standby.load(reader, pending)
    sql(primary, "DELETE FROM kv WHERE tenant=1 AND k=123")
    assert_receive {:applied, _, _, deleted, [{1, 123}]}, 5000
    assert {:ok, "insert"} == Cache.publish(cache, pending, fetched)
    assert :miss == Cache.read(table, {1, 123})
    catch_up(replica, deleted)
    assert {:ok, nil} == fill(cache, reader, {1, 123})
    assert {:hit, nil} == Cache.read(table, {1, 123})
    IO.puts("Moved keys, inserts, deletes and cached absence passed.")
    sql(primary, "BEGIN")
    sql(primary, "DELETE FROM kv WHERE tenant=1 AND k=234")
    sql(primary, "ROLLBACK")
    sql(primary, "INSERT INTO kv SELECT 3,n,'bulk' FROM generate_series(1,4097) n")
    assert_receive {:applied, _, _, bulk, :all}, 5000
    refute_received {:applied, _, _, _, [{1, 234}]}
    assert :miss == Cache.read(table, {1, 234})
    catch_up(replica, bulk)
    assert {:ok, "keep"} == fill(cache, reader, {1, 234})
    # A bulk warmup waits for a transactional marker after reading its rows.
    # A racing WAL change cancels only the affected reservation.
    {:ok, changed} = Cache.reserve(cache, {3, 1})
    {:ok, stable} = Cache.reserve(cache, {3, 2})
    old_changed = Standby.load(reader, changed)
    old_stable = Standby.load(reader, stable)
    sql(primary, "UPDATE kv SET payload='later' WHERE tenant=3 AND k=1")
    marker = :crypto.strong_rand_bytes(16)
    sql(primary, "SELECT pg_logical_emit_message(true, 'cache_lab', $1::bytea)::text", [marker])
    assert_receive {:applied, _, _, update_pos, [{3, 1}]}, 5000
    assert_receive {:applied, _, _, marker_pos, []}, 5000
    assert_receive {:marker, ^marker, ^marker_pos}, 5000
    assert update_pos < marker_pos
    assert :retry == Cache.publish(cache, changed, old_changed)
    assert {:ok, "bulk"} == Cache.publish(cache, stable, old_stable)
    {:ok, after_marker} = Cache.reserve(cache, {3, 1})
    assert after_marker.floor == update_pos
    IO.puts("The warmup kept the untouched key and dropped the changed key.")
    sql(primary, "TRUNCATE kv")
    assert_receive {:applied, _, _, truncated, :all}, 5000
    catch_up(replica, truncated)
    assert :miss == Cache.read(table, {1, 234})
    assert :ets.info(table, :size) == 1
    assert {:ok, nil} == fill(cache, reader, {1, 234})
    {:ok, previous} = Cache.reserve(cache, {1, 123})
    delayed = Standby.load(reader, previous)

    eventually(fn ->
      [[point]] =
        sql(
          primary,
          "SELECT confirmed_flush_lsn::text FROM pg_replication_slots WHERE slot_name::text=$1",
          [slot]
        )

      {:ok, applied} = Postgrex.ReplicationConnection.decode_lsn(point)
      applied >= truncated
    end)

    assert [[true]] ==
             sql(
               primary,
               "SELECT pg_terminate_backend(active_pid) FROM pg_replication_slots WHERE slot_name::text=$1",
               [slot]
             )

    assert_receive {:offline, ^epoch}, 5000
    assert_receive {:ready, new_epoch, new_slot, _}, 5000
    assert epoch != new_epoch and slot != new_slot
    assert :retry == Cache.publish(cache, previous, delayed)
    assert :miss == Cache.read(table, {1, 234})
    sql(primary, "INSERT INTO kv VALUES(1,123,'back')")
    assert_receive {:applied, _, _, again, [{1, 123}]}, 5000
    catch_up(replica, again)
    {:ok, next} = Cache.reserve(cache, {1, 123})
    assert :wrong_epoch == Standby.load(reader, next)
    new_reader = Standby.connect([port: 5433] ++ @opts, new_epoch)
    assert {:ok, "back"} == Cache.publish(cache, next, Standby.load(new_reader, next))
    Process.unlink(feed)
    Process.exit(feed, :kill)
    assert_receive {:offline, ^new_epoch}, 5000
    assert :miss == Cache.read(table, {1, 123})
    assert :offline == Cache.reserve(cache, {1, 123})
    IO.puts("Truncate, slot acknowledgement, forced reconnect and feed death passed.")
  end
end
