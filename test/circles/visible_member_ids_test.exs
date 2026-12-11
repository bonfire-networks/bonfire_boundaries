defmodule Bonfire.Boundaries.Circles.VisibleMemberIdsTest do
  @moduledoc """
  The ids of all of a circle's members a viewer may `:see`, in one query: the same members `list_members/2` lists for that viewer, without its pages (eg. for the events of a circle's members).
  """
  use Bonfire.Boundaries.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Boundaries.Circles
  alias Bonfire.Me.Fake

  setup do
    owner = Fake.fake_user!()
    discoverable = Fake.fake_user!()
    undiscoverable = Fake.fake_user!("hidden member", %{}, undiscoverable: true)
    {:ok, circle} = Circles.create(owner, "regulars")

    for member <- [discoverable, undiscoverable] do
      {:ok, _} = Circles.add_to_circles(member, circle, skip_boundary_check: true)
    end

    {:ok,
     owner: owner, circle: circle, discoverable: discoverable, undiscoverable: undiscoverable}
  end

  defp listed_ids(circle, opts),
    do:
      circle
      |> Circles.list_members(opts ++ [limit: 50])
      |> Map.get(:edges, [])
      |> Enum.map(& &1.subject_id)
      |> Enum.sort()

  test "a guest gets the members who may be seen, as list_members/2 lists them", %{
    circle: circle,
    discoverable: discoverable,
    undiscoverable: undiscoverable
  } do
    ids = Circles.visible_member_ids(circle, current_user: nil)

    assert discoverable.id in ids
    refute undiscoverable.id in ids
    assert Enum.sort(ids) == listed_ids(circle, current_user: nil)
  end

  test "the circle's caretaker gets every member they added, as list_members/2 lists them", %{
    owner: owner,
    circle: circle,
    discoverable: discoverable,
    undiscoverable: undiscoverable
  } do
    ids = Circles.visible_member_ids(circle, current_user: owner)

    assert Enum.sort(ids) == Enum.sort([discoverable.id, undiscoverable.id])
    assert Enum.sort(ids) == listed_ids(circle, current_user: owner)
  end
end
