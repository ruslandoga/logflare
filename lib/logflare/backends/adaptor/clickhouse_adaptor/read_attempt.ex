defmodule Logflare.Backends.Adaptor.ClickHouseAdaptor.ReadAttempt do
  @moduledoc """
  Distinguishes a request that could not be sent from a response lost in transit.
  A pool gets one extra attempt, shared by checkout races and HTTP/1 pre-send closes.
  """

  alias Logflare.Backends.Adaptor.ClickHouseAdaptor
  alias Logflare.Backends.QueryError

  def run(checkout, query) do
    case attempt(checkout, query) do
      {:retry, _reason} ->
        case attempt(checkout, query) do
          {:retry, reason} -> {:pre_send_error, reason}
          other -> other
        end

      other ->
        other
    end
  end

  defp attempt(checkout, query) do
    case checkout.() do
      {:ok, pool} ->
        case query.(pool) do
          {:error, %Mint.HTTPError{module: Mint.HTTP1, reason: :closed} = e} -> {:retry, e}
          result -> result
        end

      {:error, reason} ->
        {:pre_send_error, reason}
    end
  catch
    :exit, {reason, {DBConnection.Holder, :checkout, _args}} when reason in [:normal, :noproc] ->
      {:retry, reason}

    :exit, {reason, {DBConnection.Holder, :checkout, _args}} ->
      {:pre_send_error, reason}
  end

  def allow_failover?(:backend_not_found), do: false
  def allow_failover?(:shutdown), do: false
  def allow_failover?({:shutdown, _reason}), do: false
  def allow_failover?(_reason), do: true

  def lost_response?(%QueryError{
        backend: ClickHouseAdaptor,
        kind: :connection_error,
        raw_error: %Mint.TransportError{reason: :closed}
      }),
      do: true

  def lost_response?(_), do: false
end
