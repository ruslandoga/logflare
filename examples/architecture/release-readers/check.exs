Code.require_file("lib/logflare/ecto/open_enum.ex")
ExUnit.start()

defmodule ReleaseReaders do
  alias Logflare.Ecto.OpenEnum

  # These fixtures capture Source.system_source_type in the named releases.
  defp codec("v1.57." <> patch) when patch in ["0", "1"] do
    {Ecto.Enum, Ecto.Enum.init(values: [:metrics, :logs, :traces])}
  end

  defp codec("v1.57." <> patch) when patch in ["2", "3", "4"] do
    {OpenEnum, OpenEnum.init(values: [:metrics, :logs, :traces, :alerts])}
  end

  defp codec(_), do: :unknown

  def can_list?(release, persisted_types) do
    case codec(release) do
      {mod, options} ->
        Enum.all?(persisted_types, fn value -> match?({:ok, _}, mod.load(value, nil, options)) end)

      :unknown ->
        false
    end
  end

  defp can_write?(release, type) do
    case codec(release) do
      {mod, options} -> match?({:ok, _}, mod.cast(type, options))
      :unknown -> false
    end
  end

  def provision(readers, writer, existing, type) when is_binary(type) do
    rows = Enum.uniq(existing ++ [type])

    if readers != [] and can_write?(writer, type) and Enum.all?(readers, &can_list?(&1, rows)),
      do: {:ok, rows},
      else: {:wait, existing}
  end
end

defmodule ReleaseReadersTest do
  use ExUnit.Case
  import ReleaseReaders

  @existing ~w(logs metrics)
  @current "v1.57.4"

  test "even one old reader blocks a new alerts row" do
    assert can_list?("v1.57.1", @existing)
    assert {:wait, @existing} = provision(["v1.57.1", @current], @current, @existing, "alerts")
  end

  test "missing reader inventory or an unknown release keeps writes paused" do
    for readers <- [[], ["unknown"], [@current, "unknown"]] do
      assert {:wait, @existing} = provision(readers, @current, @existing, "alerts")
    end

    assert {:wait, @existing} = provision([@current], "unknown", @existing, "alerts")
  end

  test "a stored alerts row also constrains the rollback target" do
    upgraded = ~w(v1.57.2 v1.57.3 v1.57.4)
    assert {:ok, rows} = provision(upgraded, @current, @existing, "alerts")
    assert rows == ~w(logs metrics alerts)
    assert {:ok, ^rows} = provision(upgraded, @current, rows, "alerts")

    for release <- ~w(v1.57.0 v1.57.1), do: refute(can_list?(release, rows))
    for release <- upgraded, do: assert(can_list?(release, rows))
  end

  test "loading unknown values does not authorize writing them" do
    assert can_list?(@current, ["future"])
    assert {:wait, @existing} = provision([@current], @current, @existing, "future")
    assert {:wait, @existing} = provision([@current], "v1.57.1", @existing, "alerts")
  end
end
