defmodule ProjectGrants do
  @moduledoc """
  Offline review only. Input consists of decoded fixture policies,
  per-project receipts and unmodified error messages. No API, account updates,
  generated credentials, access changes or executable requests.
  """
  @role "roles/bigquery.jobUser"

  # Recognize only unambiguous whole messages, never a substring of a longer response.
  def rejection("user:" <> mail, message) when is_binary(message) do
    named = [
      "User #{mail} does not exist",
      "User \"#{mail}\" does not exist",
      "User user:#{mail} does not exist"
    ]

    if String.trim_trailing(message, ".") in named and mail != "" do
      {:review_invalid_account, mail}
    else
      :reconcile_manually
    end
  end

  def rejection(_, _), do: :reconcile_manually

  def grants(policy) do
    for binding <- Map.get(policy, :bindings) || [],
        member <- Map.get(binding, :members) || [],
        into: MapSet.new(),
        do: {member, binding.role, Map.get(binding, :condition)}
  end

  def review(policy, {member, _, _} = intended) do
    existing = grants(policy)
    other = for {^member, _, _} = grant <- existing, grant != intended, do: grant

    status =
      cond do
        MapSet.member?(existing, intended) -> :present
        other != [] -> :review
        true -> :missing
      end

    %{status: status, other: Enum.sort(other), snapshot: policy}
  end

  def receipt(project, before, after_policy, {"user:" <> _mail, @role, nil} = grant, operation)
      when is_binary(project) and project != "" and is_binary(operation) and operation != "" do
    # Only accept an acknowledged, isolated delta with an unchanged policy version.
    with %{status: :missing} <- review(before, grant),
         true <- is_binary(before.etag) and is_binary(after_policy.etag),
         true <- before.etag != "" and after_policy.etag != "",
         true <- before.etag != after_policy.etag and before.version == after_policy.version,
         true <- grants(after_policy) == MapSet.put(grants(before), grant) do
      {:managed, project, grant, operation, after_policy.etag}
    else
      _ -> :unverified
    end
  end

  def receipt(_, _, _, _, _), do: :unverified

  def removal(project, policy, {"user:" <> _mail, @role, nil} = grant, receipts, remaining_users)
      when remaining_users == 0 do
    cond do
      review(policy, grant).status != :present ->
        :no_action

      Enum.any?(receipts, fn
        {:managed, ^project, ^grant, _, revision} -> revision == policy.etag
        _ -> false
      end) ->
        {:review_cleanup, project, grant, policy.etag}

      true ->
        :preserve_and_review
    end
  end

  def removal(_, _, _, _, _), do: :no_action
end
