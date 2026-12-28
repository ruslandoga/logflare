defmodule StripedIngest.Ingest do
  @moduledoc """
  One receipt covers a request. Hold only tokens for accepted copies and
  prepared chunks for backpressure. The caller owns this value.
  """
  alias StripedIngest.Writer
  defstruct waiting: [], pending: %{}, rejected: []

  def submit(input, transform, destinations) do
    {groups, rejected} =
      Enum.reduce(input, {%{}, []}, fn raw, {groups, rejected} = state ->
        case transform.(raw) do
          :drop -> state
          {:error, reason} -> {groups, [{nil, raw, reason} | rejected]}
          {:ok, row} -> group(row, Enum.uniq_by(destinations.(row), & &1.key), state)
        end
      end)

    Enum.reduce(groups, %__MODULE__{rejected: rejected}, fn {route, entries}, receipt ->
      put_chunks(receipt, route, Writer.chunks(route, Enum.reverse(entries)))
    end)
  end

  defp group(row, [], {groups, rejected}), do: {groups, [{nil, row, :no_destination} | rejected]}

  defp group(row, routes, state) do
    size = if is_binary(row), do: byte_size(row), else: :erlang.external_size(row)

    Enum.reduce(routes, state, fn route, {groups, rejected} ->
      if size in 1..route.bytes do
        entry = {row, size, make_ref()}
        {Map.update(groups, route, [entry], &[entry | &1]), rejected}
      else
        {groups, [{route.key, row, :invalid_size} | rejected]}
      end
    end)
  end

  def retry(%__MODULE__{} = receipt) do
    Enum.reduce(receipt.waiting, %{receipt | waiting: []}, fn {route, chunks, _}, acc ->
      put_chunks(acc, route, chunks)
    end)
  end

  defp put_chunks(receipt, _, []), do: receipt

  defp put_chunks(receipt, route, [chunk | rest] = remaining) do
    case StripedIngest.StripedBuffer.put_batch(route.buffer, chunk) do
      :ok ->
        pending =
          Enum.reduce(chunk, receipt.pending, fn {_, _, token}, acc ->
            Map.put(acc, token, route.key)
          end)

        put_chunks(%{receipt | pending: pending}, route, rest)

      {:error, reason} ->
        %{receipt | waiting: [{route, remaining, reason} | receipt.waiting]}
    end
  end

  # A flush may include other requests. Foreign or repeated tokens do nothing.
  def settle(receipt, {:ok, tokens}), do: %{receipt | pending: Map.drop(receipt.pending, tokens)}
  def settle(receipt, _), do: receipt

  def complete?(receipt) do
    receipt.waiting == [] and receipt.rejected == [] and map_size(receipt.pending) == 0
  end
end
