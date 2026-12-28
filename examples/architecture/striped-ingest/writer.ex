defmodule StripedIngest.Writer do
  @moduledoc """
  Bind once per compatible write group. The same row and byte bounds apply
  before admission and when a collector combines chunks across stripes.
  """
  alias StripedIngest.StripedBuffer, as: Buffer

  def bind(owner, key, opts) do
    rows = Keyword.fetch!(opts, :batch_rows)
    bytes = Keyword.fetch!(opts, :batch_bytes)
    true = is_integer(rows) and rows > 0 and is_integer(bytes) and bytes > 0
    %Buffer{} = buffer = Buffer.bind(owner, key, Keyword.fetch!(opts, :queue_bytes))
    %{key: key, buffer: buffer, rows: rows, bytes: min(bytes, min(buffer.limit, buffer.cap))}
  end

  def chunks(route, entries) do
    Enum.chunk_while(
      entries,
      {[], 0, 0},
      fn {_, size, _} = entry, {batch, rows, bytes} ->
        if rows == route.rows or bytes + size > route.bytes do
          {:cont, Enum.reverse(batch), {[entry], 1, size}}
        else
          {:cont, {[entry | batch], rows + 1, bytes + size}}
        end
      end,
      fn
        {[], _, _} -> {:cont, nil}
        {batch, _, _} -> {:cont, Enum.reverse(batch), nil}
      end
    )
  end

  def flush(route, write) do
    Buffer.flush(route.buffer, route.rows, route.bytes, &write.(route.key, &1))
  end
end
