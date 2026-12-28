defmodule Logflare.Backends.Spool.ConsumerPipeline.SegmentBudget do
  @moduledoc false
  alias Logflare.Backends.Spool.SpoolAck

  @bytes 1
  @failures 2

  def new do
    ref = :atomics.new(2, signed: true)
    require_probe(ref)
    ref
  end

  def require_probe(ref), do: :atomics.add(ref, @failures, 1)
  def probe_required?(ref), do: :atomics.get(ref, @failures) > 0

  # Only the background fetch task calls this. A failure that arrives
  # during the probe must invalidate the earlier successful check.
  def admitted?(ref, probe) do
    case :atomics.get(ref, @failures) do
      0 -> true
      failures -> probe.() and :atomics.compare_exchange(ref, @failures, failures, 0) == :ok
    end
  end

  def used(ref), do: :atomics.get(ref, @bytes)
  def full?(_ref, :infinity), do: false
  def full?(ref, limit), do: used(ref) >= limit

  # The producer is the sole reserver. Other processes can only give bytes back.
  def reserve(ref, segments, demand, limit) do
    outstanding = used(ref)

    {count, bytes} =
      segments
      |> Enum.take(demand)
      |> Enum.reduce_while({0, 0}, fn segment, {count, pending} ->
        total = pending + byte_size(segment)

        if limit == :infinity or (count == 0 and outstanding == 0) or outstanding + total <= limit do
          {:cont, {count + 1, total}}
        else
          {:halt, {count, pending}}
        end
      end)

    if count > 0, do: :atomics.add(ref, @bytes, bytes)
    Enum.split(segments, count)
  end

  def settle(successful, failed) do
    Enum.each(failed, fn data ->
      if ref = data[:in_flight_ref], do: require_probe(ref)
      SpoolAck.abandon(data[:handle])
    end)

    for data <- successful ++ failed, ref = data[:in_flight_ref] do
      :atomics.sub(ref, @bytes, Map.get(data, :bytes, 0))
    end

    successful
    |> Enum.frequencies_by(& &1[:handle])
    |> Enum.each(fn {handle, count} -> SpoolAck.ack(handle, count) end)
  end
end
