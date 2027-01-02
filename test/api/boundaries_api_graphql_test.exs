defmodule Bonfire.Boundaries.API.GraphQLTest do
  use Bonfire.Boundaries.DataCase, async: true

  alias Bonfire.API.GraphQL.Schema
  alias Bonfire.Boundaries.Acls
  alias Bonfire.Boundaries.Circles
  alias Bonfire.Social.Graph.Follows

  import Bonfire.Me.Fake

  @moduletag :graphql

  @query """
  query($ctx: String) {
    boundaries(context: $ctx) {
      context
      presets { id label description icon dimensions { key value } overrides_locked }
      overrides { key label help }
      dimensions { key label options { value label icon description disabled } }
    }
  }
  """

  @post_options_query """
  query {
    boundaries(context: "post") {
      options {
        id
        label
        description
        custom
        slug
      }
    }
  }
  """

  @create_post_mutation """
  mutation($content: PostContentInput!, $boundary: String) {
    create_post(post_content: $content, boundary: $boundary) { id }
  }
  """

  @add_to_circle_mutation """
  mutation($circleId: ID!, $subjectIds: [ID!]!) {
    add_to_circle(circle_id: $circleId, subject_ids: $subjectIds)
  }
  """

  @remove_from_circle_mutation """
  mutation($circleId: ID!, $subjectIds: [ID!]!) {
    remove_from_circle(circle_id: $circleId, subject_ids: $subjectIds)
  }
  """

  @create_circle_mutation """
  mutation($circle: CircleInput!) {
    create_circle(circle: $circle) {
      id
      name
      summary
    }
  }
  """

  @update_circle_mutation """
  mutation($id: ID!, $circle: CircleInput!) {
    update_circle(id: $id, circle: $circle) {
      id
      name
      summary
    }
  }
  """

  @delete_circle_mutation """
  mutation($id: ID!) {
    delete_circle(id: $id)
  }
  """

  test "BoundaryLabelledOption type has value, label, icon, description fields" do
    {:ok, result} =
      Absinthe.run(~S|{ __type(name: "BoundaryLabelledOption") { fields { name } } }|, Schema)

    names = get_in(result, [:data, "__type", "fields"]) |> Enum.map(& &1["name"])
    assert "value" in names
    assert "label" in names
    assert "icon" in names
    assert "description" in names
    refute result[:errors]
  end

  test "post boundaries options returns built-in audiences without auth" do
    {:ok, result} = Absinthe.run(@post_options_query, Schema)

    refute result[:errors]

    options = get_in(result, [:data, "boundaries", "options"])
    assert is_list(options) and options != []

    ids = Enum.map(options, & &1["id"])
    assert "public" in ids
    assert "local" in ids
    assert "mentions" in ids
    assert Enum.all?(options, &(&1["custom"] == false))
  end

  test "post boundaries options gives a guest only the presets, each with its slug" do
    {:ok, result} = Absinthe.run(@post_options_query, Schema)

    options = get_in(result, [:data, "boundaries", "options"])
    assert Enum.map(options, & &1["id"]) == ["public", "local", "mentions"]
    assert Enum.all?(options, &(&1["slug"] == &1["id"]))
  end

  test "post boundaries options has the user's own Follows audience once, by its real id" do
    me = fake_user!()

    assert [%{"id" => id} = follows] = Enum.filter(post_options(me), &(&1["slug"] == "follows"))

    assert %{"label" => "Follows", "description" => "Only people you follow.", "custom" => true} =
             follows

    [acl] =
      Bonfire.Boundaries.find_caretaker_stereotypes(
        me,
        [Acls.get_id!(:followed_may_reply)],
        Bonfire.Data.AccessControl.Acl
      )

    assert id == acl.id

    refute id in Enum.map(post_options(fake_user!()), & &1["id"]),
           "another user has their own, not this one"
  end

  test "post boundaries options has the user's custom boundaries, and not the ACLs the system manages" do
    me = fake_user!()
    {:ok, acl} = Acls.create(%{named: %{name: "pandora"}}, current_user: me)

    personal = Enum.filter(post_options(me), & &1["custom"])

    assert Enum.sort(Enum.map(personal, & &1["label"])) == ["Follows", "pandora"]

    assert %{"id" => id, "slug" => nil} = Enum.find(personal, &(&1["label"] == "pandora"))
    assert id == acl.id
  end

  test "a post made with the Follows audience is for the people its author follows" do
    [me, followed, follower, stranger] = for _ <- 1..4, do: fake_user!()
    {:ok, _} = Follows.follow(me, followed)
    {:ok, _} = Follows.follow(follower, me)

    %{"id" => follows_id} = Enum.find(post_options(me), &(&1["slug"] == "follows"))

    {:ok, result} =
      Absinthe.run(@create_post_mutation, Schema,
        variables: %{
          "content" => %{"html_body" => "for the people I follow"},
          "boundary" => follows_id
        },
        context: Schema.context(%{current_user: me})
      )

    refute result[:errors]
    post_id = get_in(result, [:data, "create_post", "id"])

    assert {:ok, _} = Bonfire.Posts.read(post_id, current_user: me)
    assert {:ok, _} = Bonfire.Posts.read(post_id, current_user: followed)

    for {who, user} <- [
          {"a follower the author doesn't follow", follower},
          {"a stranger", stranger},
          {"a guest", nil}
        ] do
      refute match?({:ok, _}, Bonfire.Posts.read(post_id, current_user: user)),
             "#{who} can't read it"
    end
  end

  defp post_options(user) do
    {:ok, result} =
      Absinthe.run(@post_options_query, Schema, context: Schema.context(%{current_user: user}))

    refute result[:errors]
    get_in(result, [:data, "boundaries", "options"])
  end

  test "returns group presets from runtime config" do
    {:ok, result} = Absinthe.run(@query, Schema, variables: %{"ctx" => "group"})
    ids = get_in(result, [:data, "boundaries", "presets"]) |> Enum.map(& &1["id"])
    assert "local_community" in ids
    # replaced by `local_community`, so not offered (still defined, for groups already on it)
    refute "public_local_community" in ids
    assert "private_club" in ids
    assert "announcement_channel" in ids
  end

  test "each preset includes all 4 dimension keys" do
    {:ok, result} = Absinthe.run(@query, Schema, variables: %{"ctx" => "group"})
    presets = get_in(result, [:data, "boundaries", "presets"])

    for preset <- presets do
      dim_keys = Enum.map(preset["dimensions"], & &1["key"])
      assert "membership" in dim_keys
      assert "visibility" in dim_keys
      assert "participation" in dim_keys
      assert "default_content_visibility" in dim_keys
    end
  end

  test "presets include overrides_locked list" do
    {:ok, result} = Absinthe.run(@query, Schema, variables: %{"ctx" => "group"})
    presets = get_in(result, [:data, "boundaries", "presets"])
    private_club = Enum.find(presets, &(&1["id"] == "private_club"))
    assert is_list(private_club["overrides_locked"])
    assert "federate" in private_club["overrides_locked"]
  end

  test "returns layer2 override toggles" do
    {:ok, result} = Absinthe.run(@query, Schema, variables: %{"ctx" => "group"})
    keys = get_in(result, [:data, "boundaries", "overrides"]) |> Enum.map(& &1["key"])
    assert "joins_need_approval" in keys
    assert "nonmembers_may_post" in keys
    assert "federate" in keys

    #  assert "discoverable" in keys # withheld until it stops rewriting the `read` bit along with `see` — a client offered it would unlist a group and grant read to everyone in one click"
  end

  test "membership dimension has expected options" do
    {:ok, result} = Absinthe.run(@query, Schema, variables: %{"ctx" => "group"})
    dims = get_in(result, [:data, "boundaries", "dimensions"])
    membership = Enum.find(dims, &(&1["key"] == "membership"))
    assert membership
    values = Enum.map(membership["options"], & &1["value"])
    assert "open" in values
    assert "on_request" in values
    assert "invite_only" in values
  end

  test "disabled on dimension option is a string or nil, not boolean" do
    {:ok, result} = Absinthe.run(@query, Schema, variables: %{"ctx" => "group"})
    dims = get_in(result, [:data, "boundaries", "dimensions"])

    for dim <- dims, opt <- dim["options"] do
      assert opt["disabled"] == nil or is_binary(opt["disabled"]),
             "disabled should be string or nil, got: #{inspect(opt["disabled"])} for #{opt["value"]}"
    end
  end

  test "BoundaryPreset type exists in schema" do
    {:ok, result} =
      Absinthe.run(~S|{ __type(name: "BoundaryPreset") { fields { name } } }|, Schema)

    names = get_in(result, [:data, "__type", "fields"]) |> Enum.map(& &1["name"])
    assert "id" in names
    assert "label" in names
    assert "dimensions" in names
    assert "overridesLocked" in names
    refute result[:errors]
  end

  test "add_to_circle returns a GraphQL error for empty subject ids" do
    user = fake_user!()
    {:ok, circle} = Circles.create(user, %{named: %{name: "graphql circle"}})

    {:ok, result} =
      Absinthe.run(@add_to_circle_mutation, Schema,
        variables: %{"circleId" => circle.id, "subjectIds" => []},
        context: Schema.context(%{current_user: user})
      )

    assert result[:errors]
    assert get_in(result, [:data, "add_to_circle"]) == nil
  end

  test "remove_from_circle returns a GraphQL error for empty subject ids" do
    user = fake_user!()
    {:ok, circle} = Circles.create(user, %{named: %{name: "graphql circle"}})

    {:ok, result} =
      Absinthe.run(@remove_from_circle_mutation, Schema,
        variables: %{"circleId" => circle.id, "subjectIds" => []},
        context: Schema.context(%{current_user: user})
      )

    assert result[:errors]
    assert get_in(result, [:data, "remove_from_circle"]) == nil
  end

  test "circle CRUD mutations return useful success payloads" do
    user = fake_user!()

    {:ok, create_result} =
      Absinthe.run(@create_circle_mutation, Schema,
        variables: %{
          "circle" => %{
            "name" => "GraphQL friends",
            "summary" => "People I know from GraphQL"
          }
        },
        context: Schema.context(%{current_user: user})
      )

    refute create_result[:errors]
    created = get_in(create_result, [:data, "create_circle"])
    assert is_binary(created["id"])
    assert created["name"] == "GraphQL friends"
    assert created["summary"] == "People I know from GraphQL"

    {:ok, update_result} =
      Absinthe.run(@update_circle_mutation, Schema,
        variables: %{
          "id" => created["id"],
          "circle" => %{
            "name" => "GraphQL close friends",
            "summary" => "People I trust with test fixtures"
          }
        },
        context: Schema.context(%{current_user: user})
      )

    refute update_result[:errors]
    updated = get_in(update_result, [:data, "update_circle"])
    assert updated["id"] == created["id"]
    assert updated["name"] == "GraphQL close friends"
    assert updated["summary"] == "People I trust with test fixtures"

    {:ok, delete_result} =
      Absinthe.run(@delete_circle_mutation, Schema,
        variables: %{"id" => created["id"]},
        context: Schema.context(%{current_user: user})
      )

    refute delete_result[:errors]
    assert get_in(delete_result, [:data, "delete_circle"]) == true
  end

  test "circle update and delete return GraphQL errors for missing ids" do
    user = fake_user!()
    missing_id = "01JABCDEF0000000000000000G"

    {:ok, update_result} =
      Absinthe.run(@update_circle_mutation, Schema,
        variables: %{
          "id" => missing_id,
          "circle" => %{"name" => "Missing circle"}
        },
        context: Schema.context(%{current_user: user})
      )

    assert update_result[:errors]
    assert get_in(update_result, [:data, "update_circle"]) == nil

    {:ok, delete_result} =
      Absinthe.run(@delete_circle_mutation, Schema,
        variables: %{"id" => missing_id},
        context: Schema.context(%{current_user: user})
      )

    assert delete_result[:errors]
    assert get_in(delete_result, [:data, "delete_circle"]) == nil
  end
end
