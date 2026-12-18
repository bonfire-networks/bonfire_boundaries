defmodule Bonfire.Boundaries.PublicPostRecipientsTest do
  @moduledoc """
  A public post already lets every local and remote user read and interact with it, so the person it replies to and the people it mentions get no grants of their own: no ACL is created for the post just to repeat what its preset gives. Under a preset that doesn't cover them (eg. `mentions`), or with per-action changes, they keep their own grants.
  """
  use Bonfire.Boundaries.DataCase, async: true
  @moduletag :backend

  import Tesla.Mock
  alias Bonfire.Me.Fake
  alias Bonfire.Posts
  alias Bonfire.Boundaries.Acls

  setup do
    # fake_remote_user fetches the mocked actor over (mocked) HTTP
    mock_global(fn env -> ActivityPub.Test.HttpRequestMock.request(env) end)
    :ok
  end

  defp publish(user, html_body, boundary, opts \\ []) do
    {reply_to, opts} = Keyword.pop(opts, :reply_to)

    attrs =
      %{post_content: %{html_body: html_body}}
      |> then(&if reply_to, do: Map.put(&1, :reply_to_id, reply_to.id), else: &1)

    {:ok, post} =
      Posts.publish([current_user: user, post_attrs: attrs, boundary: boundary] ++ opts)

    post
  end

  defp may_interact?(user, post),
    do: Bonfire.Boundaries.can?(user, [:read, :reply, :like], post)

  describe "a public reply" do
    test "to a local author adds no ACL of its own" do
      author = Fake.fake_user!()
      replier = Fake.fake_user!()
      post = publish(author, "a thought", "public")

      reply = publish(replier, "agreed", "public", reply_to: post)

      # the positive first: they can still read and interact with it
      assert may_interact?(author, reply)
      assert Acls.list_object_custom_acls(reply) == []
    end

    test "to a remote author adds no ACL of its own" do
      {:ok, remote} = Bonfire.Federate.ActivityPub.Simulate.fake_remote_user()
      remote = repo().maybe_preload(remote, :peered)
      replier = Fake.fake_user!()
      post = publish(remote, "a remote thought", "public")

      reply = publish(replier, "agreed", "public", reply_to: post)

      assert may_interact?(remote, reply)
      assert Acls.list_object_custom_acls(reply) == []
    end

    test "that turns replies off for local users keeps its recipients' own grants" do
      author = Fake.fake_user!()
      replier = Fake.fake_user!()
      mentioned = Fake.fake_user!()
      post = publish(author, "a thought", "public")

      reply =
        publish(replier, "@#{mentioned.character.username} agreed", "public",
          reply_to: post,
          to_circles: [{:local, verbs: [{:reply, false}]}]
        )

      assert [_] = Acls.list_object_custom_acls(reply)
      assert Bonfire.Boundaries.can?(mentioned, :read, reply)
    end
  end

  test "a public post mentioning a local user adds no ACL of its own" do
    author = Fake.fake_user!()
    mentioned = Fake.fake_user!()
    post = publish(author, "@#{mentioned.character.username} look", "public")

    assert may_interact?(mentioned, post)
    assert Acls.list_object_custom_acls(post) == []
  end

  # only what arrives by federation shares an instance ACL: a local post's grants stay in its own ACL, where its author can edit them
  test "a local public post that lets local users quote it keeps its own ACL" do
    author = Fake.fake_user!()
    post = publish(author, "quote me", "public", to_circles: [{:local, verbs: [:quote]}])

    assert Bonfire.Boundaries.can?(Fake.fake_user!(), :quote, post)
    assert [_] = Acls.list_object_custom_acls(post)
  end

  test "a post that only its mentions may see gives them their own grants" do
    author = Fake.fake_user!()
    mentioned = Fake.fake_user!()
    post = publish(author, "@#{mentioned.character.username} psst", "mentions")

    assert [_] = Acls.list_object_custom_acls(post)
    assert Bonfire.Boundaries.can?(mentioned, :read, post)
  end
end
