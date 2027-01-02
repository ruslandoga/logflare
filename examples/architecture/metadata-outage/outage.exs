defmodule MetadataOutage do
  def finish(ids, successes, failures, io) do
    with :ok <- io.confirm.(successes),
         :ok <- io.retry.(failures) do
      tags = Map.merge(optional_metadata(io.lookup), ids)
      io.report.(length(successes), tags)
    end
  end

  defp optional_metadata(lookup) do
    case lookup.() do
      {:ok, tags} when is_map(tags) -> tags
      _ -> %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  def await_read(deadline, read, now, sleep) do
    remaining = deadline - now.()

    if remaining <= 0 do
      :timeout
    else
      result = read.(remaining)
      left = deadline - now.()

      case result do
        _ when left < 0 ->
          :timeout

        {:error, :database_unavailable} when left > 0 ->
          sleep.(min(100, left))
          await_read(deadline, read, now, sleep)

        {:error, :database_unavailable} ->
          :timeout

        value ->
          value
      end
    end
  end
end
