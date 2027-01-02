defmodule Logflare.Backends.IngestEventQueue.QueueJanitorTest do
  use ExUnit.Case, async: false
  use Mimic

  import ExUnit.CaptureLog

  alias Logflare.Backends.IngestEventQueue
  alias Logflare.Backends.IngestEventQueue.QueueJanitor

  setup :verify_on_exit!

  test "reports only the events still available to drop after a concurrent drain" do
    for key <- [{1, 2}, {:consolidated, 2}] do
      log = capture_drop(key, {:ok, 2})
      assert log =~ "dropping 2 events"
      assert log =~ "ingest_drop_count=2 "
    end
  end

  test "does not report event loss when the queue is empty or gone" do
    for result <- [{:ok, 0}, {:error, :not_initialized}] do
      refute capture_drop({1, 2}, result) =~ "ingest_drop_count="
    end
  end

  defp capture_drop(queues_key, result) do
    state = %{
      source_id: 1,
      source_token: "test",
      backend_id: 2,
      max: 90,
      purge_ratio: 0.1,
      consolidated?: match?({:consolidated, _}, queues_key),
      consolidated_key: queues_key
    }

    key = Tuple.insert_at(queues_key, 2, self())

    IngestEventQueue
    |> expect(:list_queues, fn ^queues_key -> [key] end)
    |> expect(:truncate_recent, fn ^queues_key, 0 -> :ok end)
    |> expect(:get_table_size, fn ^key -> 100 end)
    |> expect(:drop_pending, fn ^key, 10 -> result end)

    capture_log([metadata: [:ingest_drop_count], format: "$metadata$message"], fn ->
      QueueJanitor.do_drop(state, %{avg: 120})
    end)
  end
end
