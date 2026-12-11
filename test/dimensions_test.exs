defmodule Bonfire.Boundaries.DimensionsTest do
  @moduledoc """
  Applying a membership slug (`open`, `local:members`, `on_request`, `invite_only`) to an object that is not a group: a post stands in for an event, since the module only deals in ACLs on an object.

  The base object is a `mentions` post with nobody mentioned, so no ACL on it grants `:join` or `:request`, and each answer below comes from the membership slug alone.
  """
  use Bonfire.Boundaries.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Boundaries.Circles
  alias Bonfire.Boundaries.Dimensions
  alias Bonfire.Me.Fake

  import Tesla.Mock

  setup do
    # fake_remote_user fetches the mocked actor over (mocked) HTTP, which needs federation on
    mock_global(fn env -> ActivityPub.Test.HttpRequestMock.request(env) end)
    {:ok, remote} = Bonfire.Federate.ActivityPub.Simulate.fake_remote_user()

    # nothing after this federates; publishing otherwise spawns federation tasks with no DB ownership in tests
    Process.put(:federating, false)

    author = Fake.fake_user!()

    {:ok,
     author: author,
     local: Fake.fake_user!(),
     remote: remote,
     post: Bonfire.Posts.Fake.fake_post!(author, "mentions")}
  end

  defp verdicts(who, post) do
    for verb <- [:join, :request], do: {verb, Bonfire.Boundaries.can?(who, verb, post) == true}
  end

  # {local user, remote user, guest}, each as the `:join` and `:request` answers
  @expected %{
    "open" =>
      {[join: true, request: true], [join: true, request: true], [join: true, request: false]},
    "local:members" =>
      {[join: true, request: false], [join: false, request: false], [join: false, request: false]},
    "on_request" =>
      {[join: false, request: true], [join: false, request: true], [join: false, request: false]},
    "invite_only" =>
      {[join: false, request: false], [join: false, request: false],
       [join: false, request: false]}
  }

  for {slug, {local, remote, guest}} <- @expected do
    test "#{slug} gives the local user, the remote user and the guest their verbs", ctx do
      assert verdicts(ctx.local, ctx.post) == [join: false, request: false],
             "control: nothing grants these before a membership is applied"

      assert :ok = Dimensions.apply_membership(ctx.post, unquote(slug), current_user: ctx.author)

      assert verdicts(ctx.local, ctx.post) == unquote(local)
      assert verdicts(ctx.remote, ctx.post) == unquote(remote)
      assert verdicts(:guest, ctx.post) == unquote(guest)
    end
  end

  test "changing the slug removes what the old one granted", ctx do
    assert :ok = Dimensions.apply_membership(ctx.post, "open", current_user: ctx.author)
    assert verdicts(ctx.remote, ctx.post) == [join: true, request: true]

    assert :ok = Dimensions.apply_membership(ctx.post, "local:members", current_user: ctx.author)
    assert verdicts(ctx.remote, ctx.post) == [join: false, request: false]
    assert verdicts(ctx.local, ctx.post) == [join: true, request: false]

    assert :ok = Dimensions.apply_membership(ctx.post, "on_request", current_user: ctx.author)
    assert verdicts(ctx.local, ctx.post) == [join: false, request: true]

    assert :ok = Dimensions.apply_membership(ctx.post, "invite_only", current_user: ctx.author)
    assert verdicts(ctx.local, ctx.post) == [join: false, request: false]
    assert verdicts(ctx.remote, ctx.post) == [join: false, request: false]
  end

  test "applying the same slug twice changes nothing", ctx do
    assert :ok = Dimensions.apply_membership(ctx.post, "local:members", current_user: ctx.author)
    assert :ok = Dimensions.apply_membership(ctx.post, "local:members", current_user: ctx.author)
    assert verdicts(ctx.local, ctx.post) == [join: true, request: false]
  end

  test "a system path may apply a membership with skip_boundary_check", ctx do
    assert :ok = Dimensions.apply_membership(ctx.post, "open", skip_boundary_check: true)
    assert verdicts(ctx.remote, ctx.post) == [join: true, request: true]
  end

  test "someone who may not configure the object is refused", ctx do
    assert {:error, :not_permitted} =
             Dimensions.apply_membership(ctx.post, "open", current_user: ctx.local)

    assert verdicts(ctx.remote, ctx.post) == [join: false, request: false]
  end

  test "a slug the dimension does not offer is refused, and the object keeps what it had", ctx do
    assert :ok = Dimensions.apply_membership(ctx.post, "open", current_user: ctx.author)

    for bad <- ["nonsense", "global", "anyone", nil] do
      assert {:error, _} = Dimensions.apply_membership(ctx.post, bad, current_user: ctx.author)
    end

    assert verdicts(ctx.remote, ctx.post) == [join: true, request: true]
  end

  test "validate_slugs/1 checks each dimension's slug against its own options" do
    assert :ok = Dimensions.validate_slugs(membership: "open", visibility: "global")
    assert {:error, _} = Dimensions.validate_slugs(membership: "global")
    assert {:error, _} = Dimensions.validate_slugs(membership: "open", visibility: "open")
  end

  describe "the audience of an invite-only object" do
    setup ctx do
      {:ok, circle} = Circles.create(ctx.author, %{named: %{name: "invitees"}})
      circle_member = Fake.fake_user!()
      picked = Fake.fake_user!()
      outsider = Fake.fake_user!()
      Circles.add_to_circles(circle_member, circle, current_user: ctx.author)

      post =
        Bonfire.Posts.Fake.fake_post!(ctx.author, "mentions", nil,
          to_circles: [uid(circle), uid(picked)]
        )

      {:ok, post: post, circle_member: circle_member, picked: picked, outsider: outsider}
    end

    test "invite_only alone gives its audience no :join; granting it does, to nobody else", ctx do
      assert :ok = Dimensions.apply_membership(ctx.post, "invite_only", current_user: ctx.author)

      for who <- [ctx.circle_member, ctx.picked, ctx.outsider],
          do: refute(Bonfire.Boundaries.can?(who, :join, ctx.post) == true)

      assert :ok = Dimensions.grant_to_audience(ctx.post, :join, current_user: ctx.author)

      assert Bonfire.Boundaries.can?(ctx.circle_member, :join, ctx.post) == true
      assert Bonfire.Boundaries.can?(ctx.picked, :join, ctx.post) == true
      refute Bonfire.Boundaries.can?(ctx.outsider, :join, ctx.post) == true
      refute Bonfire.Boundaries.can?(:guest, :join, ctx.post) == true
      refute Bonfire.Boundaries.can?(ctx.outsider, :request, ctx.post) == true
    end

    test "an object with no audience of its own grants nothing", ctx do
      bare = Bonfire.Posts.Fake.fake_post!(ctx.author, "mentions")
      assert :ok = Dimensions.grant_to_audience(bare, :join, current_user: ctx.author)
      refute Bonfire.Boundaries.can?(ctx.outsider, :join, bare) == true
    end
  end
end
