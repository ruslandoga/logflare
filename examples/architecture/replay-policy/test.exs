Application.ensure_all_started(:telemetry)
Code.require_file("replay.ex", __DIR__)
ExUnit.start()

defmodule DeliveryExample.ReplayTest do
  use ExUnit.Case
  alias DeliveryExample.{Replay, Copy}
  alias Logflare.LogEvent
  alias Logflare.Sources.Source
  alias Logflare.Backends.Spool.Encoder

  defp event(id, body),
    do: %LogEvent{valid: true, id: id, source_id: 1, body: body, ingested_at: DateTime.utc_now()}

  test "raw and preformatted messages render one ID, with an explicit fallback for unmarked v3" do
    source = %Source{id: 1, custom_event_message_keys: "message,id"}
    raw = event("x", %{"event_message" => "hello"})
    formatted = LogEvent.apply_custom_event_message(raw, source)

    for {data, format} <- [{raw, :raw}, {formatted, :formatted}] do
      bytes = Replay.encode([data], format)

      assert [{:ok, %{body: %{"event_message" => "hello | x"}}}] =
               Replay.replay(bytes, source, :quarantine)

      legacy = Encoder.encode_raw_chunk([data])
      assert [{:quarantine, "x"}] = Replay.replay(legacy, source, :quarantine)

      assert [{:ok, %{body: %{"event_message" => "hello | x"}}}] =
               Replay.replay(legacy, source, format)
    end
  end

  test "opt-in redaction runs before copying and encoding, ordinary drops stay at dispatch" do
    source = %Source{
      id: 1,
      transform_copy_fields_parsed: [%{from_path: ["metadata", "secret"], to_path: ["copied"]}],
      transform_drop_fields_parsed: [["metadata", "late"]]
    }

    data =
      event("x", %{
        "metadata" => %{
          "secret" => "sensitive",
          "late" => 123,
          "users" => [%{"email" => "private", "id" => 1}]
        }
      })

    [original] = Replay.prepare([data], source, %{2 => [["metadata", "secret"]]})
    assert original.body["copied"] == "sensitive"

    [safe] =
      Replay.prepare([data], source, %{
        1 => [["metadata", "secret"], ["metadata", "users", "email"]]
      })

    bytes = Encoder.encode_raw_chunk([safe])
    refute String.contains?(bytes, ["sensitive", "private"])
    assert safe.body == %{"metadata" => %{"late" => 123, "users" => [%{"id" => 1}]}}
    assert {:ok, result} = LogEvent.transform_cached(safe, source, nil)
    refute Map.has_key?(result.body["metadata"], "late")
    assert_raise ArgumentError, fn -> Replay.prepare([data], source, %{1 => [["id"]]}) end
  end

  test "attachment failures leave a healthy sink available and only spool reports retry" do
    target = %Source{id: 2, name: "target", token: :sink}
    a = event("a", %{})
    b = event("b", %{})
    invalid = %{a | id: "bad", valid: false}

    for {origin, status} <- [{:spool, :retry}, {:direct, :ok}] do
      send_copy = fn
        :broken, _ ->
          {:error, :offline}

        dest, copy ->
          send(self(), {dest, copy.id, copy.source_id, copy.via_rule_id})
          :ok
      end

      assert {^status, %{accepted: 2, rejected: 1, failures: [_, _]}} =
               Copy.deliver([a, invalid, b], 7, target, [:broken, :healthy], origin, send_copy)

      for id <- ["a", "b"], dest <- [:system, :healthy], do: assert_received({^dest, ^id, 2, 7})
      refute_received {_, "bad", _, _}
    end
  end

  test "a failed system handoff stops this target and bypasses its attachments" do
    send_copy = fn dest, copy ->
      send(self(), {dest, copy.id})
      {:error, :offline}
    end

    assert {:retry, %{accepted: 0, failures: [{:system, "a", :offline}]}} =
             Copy.deliver(
               [event("a", %{}), event("b", %{})],
               7,
               %Source{id: 2},
               [:attached],
               :spool,
               send_copy
             )

    assert_received {:system, "a"}
    refute_received {:system, "b"}
    refute_received {:attached, _}
  end
end
