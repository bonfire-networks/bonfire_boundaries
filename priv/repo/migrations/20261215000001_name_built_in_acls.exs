defmodule Bonfire.Boundaries.Repo.Migrations.NameBuiltInAcls do
  @moduledoc false
  use Ecto.Migration

  # The ACLs added by earlier migrations (rather than at install) got a row but no name, so they were taken for an object's own custom ACL. `upsert_acls/0` now adds the names too, and leaves existing ones as they are.
  def up, do: Bonfire.Boundaries.Scaffold.Instance.upsert_acls()
  def down, do: nil
end
