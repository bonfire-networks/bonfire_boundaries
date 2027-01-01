defmodule Bonfire.Boundaries.Controlleds do
  @moduledoc """
  An object is linked to one or more `Acl`s by the `Controlled` multimixin, which pairs an object ID with an ACL ID.
  Because it is a multimixin, a given object can have multiple ACLs applied. In the case of overlap, permissions are combined with `false` being prioritised.

  The `Controlled` multimixin link an object to one or more ACLs. This allows for applying multiple boundaries to the same object. In case of overlapping permissions, the system combines them following the logic described in `Bonfire.Boundaries`.

  The corresponding Ecto schema is `Bonfire.Data.AccessControl.Controlled` which is defined in a [seperate repo](https://github.com/bonfire-networks/bonfire_data_access_control).

  """
  use Arrows
  import Bonfire.Boundaries.Integration
  import Ecto.Query
  import EctoSparkles
  import Untangle
  use Bonfire.Common.Utils
  # use Bonfire.Common.Config
  # alias Bonfire.Common.Cache
  alias Bonfire.Boundaries.Acls
  alias Bonfire.Boundaries.Grants
  # alias Bonfire.Boundaries.Controlleds
  alias Bonfire.Boundaries.Verbs
  alias Bonfire.Data.AccessControl.Controlled
  alias Bonfire.Data.AccessControl.Acl

  @doc """
  Creates a `Controlled` record with the given attributes.

  ## Examples

      iex> create(%{field: value})
      {:ok, %Controlled{}}

  """
  def create(%{} = attrs) when not is_struct(attrs) do
    repo().insert(
      changeset(attrs),
      on_conflict: :nothing
    )
  end

  @doc """
  Returns a changeset for a `Controlled` with the given attributes.

  ## Examples

      iex> changeset(%Controlled{}, %{field: value})
      %Ecto.Changeset{}

  """
  def changeset(c \\ %Controlled{}, attrs) do
    Controlled.changeset(c, attrs)
  end

  @doc """
  Lists ACLs applied to the given objects by the subject (current_user).

  ## Examples

      iex> list_on_objects_by_subject(objects, current_user)
      %{object1_id => [%Acl{}], object2_id => [%Acl{}]}

  """
  def list_on_objects_by_subject(objects, current_user) do
    repo().many(list_on_objects_by_subject_q(objects, current_user))
    |> Enum.reduce(%{}, fn c, acc ->
      id = uid(c)
      # TODO: better
      Map.put(acc, id, Map.get(acc, id, []) ++ [e(c, :acl, nil) || %Acl{id: e(c, :acl_id, nil)}])
    end)
  end

  @doc """
  Whether any of these ACLs is applied to the object, asked of the DB as a true/false rather than loading its ACLs to look.
  """
  def has_any_acl?(object, acl_ids) do
    from(c in Controlled, where: c.id == ^uid(object) and c.acl_id in ^acl_ids)
    |> repo().exists?()
  end

  @doc """
  Returns true if the given subject has a per-object grant with the given verb on the object.
  Only checks non-preset (per-object) ACLs.
  """
  def subject_has_verb_on_object?(object, subject, verb) do
    list_on_objects_by_subject_q([object], subject)
    |> where([_c, grants: grants], grants.verb_id in ^Verbs.ids(verb))
    |> repo().exists?()
  end

  @doc """
  Lists ACLs applied to an object.
  Only call this as an admin or curator of the object.

  ## Examples

      iex> list_acls_on_object(object)
      [%Acl{}]
  """
  def list_acls_on_object(object, opts \\ [])

  def list_acls_on_object(%{controlled: _} = object, opts) do
    exclude =
      e(
        opts,
        :exclude_ids,
        []
      ) ++ Acls.default_exclude_ids(false)

    object
    |> repo().maybe_preload(
      :controlled,
      # load latest
      force: true
    )
    # |> debug()
    |> repo().maybe_preload(
      controlled: [
        acl: [
          :named,
          stereotyped: [:named]
        ]
      ]
    )
    |> Map.get(:controlled)
    |> List.wrap()
    |> Enum.reject(&(e(&1, :acl_id, nil) in exclude))
  end

  def list_acls_on_object(object, opts) do
    list_objects_q(object, opts)
    |> proload(
      acl:
        {"acl_",
         [
           :named,
           stereotyped: {"stereotyped_", [:named]}
         ]}
    )
    |> repo().many()
  end

  @doc """
  Lists ACL IDs for several controlled objects in one query.

  Returns `%{object_id => MapSet.t(acl_id)}` so callers can derive list-facing
  policy metadata without loading every ACL association per object.
  """
  def list_acl_ids_on_objects(objects, opts \\ []) when is_list(objects) do
    case uids(objects) do
      [] ->
        %{}

      object_ids ->
        object_ids
        |> list_objects_q(opts)
        |> select([controlled], {controlled.id, controlled.acl_id})
        |> repo().all()
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Map.new(fn {object_id, acl_ids} -> {object_id, MapSet.new(acl_ids)} end)
    end
  end

  @doc "Loads every ACL applied to an object, with its grants, in one query. Unlike `list_on_object/2` and `list_q/1`, nothing is excluded, so denial-only ACLs such as ghosting and silencing are included (eg. when deriving a reply's boundary from its parent)."
  def list_all_acls_on_object(object) do
    object_id = uid(object)

    from(acl in Acl,
      join: controlled in Controlled,
      on: controlled.acl_id == acl.id and controlled.id == ^object_id,
      left_join: grants in assoc(acl, :grants),
      preload: [grants: grants]
    )
    |> repo().all()
  end

  @doc """
  Lists ALL boundaries (ACLs and grants) applied to an object.
  Only call this as an admin or curator of the object.

  ## Examples

      iex> list_on_object(object)
      [%Boundary{}]
  """
  def list_on_object(object, opts \\ [])

  def list_on_object(%{} = object, opts) do
    exclude =
      e(
        opts,
        :exclude_ids,
        []
      ) ++ Acls.default_exclude_ids(false)

    object
    |> repo().maybe_preload(
      :controlled,
      force: true
    )
    |> debug()
    |> repo().maybe_preload(
      controlled: [
        acl: [
          :named,
          grants: [subject: [:named, :profile, :character]],
          stereotyped: [:named]
        ]
      ]
    )
    |> Map.get(:controlled)
    |> List.wrap()
    |> Enum.reject(&(e(&1, :acl_id, nil) in exclude))
  end

  def list_on_object(object, opts) do
    list_objects_q(object, opts)
    |> proload(
      acl:
        {"acl_",
         [
           :named,
           stereotyped: {"stereotyped_", [:named]},
           grants: [:verb, subject: {"subject_", [:named, :profile, :character]}]
         ]}
    )
    |> repo().many()
  end

  # def list_all, do: repo().many(list_q())

  @doc """
  Gets a preset ACL applied to an object, if any.

  ## Examples

      iex> get_preset_on_object(object)
      %ACL{}
  """
  def get_preset_on_object(object) do
    list_presets_on_objects_q([object])
    |> limit(1)
    |> repo().one()
  end

  @doc """
  Lists presets ACLs applied to the given objects.

  ## Examples

      iex> list_presets_on_objects(objects)
      %{object_id => %Preset{}}

  """
  def list_presets_on_objects(objects, opts \\ []) do
    # FIXME: caching currently ends up with everything appearing to be public...
    # Cache.cached_preloads_for_objects("object_acl", objects, &do_list_presets_on_objects/1)
    do_list_presets_on_objects(objects, opts[:membership_object_ids])
  end

  defp do_list_presets_on_objects(objects, nil),
    do: do_list_presets_on_objects(objects, [], false)

  defp do_list_presets_on_objects(objects, membership_object_ids),
    do: do_list_presets_on_objects(objects, uids(membership_object_ids), true)

  defp do_list_presets_on_objects(objects, membership_object_ids, with_membership?)
       when is_list(objects) and length(objects) > 0 do
    # Get public ACL IDs for prioritization
    public_acl_ids = Acls.preset_acl_ids("public")
    visibility_acl_ids = Acls.preset_acl_ids()

    membership_acl_ids =
      if with_membership?,
        do:
          Bonfire.Boundaries.Presets.expected_dimension_acl_ids()[:membership]
          |> Enum.flat_map(fn {_slug, ids} -> MapSet.to_list(ids) end)
          |> Enum.uniq(),
        else: []

    rows =
      repo().many(list_presets_on_objects_q(objects, membership_object_ids, membership_acl_ids))

    presets =
      rows
      |> Enum.filter(&(e(&1, :acl_id, nil) in visibility_acl_ids))
      |> Enum.group_by(&e(&1, :id, nil))
      |> Map.new(fn {object_id, controlleds} ->
        # When an object has multiple preset ACLs, prioritize public over local/other
        best_acl =
          Enum.find(controlleds, fn c ->
            e(c, :acl_id, nil) in public_acl_ids
          end) || List.first(controlleds)

        {
          object_id,
          e(best_acl, :acl, nil) || %Acl{id: e(best_acl, :acl_id, nil)}
        }
      end)

    if with_membership? do
      by_object =
        rows
        |> Enum.filter(&(e(&1, :acl_id, nil) in membership_acl_ids))
        |> Enum.group_by(&e(&1, :id, nil), &e(&1, :acl_id, nil))

      {presets,
       Map.new(membership_object_ids, fn object_id ->
         {object_id, MapSet.new(Map.get(by_object, object_id, []))}
       end)}
    else
      presets
    end
  end

  defp do_list_presets_on_objects(_, _, with_membership?),
    do: if(with_membership?, do: {%{}, %{}}, else: %{})

  @doc """
  Lists subjects who have been granted a given verb on specified object(s).

  ## Examples

      iex> list_subjects_by_verb(objects, :read)

      iex> list_subjects_by_verb(objects, :edit, false)
  """
  def list_subjects_by_verb(objects, verb, value \\ true) when is_binary(verb) or is_atom(verb) do
    list_on_objects_by_verb_q(objects, Verbs.ids(verb), value)
    |> repo().many()
    # |> debug()
    |> Enum.flat_map(fn c ->
      # grants is a has_many list, so iterate over it directly
      (e(c, :acl, :grants, nil) || [])
      |> Enum.map(fn grant ->
        {"#{e(grant, :verb_id, nil)}-#{e(grant, :subject_id, nil)}", e(grant, :subject, nil)}
      end)
    end)
    |> Map.new()
    |> Map.values()
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Lists grants of a given verb on specified object(s).

  ## Examples

      iex> list_grants_by_verbs(objects, :read)

      iex> list_grants_by_verbs(objects, :edit, false)
  """
  def list_grants_by_verbs(objects, verbs, value \\ true) when is_list(verbs) do
    list_on_objects_by_verb_q(objects, Verbs.ids(verbs), value)
    |> repo().many()
    # |> debug()
    |> Map.new(fn c ->
      # note: Map.new discards duplicates for the same key
      {
        "#{e(c, :acl, :grants, :verb_id, nil)}-#{e(c, :acl, :grants, :subject_id, nil)}",
        e(c, :acl, :grants, nil)
      }
    end)
  end

  def list_q(opts \\ []) do
    exclude =
      e(
        opts,
        :exclude_ids,
        []
      ) ++ Acls.default_exclude_ids(false)

    from(
      c in Controlled,
      left_join: acl in assoc(c, :acl),
      as: :acl,
      left_join: stereotyped in assoc(acl, :stereotyped),
      as: :stereotyped,
      where:
        acl.id not in ^exclude and
          (is_nil(stereotyped.id) or
             stereotyped.stereotype_id not in ^exclude),
      order_by: [asc: c.acl_id]
      # preload: [acl: {acl, named: named}]
      # preload: [acl: acl]
    )
  end

  # TODO: instead of preloading named from DB we can use names from Config

  defp list_objects_q(objects, opts \\ []) do
    where(list_q(opts), [c], c.id in ^uids(objects))
  end

  defp list_on_objects_by_subject_q(objects, current_user) do
    list_objects_q(objects)
    |> proload(acl: [:named, stereotyped: {"stereotyped_", [:named]}, grants: [:verb]])
    |> where(
      [c, grants: grants],
      grants.subject_id == ^uid(current_user) and c.acl_id not in ^Acls.preset_acl_ids()
    )
  end

  defp list_on_objects_by_verb_q(objects, verbs, value) do
    list_objects_q(objects)
    |> proload(
      acl: [
        :named,
        stereotyped: {"stereotyped_", [:named]},
        grants: [:verb, subject: {"subject_", [:named, :profile, :character]}]
      ]
    )
    |> where(
      [c, grants: grants],
      grants.verb_id in ^uids(verbs) and grants.value == ^value
    )
  end

  defp list_presets_on_objects_q(objects) do
    list_objects_q(objects)
    |> where([c], c.acl_id in ^Acls.preset_acl_ids())
  end

  # the visibility ACLs of every object, plus the membership ACLs of those listed, in the same query
  defp list_presets_on_objects_q(objects, [], _membership_acl_ids),
    do: list_presets_on_objects_q(objects)

  defp list_presets_on_objects_q(objects, membership_object_ids, membership_acl_ids) do
    visibility_acl_ids = Acls.preset_acl_ids()

    list_objects_q(objects)
    |> where(
      [c],
      c.acl_id in ^visibility_acl_ids or
        (c.id in ^membership_object_ids and c.acl_id in ^membership_acl_ids)
    )
  end

  @doc """
  Lists all preset ACL IDs applied to each object, for visibility detection.

  Unlike `list_presets_on_objects/1` which returns one "best" ACL per object,
  this returns the full set of ACL IDs, enabling set-based visibility matching
  (e.g., distinguishing "public" from "unlisted" by checking for remote interaction ACLs).

  Returns `%{object_id => MapSet.t(acl_id)}`.
  """
  def list_preset_acl_ids_on_objects(objects) when is_list(objects) and length(objects) > 0 do
    all_visibility_acl_ids = all_visibility_acl_ids()

    from(c in Controlled,
      where: c.id in ^uids(objects) and c.acl_id in ^all_visibility_acl_ids,
      select: {c.id, c.acl_id}
    )
    |> repo().all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {object_id, acl_ids} -> {object_id, MapSet.new(acl_ids)} end)
  end

  def list_preset_acl_ids_on_objects(_), do: %{}

  @doc """
  Returns the set of ACL IDs for a single object, for visibility detection.
  """
  def list_preset_acl_ids_on_object(object) do
    all_visibility_acl_ids = all_visibility_acl_ids()

    from(c in Controlled,
      where: c.id == ^uid(object) and c.acl_id in ^all_visibility_acl_ids,
      select: c.acl_id
    )
    |> repo().all()
    |> MapSet.new()
  end

  @doc """
  Takes away whoever an object's current audience lets in, before giving it another: the visibility ACLs of any preset, the "people I follow" ACL, and custom boundaries. Read from the object rather than from the preset the caller believes it has, since personal and custom ACLs match no preset.

  Keeps what doesn't come from the chosen audience: the author's own access, blocks, locks and hides, a group's ACLs, joining an event, people added individually, and denial-only ACLs (a reply shares its parent's, so dropping one could readmit someone).
  """
  def remove_audience_acls(object, opts \\ []) do
    case list_audience_acl_ids(object) do
      [] ->
        :ok

      acl_ids ->
        with {num, _} when is_integer(num) <- remove_acls(object, acl_ids, opts), do: :ok
    end
  end

  defp list_audience_acl_ids(object) do
    built_in_ids = Acls.built_in_ids()
    visibility_ids = all_visibility_acl_ids() ++ dimension_visibility_acl_ids()
    followed_id = Acls.get_id!(:followed_may_reply)

    object
    |> list_all_acls_on_object()
    |> repo().maybe_preload(:stereotyped)
    |> Enum.filter(fn acl ->
      stereotype_id = e(acl, :stereotyped, :stereotype_id, nil)

      cond do
        acl.id in built_in_ids -> acl.id in visibility_ids
        stereotype_id -> stereotype_id == followed_id
        # an empty one goes too: whoever is added to it later would get in
        true -> acl.grants == [] or Enum.any?(acl.grants, & &1.value)
      end
    end)
    |> Enum.map(& &1.id)
  end

  # posts in groups can have these (eg. `nonfederated`), which `all_visibility_acl_ids/0` leaves out
  defp dimension_visibility_acl_ids do
    Bonfire.Boundaries.Presets.expected_dimension_acl_ids()[:visibility]
    |> Enum.flat_map(fn {_slug, ids} -> MapSet.to_list(ids) end)
  end

  # "Which ACLs does a preset OWN?" and "which preset is this object on?" are different questions, and only the second one is `:preset_acls_match`. Both configs are consulted here because an ACL a preset APPLIES has to be swapped out when the preset changes, even when it is deliberately absent from the matcher, eg. `everyone_may_request` is applied by `public` and `local` but kept out of matching, since `preset_boundary_tuple_from_acl/3` tests `public` first and would otherwise read every local post as public. Reading only the matcher leaves such an ACL stranded on the object across a preset change.
  defp all_visibility_acl_ids do
    preset_acls_match = Bonfire.Common.Config.get!(:preset_acls_match)
    preset_acls_applied = Bonfire.Common.Config.get!(:preset_acls)

    ["public", "unlisted", "local"]
    |> Enum.flat_map(fn preset ->
      Acls.preset_acl_ids(preset, preset_acls_match) ++
        Acls.preset_acl_ids(preset, preset_acls_applied)
    end)
    |> Enum.concat(Acls.remote_public_acl_ids())
    |> Enum.uniq()
  end

  @doc """
  Checks which objects have grants to the followers stereotype circle.

  Used to distinguish Mastodon "private" (followers + mentions) from "direct" (mentions only)
  when an object has no preset ACLs.

  Returns a `MapSet` of object IDs that have at least one grant targeting the followers circle.
  """
  def list_objects_with_followers_grants(object_ids)
      when is_list(object_ids) and length(object_ids) > 0 do
    case followers_grants_query(object_ids) do
      nil ->
        MapSet.new()

      query ->
        query
        |> select([c], c.id)
        |> distinct(true)
        |> repo().all()
        |> MapSet.new()
    end
  end

  def list_objects_with_followers_grants(_), do: MapSet.new()

  @doc "Mastodon's visibility word for each object (public, unlisted, private, direct), from its preset ACLs and followers grant: two queries for the lot."
  def visibility_on_objects(object_ids) when is_list(object_ids) and object_ids != [] do
    acl_ids = list_preset_acl_ids_on_objects(object_ids)

    no_preset =
      Enum.filter(object_ids, &(MapSet.size(Map.get(acl_ids, &1, MapSet.new())) == 0))

    followers = list_objects_with_followers_grants(no_preset)

    Map.new(object_ids, fn id ->
      {id, visibility_for(Map.get(acl_ids, id, MapSet.new()), MapSet.member?(followers, id))}
    end)
  end

  def visibility_on_objects(_), do: %{}

  @doc "Mastodon's visibility word for one object's preset ACL ids: public when it grants the remote public ACL, unlisted for the public, unlisted or local presets, else private or direct by the followers grant (`visibility_test` pins it)."
  def visibility_for(%MapSet{} = acl_ids, followers_grant?) do
    if MapSet.size(acl_ids) == 0 do
      # no preset ACLs: followers-only or mentions-only
      if followers_grant?, do: "private", else: "direct"
    else
      remote_ids = MapSet.new(Acls.remote_public_acl_ids())
      has_remote = not MapSet.disjoint?(acl_ids, remote_ids)

      preset_acls = Bonfire.Common.Config.get!(:preset_acls_match)
      public_ids = MapSet.new(Acls.preset_acl_ids("public", preset_acls))
      unlisted_ids = MapSet.new(Acls.preset_acl_ids("unlisted", preset_acls))
      local_ids = MapSet.new(Acls.preset_acl_ids("local", preset_acls))
      has_public = not MapSet.disjoint?(acl_ids, public_ids)
      has_local = not MapSet.disjoint?(acl_ids, local_ids)

      cond do
        has_remote -> "public"
        not MapSet.disjoint?(acl_ids, unlisted_ids) -> "unlisted"
        has_public -> "unlisted"
        has_local -> "unlisted"
        true -> "direct"
      end
    end
  end

  def visibility_for(_, _), do: "public"

  @doc """
  Checks if a single object has a grant to the followers stereotype circle.
  """
  def object_has_followers_grant?(object_id) do
    # asks Postgres the yes/no question rather than listing the matches and deciding here: the join yields a row per matching grant, so the set-building version ships every one of them to us only to answer a boolean that `exists?` short-circuits on the first
    case followers_grants_query([object_id]) do
      nil -> false
      query -> query |> limit(1) |> repo().exists?()
    end
  end

  # shared so the two answers cannot drift apart: a grant counts when it targets the followers circle DIRECTLY or targets a circle stereotyped as one, and only when it actually grants (`value == true`) rather than denies
  defp followers_grants_query(object_ids) do
    alias Bonfire.Data.AccessControl.Grant

    case Bonfire.Boundaries.Circles.get_id(:followers) do
      nil ->
        nil

      followers_circle_id ->
        from(c in Controlled,
          join: g in Grant,
          on: g.acl_id == c.acl_id,
          left_join: s in Bonfire.Data.AccessControl.Stereotyped,
          on: s.id == g.subject_id,
          where: c.id in ^uids(object_ids) and g.value == true,
          where: g.subject_id == ^followers_circle_id or s.stereotype_id == ^followers_circle_id
        )
    end
  end

  @doc """
  Removes the given ACLs from an object. Requires `current_user:` (who must be able to configure the object) or `skip_boundary_check: true` for system paths, and returns `{:error, :not_permitted}` otherwise.

  The ACLs a lock or a hide attaches (`:locked`, `:hidden`, and each person's own hide) are refused whoever asks, since someone else applied them and they restrict everyone but the creator: they only come off through `Bonfire.Boundaries.Blocks.unblock/3`, which applies the standing each one needs.

  ## Examples

      iex> remove_acls(object, acls, current_user: user)
  """
  def remove_acls(object, acls, opts \\ [])

  def remove_acls(_object, acls, _opts)
      when is_nil(acls) or acls == [],
      do: error("No acl ID provided, so could not remove")

  def remove_acls(object, acls, opts) do
    with :ok <- check_not_block_acls(acls),
         :ok <- check_may_configure(object, opts) do
      do_remove_acls(object, acls)
    end
  end

  # the ACLs `Blocks` attaches for a lock (`:locked`) or a hide (`:hidden` for everyone, or one made from the person's own `hidden_by_me` stereotype)
  defp check_not_block_acls(acls) do
    ids = uids_or(acls, &acl_id/1)

    if Enum.any?(ids, &(&1 in [Acls.get_id!(:locked), Acls.get_id!(:hidden)])) or
         repo().exists?(
           from(s in Bonfire.Data.AccessControl.Stereotyped,
             where: s.id in ^ids and s.stereotype_id == ^Acls.get_id!(:hidden_by_me)
           )
         ),
       do: {:error, :not_permitted},
       else: :ok
  end

  @doc "Removes the given ACLs from an object with no check, for internal use: please call `remove_acls/3` which checks for permission."
  def do_remove_acls(object, acls) do
    from(e in Controlled,
      where:
        e.id == ^uid!(object) and
          e.acl_id in ^uids_or(acls, &acl_id/1)
    )
    |> repo().delete_many()
  end

  def remove_all_acls(object) do
    from(e in Controlled,
      where: e.id == ^uid!(object)
    )
    |> repo().delete_many()
  end

  defp acl_id(%{acl_id: id}), do: id
  defp acl_id(id), do: Bonfire.Boundaries.Acls.get_id(id)

  @doc """
  Adds the given ACL to an object. Requires `current_user:` (who must be able to configure the object, and may only attach their own ACLs or built-in ones) or `skip_boundary_check: true` for system paths, and returns `{:error, :not_permitted}` otherwise.

  ## Examples

      iex> add_acls(object, :acl, current_user: user)
      {:ok, %Controlled{}}

  """
  def add_acls(object, acls, opts \\ []) do
    with :ok <- check_may_configure(object, opts),
         :ok <- check_may_attach(acls, opts) do
      do_add_acls(object, acls)
    end
  end

  @doc "Adds the given ACL to an object with no check, for internal use: please call `add_acls/3` which checks for permission."
  def do_add_acls(object, acl) when is_atom(acl) do
    Bonfire.Boundaries.Acls.get_id!(acl)
    |> do_add_acls(object, ...)
  end

  def do_add_acls(object, acl) when not is_list(acl) do
    create(%{id: uid!(object), acl_id: uid!(acl)})
  end

  def do_add_acls(object, acls) when is_list(acls) do
    # TODO: optimise
    Enum.map(acls, &do_add_acls(object, &1))
  end

  @doc """
  Whether the user may change the boundaries of the object: they created it, are its caretaker, or are permitted to `:configure` it. An object the admin circle takes care of (eg. an instance-wide circle) may be changed by whoever may `:assign` on the instance, as `Circles.get_for_caretaker/3` lets them open it.
  """
  def may_configure?(user, object) do
    user_id = id(user)
    object_id = uid(object)

    cond do
      is_nil(user_id) or is_nil(object_id) ->
        false

      repo().exists?(
        from(c in Bonfire.Data.Social.Created,
          where: c.id == ^object_id and c.creator_id == ^user_id
        )
      ) ->
        true

      repo().exists?(
        from(c in Bonfire.Data.Identity.Caretaker,
          where: c.id == ^object_id and c.caretaker_id == ^user_id
        )
      ) ->
        true

      repo().exists?(
        from(c in Bonfire.Data.Identity.Caretaker,
          where:
            c.id == ^object_id and
                c.caretaker_id == ^Bonfire.Boundaries.Scaffold.Instance.admin_circle()
        )
      ) and
          Bonfire.Boundaries.can?(user, :assign, :instance, ensure_admin_check: true) ->
        true

      true ->
        Bonfire.Boundaries.can?(user, :configure, object) == true
    end
  end

  defp check_may_configure(object, opts) do
    if skip_check?(opts) or may_configure?(current_user(opts), object),
      do: :ok,
      else: {:error, :not_permitted}
  end

  defp check_may_attach(acls, opts) do
    if skip_check?(opts) or
         Enum.all?(List.wrap(acls), &Acls.may_attach?(&1, opts)),
       do: :ok,
       else: {:error, :not_permitted}
  end

  defp skip_check?(opts), do: Bonfire.Boundaries.Queries.skip_boundary_check?(opts) == true

  @doc """
  Grants a role to a subject for an object.

  ## Examples

      iex> grant_role(subject_id, object, :editor)
      {:ok, %Grant{}}

  """
  def grant_role(subject_id, object, role, opts \\ []) do
    # checked once, by whoever gets the object's own ACL: which is who may configure the object, the same standing as changing its grants
    with {:ok, acl} <- Acls.get_or_create_object_custom_acl(object, opts) do
      Grants.do_grant_role(subject_id, acl, role, opts)
    end
  end

  @doc """
  Grants a role to a subject for an object, first clearing the roles in `revoke_previous_roles`.

  A role only GRANTS verbs, and writes negatives solely for explicit "cannot" roles, so granting a narrower role on top of a wider one leaves the wider one's verbs in place. Callers that mean "this role, and only this role" need the clearing, and doing it here keeps both halves on a single ACL resolution.

  `revoke_previous_roles` should name only the roles the caller itself may set, never every role the subject holds: something granted for an unrelated reason must survive.

  ## Examples

      iex> regrant_role(subject_id, object, :contribute, [:interact, :contribute])
      {:ok, %Grant{}}
  """
  def regrant_role(subject_id, object, role, revoke_previous_roles, opts \\ []) do
    with {:ok, acl} <- Acls.get_or_create_object_custom_acl(object, opts) do
      for revoke <- revoke_previous_roles, revoke != role do
        Grants.do_remove_role(subject_id, acl, revoke, opts)
      end

      Grants.do_grant_role(subject_id, acl, role, opts)
    end
  end

  @doc """
  Removes a role a subject was granted on an object, undoing `grant_role/4`.

  Unlike granting, this never creates the object's custom ACL: with no custom ACL there is no bespoke grant to take back.

  ## Examples

      iex> remove_role(subject_id, object, :editor)
      [ok: %Grant{}]

  """
  def remove_role(subject_id, object, role, opts \\ []) do
    case Acls.get_object_custom_acl(object) do
      {:ok, acl} -> Grants.remove_role(subject_id, acl, role, opts)
      _ -> []
    end
  end

  @doc """
  Allows a subject some verbs on an object, where no role fits, eg. what an invitation to a group or event lets someone do.

  Granted on the object's own (custom) ACL, created if it has none, so `opts` need `current_user:` (who may configure the object) or `skip_boundary_check: true`, else `{:error, :not_permitted}`. `remove_verbs/4` takes them back.
  """
  def grant_verbs(subject, object, verbs, opts \\ []) when is_list(verbs) do
    with {:ok, acl} <- Acls.get_or_create_object_custom_acl(object, opts),
         grants when is_list(grants) <- Grants.grant(uid!(subject), uid!(acl), verbs, true, opts) do
      {:ok, grants}
    end
  end

  @doc "Takes back verbs that `grant_verbs/4` allowed a subject on an object. What denies them stays, and so does what a circle they are in allows. Needs the same `opts`, and never creates the object's custom ACL."
  def remove_verbs(subject, object, verbs, opts \\ []) when is_list(verbs) do
    for acl <- Acls.list_object_custom_acls(object),
        do: Grants.remove_allowed(List.wrap(subject), acl, verbs, opts)
  end
end
