defmodule Logflare.Alerting.RunPolicy do
  alias Logflare.Backends.Adaptor
  alias Logflare.Backends.Adaptor.SlackAdaptor
  alias Logflare.Backends.Adaptor.WebhookAdaptor
  alias Crontab.DateChecker
  require OpenTelemetry.Tracer

  def decision(%{language: lang}, _) when lang != :bq_sql, do: {:skip, "unsupported"}
  def decision(_, %{"trigger" => "manual"}), do: :manual
  def decision(%{enabled: false}, _), do: {:skip, "disabled"}

  def decision(%{cron: current}, %{"cron" => saved}) when saved != current,
    do: {:skip, "rescheduled"}

  def decision(_, _), do: :scheduled

  # Independent of when the alert is saved. Minutes repeat within each selected hour.
  def spaced?(%{reboot: true}), do: false

  def spaced?(expr) do
    minutes =
      for m <- 0..59,
          DateChecker.matches_date?(
            [minute: expr.minute],
            ~N[2026-01-01 00:00:00] |> Map.put(:minute, m)
          ),
          do: m

    hours =
      for h <- 0..23,
          DateChecker.matches_date?(
            [hour: expr.hour],
            ~N[2026-01-01 00:00:00] |> Map.put(:hour, h)
          ),
          do: h

    adjacent = Enum.any?(hours, &(rem(&1 + 1, 24) in hours))

    minutes != [] and hours != [] and
      Enum.all?(Enum.chunk_every(minutes, 2, 1, :discard), fn [a, b] -> b - a >= 5 end) and
      (not adjacent or 60 + hd(minutes) - List.last(minutes) >= 5)
  end

  def deliver(alert, results) do
    targets =
      [
        {"webhook", alert.webhook_notification_url,
         fn ->
           WebhookAdaptor.Client.send(
             url: alert.webhook_notification_url,
             body: %{"result" => results}
           )
         end},
        {"slack", alert.slack_hook_url, fn -> SlackAdaptor.send_message(alert, results) end}
      ] ++
        for %{enabled: true} = backend <- alert.backends do
          {"backend:#{backend.id}", true,
           fn -> Adaptor.get_adaptor(backend).send_alert(backend, alert, results) end}
        end

    deliveries = outcomes(targets)

    for %{destination: destination, status: status} <- deliveries do
      OpenTelemetry.Tracer.add_event("alerting.run_alert.delivery", %{
        "alert.destination" => destination,
        "alert.status" => status
      })
    end

    deliveries
  end

  def outcomes(targets) do
    for {key, enabled, send} <- targets, enabled do
      %{destination: key, status: attempt(send)}
    end
  end

  defp attempt(send) do
    case send.() do
      :ok -> "sent"
      {:ok, %{status: code}} when code in 200..299 -> "sent"
      {:ok, %{status: code}} when is_integer(code) -> "http_#{code}"
      {:error, _} -> "transport_error"
      _ -> "unconfirmed"
    end
  rescue
    _ -> "exception"
  catch
    :exit, _ -> "exit"
  end
end
