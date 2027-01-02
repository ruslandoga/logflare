defmodule Logflare.RecordUsages.Cache do
  @moduledoc """
  Holds the latest UTC Unix second for each resource on this node.
  The supervised process owns the table. Requests update it directly and
  never wait for a worker or for a database write.
  """

  use GenServer

  @type key :: {module(), pos_integer()}
  @type snapshot :: [{key(), integer()}]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(__MODULE__, [:named_table, :public, read_concurrency: true, write_concurrency: :auto])

    {:ok, nil}
  end

  @spec record(key(), integer()) :: :ok
  def record(key, timestamp) do
    keep_latest(key, timestamp)
  rescue
    # Usage is best effort. Authentication must work while the owner restarts.
    ArgumentError -> :ok
  end

  defp keep_latest(key, timestamp) do
    case :ets.lookup(__MODULE__, key) do
      [{_, previous}] when previous >= timestamp ->
        :ok

      [] ->
        if :ets.insert_new(__MODULE__, {key, timestamp}),
          do: :ok,
          else: keep_latest(key, timestamp)

      [row] ->
        # A flush or another request may already have replaced the observed row.
        case :ets.select_replace(__MODULE__, [{row, [], [{:const, {key, timestamp}}]}]) do
          1 -> :ok
          0 -> keep_latest(key, timestamp)
        end
    end
  end

  @spec snapshot() :: snapshot()
  def snapshot, do: :ets.tab2list(__MODULE__)

  @spec acknowledge(snapshot()) :: :ok
  def acknowledge(entries) do
    # A newer timestamp for the same key still needs to be flushed.
    Enum.each(entries, &:ets.delete_object(__MODULE__, &1))
  end

  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(__MODULE__)
    :ok
  end

  def stats do
    case :ets.info(__MODULE__) do
      :undefined -> nil
      info -> %{rows: info[:size], bytes: info[:memory] * :erlang.system_info(:wordsize)}
    end
  end
end
