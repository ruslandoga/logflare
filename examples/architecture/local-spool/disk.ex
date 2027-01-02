defmodule LocalSpool.Disk do
  @moduledoc """
  One private directory and one serialized writer/replayer.
  Each file holds a bounded map of destination => prepared rows.
  """

  def append(dir, deliveries) when is_map(deliveries) and map_size(deliveries) > 0 do
    File.mkdir_p!(dir)
    id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    path = Path.join(dir, id <> ".open")
    write!(path, deliveries, [:exclusive])
    path
  end

  def seal(path) do
    with {:ok, _} <- read(path) do
      ready = Path.rootname(path, ".open") <> ".ready"
      File.rename!(path, ready)
      {:ok, ready}
    end
  end

  # With ingress stopped, a complete .open file is safe to publish on restart.
  def replay(dir, deliver) do
    File.mkdir_p!(dir)

    for name <- File.ls!(dir),
        Path.extname(name) in [".open", ".ready"] do
      path = Path.join(dir, name)

      result =
        with {:ok, ready} <- ensure_sealed(path),
             {:ok, outstanding} <- read(ready) do
          send_pending(ready, outstanding, deliver)
        end

      {name, result}
    end
  end

  defp ensure_sealed(path) do
    if Path.extname(path) == ".open", do: seal(path), else: {:ok, path}
  end

  defp send_pending(path, deliveries, deliver) do
    pending =
      Enum.reduce(deliveries, deliveries, fn {key, rows}, remaining ->
        case deliver.(key, rows) do
          :ack ->
            next = Map.delete(remaining, key)
            checkpoint!(path, next)
            next

          _ ->
            remaining
        end
      end)

    if pending == %{}, do: :done, else: {:pending, Map.keys(pending)}
  end

  defp checkpoint!(path, pending) when pending == %{}, do: File.rm!(path)

  defp checkpoint!(path, pending) do
    write!(path <> ".tmp", pending, [])
    File.rename!(path <> ".tmp", path)
  end

  defp write!(path, deliveries, options) do
    data = :erlang.term_to_binary(deliveries)
    frame = <<"LF1", byte_size(data)::32, :erlang.crc32(data)::32, data::binary>>

    File.open!(path, [:write, :binary | options], fn file ->
      :ok = IO.binwrite(file, frame)
      :ok = :file.sync(file)
    end)
  end

  defp read(path) do
    with <<"LF1", size::32, crc::32, data::binary-size(size)>> <- File.read!(path),
         true <- :erlang.crc32(data) == crc,
         {deliveries, ^size} <- :erlang.binary_to_term(data, [:safe, :used]),
         true <- is_map(deliveries) and map_size(deliveries) > 0 do
      {:ok, deliveries}
    else
      _ -> {:retained, :invalid_frame}
    end
  rescue
    ArgumentError -> {:retained, :invalid_term}
  end
end
