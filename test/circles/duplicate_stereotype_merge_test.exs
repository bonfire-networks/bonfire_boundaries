defmodule Bonfire.Boundaries.Scaffold.DuplicateStereotypeMergeTest do
  @moduledoc """
  `Bonfire.Boundaries.Scaffold.DuplicateStereotypeCirclesDataMigration` keeps the earliest circle of each caretaker and stereotype, moves the members of the others to it, and deletes the others.

  Only circles may be merged. A user's per-object custom ACLs all have that user as caretaker and `custom_acl` as stereotype, so they look like duplicates too: deleting them deletes their grants and their `Controlled` rows. A lost grant narrows access, and a lost denial widens it.
  """
  use Bonfire.Boundaries.DataCase, async: false

  import Ecto.Query

  @moduletag :backend

  alias Bonfire.Boundaries
  alias Bonfire.Boundaries.Acls
  alias Bonfire.Boundaries.Circles
  alias Bonfire.Boundaries.Grants
  alias Bonfire.Boundaries.Scaffold.DuplicateStereotypeCirclesDataMigration, as: Merge
  alias Bonfire.Common.Repo
  alias Bonfire.Data.AccessControl.Circle
  alias Bonfire.Data.AccessControl.Controlled
  alias Bonfire.Data.AccessControl.Encircle
  alias Bonfire.Data.AccessControl.Grant
  alias Bonfire.Data.AccessControl.Stereotyped
  alias Bonfire.Me.Fake

  defp exists?(id), do: Repo.exists?(from(p in Needle.Pointer, where: p.id == ^id))

  defp grants(acl_id),
    do: Repo.one(from(g in Grant, where: g.acl_id == ^acl_id, select: count()))

  defp denials(acl_id),
    do:
      Repo.one(from(g in Grant, where: g.acl_id == ^acl_id and g.value == false, select: count()))

  defp controlled(acl_id),
    do: Repo.one(from(c in Controlled, where: c.acl_id == ^acl_id, select: count()))

  defp members(circle_id),
    do:
      Repo.all(from(e in Encircle, where: e.circle_id == ^circle_id, select: e.subject_id))
      |> Enum.sort()

  defp reads?(user, object), do: Boundaries.can?(user, :read, object) == true

  defp acl_state(acls), do: for(acl <- acls, do: {grants(acl), denials(acl), controlled(acl)})

  setup do
    owner = Fake.fake_user!()
    reader = Fake.fake_user!()
    stranger = Fake.fake_user!()

    # the owner's 1st custom ACL: a post only for its author, shared with `reader`
    {:ok, shared} =
      Bonfire.Posts.publish(
        current_user: owner,
        post_attrs: %{post_content: %{html_body: "shared with one reader"}},
        boundary: "mentions"
      )

    refute reads?(reader, shared)
    {:ok, %{id: share_acl}} = Acls.get_or_create_object_custom_acl(shared, owner)
    {:ok, _} = Grants.grant(reader.id, share_acl, :read, true, current_user: owner)

    # the owner's 2nd custom ACL: a public post, denied to a circle with `stranger` in it
    {:ok, denied} =
      Bonfire.Posts.publish(
        current_user: owner,
        post_attrs: %{post_content: %{html_body: "public, except for one circle"}},
        boundary: "public"
      )

    assert reads?(stranger, denied)
    {:ok, closed_to} = Circles.create(owner, %{named: %{name: "closed to"}})
    {:ok, _} = Circles.add_to_circles(stranger, closed_to, skip_boundary_check: true)
    {:ok, %{id: deny_acl}} = Acls.get_or_create_object_custom_acl(denied, owner)
    Grants.grant(closed_to.id, deny_acl, [:see, :read], false, current_user: owner)

    assert share_acl < deny_acl, "control: the deny ACL is the later of the owner's two"
    assert reads?(reader, shared), "control: the share works"
    refute reads?(stranger, denied), "control: the denial works"
    assert denials(deny_acl) == 2 and controlled(deny_acl) == 1

    # a genuine duplicate: a second `:silence_me` circle for a user who has one from signup
    caretaker = Fake.fake_user!()
    [first] = Circles.get_stereotype_circles(caretaker, [:silence_me])
    {:ok, second} = Circles.create_stereotype_circle(caretaker, :silence_me)
    assert first.id < second.id

    [a, b, c] = for _ <- 1..3, do: Fake.fake_user!()

    for {subject, circle} <- [{a, first}, {b, first}, {b, second}, {c, second}],
        do: {:ok, _} = Circles.add_to_circles(subject, circle, skip_boundary_check: true)

    %{
      reader: reader,
      stranger: stranger,
      shared: shared,
      denied: denied,
      share_acl: share_acl,
      deny_acl: deny_acl,
      first_circle: first.id,
      second_circle: second.id,
      circle_members: Enum.sort([a.id, b.id, c.id])
    }
  end

  test "merging duplicate circles leaves a user's custom ACLs, their grants and their denials alone",
       ctx do
    before = acl_state([ctx.share_acl, ctx.deny_acl])

    refute %{id: ctx.deny_acl} in Repo.all(Merge.base_query()),
           "a custom ACL is not a circle, so it is not a duplicate one"

    Merge.migrate(Repo.all(Merge.base_query()))

    assert exists?(ctx.share_acl) and exists?(ctx.deny_acl)
    assert acl_state([ctx.share_acl, ctx.deny_acl]) == before
    assert reads?(ctx.reader, ctx.shared), "the share was lost"
    refute reads?(ctx.stranger, ctx.denied), "the denial was lost, so access widened"
  end

  test "duplicate circles are merged into the earliest, and a second run finds nothing", ctx do
    assert %{id: ctx.second_circle} in Repo.all(Merge.base_query())

    # the keeper is picked among the rows of the same caretaker and stereotype, so no stereotype may be shared by circles and other rows
    assert Repo.all(
             from(s in Stereotyped,
               left_join: ci in Circle,
               on: ci.id == s.id,
               group_by: s.stereotype_id,
               having: fragment("bool_or(? IS NOT NULL) AND bool_or(? IS NULL)", ci.id, ci.id),
               select: s.stereotype_id
             )
           ) == []

    Merge.migrate(Repo.all(Merge.base_query()))

    refute exists?(ctx.second_circle)
    assert members(ctx.second_circle) == []
    assert exists?(ctx.first_circle)
    assert members(ctx.first_circle) == ctx.circle_members

    assert Repo.all(Merge.base_query()) == []
  end
end
