defmodule Bonfire.Boundaries.UserCirclesTest do
  use Bonfire.Boundaries.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Data.AccessControl.Circle
  alias Bonfire.Me.Fake
  alias Bonfire.Me.Users
  alias Bonfire.Boundaries.Circles

  test "listing instance-wide circles (which I am permitted to see) works" do
    user = Bonfire.Me.Fake.fake_user!()

    assert circles = Circles.list_visible(user)
    # preset_circles = Bonfire.Boundaries.Circles.circles() |> Map.keys()
    # debug(circles, "visible circles")
    assert length(circles) == 5
  end

  # A re-add (eg. a mirrored group's moderators synced again) must not hit the unique index: Postgres aborts the transaction around a violated constraint even when Ecto turns it into a changeset error, so everything after it in the transaction failed with "transaction rolling back"
  test "adding someone already in a circle is a no-op, also inside a transaction, and answers with their membership" do
    user = Bonfire.Me.Fake.fake_user!()
    member = Bonfire.Me.Fake.fake_user!()
    assert {:ok, circle} = Circles.create(user, "regulars")

    assert {:ok, first} = Circles.add_to_circles(member, circle, skip_boundary_check: true)

    assert {:ok, :done} =
             repo().transact_with(fn ->
               assert {:ok, again} =
                        Circles.add_to_circles(member, circle, skip_boundary_check: true)

               assert again.id == first.id, "the membership they already have"

               # the transaction is still usable
               assert Circles.is_encircled_by?(member, circle)
               {:ok, :done}
             end)
  end

  test "creation works" do
    user = Bonfire.Me.Fake.fake_user!()
    name = "test circle"
    assert {:ok, circle} = Circles.create(user, name)
    assert name == circle.named.name
    assert user.id == circle.caretaker.caretaker_id
  end

  test "creating a circle with stereotyped params makes it a circle of that stereotype" do
    user = Bonfire.Me.Fake.fake_user!()
    stereotype_id = Circles.get_id!(:silence_me)

    assert {:ok, circle} =
             Circles.create(user, %{
               named: %{name: "quiet ones"},
               stereotyped: %{stereotype_id: stereotype_id}
             })

    assert stereotype_id == repo().maybe_preload(circle, :stereotyped).stereotyped.stereotype_id
  end

  describe "the query for my circles" do
    # an `or` between two tables keeps Postgres from starting at the `caretaker_id` index, so it read every instance's circle to find one
    test "has no condition on extra ids when there are none" do
      user = Bonfire.Me.Fake.fake_user!()
      assert {:ok, circle} = Circles.create(user, "mine")
      assert {:ok, others} = Circles.create(Bonfire.Me.Fake.fake_user!(), "not mine")

      for opts <- [[], [extra_ids_to_include: []], [extra_ids_to_include: nil]] do
        query = Circles.query_my(user, opts)
        {sql, _} = Ecto.Adapters.SQL.to_sql(:all, repo(), query)
        ids = query |> repo().all() |> Enum.map(& &1.id)

        assert circle.id in ids
        refute others.id in ids
        refute sql =~ ~r/"caretaker_id" = ANY\(\$\d+\)\) OR/
      end
    end

    test "includes the extra ids when there are some" do
      user = Bonfire.Me.Fake.fake_user!()
      assert {:ok, circle} = Circles.create(user, "mine")
      assert {:ok, extra} = Circles.create(Bonfire.Me.Fake.fake_user!(), "extra")
      assert {:ok, others} = Circles.create(Bonfire.Me.Fake.fake_user!(), "not mine")

      ids =
        Circles.query_my(user, extra_ids_to_include: [extra.id])
        |> repo().all()
        |> Enum.map(& &1.id)

      assert circle.id in ids
      assert extra.id in ids
      refute others.id in ids
    end
  end

  test "listing my circles (which I'm caretaker of) works" do
    user = Bonfire.Me.Fake.fake_user!()
    name = "test circle"
    assert {:ok, circle} = Circles.create(user, name)

    assert circles =
             Circles.list_my(user)
             |> debug("mycircles")

    circles = e(circles, :edges, nil) || circles

    assert is_list(circles)
    # is this right?
    # assert length(circles) > length(Bonfire.Boundaries.Circles.list_built_ins()) - 5
    assert length(circles) > 0

    # my_circle = List.last(circles)
    my_circle = Enum.find(circles, fn %{id: id} -> id == circle.id end)
    my_circle = repo().maybe_preload(my_circle, [:named, :caretaker])

    assert name == my_circle.named.name
    assert user.id == my_circle.caretaker.caretaker_id
  end

  test "cannot list someone else's circles (which they're caretaker of) " do
    user = Bonfire.Me.Fake.fake_user!()
    name = "test circle"
    assert {:ok, circle} = Circles.create(user, name)

    me = Bonfire.Me.Fake.fake_user!()

    assert circles =
             Circles.list_my(me)
             |> debug("mycircles")

    # is this right?
    assert length(circles) <= length(Bonfire.Boundaries.Circles.list_built_ins()) - 5
  end

  # test "listing circles I am permitted to see works" do
  #   user = Bonfire.Me.Fake.fake_user!()
  #   name = "test circle"
  #   assert {:ok, circle} = Circles.create(user, name)

  #   assert circles = Circles.list_visible(user)
  #   |> debug("visicircles")
  #   assert is_list(circles) and length(circles) > 0

  #   my_circle = List.first(circles)
  #   my_circle = repo().maybe_preload(my_circle, [:named, :caretaker])

  #   assert name == my_circle.named.name
  #   assert user.id == my_circle.caretaker.caretaker_id
  # end

  test "cannot list circles which I am not permitted to see" do
    me = Bonfire.Me.Fake.fake_user!()
    user = Bonfire.Me.Fake.fake_user!()
    name = "test circle by other user"
    assert {:ok, circle} = Circles.create(user, name)

    assert circles =
             Circles.list_visible(me)
             |> repo().preload([:named, :caretaker])

    # debug(circles, "circles visible to me")
    assert length(circles) == 5
  end

  test "can create a circle and add people to it" do
    # create a bunch of users
    account = Bonfire.Me.Fake.fake_account!()
    me = Bonfire.Me.Fake.fake_user!(account)
    alice = Bonfire.Me.Fake.fake_user!(account)
    bob = Bonfire.Me.Fake.fake_user!(account)
    carl = Bonfire.Me.Fake.fake_user!(account)

    # create a circle with alice and bob
    {:ok, circle} = Circles.create(me, %{named: %{name: "family"}})
    {:ok, _} = Circles.add_to_circles(alice, circle, skip_boundary_check: true)
    {:ok, _} = Circles.add_to_circles(bob, circle, skip_boundary_check: true)

    assert Bonfire.Boundaries.Circles.is_encircled_by?(alice, circle)
    assert Bonfire.Boundaries.Circles.is_encircled_by?(bob, circle)
    refute Bonfire.Boundaries.Circles.is_encircled_by?(carl, circle)
  end

  test "lists management counts and bounded member previews" do
    # the account holds 5 profiles (me plus 4 members), more than the default per-account cap of 4
    Process.put([:bonfire_me, Bonfire.Me.Users, :max_per_account], 5)

    account = Bonfire.Me.Fake.fake_account!()
    me = Bonfire.Me.Fake.fake_user!(account)
    members = Enum.map(1..4, fn _ -> Bonfire.Me.Fake.fake_user!(account) end)

    {:ok, circle} = Circles.create(me, %{named: %{name: "organisers"}})
    Enum.each(members, &Circles.add_to_circles(&1, circle, skip_boundary_check: true))

    [listed_circle] =
      Circles.list_my_for_manager(me,
        exclude_stereotypes: true,
        exclude_built_ins: true
      )

    assert listed_circle.id == circle.id
    assert listed_circle.encircles_count == 4

    previews = Circles.list_member_previews([circle.id], limit: 3)

    assert previews |> Map.fetch!(circle.id) |> length() == 3

    assert Enum.all?(Map.fetch!(previews, circle.id), fn member ->
             member.subject.profile.id
           end)
  end

  test "get_for_manager refuses stereotype circles" do
    me = Bonfire.Me.Fake.fake_user!()

    {:ok, circle} = Circles.create(me, %{named: %{name: "custom"}})
    assert {:ok, _} = Circles.get_for_manager(circle.id, me)

    assert [stereotype_circle | _] = Circles.get_stereotype_circles(me, [:followed, :followers])

    assert {:error, _} = Circles.get_for_manager(stereotype_circle.id, me)
  end

  test "applies a blank description as nil instead of dropping the key" do
    changeset = Circles.details_changeset(%{name: "Friends", description: ""})

    assert changeset.valid?
    assert %{name: "Friends", description: nil} = Ecto.Changeset.apply_changes(changeset)
  end

  test "validates circle details" do
    assert Circles.details_changeset(%{
             name: "Mutual aid",
             description: "Neighbours helping neighbours"
           }).valid?

    refute Circles.details_changeset(%{name: ""}).valid?
    refute Circles.details_changeset(%{name: String.duplicate("a", 65)}).valid?

    refute Circles.details_changeset(%{name: "Friends", description: String.duplicate("a", 241)}).valid?
  end

  test "deleting a circle works" do
    user = Bonfire.Me.Fake.fake_user!()
    circles = Circles.list_my(user)
    assert {:ok, _} = Circles.delete(List.first(circles), current_user: user)
  end
end
