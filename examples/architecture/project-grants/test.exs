Code.require_file("project_grants.exs", __DIR__)
ExUnit.start()

defmodule ProjectGrantsTest do
  use ExUnit.Case, async: true
  alias ProjectGrants, as: Policy

  test "an earlier or ambiguous user rejection never implicates B" do
    b = "user:b@example.test"
    assert Policy.rejection(b, "User a@example.test does not exist") == :reconcile_manually
    assert Policy.rejection(b, "Error affecting both accounts") == :reconcile_manually

    assert Policy.rejection(b, "User b@example.test does not exist.") ==
             {:review_invalid_account, "b@example.test"}
  end

  test "review exact IAM principal, role, condition and preserve the entire snapshot" do
    member = "serviceAccount:worker@example.test"
    admin = "roles/bigquery.admin"

    for {who, role, condition, expected} <- [
          {member, admin, nil, :present},
          {member, "roles/viewer", nil, :review},
          {member <> ".extra", admin, nil, :missing},
          {member, admin, %{expression: "x"}, :review}
        ] do
      data = %{
        etag: "v",
        version: 3,
        bindings: [%{members: [who], role: role, condition: condition}]
      }

      assert %{snapshot: ^data, status: ^expected} = Policy.review(data, {member, admin, nil})
    end
  end

  test "cleanup candidate requires the project's confirmed, unchanged, unshared addition" do
    a = "user:a@example.test"
    b = "user:b@example.test"
    role = "roles/bigquery.jobUser"
    before = %{version: 3, etag: "1", bindings: [%{members: [a], role: role}]}
    after_policy = %{version: 3, etag: "2", bindings: [%{members: [a, b], role: role}]}

    receipts =
      for who <- [a, b], do: Policy.receipt("p", before, after_policy, {who, role, nil}, "change")

    assert Policy.removal("p", after_policy, {a, role, nil}, receipts, 0) == :preserve_and_review

    assert {:review_cleanup, "p", {^b, ^role, nil}, "2"} =
             Policy.removal("p", after_policy, {b, role, nil}, receipts, 0)

    assert Policy.removal("other", after_policy, {b, role, nil}, receipts, 0) ==
             :preserve_and_review

    assert Policy.removal("p", %{after_policy | etag: "3"}, {b, role, nil}, receipts, 0) ==
             :preserve_and_review

    assert Policy.removal("p", after_policy, {b, role, nil}, receipts, 1) == :no_action
  end

  test "unrelated simultaneous changes cannot establish ownership" do
    grant = {"user:b@example.test", "roles/bigquery.jobUser", nil}
    before = %{version: 3, etag: "one", bindings: []}

    response = %{
      version: 3,
      etag: "two",
      bindings: [
        %{role: "roles/bigquery.jobUser", members: ["user:a@example.test", "user:b@example.test"]}
      ]
    }

    assert :unverified == Policy.receipt("p", before, response, grant, "op")
  end
end
