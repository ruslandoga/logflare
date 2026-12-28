defmodule DeliveryExample.Replay do
  @moduledoc """
  Prototype format marker on the existing version 3 envelope.
  The explicit fallback must be chosen for each unmarked backlog.
  """
  alias Logflare.LogEvent
  alias Logflare.Logs.DispatchTransforms
  alias Logflare.Backends.Spool.Encoder

  # Policies are scoped by source ID. Only metadata paths are eligible.
  def prepare(events, source, policies) do
    paths = Map.get(policies, source.id, [])

    unless Enum.all?(paths, fn
             ["metadata", _ | _] = path -> Enum.all?(path, &(is_binary(&1) and &1 != ""))
             _ -> false
           end),
           do: raise(ArgumentError, "invalid redaction path")

    events
    |> Enum.map(fn event ->
      body = Enum.reduce(paths, event.body, fn path, acc -> remove(acc, path) end)
      LogEvent.replace_body(event, body)
    end)
    |> DispatchTransforms.apply_pre_spool(source)
  end

  defp remove(values, path) when is_list(values), do: Enum.map(values, &remove(&1, path))
  defp remove(map, [key]) when is_map(map), do: Map.delete(map, key)

  defp remove(map, [key | rest]) when is_map(map) and is_map_key(map, key),
    do: Map.update!(map, key, &remove(&1, rest))

  defp remove(other, _), do: other

  # Reuse the real encoder for all fields. Production would write this marker
  # in encode_raw/1 directly to avoid the extra decode/encode.
  def encode(events, format) when format in [:raw, :formatted] do
    <<count::32, etf::binary>> = Encoder.encode_raw_chunk(events)

    tagged =
      etf
      |> :erlang.binary_to_term([:safe])
      |> Enum.map(&Map.put(&1, :message_format, format))
      |> :erlang.term_to_binary()

    <<count::32, tagged::binary>>
  end

  def replay(<<count::32, etf::binary>>, source, legacy_policy) do
    records = :erlang.binary_to_term(etf, [:safe])
    if length(records) != count, do: raise(ArgumentError, "incorrect frame count")

    Enum.map(records, fn record ->
      event = LogEvent.make_from_spool(record, source)

      case Map.get(record, :message_format, legacy_policy) do
        :raw -> {:ok, LogEvent.apply_custom_event_message(event, source)}
        :formatted -> {:ok, event}
        _ -> {:quarantine, record.id}
      end
    end)
  end
end

defmodule DeliveryExample.Copy do
  @moduledoc "Handles one matched target per call. Rule matching stays in SourceRouter."
  alias Logflare.Logs.DispatchTransforms

  def deliver(events, rule_id, sink, attachments, origin, send_copy)
      when origin in [:spool, :direct] do
    copies =
      for event <- events, is_nil(event.via_rule_id) do
        %{
          event
          | source_id: sink.id,
            source_name: sink.name,
            source_uuid: sink.token,
            via_rule_id: rule_id
        }
      end

    {accepted, rejected} =
      copies |> DispatchTransforms.apply_pre_spool(sink) |> DispatchTransforms.apply_all(sink)

    result =
      Enum.reduce_while(
        accepted,
        %{accepted: 0, rejected: length(rejected), failures: []},
        fn event, acc ->
          case send_copy.(:system, event) do
            :ok ->
              failed =
                for backend <- attachments,
                    {:error, reason} <- [send_copy.(backend, event)],
                    do: {backend, event.id, reason}

              {:cont, %{acc | accepted: acc.accepted + 1, failures: failed ++ acc.failures}}

            {:error, reason} ->
              {:halt, %{acc | failures: [{:system, event.id, reason} | acc.failures]}}
          end
        end
      )

    case {origin, result.failures} do
      {:spool, [_ | _]} -> {:retry, result}
      _ -> {:ok, result}
    end
  end
end
