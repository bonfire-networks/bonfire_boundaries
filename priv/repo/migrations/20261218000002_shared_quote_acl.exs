defmodule Bonfire.Boundaries.Repo.Migrations.SharedQuoteAcl do
  @moduledoc false
  use Ecto.Migration

  # Creates the `locals_may_quote` ACL and its grant, which public objects from other instances with Mastodon's default quote policy now share, rather than each getting an ACL of its own. `upsert_verbs_acls_and_grants/0` inserts every current ACL and re-upserts the grants, so this also picks up anything else config gained since the last such migration.
  def up, do: Bonfire.Boundaries.Scaffold.Instance.upsert_verbs_acls_and_grants()
  def down, do: nil
end
