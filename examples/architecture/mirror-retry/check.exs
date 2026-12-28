ExUnit.start()

defmodule Mirror do
  def pin(tag, digest) do
    if Regex.match?(~r/\Asha256:[a-f0-9]{64}\z/, digest) do
      {:ok,
       %{
         source: "docker.io/supabase/logflare@" <> digest,
         digest: digest,
         targets: [
           "public.ecr.aws/supabase/logflare:" <> tag,
           "ghcr.io/supabase/logflare:" <> tag
         ]
       }}
    else
      {:error, :invalid_digest}
    end
  end

  def attempt(plan, inspect_target, copy) do
    results =
      Map.new(plan.targets, fn target ->
        {target, mirror(plan, target, inspect_target, copy)}
      end)

    success = Enum.all?(results, fn {_, status} -> status in [:already_verified, :verified] end)
    %{source: plan.source, digest: plan.digest, results: results, success: success}
  end

  defp mirror(%{digest: expected} = plan, target, inspect_target, copy) do
    case inspect_target.(target) do
      {:ok, ^expected} -> :already_verified
      {:error, reason} -> {:inspection_failed, reason}
      :missing -> copy_and_verify(plan, target, inspect_target, copy)
      {:ok, _other} -> copy_and_verify(plan, target, inspect_target, copy)
    end
  end

  defp copy_and_verify(plan, target, inspect_target, copy) do
    with :ok <- copy.(plan.source, target) do
      case inspect_target.(target) do
        {:ok, digest} when digest == plan.digest -> :verified
        {:ok, other} -> {:digest_mismatch, other}
        :missing -> :missing_after_copy
        {:error, reason} -> {:verification_failed, reason}
      end
    else
      {:error, reason} -> {:copy_failed, reason}
    end
  end
end

defmodule MirrorTest do
  use ExUnit.Case

  @digest "sha256:" <> String.duplicate("a", 64)
  @other_digest "sha256:" <> String.duplicate("b", 64)

  setup do
    {:ok, plan} = Mirror.pin("test", @digest)
    [ecr, ghcr] = plan.targets
    %{plan: plan, ecr: ecr, ghcr: ghcr}
  end

  test "a moving tag alone cannot identify the source manifest" do
    assert {:error, :invalid_digest} = Mirror.pin("test", "latest")
  end

  test "retry copies only the failed mirror from the same digest", %{
    plan: plan,
    ecr: ecr,
    ghcr: ghcr
  } do
    inspect_target = fn target -> Process.get(target, :missing) end

    copy = fn source, target ->
      send(self(), {:copy, source, target})

      if target == ghcr and Process.get(:deny, true) do
        {:error, :denied}
      else
        Process.put(target, {:ok, @digest})
        :ok
      end
    end

    first = Mirror.attempt(plan, inspect_target, copy)
    refute first.success
    assert first.results == %{ecr => :verified, ghcr => {:copy_failed, :denied}}
    source = "docker.io/supabase/logflare@" <> @digest
    assert_received {:copy, ^source, ^ecr}
    assert_received {:copy, ^source, ^ghcr}

    Process.put(:deny, false)
    second = Mirror.attempt(plan, inspect_target, copy)
    assert second.success
    assert second.results == %{ecr => :already_verified, ghcr => :verified}
    assert_received {:copy, ^source, ^ghcr}
    refute_received {:copy, _, _}
  end

  test "an inspection failure does not trigger a copy", %{plan: plan, ecr: ecr, ghcr: ghcr} do
    inspect_target = fn
      ^ecr -> {:error, :timeout}
      ^ghcr -> {:ok, @digest}
    end

    result = Mirror.attempt(plan, inspect_target, fn _, _ -> flunk("unexpected copy") end)
    refute result.success
    assert result.results == %{ecr => {:inspection_failed, :timeout}, ghcr => :already_verified}
  end

  test "a successful copy still needs a matching destination", %{plan: plan, ecr: ecr, ghcr: ghcr} do
    inspect_target = fn
      ^ecr -> {:ok, @other_digest}
      ^ghcr -> :missing
    end

    result = Mirror.attempt(plan, inspect_target, fn _, _ -> :ok end)
    refute result.success

    assert result.results == %{
             ecr => {:digest_mismatch, @other_digest},
             ghcr => :missing_after_copy
           }
  end
end
