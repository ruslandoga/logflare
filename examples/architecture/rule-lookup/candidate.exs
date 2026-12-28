# Only after confirming the plan, impact, lack of an equivalent index and an acceptable lock window.
defmodule Logflare.Repo.Migrations.IndexRuleBackendLookup do
  use Ecto.Migration
  def up, do: create(index(:rules, [:backend_id, :source_id], name: :rules_backend_source_lookup))
  def down, do: drop(index(:rules, [:backend_id, :source_id], name: :rules_backend_source_lookup))
end
