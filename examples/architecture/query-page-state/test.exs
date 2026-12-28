Code.require_file("pages.exs", __DIR__)
ExUnit.start()

defmodule QueryPagesTest do
  use ExUnit.Case, async: true
  alias QueryPages, as: Pages

  setup do
    {req, state} = Pages.run(%Pages{}, 1, {:bq_sql, "SELECT 1", 7})
    %{state: Pages.finish(state, req, {:ok, [1], "a2"})}
  end

  test "failed replacement keeps the previous continuation and backend", %{state: s} do
    {b, s} = Pages.run(s, 1, {:bq_sql, "bad SQL", 8})
    assert {:unavailable, ^s} = Pages.next(s, 1)
    s = Pages.finish(s, b, {:error, :invalid})
    assert s.error == :invalid
    {req, s} = Pages.next(s, 1)
    assert req.token == "a2" and req.query == {:bq_sql, "SELECT 1", 7}
    assert %{result: %{pages: [[1], [2]]}} = Pages.finish(s, req, {:ok, [2], nil})
  end

  test "a slow old completion cannot replace the new page", %{state: s} do
    {b, s} = Pages.next(s, 1)
    {c, s} = Pages.run(s, 1, {:bq_sql, "SELECT 3", 8})
    s = Pages.finish(s, c, {:ok, [3], "c2"})
    assert Pages.finish(s, b, {:ok, [2], nil}) == s
    assert s.result.pages == [[3]]
  end

  test "changing the effective account clears cached results and pending work", %{state: s} do
    {b, s} = Pages.next(s, 1)
    assert {:unavailable, %Pages{user: 2, result: nil, pending: nil} = other} = Pages.next(s, 2)
    assert Pages.finish(other, b, {:ok, [2], nil}) == other
  end
end
