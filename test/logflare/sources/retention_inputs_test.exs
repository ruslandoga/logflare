defmodule Logflare.Sources.RetentionInputsTest do
  use ExUnit.Case, async: true
  use Mimic

  alias Logflare.Billing
  alias Logflare.Google.BigQuery.GCPConfig
  alias Logflare.Sources.Source
  alias Logflare.Users

  setup :verify_on_exit!

  @source %Source{name: "logs", user_id: 42}

  test "unrelated edits preserve stored overrides and do not pin a displayed default" do
    reject(&Users.get/1)
    reject(&Billing.get_plan_by_user/1)

    for {saved, displayed} <- [{7, nil}, {7, 7}, {nil, 7}],
        edit <- [&Source.changeset/2, &Source.update_by_user_changeset/2] do
      source = %{@source | bigquery_table_ttl: saved, retention_days: displayed}
      changeset = edit.(source, %{"description" => "edited"})
      assert changeset.valid?
      assert changeset.changes == %{description: "edited"}
    end
  end

  test "resubmitting the saved value checks today's plan before a retry" do
    user = %Logflare.User{id: 42, bigquery_project_id: GCPConfig.default_project_id()}
    stub(Users, :get, fn 42 -> user end)

    stub(Billing, :get_plan_by_user, fn ^user ->
      %Billing.Plan{limit_source_ttl: :timer.hours(72)}
    end)

    for attrs <- [%{"retention_days" => "7"}, %{bigquery_table_ttl: 7}] do
      source = %{@source | bigquery_table_ttl: 7, retention_days: 7}
      changeset = Source.update_by_user_changeset(source, attrs)
      refute changeset.valid?
      assert {"ttl is over your plan limit", []} = changeset.errors[:retention_days]
    end
  end

  test "negative days are invalid even before the source has an owner" do
    reject(&Users.get/1)
    reject(&Billing.get_plan_by_user/1)

    for source <- [@source, %{@source | user_id: nil}],
        attrs <- [%{"retention_days" => "-1"}, %{bigquery_table_ttl: -1}] do
      changeset = Source.update_by_user_changeset(source, attrs)
      refute changeset.valid?
      assert {"must be zero or greater", []} = changeset.errors[:retention_days]
    end
  end

  test "either spelling can clear the override even when the virtual field was already nil" do
    reject(&Users.get/1)
    reject(&Billing.get_plan_by_user/1)
    source = %{@source | bigquery_table_ttl: 7}

    for attrs <- [%{"retention_days" => nil}, %{bigquery_table_ttl: nil}] do
      changeset = Source.update_by_user_changeset(source, attrs)
      assert changeset.valid?
      assert Map.fetch!(changeset.changes, :bigquery_table_ttl) == nil
    end
  end

  test "explicit values can pin today's default and both spellings enforce the plan" do
    user = %Logflare.User{id: 42, bigquery_project_id: GCPConfig.default_project_id()}
    stub(Users, :get, fn 42 -> user end)

    stub(Billing, :get_plan_by_user, fn ^user ->
      %Billing.Plan{limit_source_ttl: :timer.hours(72)}
    end)

    source = %{@source | retention_days: 3}

    for key <- [:retention_days, :bigquery_table_ttl] do
      saved = Source.update_by_user_changeset(source, %{key => 3})
      assert saved.valid?
      assert saved.changes.bigquery_table_ttl == 3
      invalid = Source.changeset(source, %{key => 4})
      refute invalid.valid?
      assert {"ttl is over your plan limit", []} = invalid.errors[:retention_days]
    end
  end

  test "equal cast values are accepted and conflicting aliases are rejected" do
    source = %{@source | user_id: nil}

    changeset =
      Source.update_by_user_changeset(source, %{retention_days: "2", bigquery_table_ttl: 2})

    assert changeset.valid?
    assert changeset.changes.bigquery_table_ttl == 2

    for other <- [1, nil] do
      conflict =
        Source.update_by_user_changeset(source, %{retention_days: 2, bigquery_table_ttl: other})

      refute conflict.valid?
      assert {"must match bigquery_table_ttl", []} = conflict.errors[:retention_days]
    end
  end

  test "a custom BigQuery project keeps its plan exception" do
    expect(Users, :get, fn 42 -> %Logflare.User{id: 42, bigquery_project_id: "custom-project"} end)

    reject(&Billing.get_plan_by_user/1)
    changeset = Source.update_by_user_changeset(@source, %{"bigquery_table_ttl" => 100})
    assert changeset.valid?
    assert changeset.changes.retention_days == 100
    assert changeset.changes.bigquery_table_ttl == 100
  end
end
