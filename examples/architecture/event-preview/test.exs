Code.require_file("example.exs", __DIR__)

ExUnit.start()
{:ok, _} = Application.ensure_all_started(:mimic)
{:ok, _} = Application.ensure_all_started(:telemetry)

for module <- [
      Logflare.Backends.Adaptor,
      Logflare.Backends.Cache,
      Logflare.Backends.IngestEventQueue,
      Logflare.Backends.SystemBackend,
      Logflare.EnrichmentRules.Cache,
      Logflare.Rules.Cache,
      Logflare.SingleTenant,
      Logflare.Sources.Cache,
      Logflare.Sources.Counters,
      Logflare.Sources.Source.RateSampler,
      Logflare.SystemMetrics.AllLogsLogged
    ] do
  Mimic.copy(module)
end

defmodule Logflare.Examples.EventPreviewTest do
  use ExUnit.Case
  use Mimic

  alias GoogleApi.BigQuery.V2.Model.TableFieldSchema
  alias GoogleApi.BigQuery.V2.Model.TableSchema
  alias Logflare.Backends
  alias Logflare.Examples.EventPreview
  alias Logflare.Examples.PreviewFixture
  alias Logflare.Sources.Source.RateSampler
  alias Logflare.Sources.SourceRouter.RulesTree

  setup do
    %{event: PreviewFixture.sample(), config: PreviewFixture.config()}
  end

  test "a copied field can drop the event before dispatch", %{event: event, config: config} do
    sample = put_in(event.body["metadata"]["tier"], "drop")

    assert %{
             status: :dropped,
             reason: :drop_lql,
             paths: [],
             matching_rules: :not_evaluated,
             changes: [added: ["metadata", "plan"]]
           } = EventPreview.run(sample, config)
  end

  test "a future timestamp stops evaluation", %{event: event, config: config} do
    future = System.system_time(:microsecond) + Backends.max_future_event_us() + 60_000_000
    sample = put_in(event.body["timestamp"], future)

    assert %{status: :dropped, reason: :future_timestamp, paths: []} =
             EventPreview.run(sample, config)
  end

  test "opting out of defaults preserves an explicit link to the same backend", %{
    event: event,
    config: config
  } do
    config = put_in(config.source.default_ingest_backend_enabled?, false)
    report = EventPreview.run(event, config)
    assert {:attached, 20, :selected} in report.paths
    refute {:account_default, 20, :selected} in report.paths
  end

  test "the matching rule stays visible when a directive blocks its destination", %{
    event: event,
    config: config
  } do
    sample = put_in(event.body["metadata"]["internal"], true)
    report = EventPreview.run(sample, config)
    assert report.matching_rules == [42]
    assert {:account_default, 20, :selected} in report.paths
    assert {:attached, 30, :only_default} in report.paths
    assert {{:rule, 42}, 30, :only_default} in report.paths

    string = put_in(sample.body["metadata"]["internal"], "true")
    assert {:attached, 30, :selected} in EventPreview.run(string, config).paths
  end

  test "disabled, unavailable and missing inputs produce distinct explanations", %{
    event: event,
    config: config
  } do
    disabled = put_in(config.backends[30].enabled, false)
    assert {{:rule, 42}, 30, :disabled} in EventPreview.run(event, disabled).paths

    missing = %{config | backends: Map.delete(config.backends, 30)}
    assert {{:rule, 42}, 30, :unknown} in EventPreview.run(event, missing).paths

    kv = put_in(config.source.transform_key_values, "m.tier:m.name")

    assert %{status: :unknown, reason: :key_values_required, paths: []} =
             EventPreview.run(event, kv)

    assert %{status: :unknown, reason: :enrichment_rules_required} =
             EventPreview.run(event, %{config | compiled: :unknown})
  end

  test "the supplied schema can reject a copied field before routing", %{
    event: event,
    config: config
  } do
    config = put_in(config.source.validate_schema, true)

    assert %{status: :unknown, reason: :schema_required} =
             EventPreview.run(event, %{config | schema: :unknown})

    plan = %TableFieldSchema{name: "plan", type: "INTEGER", mode: "NULLABLE"}

    metadata = %TableFieldSchema{
      name: "metadata",
      type: "RECORD",
      mode: "NULLABLE",
      fields: [plan]
    }

    config = %{config | schema: %TableSchema{fields: [metadata]}}

    assert %{status: :rejected, reason: :schema_mismatch, paths: []} =
             EventPreview.run(event, config)
  end

  test "a routed copy gets the drop filter again after the message changes", %{
    event: event,
    config: config
  } do
    {:ok, filters} = Logflare.Lql.Parser.parse("event_message:blocked")

    source = %{
      config.source
      | drop_lql_string: "event_message:blocked",
        drop_lql_filters: filters,
        custom_event_message_keys: "id"
    }

    report = EventPreview.run(%{event | id: "blocked"}, %{config | source: source})
    assert {:changed, ["event_message"]} in report.changes
    assert {:attached, 30, :selected} in report.paths
    assert {{:rule, 42}, 30, :drop_lql} in report.paths
  end

  test "preview paths agree with recorded queue handoffs from real ingestion", %{
    event: event,
    config: config
  } do
    report = EventPreview.run(event, config)
    assert report.status == :kept
    assert report.changes == [removed: ["metadata", "debug"], added: ["metadata", "plan"]]
    refute inspect(report) =~ "gold"

    record_handoffs(config)
    assert {:ok, 1} = Backends.ingest_logs([event], config.source)
    predicted = for {via, target, :selected} <- report.paths, do: {via, target}

    assert predicted == [
             {:system, :legacy},
             {:account_default, 20},
             {:attached, 30},
             {{:rule, 42}, 30}
           ]

    for {via, destination} <- predicted do
      rule =
        case via do
          {:rule, id} -> id
          _ -> nil
        end

      id = if destination == :legacy, do: nil, else: destination
      assert_receive {:handoff, ^id, ^rule}
    end

    refute_received {:handoff, _, _}
  end

  # Only this test runs the live path. All lookups and delivery effects stay in this VM.
  defp record_handoffs(config) do
    start_supervised!({Registry, keys: :unique, name: Backends.SourceRegistry})

    {:ok, _} =
      Registry.register(Backends.SourceRegistry, {config.source.id, Backends.SourceSup}, :ready)

    stub(Backends.SystemBackend, :lookup_system_default_backend, fn _ -> nil end)
    stub(Logflare.SingleTenant, :backend_type, fn -> :bigquery end)
    stub(Logflare.EnrichmentRules.Cache, :compiled_by_source_id, fn _ -> nil end)
    stub(Logflare.Sources.Cache, :get_by_id, fn _ -> config.source end)

    stub(Backends.Cache, :list_backends, fn _ ->
      Enum.map(config.attached_ids, &config.backends[&1])
    end)

    stub(Backends.Cache, :list_default_ingest_backends, fn _ ->
      Enum.map(config.default_ids, &config.backends[&1])
    end)

    stub(Backends.Cache, :get_backend, fn id -> config.backends[id] end)

    stub(Logflare.Rules.Cache, :rules_tree_by_source_id, fn _ -> RulesTree.build(config.rules) end)

    stub(Logflare.Rules.Cache, :get_rules, fn ids ->
      Enum.filter(config.rules, &(&1.id in ids))
    end)

    stub(Backends.Adaptor, :exports?, fn _, :pre_ingest, 3 -> false end)
    stub(RateSampler, :bump, fn _, _ -> :ok end)
    stub(RateSampler, :rate, fn _ -> 10 end)
    stub(Logflare.Sources.Counters, :increment, fn _, _ -> :ok end)
    stub(Logflare.SystemMetrics.AllLogsLogged, :increment, fn _, _ -> :ok end)

    stub(Backends.IngestEventQueue, :add_to_table, fn {_, id}, [event] ->
      send(self(), {:handoff, id, event.via_rule_id})
      :ok
    end)
  end
end
