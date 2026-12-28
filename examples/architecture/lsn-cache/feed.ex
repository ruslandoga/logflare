defmodule CacheLab.Feed do
  @moduledoc """
  A temporary pgoutput stream for the lab's public.kv table.
  A new slot starts a fresh epoch. The listener must drop its old cache.
  """
  use Postgrex.ReplicationConnection

  @key_limit 4096
  @pg_epoch DateTime.to_unix(~U[2000-01-01 00:00:00Z], :microsecond)

  def start_link(db_opts, listener) do
    opts = Keyword.merge(db_opts, auto_reconnect: true, sync_connect: false)
    Postgrex.ReplicationConnection.start_link(__MODULE__, listener, opts)
  end

  @impl true
  def init(listener), do: {:ok, empty(listener)}

  defp empty(listener) do
    %{
      listener: listener,
      epoch: nil,
      applied: 0,
      boundary: nil,
      marker: nil,
      oid: nil,
      xid: nil,
      keys: [],
      count: 0
    }
  end

  @impl true
  def handle_connect(state) do
    slot = "cache_lab_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    {:query, "CREATE_REPLICATION_SLOT #{slot} TEMPORARY LOGICAL pgoutput NOEXPORT_SNAPSHOT",
     state}
  end

  @impl true
  def handle_result([%Postgrex.Result{rows: [[slot, point, nil, "pgoutput"]]}], state) do
    {:ok, lsn} = Postgrex.ReplicationConnection.decode_lsn(point)
    epoch = make_ref()
    :ok = GenServer.call(state.listener, {:connected, self(), epoch, slot, lsn})

    sql =
      "START_REPLICATION SLOT #{slot} LOGICAL #{point} (proto_version '1', publication_names 'cache_pub', messages 'true')"

    {:stream, sql, [], %{state | epoch: epoch, applied: lsn}}
  end

  def handle_result(%Postgrex.Error{} = error, _state), do: raise(error)

  @impl true
  def handle_disconnect(state) do
    if state.epoch, do: GenServer.call(state.listener, {:disconnected, state.epoch})
    {:noreply, empty(state.listener)}
  end

  @impl true
  def handle_data(<<?k, _wal_end::64, _clock::64, reply>>, state) do
    # The server can be far ahead of an open transaction or a slow listener.
    feedback = if reply == 1, do: [status(state.applied)], else: []
    {:noreply, feedback, state}
  end

  def handle_data(<<?w, _start::64, _wal_end::64, _clock::64, data::binary>>, state),
    do: event(data, state)

  def handle_data(_, _state), do: {:disconnect, "unexpected end of pgoutput stream"}

  defp event(<<?B, final::64, ts::64, xid::32>>, %{xid: nil} = state),
    do: {:noreply, %{state | xid: xid, boundary: {final, ts}, marker: nil, keys: [], count: 0}}

  defp event(
         <<?C, 0, commit::64, finish::64, ts::64>>,
         %{xid: xid, boundary: {commit, ts}} = state
       )
       when is_integer(xid) and finish > state.applied and finish > commit do
    keys = if state.keys == :all, do: :all, else: state.keys |> Enum.reverse() |> Enum.uniq()
    :ok = GenServer.call(state.listener, {:commit, state.epoch, xid, commit, finish, keys})

    if state.marker,
      do: GenServer.call(state.listener, {:marker, state.epoch, state.marker, finish})

    {:noreply, [status(finish)], %{state | applied: finish, xid: nil, keys: []}}
  end

  defp event(<<tag, _::binary>>, _state) when tag in [?B, ?C],
    do: {:disconnect, "unexpected transaction boundary"}

  defp event(
         <<?R, oid::32, "public", 0, "kv", 0, ?f, 3::16, _, "tenant", 0, 23::32, _::32, _, "k", 0,
           23::32, _::32, _, "payload", 0, 25::32, _::32>>,
         state
       ),
       do: {:noreply, %{state | oid: oid}}

  defp event(<<?R, _::binary>>, state), do: {:noreply, %{state | oid: nil, keys: :all}}
  defp event(_, %{xid: nil}), do: {:disconnect, "change outside a transaction"}

  defp event(
         <<?M, 1, _lsn::64, "cache_lab", 0, 16::32, marker::binary-size(16)>>,
         %{marker: nil} = state
       ),
       do: {:noreply, %{state | marker: marker}}

  defp event(_, %{keys: :all} = state), do: {:noreply, state}

  defp event(<<op, oid::32, tuple::binary>>, %{oid: oid} = state) when op in [?I, ?U, ?D] do
    case change(op, tuple) do
      {:ok, changed} when state.count + length(changed) <= @key_limit ->
        keys = Enum.reverse(changed, state.keys)
        {:noreply, %{state | keys: keys, count: state.count + length(changed)}}

      _ ->
        {:noreply, %{state | keys: :all}}
    end
  end

  # Truncate, schema changes and unrecognized messages invalidate the whole cache.
  defp event(_, state), do: {:noreply, %{state | keys: :all}}

  defp change(?U, <<?O, data::binary>>) do
    with {:ok, old, <<?N, rest::binary>>} <- row(data),
         {:ok, new, <<>>} <- row(rest) do
      {:ok, [old, new]}
    end
  end

  defp change(op, <<tag, data::binary>>) when {op, tag} in [{?I, ?N}, {?D, ?O}] do
    with {:ok, key, <<>>} <- row(data), do: {:ok, [key]}
  end

  defp change(_, _), do: :all

  defp row(
         <<3::16, ?t, n::32, tenant::binary-size(n), ?t, m::32, key::binary-size(m),
           data::binary>>
       ) do
    with {tenant, ""} <- Integer.parse(tenant),
         {key, ""} <- Integer.parse(key),
         {:ok, rest} <- skip_payload(data) do
      {:ok, {tenant, key}, rest}
    end
  end

  defp row(_), do: :all

  defp skip_payload(<<?t, size::32, _::binary-size(size), rest::binary>>), do: {:ok, rest}
  defp skip_payload(<<tag, rest::binary>>) when tag in [?n, ?u], do: {:ok, rest}
  defp skip_payload(_), do: :all

  defp status(lsn) do
    now = System.os_time(:microsecond) - @pg_epoch
    <<?r, lsn::64, lsn::64, lsn::64, now::signed-64, 0>>
  end
end
