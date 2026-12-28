defmodule Logflare.LogEvent.RawSignalTest do
  use ExUnit.Case, async: true
  alias Logflare.LogEvent.TypeDetection

  test "explicit metadata and strong signal pairs" do
    for field <- ["metric_name", "metric"] do
      assert :metric == TypeDetection.detect(%{field => "x", "value" => 0})
      assert :log == TypeDetection.detect(%{field => "x"})
    end

    for duration <- [0, "42", 1.25], key <- ~w(duration duration_ms duration_us duration_ns) do
      p = %{"trace_id" => "a", "span_id" => "b", key => duration}
      assert :trace == TypeDetection.detect(p)
      assert :log == TypeDetection.detect(Map.delete(p, "span_id"))
      assert :log == TypeDetection.detect(Map.put(p, "metadata", %{"type" => "log"}))
    end
  end
end
