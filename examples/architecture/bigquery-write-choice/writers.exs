defmodule WriterChoice do
  @moduledoc """
  The upgraded store changes the default for future inserts only.
  """
  def upgrade(existing), do: %{sources: existing, default: nil}

  def insert(store, id, options) do
    choice = Map.get(options, :storage_write, store.default)
    true = choice in [nil, true, false]
    %{store | sources: Map.put_new(store.sources, id, choice)}
  end

  def resolve(false, _flag), do: :streaming
  def resolve(true, _flag), do: :storage_write
  def resolve(nil, flag) when is_boolean(flag), do: resolve(flag, flag)

  def rollback(store) do
    rows = Map.new(store.sources, fn {id, v} -> {id, if(is_nil(v), do: false, else: v)} end)
    %{store | default: false, sources: rows}
  end
end
