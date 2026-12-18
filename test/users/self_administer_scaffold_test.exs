defmodule Bonfire.Boundaries.SelfAdministerScaffoldTest do
  @moduledoc """
  What a user does on their own user, posts, circles and boundaries works, and others are refused. These guard dropping the "I may administer" ACL each user is scaffolded with (one ACL and about 29 grants per user), which a remote user may not need.
  """
  use Bonfire.Boundaries.DataCase, async: true
  @moduletag :backend

  # import Ecto.Query
  # import Tesla.Mock
  alias Bonfire.Me.Fake
  alias Bonfire.Posts
  alias Bonfire.Boundaries.{Acls, Circles}
  alias Bonfire.Common.Needles
  # alias Bonfire.Data.AccessControl.{Controlled, Grant, Stereotyped}

  # TODO: re-enable with the "gets no ACL or grants" tests below
  # setup do
  #   # fake_remote_user fetches the mocked actor over (mocked) HTTP
  #   mock_global(fn env -> ActivityPub.Test.HttpRequestMock.request(env) end)
  #   :ok
  # end

  # defp administer_acl_id, do: Acls.get_id!(:i_may_administer)

  # defp self_grants(user_id),
  #   do:
  #     repo().all(
  #       from(g in Grant,
  #         join: s in Stereotyped,
  #         on: s.id == g.acl_id,
  #         where: s.stereotype_id == ^administer_acl_id() and g.subject_id == ^user_id,
  #         select: g.id
  #       )
  #     )

  # defp administer_acls_on(object_id),
  #   do:
  #     repo().all(
  #       from(c in Controlled,
  #         join: s in Stereotyped,
  #         on: s.id == c.acl_id,
  #         where: s.stereotype_id == ^administer_acl_id() and c.id == ^object_id,
  #         select: c.acl_id
  #       )
  #     )

  defp may?(user, verb, object_id),
    do: match?({:ok, _}, Needles.get(object_id, current_user: user, verbs: [verb]))

  describe "a new user" do
    test "can still act on themselves, their circles and their boundaries" do
      me = Fake.fake_user!()

      # the positives first
      assert may?(me, :read, me.id)
      assert may?(me, :edit, me.id)

      assert {:ok, circle} = Circles.create(me, %{named: %{name: "bestie"}})
      assert {:ok, _} = Circles.edit(circle, me, %{named: %{name: "best friends"}})

      assert {:ok, acl} = Acls.create(%{named: %{name: "my preset"}}, current_user: me)
      assert {:ok, _} = Acls.edit(acl, me, %{named: %{name: "my other preset"}})

      # then the negatives
      other = Fake.fake_user!()
      refute may?(other, :edit, me.id)
      assert {:error, _} = Circles.edit(circle, other, %{named: %{name: "mine now"}})
    end

    test "can still edit and delete their own post, and others can't" do
      me = Fake.fake_user!()
      other = Fake.fake_user!()

      {:ok, post} =
        Posts.publish(
          current_user: me,
          post_attrs: %{post_content: %{html_body: "my post"}},
          boundary: "public"
        )

      assert may?(me, :edit, post.id)
      assert may?(me, :delete, post.id)

      assert may?(other, :read, post.id)
      refute may?(other, :edit, post.id)
      refute may?(other, :delete, post.id)
    end

    # TODO: these fail while users and their objects still get the `i_may_administer` ACL, which editing or deleting their own user and posts relies on, since `boundarise` has no shortcut for an object's creator or caretaker. Re-enable when it is dropped (for remote users only, who never act through our boundary checks)
    # test "gets no ACL or grants for administering themselves" do
    #   %{id: user_id} = Fake.fake_user!()
    #
    #   assert self_grants(user_id) == []
    #   assert administer_acls_on(user_id) == []
    # end
    #
    # test "their posts get no ACL for administering themselves" do
    #   me = Fake.fake_user!()
    #
    #   {:ok, post} =
    #     Posts.publish(
    #       current_user: me,
    #       post_attrs: %{post_content: %{html_body: "my post"}},
    #       boundary: "public"
    #     )
    #
    #   assert administer_acls_on(post.id) == []
    # end
  end

  # describe "a new remote user" do
  #   test "gets no ACL or grants for administering themselves" do
  #     {:ok, remote} = Bonfire.Federate.ActivityPub.Simulate.fake_remote_user()
  #
  #     assert self_grants(remote.id) == []
  #     assert administer_acls_on(remote.id) == []
  #   end
  # end
end
