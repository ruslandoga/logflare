defmodule Logflare.Alerting.RunPolicyTest do
  use ExUnit.Case
  alias Logflare.Alerting.{AlertQuery, RunPolicy}

  @current %AlertQuery{
    name: "n",
    query: "select 1",
    cron: "*/10 * * * *",
    enabled: true,
    language: :bq_sql
  }
  test "skip disabled or rescheduled jobs, distinguish manual runs" do
    disabled = %{@current | enabled: false}
    assert {:skip, "disabled"} = RunPolicy.decision(disabled, %{})
    assert :manual = RunPolicy.decision(disabled, %{"trigger" => "manual"})
    assert {:skip, "rescheduled"} = RunPolicy.decision(@current, %{"cron" => "0 * * * *"})
    assert :scheduled = RunPolicy.decision(@current, %{"cron" => @current.cron})
  end

  test "isolate errors with redacted responses" do
    targets = [
      {"webhook", true, fn -> {:ok, %{status: 503}} end},
      {"slack", true, fn -> {:error, :refused} end},
      {"broken", true, fn -> raise "private body" end},
      {"off", false, fn -> flunk() end},
      {"other", true, fn -> :ok end}
    ]

    assert Enum.map(RunPolicy.outcomes(targets), & &1.status) == [
             "http_503",
             "transport_error",
             "exception",
             "sent"
           ]
  end

  test "unsupported languages remain readable while disabled" do
    for language <- [:lql, :pg_sql] do
      refute AlertQuery.changeset(@current, %{language: language}).valid?
      assert AlertQuery.changeset(@current, %{enabled: false, language: language}).valid?
      assert {:skip, "unsupported"} = RunPolicy.decision(%{@current | language: language}, %{})
    end
  end

  test "all recurring minute gaps including the hour boundary" do
    for cron <- [
          "0,10,11 * * * *",
          "0,59 * * * *",
          "0,59 23,0 * * *",
          "*/3 * * * *",
          "* * * * *",
          "@reboot"
        ] do
      refute AlertQuery.changeset(@current, %{cron: cron}).valid?, cron
    end

    for cron <- ["*/5 * * * *", "0,59 1,3 * * *", "1,6,16 * * * *"] do
      assert AlertQuery.changeset(@current, %{cron: cron}).valid?, cron
    end
  end
end
