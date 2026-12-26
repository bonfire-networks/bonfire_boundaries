defmodule Bonfire.Boundaries.Repo.Migrations.GrantUniqueIndexSubjectFirst do
  @moduledoc """
  Reorders the unique index on grants to start with the subject, so deleting something no longer reads the whole table, see `Bonfire.Data.AccessControl.Grant.Migration.replace_grant_unique_index/0`.
  """
  use Ecto.Migration
  use Needle.Migration.Indexable

  # the migration lock holds a transaction open, which a concurrent build would wait for forever
  @disable_migration_lock true

  def up do
    Bonfire.Data.AccessControl.Grant.Migration.replace_grant_unique_index()
  end

  def down do
    Bonfire.Data.AccessControl.Grant.Migration.restore_grant_unique_index()
  end
end
