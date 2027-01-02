defmodule Logflare.Logs.BatchTransformsTest do
  use ExUnit.Case, async: false
  import Mimic
  alias Logflare.Sources.Source
  alias Logflare.LogEvent
  alias Logflare.Logs.DispatchTransforms

  test "copies and key-value enrichment tolerate non-map parents and preserve false and zero" do
    stub(Logflare.KeyValues.Cache, :lookup_cached, fn _, key, _ -> {:ok, "looked up " <> key} end)
    rule = %{from_path: ["tenant", "id"], to_path: ["copy"]}

    source = %Source{
      user_id: 1,
      transform_copy_fields_parsed: [rule],
      transform_key_values_parsed: [%{rule | to_path: ["added"]}]
    }

    events =
      for tenant <- ["bad", [1], nil, %{"id" => false}, %{"id" => 0}, %{"id" => "valid"}] do
        %LogEvent{valid: true, body: %{"tenant" => tenant}}
      end

    results =
      for event <- DispatchTransforms.apply_pre_spool(events, source) do
        assert {:ok, transformed} = LogEvent.transform_cached(event, source, nil)
        {transformed.body["copy"], transformed.body["added"]}
      end

    assert results == [
             {nil, nil},
             {nil, nil},
             {nil, nil},
             {false, "looked up false"},
             {0, "looked up 0"},
             {"valid", "looked up valid"}
           ]
  end

  test "replay compiles the expression once across 100 events, skips compiled sources" do
    source = %Source{custom_event_message_keys: "message,id,m.name"}
    prepared = Source.parse_custom_event_message_keys(source)

    event = %LogEvent{
      valid: true,
      id: "1",
      via_rule_id: 3,
      body: %{"message" => "hi", "metadata" => %{"name" => "A"}}
    }

    events = List.duplicate(event, 100)
    mfa = {Warpath.Expression, :compile, 1}
    :erlang.trace_pattern(mfa, true, [:local, :call_count])

    try do
      {rendered, []} = DispatchTransforms.apply_all(events, source)
      assert {:call_count, 1} = :erlang.trace_info(mfa, :call_count)
      assert {^rendered, []} = DispatchTransforms.apply_all(events, prepared)
      assert {:call_count, 1} = :erlang.trace_info(mfa, :call_count)
      assert Enum.all?(rendered, &(&1.body["event_message"] == ~s(hi | 1 | "A")))
    after
      :erlang.trace_pattern(mfa, false, [:local, :call_count])
    end
  end
end
