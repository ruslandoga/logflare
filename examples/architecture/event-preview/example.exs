Code.require_file("event_preview.ex", __DIR__)

defmodule Logflare.Examples.PreviewFixture do
  alias Logflare.Backends.Backend
  alias Logflare.LogEvent
  alias Logflare.Lql.Parser
  alias Logflare.Rules.Rule
  alias Logflare.Sources.Source

  def sample do
    %LogEvent{
      valid: true,
      source_id: 1,
      body: %{"event_message" => "checkout", "metadata" => %{"tier" => "gold", "debug" => true}}
    }
  end

  def config do
    {:ok, drop_filters} = Parser.parse("m.plan:drop")
    {:ok, gold_filters} = Parser.parse("m.plan:gold")

    %{
      source: %Source{
        id: 1,
        user_id: 4,
        validate_schema: false,
        name: "checkout",
        transform_copy_fields: "m.tier:m.plan",
        transform_drop_fields: "m.debug",
        drop_lql_string: "m.plan:drop",
        drop_lql_filters: drop_filters,
        labels: "__LF_ONLY_DEFAULT_BACKENDS=m.internal",
        default_ingest_backend_enabled?: true
      },
      schema: :disabled,
      compiled: nil,
      system: nil,
      default_ids: [20],
      attached_ids: [20, 30],
      backends: %{
        20 => %Backend{id: 20, type: :webhook, default_ingest?: true},
        30 => %Backend{id: 30, type: :webhook, consolidated_ingest?: true}
      },
      rules: [%Rule{id: 42, source_id: 1, backend_id: 30, lql_filters: gold_filters}]
    }
  end
end

if "--show" in System.argv() do
  alias Logflare.Examples.EventPreview
  alias Logflare.Examples.PreviewFixture

  IO.inspect(EventPreview.run(PreviewFixture.sample(), PreviewFixture.config()),
    charlists: :as_lists
  )
end
