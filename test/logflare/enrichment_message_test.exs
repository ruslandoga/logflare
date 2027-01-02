defmodule Logflare.EnrichmentMessageTest do
  use ExUnit.Case, async: true
  alias Logflare.EnrichmentRules.EnrichmentRule

  defp set_field(path) do
    EnrichmentRule.changeset(%EnrichmentRule{}, %{
      source_id: 1,
      conditions: [%{"path" => "message", "predicate" => "exists"}],
      set_fields: %{path => "new text"}
    })
  end

  test "rules cannot replace the message under either top-level name" do
    for path <- ["message", "message.child", "event_message", " message "] do
      changeset = set_field(path)
      refute changeset.valid?
      assert {"cannot set reserved field: " <> ^path, _} = changeset.errors[:set_fields]
    end
  end

  test "rules may read the message and write nested metadata" do
    for path <- ["m.message", "metadata.message", "other.message"] do
      assert set_field(path).valid?
    end
  end
end
