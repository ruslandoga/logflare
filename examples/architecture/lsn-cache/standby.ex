defmodule CacheLab.Standby do
  @moduledoc """
  This lab connects directly to one known physical standby without a proxy.
  A new connection or feed epoch must start with no replay observation.
  """
  def connect(opts, epoch) do
    samples = :atomics.new(2, signed: false)
    reset = fn _conn -> :atomics.put(samples, 1, 0) end
    {:ok, conn} = Postgrex.start_link(Keyword.merge(opts, pool_size: 1, after_connect: reset))
    %{conn: conn, epoch: epoch, samples: samples}
  end

  def probes(reader), do: :atomics.get(reader.samples, 2)

  def load(%{epoch: epoch} = reader, %{epoch: epoch} = ticket) do
    # This single connection serializes probes. The next checkout can reuse
    # a lower bound only because it goes back to the same server and history.
    {:ok, result} =
      Postgrex.transaction(reader.conn, fn tx ->
        Postgrex.query!(tx, "SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ ONLY", [])
        known = :atomics.get(reader.samples, 1)
        pos = if known > 0 and known >= ticket.floor, do: known, else: probe(tx, reader)

        if is_integer(pos) and pos >= ticket.floor do
          {tenant, key} = ticket.key

          %{rows: rows} =
            Postgrex.query!(tx, "SELECT payload FROM kv WHERE tenant=$1 AND k=$2", [tenant, key])

          value =
            case rows do
              [] -> nil
              [[value]] -> value
            end

          {:replayed, epoch, pos, value}
        else
          :behind
        end
      end)

    result
  end

  def load(_, _), do: :wrong_epoch

  defp probe(tx, reader) do
    :atomics.add(reader.samples, 2, 1)

    %{rows: [[standby, replay]]} =
      Postgrex.query!(tx, "SELECT pg_is_in_recovery(), pg_last_wal_replay_lsn()::text", [])

    with true <- standby,
         true <- is_binary(replay),
         {:ok, pos} <- Postgrex.ReplicationConnection.decode_lsn(replay) do
      :atomics.put(reader.samples, 1, pos)
      pos
    else
      _ -> nil
    end
  end
end
