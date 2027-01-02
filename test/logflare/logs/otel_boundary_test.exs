defmodule Logflare.Logs.OtelBoundaryTest do
  use ExUnit.Case

  alias Opentelemetry.Proto.Metrics.V1.{
    Metric,
    ExponentialHistogram,
    ExponentialHistogramDataPoint,
    NumberDataPoint,
    Gauge,
    Sum,
    ResourceMetrics,
    ScopeMetrics
  }

  alias Logflare.Logs.{Otel, OtelMetric, OtelTrace, OtelLog}
  alias Opentelemetry.Proto.Common.V1.InstrumentationScope
  alias Opentelemetry.Proto.Resource.V1.Resource
  alias Opentelemetry.Proto.Trace.V1.{ResourceSpans, ScopeSpans, Span}
  alias Opentelemetry.Proto.Logs.V1.{ResourceLogs, ScopeLogs, LogRecord}

  defp roundtrip(%module{} = msg, converter) do
    converter.handle_batch([msg |> module.encode() |> module.decode()], nil)
  end

  defp metrics(data, r \\ nil, s \\ nil) do
    m = %Metric{name: "requests", data: data}

    roundtrip(
      %ResourceMetrics{resource: r, scope_metrics: [%ScopeMetrics{scope: s, metrics: [m]}]},
      OtelMetric
    )
  end

  test "zero_count and scale are independent, both bucket groups optional" do
    bucket = %ExponentialHistogramDataPoint.Buckets{offset: -1, bucket_counts: [2]}

    for scale <- [-2, 2],
        {pos, neg} <- [{bucket, nil}, {nil, bucket}, {nil, nil}, {bucket, bucket}] do
      n = 7 + 2 * Enum.count([pos, neg], & &1)

      p = %ExponentialHistogramDataPoint{
        scale: scale,
        zero_count: 7,
        count: n,
        positive: pos,
        negative: neg
      }

      [event, _] = metrics({:exponential_histogram, %ExponentialHistogram{data_points: [p, p]}})
      assert %{"scale" => ^scale, "zero_count" => 7, "count" => ^n} = event

      for {name, value} <- [{"positive", pos}, {"negative", neg}] do
        expected =
          if value,
            do: %{"offset" => -1, "bucket_counts" => [2]},
            else: %{"offset" => 0, "bucket_counts" => []}

        assert event[name] == expected
      end
    end
  end

  def on_rejection(_, measurements, meta, pid) do
    if self() == pid, do: send(pid, {measurements, meta})
  end

  test "reject only invalid numeric points, preserve zero" do
    key = make_ref()

    :ok =
      :telemetry.attach(
        key,
        [:logflare, :otel, :point_rejected],
        &__MODULE__.on_rejection/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(key) end)

    ps = [
      %NumberDataPoint{value: {:as_int, 0}},
      %NumberDataPoint{},
      %NumberDataPoint{value: {:as_double, 2.5}}
    ]

    for input <- [{:sum, %Sum{data_points: ps}}, {:gauge, %Gauge{data_points: ps}}] do
      assert Enum.map(metrics(input), & &1["value"]) == [0, 2.5]
      assert_received {%{count: 1}, %{reason: :invalid_number}}
      refute_received _
    end
  end

  test "omitted messages match empty messages for all signals" do
    inputs = fn r, s ->
      [
        metrics({:gauge, %Gauge{data_points: [%NumberDataPoint{value: {:as_int, 1}}]}}, r, s),
        roundtrip(
          %ResourceLogs{
            resource: r,
            scope_logs: [%ScopeLogs{scope: s, log_records: [%LogRecord{}]}]
          },
          OtelLog
        ),
        roundtrip(
          %ResourceSpans{resource: r, scope_spans: [%ScopeSpans{scope: s, spans: [%Span{}]}]},
          OtelTrace
        )
      ]
    end

    reference = inputs.(%Resource{}, %InstrumentationScope{})
    assert Enum.all?(reference, &match?([_ | _], &1))

    for {r, s} <- [{nil, nil}, {%Resource{}, nil}, {nil, %InstrumentationScope{}}],
        do: assert(inputs.(r, s) == reference)
  end

  test "nested service name wins when usable" do
    f = fn service -> Otel.resource_project(%{"service" => service, "service.name" => "flat"}) end
    assert f.(%{"name" => "nested"}) == "nested"
    for service <- ["scalar", nil, 42, %{"name" => ""}], do: assert(f.(service) == "flat")
    assert is_nil(Otel.resource_project(%{}))
  end

  test "the stable name survives display changes and a JSON round trip" do
    [m] = metrics({:gauge, %Gauge{data_points: [%NumberDataPoint{value: {:as_int, 1}}]}})

    for rendered <- ["requests 1", "value=1"] do
      copy = m |> Map.put("event_message", rendered) |> Jason.encode!() |> Jason.decode!()
      assert copy["metric_name"] == "requests"
      assert copy["event_message"] == rendered
    end
  end
end
