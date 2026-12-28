defmodule Logflare.Sql.TranslatedParametersTest do
  use ExUnit.Case, async: true
  alias Logflare.Sql.DialectTranslation

  test "Only parameter AST nodes get positions in SQL order" do
    assert {:ok, {sql, ["p", "p"]}} =
             DialectTranslation.translate_with_parameters("SELECT '@p', @p, @p", nil)

    assert sql == "SELECT '@p', $1::text, $2::text"

    assert {:ok, %{1 => "p", 2 => "p"}} = Logflare.Sql.parameter_positions("SELECT '@p', @p, @p")

    assert {:ok, %{1 => "company"}} =
             Logflare.Sql.parameter_positions("SELECT @company", dialect: "clickhouse")

    assert {:ok, {sql, ["prefix", "p", "prefix"]}} =
             DialectTranslation.translate_with_parameters(
               "SELECT @prefix, @p FROM logs WHERE status=@prefix",
               nil
             )

    assert sql =~ "SELECT $1::text, $2::text"
    assert sql =~ "$3::text"
  end
end
