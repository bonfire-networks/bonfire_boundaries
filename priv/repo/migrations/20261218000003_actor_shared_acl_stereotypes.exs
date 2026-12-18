defmodule Bonfire.Boundaries.Repo.Migrations.ActorSharedAclStereotypes do
  @moduledoc false
  use Ecto.Migration

  # Creates the `followers_may_quote` and `followers_only` stereotypes, which each author's shared ACL is made from (`:actor_shared_boundaries_by_stereotype`): their objects from another instance with the same grants now share one ACL, rather than each getting one of its own. The authors' own ACLs are created when they're first needed, not here.
  def up, do: Bonfire.Boundaries.Scaffold.Instance.upsert_verbs_acls_and_grants()
  def down, do: nil
end
