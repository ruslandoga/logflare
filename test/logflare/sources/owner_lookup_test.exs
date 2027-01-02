defmodule Logflare.Sources.OwnerLookupTest do
  use ExUnit.Case, async: false
  use Mimic

  alias Logflare.Billing
  alias Logflare.Repo
  alias Logflare.Sources
  alias Logflare.Sources.Source
  alias Logflare.User
  alias Logflare.Users

  setup :verify_on_exit!

  test "only a source is a successful fetch" do
    source = %Source{id: 1, user_id: 2}
    expect(Repo, :get_by, fn Source, [id: 1] -> nil end)
    assert {:error, :not_found} = Sources.fetch_source_by(id: 1)

    expect(Repo, :get_by, 2, fn Source, [id: 1] -> source end)
    expect(Users.Cache, :get, fn 2 -> {:error, :database_unavailable} end)
    assert {:error, :database_unavailable} = Sources.fetch_source_by(id: 1)

    expect(Users.Cache, :get, fn 2 -> %User{id: 2} end)
    expect(Billing.Cache, :get_plan_by_user, fn _ -> {:error, :database_unavailable} end)
    assert {:error, :database_unavailable} = Sources.fetch_source_by(id: 1)
  end

  test "single-owner lists use one plan for both inherited and explicit retention" do
    for list <- [&Sources.list_sources_by_user/1, &Sources.list_system_sources_by_user/1] do
      expect(Repo, :all, fn _ -> [] end)
      assert list.(2) == []

      expect(Repo, :all, fn _ ->
        [%Source{user_id: 2}, %Source{user_id: 2, bigquery_table_ttl: 1}]
      end)

      expect(Users.Cache, :get, fn 2 -> %User{id: 2} end)

      expect(Billing.Cache, :get_plan_by_user, fn %User{id: 2} ->
        %Billing.Plan{limit_source_ttl: :timer.hours(72)}
      end)

      assert [%{retention_days: 3}, %{retention_days: 1}] = list.(2)
    end
  end
end
