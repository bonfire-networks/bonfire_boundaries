defmodule Bonfire.Boundaries.ManagedCirclesTest do
  @moduledoc """
  Instance circles that an outside source (a Ghost tier, a Stripe membership) owns by name prefix. Each source reconciles only the circles under its own prefix, so one source never removes a user from another's circles or from circles an admin made by hand.
  """
  # `async: false`: these are instance-scoped circles, shared state across concurrent tests
  use Bonfire.Boundaries.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Boundaries.Circles
  alias Bonfire.Boundaries.ManagedCircles
  alias Bonfire.Boundaries.Scaffold.Instance, as: InstanceScaffold
  alias Bonfire.Me.Fake

  defp get_or_create!(prefix, slug) do
    assert {:ok, circle, _state} =
             ManagedCircles.get_or_create(prefix, slug, "Summary #{slug}", %{slug: slug})

    circle
  end

  defp lookup(name) do
    with {:ok, circle} <- Circles.get_by_name(name, InstanceScaffold.admin_circle()),
         do: {:ok, repo().preload(circle, :extra_info)}
  end

  defp current_names(user, prefix) do
    InstanceScaffold.admin_circle()
    |> Circles.circles_containing_subject(user)
    |> Enum.map(& &1.named.name)
    |> Enum.filter(&String.starts_with?(&1, prefix))
    |> Enum.sort()
  end

  defp all_names(user) do
    InstanceScaffold.admin_circle()
    |> Circles.circles_containing_subject(user)
    |> Enum.map(& &1.named.name)
  end

  describe "get_or_create/4" do
    test "creates the circle, then reports :unchanged, leaving one circle" do
      assert {:ok, circle, :created} =
               ManagedCircles.get_or_create("a:", "gold", "Gold tier", %{slug: "gold"})

      assert circle.named.name == "a:gold"

      assert {:ok, same, :unchanged} =
               ManagedCircles.get_or_create("a:", "gold", "Gold tier", %{slug: "gold"})

      assert same.id == circle.id

      assert [_] = Enum.filter(Circles.list_my(:instance), &(&1.named.name == "a:gold"))
    end

    test "refreshes the summary and info when they change" do
      assert {:ok, _, :created} =
               ManagedCircles.get_or_create("a:", "gold", "Gold", %{slug: "gold", n: 1})

      assert {:ok, circle, :updated} =
               ManagedCircles.get_or_create("a:", "gold", "Gold+", %{slug: "gold", n: 2})

      assert circle.extra_info.summary == "Gold+"

      assert {:ok, _, :unchanged} =
               ManagedCircles.get_or_create("a:", "gold", "Gold+", %{slug: "gold", n: 2})
    end
  end

  describe "reconcile/4" do
    test "adds and removes only circles of its own prefix" do
      user = Fake.fake_user!()
      a1 = get_or_create!("a:", "one")
      get_or_create!("a:", "two")
      b1 = get_or_create!("b:", "one")
      {:ok, plain} = Circles.create(:instance, %{named: %{name: "plain-circle"}})

      for c <- [a1, b1, plain],
          do: assert({:ok, _} = Circles.add_to_circles(user, c, skip_boundary_check: true))

      assert {:ok, %{added: 1, removed: 1}} = ManagedCircles.reconcile(user, "a:", ["two"])

      assert current_names(user, "a:") == ["a:two"]
      names = all_names(user)
      assert "b:one" in names
      assert "plain-circle" in names
      refute "a:one" in names
    end

    test "is a no-op when already in sync, and skips slugs with no circle" do
      user = Fake.fake_user!()
      get_or_create!("a:", "one")

      assert {:ok, %{added: 1, removed: 0}} =
               ManagedCircles.reconcile(user, "a:", ["one", "nope"])

      assert {:ok, %{added: 0, removed: 0}} =
               ManagedCircles.reconcile(user, "a:", ["one", "nope"])
    end

    test "takes a pre-resolved circle map" do
      user = Fake.fake_user!()
      get_or_create!("a:", "one")
      get_or_create!("a:", "two")
      map = ManagedCircles.circle_map("a:", ["one", "two"])

      assert %{"one" => _, "two" => _} = map

      assert {:ok, %{added: 1, removed: 0}} =
               ManagedCircles.reconcile(user, "a:", ["two"], circle_map: map)

      assert current_names(user, "a:") == ["a:two"]
    end
  end

  describe "archive_missing/2" do
    test "marks only own-prefix circles whose slug is gone, once, and reconcile then drops members" do
      user = Fake.fake_user!()
      keep = get_or_create!("a:", "keep")
      gone = get_or_create!("a:", "gone")
      get_or_create!("b:", "gone")
      for c <- [keep, gone], do: Circles.add_to_circles(user, c, skip_boundary_check: true)

      assert [{"gone", {:ok, :archived}}] =
               ManagedCircles.archive_missing("a:", ["keep"])
               |> Enum.filter(&(elem(&1, 0) == "gone"))

      assert [{"gone", {:ok, :unchanged}}] =
               ManagedCircles.archive_missing("a:", ["keep"])
               |> Enum.filter(&(elem(&1, 0) == "gone"))

      {:ok, gone} = lookup("a:gone")
      assert gone.extra_info.summary =~ "(archived)"
      {:ok, keep} = lookup("a:keep")
      refute keep.extra_info.summary =~ "(archived)"
      {:ok, other} = lookup("b:gone")
      refute other.extra_info.summary =~ "(archived)"

      assert {:ok, %{added: 0, removed: 1}} = ManagedCircles.reconcile(user, "a:", ["keep"])
      assert current_names(user, "a:") == ["a:keep"]
    end
  end

  describe "revoke_all/2" do
    test "removes every circle of the prefix and nothing else, keeping the user" do
      user = Fake.fake_user!()
      a1 = get_or_create!("a:", "one")
      a2 = get_or_create!("a:", "two")
      b1 = get_or_create!("b:", "one")

      for c <- [a1, a2, b1],
          do: assert({:ok, _} = Circles.add_to_circles(user, c, skip_boundary_check: true))

      assert {:ok, 2} = ManagedCircles.revoke_all(user, "a:")

      assert current_names(user, "a:") == []
      assert "b:one" in all_names(user)
      assert {:ok, 0} = ManagedCircles.revoke_all(user, "a:")
      assert {:ok, _} = Bonfire.Me.Users.by_id(user.id)
    end
  end
end
