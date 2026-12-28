defmodule Logflare.Backends.SpoolConfigTest do
  use ExUnit.Case, async: true

  alias Logflare.Backends.Spool.Queue.PubSub
  alias Logflare.Backends.Spool.Queue.SQS

  describe "Queue.PubSub.resolve/1" do
    test "accepts valid projects/ paths" do
      assert {:ok, "projects/logflare/topics/logflare-spool"} =
               PubSub.resolve("projects/logflare/topics/logflare-spool")

      assert {:ok, "projects/logflare/subscriptions/logflare-spool-sub"} =
               PubSub.resolve("projects/logflare/subscriptions/logflare-spool-sub")
    end

    test "rejects paths not starting with projects/" do
      assert {:error, _reason} = PubSub.resolve("logflare-spool")
      assert {:error, _reason} = PubSub.resolve("topics/logflare-spool")
    end
  end

  describe "Queue.SQS.resolve/1 — mocked" do
    test "returns the URL from SQS on success" do
      import Mimic

      stub(ExAws, :request, fn _op, _opts ->
        {:ok, %{body: %{queue_url: "http://localhost:9324/000000000000/logflare-spool"}}}
      end)

      assert {:ok, "http://localhost:9324/000000000000/logflare-spool"} =
               SQS.resolve("logflare-spool")
    end

    test "returns error when SQS call fails" do
      import Mimic
      stub(ExAws, :request, fn _op, _opts -> {:error, {:http_error, 404, "not found"}} end)
      assert {:error, _} = SQS.resolve("logflare-spool")
    end
  end
end
