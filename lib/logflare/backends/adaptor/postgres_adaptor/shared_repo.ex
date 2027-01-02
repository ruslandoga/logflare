defmodule Logflare.Backends.Adaptor.PostgresAdaptor.SharedRepo do
  @moduledoc """
  Shared repository for all connections in Postgres Adaptor
  """

  use Ecto.Repo,
    otp_app: :logflare,
    adapter: Ecto.Adapters.Postgres

  alias Logflare.Backends.Adaptor.PostgresAdaptor.Repo.Migrations
  alias Logflare.Backends.Adaptor.PostgresAdaptor.Supervisor
  alias Logflare.Backends.Backend
  alias Logflare.Sources.Source
  alias Logflare.Utils.SSRF

  require Logger

  @doc """
  Start new repository for given backend definition
  """
  @spec start(Backend.t()) :: {:ok, pid()} | {:error, term()}
  def start(%Backend{} = backend) do
    config = backend.config
    default_pool_size = Application.fetch_env!(:logflare, :postgres_backend_adapter)[:pool_size]

    opts =
      connection_opts(config) ++
        [
          name: Supervisor.via(backend),
          pool_size: Map.get(config, :pool_size, default_pool_size),
          sync_connect: true,
          after_connect: {__MODULE__, :__after_connect__, [Map.get(config, :schema)]}
        ]

    opts = opts ++ SSRF.db_connection_opts({:ssl, true})

    with {:error, {:already_started, pid}} <- Supervisor.start_child({__MODULE__, opts}) do
      {:ok, pid}
    end
  end

  # A probe must neither join a live backend pool nor create the submitted schema.
  def probe(%Backend{config: config}) do
    options =
      connection_opts(config) ++
        [name: nil, pool_size: 1, sync_connect: true, backoff_type: :stop]

    with {:ok, pid} <- start_link(options) do
      old = put_dynamic_repo(pid)

      try do
        query("SELECT 1 AS result", [], timeout: 5_000)
      after
        put_dynamic_repo(old)
        if Process.alive?(pid), do: Elixir.Supervisor.stop(pid)
      end
    end
  rescue
    _ in [ArgumentError, DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, :cannot_connect}
  catch
    :exit, _ -> {:error, :cannot_connect}
  end

  defp connection_opts(config) do
    opts =
      if config[:url] do
        [url: config.url]
      else
        config
        |> Map.take([:username, :password, :hostname, :database, :port, :ssl])
        |> Map.to_list()
      end

    if Logflare.SingleTenant.single_tenant?() do
      opts ++ [socket_options: config[:socket_options]]
    else
      opts
    end
  end

  @doc """
  Set repository for current process
  """
  @spec set_repo(Backend.t()) :: {:ok, pid() | atom()} | :error
  def set_repo(%Backend{} = backend) do
    with {:ok, pid} <- start(backend) do
      {:ok, put_dynamic_repo(pid)}
    end
  end

  @doc """
  Run `func` with repository set to one for given backend

  > #### Warning {: .warning}
  >
  > Repository will be set only for current process and will not cross process
  > boundaries.
  """
  @spec with_repo(Backend.t(), func :: (-> a)) :: a when a: term()
  def with_repo(%Backend{} = backend, func) do
    {:ok, old_repo} = set_repo(backend)

    try do
      func.()
    rescue
      _e in DBConnection.ConnectionError ->
        {:error, :cannot_connect}
    catch
      :exit, {:killed, _} -> {:error, :cannot_connect}
      :exit, {:noproc, _} -> {:error, :cannot_connect}
    after
      put_dynamic_repo(old_repo)
    end
  end

  @doc """
  Run migrations for currently selected repository

  > #### Warning {: .warning}
  >
  > This is desctructive operation. Be cautious when you call it.
  """
  @spec migrate!(Source.t()) :: :ok | {:error, term()}
  def migrate!(%Source{} = source) do
    Migrations.migrate(source)
  rescue
    DBConnection.ConnectionError ->
      {:error, :cannot_connect}

    e in Postgrex.Error ->
      Logger.error(%{error: e})

      {:error, {:failed_migration, e}}
  catch
    :exit, {:killed, _} -> {:error, :cannot_connect}
    :exit, {:noproc, _} -> {:error, :cannot_connect}
  end

  @spec down!(Source.t()) :: Ecto.Adapters.SQL.query_result()
  def down!(%Source{} = source) do
    Migrations.down(source)
  end

  @doc false
  def __after_connect__(_, nil), do: :ok

  def __after_connect__(conn, schema) do
    Postgrex.query!(conn, "CREATE SCHEMA IF NOT EXISTS #{schema}", [])
    Postgrex.query!(conn, "SET search_path=#{schema}", [])

    :ok
  end
end
