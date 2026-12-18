defmodule Bonfire.Boundaries.Acls do
  @moduledoc """
  Provides functionality for managing Access Control Lists (ACLs) in the Bonfire system.

  An `Acl` is a list of `Grant`s used to define access permissions for objects. It represents fully populated access control rules that can be reused. It can be used to secure multiple objects and exists independently of any object.

  > ACLs (also referred to as "preset boundaries") enable you to make a list of circles and users and then grant specific roles or permissions to each of those. For example, you might create a "Fitness" ACL and grant the "Participate" role to your gym buddies, allowing them to interact with your fitness-related content, while granting the "Interact" role to your family and friends, who can view and react to your posts but not comment on them.

  The corresponding Ecto schema is `Bonfire.Data.AccessControl.Acl` which is defined in a [seperate repo](https://github.com/bonfire-networks/bonfire_data_access_control).
  """
  use Arrows
  use Bonfire.Common.Utils
  import Bonfire.Boundaries.Integration
  import Ecto.Query
  import EctoSparkles
  import Bonfire.Boundaries.Integration
  # import Bonfire.Boundaries.Queries

  alias Bonfire.Data.Identity.Named
  alias Bonfire.Data.Identity.ExtraInfo
  alias Bonfire.Data.Identity.Caretaker
  alias Bonfire.Data.AccessControl.Acl
  alias Bonfire.Data.AccessControl.Controlled
  alias Bonfire.Data.AccessControl.Grant
  alias Bonfire.Data.AccessControl.Stereotyped
  alias Needle.Pointer
  alias Bonfire.Data.Identity.User
  alias Bonfire.Boundaries
  alias Bonfire.Boundaries.Controlleds
  alias Bonfire.Boundaries.Verbs
  alias Bonfire.Boundaries.Circles
  alias Bonfire.Boundaries.Scaffold
  alias Bonfire.Boundaries.Grants
  alias Bonfire.Boundaries.Roles
  alias Bonfire.Boundaries.VerbGrants
  alias Ecto.Changeset
  alias Needle.Changesets

  @doc """
  Returns a list of stereotype IDs to exclude from queries.

  ## Examples

      iex> Bonfire.Boundaries.Acls.exclude_stereotypes()
      ["2HEYS11ENCEDMES0CAN0TSEEME", "7HECVST0MAC1F0RAN0BJECTETC"]

      iex> Bonfire.Boundaries.Acls.exclude_stereotypes(false)
      ["2HEYS11ENCEDMES0CAN0TSEEME"]
  """
  def exclude_stereotypes(including_custom? \\ true)

  def exclude_stereotypes(false) do
    # don't show "others who silenced me"
    ["2HEYS11ENCEDMES0CAN0TSEEME"]
  end

  def exclude_stereotypes(_true) do
    # don't show "others who silenced me" and custom per-object ACLs
    ["2HEYS11ENCEDMES0CAN0TSEEME", "7HECVST0MAC1F0RAN0BJECTETC"]
  end

  @doc """
  Returns a list of default IDs to exclude from queries.

  ## Examples

      iex> Bonfire.Boundaries.Acls.default_exclude_ids()
      ["2HEYS11ENCEDMES0CAN0TSEEME", "7HECVST0MAC1F0RAN0BJECTETC", "71MAYADM1N1STERMY0WNSTVFFS", "0H0STEDCANTSEE0RD0ANYTH1NG", "1S11ENCEDTHEMS0CAN0TP1NGME"]
  """
  def default_exclude_ids(including_custom? \\ true) do
    exclude_stereotypes(including_custom?) ++
      [
        # admin
        "71MAYADM1N1STERMY0WNSTVFFS",
        #  ghosting
        "0H0STEDCANTSEE0RD0ANYTH1NG",
        # silencing
        "1S11ENCEDTHEMS0CAN0TP1NGME"
        # "1HANDP1CKEDZEPE0P1E1F0110W" # following
      ]
  end

  @doc """
  Returns a list of ACL IDs for remote public access.

  Derived from the ACL names rather than written out, because a versioned ACL keeps its name and takes a NEW id, and a literal would keep pointing at the deprecated one. The deprecated names are included so objects created before the split still match.

  ## Examples

      iex> ids = Bonfire.Boundaries.Acls.remote_public_acl_ids()
      iex> Bonfire.Boundaries.Acls.get_id!(:remotes_may_interact) in ids
      true
  """
  def remote_public_acl_ids,
    do:
      Enum.map(
        [
          :remotes_may_interact,
          :remotes_may_participate,
          :remotes_may_reply_follow_join_request,
          :remotes_may_contribute,
          :remotes_may_contribute_follow_join_request,
          :remotes_may_contribute_see_read_interact
        ],
        &get_id!/1
      )

  @doc """
  Returns a list of ACL IDs for a preset (eg. "local" and "public").
  """
  def preset_acl_ids(preset, preset_acls \\ Config.get!(:preset_acls_match)),
    do:
      (preset_acls[preset] || [])
      |> Enum.map(&get_id!/1)

  def preset_acl_ids do
    Config.get(:public_acls_on_objects, [
      :everyone_may_see_read,
      :locals_may_interact,
      :locals_may_reply
    ])
    |> Enum.map(&get_id!/1)
  end

  @doc """
    Returns a list of special built-in ACLs (e.g., guest, local, activity_pub).
  """
  def acls, do: Config.get([:bonfire_boundaries, :acls], [])

  @doc """
  Retrieves an ACL by its slug.

  ## Examples

      iex> Bonfire.Boundaries.Acls.get(:instance_care)

      iex> Bonfire.Boundaries.Acls.get(:non_existent)
      nil
  """
  def get(slug) when is_atom(slug), do: acls()[slug]

  @doc """
  Retrieves an ACL by its slug, raising an error if not found.
  """
  def get!(slug) when is_atom(slug) do
    # || ( Bonfire.Boundaries.Scaffold.insert && get(slug) )
    get(slug) ||
      raise RuntimeError, message: "Missing default acl: #{inspect(slug)}"
  end

  @doc """
  Retrieves an ACL ID by its slug.

  ## Examples

      iex> Bonfire.Boundaries.Acls.get_id(:instance_care)
      "01SETT1NGSF0R10CA11NSTANCE"

      iex> Bonfire.Boundaries.Acls.get_id(:non_existent)
      nil
  """
  def get_id(slug), do: e(acls(), slug, :id, nil)
  def get_id!(slug), do: get!(slug)[:id]

  def acl_id(:instance) do
    Bonfire.Boundaries.Scaffold.Instance.instance_acl()
  end

  def acl_id(obj) do
    uid(obj) || get_id!(obj)
  end

  @doc """
  Sets ACLs (existing ones or creating some on-the-fly) and Controlled on an object.

  ## Examples

      iex> Bonfire.Boundaries.Acls.set(%{}, creator, [boundary: "local"])
      {:ok, :granted}
  """
  def set(object, creator, opts)
      when is_list(opts) and is_struct(object) do
    with {_num, nil} <- do_set(object, creator, opts) do
      {:ok, :granted}
    end
  end

  @doc """
  Previews ACLs as they would be set based on provided opts.

  ## Examples

      iex> Bonfire.Boundaries.Acls.preview(creator, [
        preview_for_id: object_id,
        boundary: "mentions",
        to_circles: mentioned_users_or_custom_circles
      ])

      iex> Bonfire.Boundaries.Acls.preview(creator, [
        preview_for_id: object_id,
        boundary: "clone_context",
        context_id: context_object_id
      ])

  """
  def preview(creator, opts)
      when is_list(opts) do
    # matched a ONE-element list until `users_grants_on/2` started expanding the subject into its locality circles, which returns an entry per `{subject, value}` group. Combining them applies the same negative-wins rule the SQL does; matching a single entry silently fell through to the error branch instead.
    with {:error, {:ok, [_ | _] = grants}} <- do_preview(creator, opts) do
      {:ok, e(Boundaries.combine_users_grants_on(grants), :verbs, [])}
    else
      {:error, {:ok, []}} ->
        {:ok, []}

      other ->
        error(other)
    end
  end

  defp do_preview(creator, opts) do
    object = generate_object()

    repo().transaction(fn _repo ->
      do_set(object, creator, opts)

      repo().rollback(
        {:ok,
         Bonfire.Boundaries.users_grants_on(
           opts[:preview_for_id] || Circles.get_id!(:guest),
           object
         )}
      )
    end)
  end

  defp generate_object do
    Needle.Pointer.create(Bonfire.Data.Social.Post)
    |> Bonfire.Common.Repo.insert!()
  end

  defp do_set(object, creator, opts) do
    id = uid(object)

    # Needle.ULID.as_uuid(id) |> debug("oooid for #{id}")

    case prepare_cast(object, creator, opts) do
      {:ok, control_acls} ->
        control_acls

      {fun, control_acls} when is_function(fun) ->
        fun.(repo())

        control_acls
    end
    |> Enum.map(&Map.put(&1, :id, id))
    |> debug("insert controlled")
    |> repo().insert_all(Controlled, ..., on_conflict: :nothing)
    |> debug("inserted?")
  end

  @doc """
  Casts ACLs (existing ones or creating some on-the-fly) and Controlled on an object.

  ## Examples

      iex> Bonfire.Boundaries.Acls.cast(changeset, creator, [boundary: "local"])
  """
  def cast(changeset, creator, opts) do
    object_id = uid(changeset) || "no_id"
    debug("=== cast CALLED for object #{object_id} ===")

    # ACLs that come with WHERE it is published rather than with its boundary, such as a group's shared ones, so they apply whatever boundary was chosen
    extra_acls = Enum.map(List.wrap(e(opts, :acl_ids, nil)), &%{acl_id: &1})

    # once each: a reply that copies its thread's ACLs (`clone_context`) already has the group's, and an object can hold an ACL only once
    with_extra = &Enum.uniq_by(&1 ++ extra_acls, fn %{acl_id: acl_id} -> acl_id end)

    case prepare_cast(changeset, creator, opts) do
      {:ok, control_acls} ->
        debug("=== cast: putting assoc for #{object_id} ===")
        Changesets.put_assoc(changeset, :controlled, with_extra.(control_acls))

      {fun, control_acls} when is_function(fun) ->
        debug("=== cast: using prepare_changes for #{object_id} ===")

        changeset
        |> Changeset.prepare_changes(fun)
        |> Changesets.put_assoc!(:controlled, with_extra.(control_acls))
    end
    |> debug("after cast")
  end

  @doc """
  The boundary preset to apply when the caller didn't choose one: the restrictive `"private"` preset
  (`[]` base grants — only the explicit `to_circles` recipients get access) when circles/users are
  being addressed, otherwise the configured `:default_boundary_preset` (usually `"public"`). Shared
  by `prepare_cast/3` and `Bonfire.Social.Objects.set_boundaries/4` so the fallback lives in one place.
  """
  def default_boundary_preset(to_circles, for_module) do
    if not empty?(to_circles),
      do: "private",
      else: Bonfire.Common.Config.get_ext(for_module, :default_boundary_preset, "public")
  end

  def prepare_cast(changeset_or_obj, creator, opts) do
    object_id =
      uid(changeset_or_obj) ||
        "no_id"
        |> debug("=== prepare_cast CALLED for object ===")

    # debug(Process.info(self(), :current_stacktrace), "stacktrace")

    # opts
    # |> debug("cast opts")

    context_id = maybe_from_opts(opts, :context_id)

    # `{subject, verbs: …}` entries grant or deny single verbs, without making the subject a recipient
    {circle_verb_grants, to_circles} =
      VerbGrants.split_from_circles(maybe_from_opts(opts, :to_circles, []), creator)

    boundary = maybe_from_opts(opts, :boundary, nil) || maybe_from_opts(opts, :to_boundaries, nil)

    {preset, control_acls} =
      case boundary do
        {:clone, controlled_object_id} ->
          apply_same_acls_as_existing_object(controlled_object_id, creator, opts)

        # copies the THREAD's (`context_id`) ACLs; a reply never gets here, since `SetBoundaries` sets `boundary: {:clone, reply_to}` (above) to copy the post it replies to instead
        ["clone_context"] when is_binary(context_id) and context_id != "" ->
          apply_same_acls_as_existing_object(context_id, creator, opts)

        ["clone_context"] ->
          # the target context was lost (eg. composer cleared it) — fail closed with
          # only the universal defaults + explicit recipients, rather than silently
          # resolving to some other preset
          warn("clone_context boundary without a context_id — applying no preset ACLs")
          preset_acls_tuple(creator, [], opts)

        nil when is_binary(context_id) ->
          apply_same_acls_as_existing_object(context_id, creator, opts)

        nil ->
          preset_acls_tuple(
            creator,
            default_boundary_preset(to_circles, e(opts, :for_module, nil)),
            opts
          )

        to_boundaries ->
          preset_acls_tuple(creator, to_boundaries, opts)
      end

    # debug(control_acls, "preset + inputted ACLs to set")
    # |> Enum.map(&Needle.ULID.as_uuid(&1.acl_id))
    # |> debug()

    #     repo().all(from c in Caretaker, where: c.caretaker_id == ^uid(creator), select: c.id)
    # |> debug("DEBUG Raw caretaker IDs in find_acls")

    per_action_changes? = circle_verb_grants != [] or not empty?(e(opts, :verb_grants, nil))

    recipients =
      custom_recipients(changeset_or_obj, preset, to_circles, creator, per_action_changes?, opts)

    # only the per-verb `to_circles` entries (eg. an incoming `interactionPolicy`) drop what changes nothing; an explicit `verb_grants:` (the composer's toggles, the API's permissions) is kept as given, since what else grants a verb (eg. the author's own default boundaries) isn't all known here, and a redundant denial is harmless where a missing one can let someone through
    circle_verb_grants =
      drop_verb_grants_changing_nothing(circle_verb_grants, preset, recipients, opts)

    verb_grants =
      case e(opts, :verb_grants, []) do
        verb_grants when is_list(verb_grants) ->
          verb_grants ++ circle_verb_grants

        verb_grants when is_map(verb_grants) and verb_grants != %{} ->
          verb_grants

        _ ->
          circle_verb_grants
      end
      |> debug("verb_grants input")

    {control_acls, verb_grants} =
      maybe_copy_preset_for_exceptions(preset, control_acls, verb_grants)

    case recipients do
      [] when verb_grants == [] ->
        debug(control_acls, "=== prepare_cast RETURNING {:ok, control_acls} for #{object_id} ===")
        {:ok, control_acls}

      custom_recipients ->
        debug(custom_recipients, "custom_recipients for #{object_id}")

        # TODO: enable using cast on existing objects by using `get_or_create_object_custom_acl(object)` to check if a custom Acl already exists?
        acl_id = Needle.UID.generate(Acl)
        debug("=== GENERATED ACL ID: #{acl_id} for object #{object_id} ===")

        # default_role = e(opts, :role_to_grant, nil) || Config.get!([:role_to_grant, :default])

        # Process default verbs for all recipients
        custom_recipient_grants =
          (e(opts, :verbs_to_grant, nil) ||
             Config.get!([:verbs_to_grant, :default]))
          |> debug("default verbs_to_grant")
          |> Enum.flat_map(custom_recipients, &grant_to(&1, acl_id, ..., true, opts))

        # Process direct verb grants (bypasses role system)

        direct_grants =
          verb_grants
          |> Enum.flat_map(fn {subject_id, verb, value} ->
            grant_to(subject_id, acl_id, verb, value, opts)
          end)
          |> debug("direct_grants output")

        # Deduplicate grants - direct_grants override default_grants for same subject+verb
        unique_custom_acl_grants =
          if direct_grants == [] do
            custom_recipient_grants
          else
            # Create a map key for deduplication
            direct_keys =
              direct_grants
              |> Enum.map(fn grant ->
                {grant.subject_id, grant.verb_id}
              end)
              |> MapSet.new()

            # Keep only default grants that don't conflict with direct grants
            filtered_defaults =
              custom_recipient_grants
              |> Enum.reject(fn grant ->
                MapSet.member?(direct_keys, {grant.subject_id, grant.verb_id})
              end)

            filtered_defaults ++ direct_grants
          end
          |> debug("all custom grants")
          |> Grants.uniq_grants_to_create()
          |> debug("on-the-fly unique ACLs to create")

        # read from the boundary as given: `preset` is already "public" for "public_remote"
        shared_acls =
          if "public_remote" in List.wrap(boundary) or e(opts, :local, nil) == false,
            do: shared_acls_for(unique_custom_acl_grants, creator),
            else: []

        if shared_acls != [] do
          debug(shared_acls, "shared ACLs instead of a custom one for #{object_id}")
          {:ok, control_acls ++ shared_acls}
        else
          debug("=== prepare_cast RETURNING {fun, control_acls} for #{object_id} ===")

          {
            fn changeset ->
              debug("=== EXECUTING INSERT FUNCTION for ACL #{acl_id} ===")
              insert_custom_acl_and_grants(changeset, acl_id, unique_custom_acl_grants)

              changeset
              |> debug("returning changeset from prepare_changes")
            end,
            [%{acl_id: acl_id} | control_acls]
          }
        end
    end
  end

  # An action turned off with exceptions: every circle the preset grants a verb to is denied it, and some other circle is granted it. A denial always wins, so those denials would also refuse the exception's members (eg. people I follow are local or remote users too), and the preset's shared ACLs can't have the verb taken out for one object. So instead the object doesn't get the preset's ACLs: its own ACL gets the preset's grants without that verb (from config), plus the exception grants, and the denials are dropped. Only then: an action off with no exceptions keeps the preset's ACLs and the denials.
  defp maybe_copy_preset_for_exceptions(preset, control_acls, verb_grants)
       when is_binary(preset) and is_list(verb_grants) and verb_grants != [] do
    acl_names = Bonfire.Boundaries.Presets.acls_from_preset_boundary_names(preset)
    preset_rows = preset_grant_rows(preset)

    granted_to = fn verb_id ->
      for {circle_id, verb, true} <- preset_rows,
          Verbs.get_id!(verb) == verb_id,
          uniq: true,
          do: circle_id
    end

    explicit =
      Enum.map(verb_grants, fn {subject, verb, value} ->
        {uid(subject), Verbs.get_id!(verb), value}
      end)

    off_verb_ids =
      for {_subject_id, verb_id, _value} <- explicit,
          audience = granted_to.(verb_id),
          audience != [],
          Enum.all?(audience, &({&1, verb_id, false} in explicit)),
          Enum.any?(explicit, fn {subject_id, v, value} ->
            v == verb_id and value == true and subject_id not in audience
          end),
          uniq: true,
          do: verb_id

    if off_verb_ids == [] do
      {control_acls, verb_grants}
    else
      preset_acl_ids = Enum.map(acl_names, &get_id!/1)

      copied =
        for {circle_id, verb, value} <- preset_rows,
            not (value == true and Verbs.get_id!(verb) in off_verb_ids),
            do: {circle_id, verb, value}

      kept =
        Enum.reject(verb_grants, fn {subject, verb, value} ->
          verb_id = Verbs.get_id!(verb)
          value == false and verb_id in off_verb_ids and uid(subject) in granted_to.(verb_id)
        end)

      {Enum.reject(control_acls, &(e(&1, :acl_id, nil) in preset_acl_ids)), copied ++ kept}
    end
  end

  defp maybe_copy_preset_for_exceptions(_preset, control_acls, verb_grants),
    do: {control_acls, verb_grants}

  # A direct verb grant that changes nothing is dropped, so what the boundary already gives or withholds isn't repeated as rows:
  # - a denial of a verb nobody would get anyway (neither the preset's ACLs nor the recipients' default verbs give it);
  # - a grant of a verb the subject already has from the preset's ACLs, or, on an object the subject can't read other than as a recipient, one the recipients' default verbs already include.
  # What the preset gives is read from config (its ACLs' grants), not the database.
  defp drop_verb_grants_changing_nothing(verb_grants, preset, recipients, opts)
       when is_list(verb_grants) and verb_grants != [] do
    preset_grants =
      for {circle_id, verb, value} <- preset_grant_rows(preset),
          value,
          into: MapSet.new(),
          do: {circle_id, Verbs.get_id!(verb)}

    preset_verb_ids = MapSet.new(preset_grants, &elem(&1, 1))

    recipient_verb_ids =
      if recipients == [],
        do: [],
        else:
          (e(opts, :verbs_to_grant, nil) || Config.get!([:verbs_to_grant, :default]))
          |> Enum.map(&Verbs.get_id!/1)

    read_id = Verbs.get_id!(:read)

    Enum.filter(verb_grants, fn {subject, verb, value} ->
      subject_id = uid(subject)
      verb_id = Verbs.get_id!(verb)

      if value == false do
        # keep a denial only where someone would otherwise get the verb
        MapSet.member?(preset_verb_ids, verb_id) or verb_id in recipient_verb_ids
      else
        already_given? =
          MapSet.member?(preset_grants, {subject_id, verb_id}) or
            (verb_id in recipient_verb_ids and
               not MapSet.member?(preset_grants, {subject_id, read_id}))

        not already_given?
      end
    end)
  end

  defp drop_verb_grants_changing_nothing(verb_grants, _preset, _recipients, _opts),
    do: verb_grants

  # A preset's grants as `{circle_id, verb, value}`, read from config (its ACLs' grants), not the database. Grants to `:SELF` are left out.
  defp preset_grant_rows(preset),
    do: acl_grant_rows(Bonfire.Boundaries.Presets.acls_from_preset_boundary_names(preset))

  # An object from another instance whose grants (as they would go in its own ACL) are exactly those of some shared ACLs gets those ACLs rather than one of its own: as `%{acl_id: id}` entries, or `[]` when anything is left uncovered. Two kinds of shared ACL:
  # - the instance's (config `:acls` marked `shared: true`, eg. `locals_may_quote`), the same for everyone;
  # - the author's own (`:actor_shared_boundaries_by_stereotype`, eg. their followers may read their followers-only posts), created here with the first object that needs it, so most authors never get one.
  # The caller only asks for objects from other instances, since a local object's grants live in its own ACL for its author to edit, and nobody edits a federated object's grants here.
  # Costs a query for the author's circles (eg. their followers) and, on a match, one to find their ACLs; inserts only for an author's first matching object. Two first objects of one author arriving at once can each create the author's ACL, which is harmless: both are used.
  defp shared_acls_for(grants, creator) when is_list(grants) and grants != [] do
    wanted = MapSet.new(grants, &{&1.subject_id, &1.verb_id, &1.value})

    instance_shapes =
      for {name, %{shared: true, id: acl_id}} <- acls(),
          do: {{:instance, acl_id}, acl_grant_rows([name]) |> MapSet.new(&to_id_row/1)}

    covering =
      for {shape, rows} <- instance_shapes ++ actor_shared_shapes(creator),
          MapSet.size(rows) > 0 and MapSet.subset?(rows, wanted),
          do: {shape, rows}

    covered =
      Enum.reduce(covering, MapSet.new(), fn {_, rows}, acc -> MapSet.union(acc, rows) end)

    if MapSet.equal?(covered, wanted) do
      instance_acl_ids = for {{:instance, acl_id}, _} <- covering, do: acl_id
      actor_stereotypes = for {{:actor, stereotype}, _} <- covering, do: stereotype

      Enum.map(
        instance_acl_ids ++ actor_shared_acl_ids(creator, actor_stereotypes),
        &%{acl_id: &1}
      )
    else
      []
    end
  end

  defp shared_acls_for(_grants, _creator), do: []

  # The entries of `:actor_shared_boundaries_by_stereotype` as `creator`'s grants, `{{:actor, stereotype}, rows}`, with each of the entry's circles as `creator`'s own (eg. their followers). An entry with a circle `creator` doesn't have is left out
  defp actor_shared_shapes(nil), do: []

  defp actor_shared_shapes(creator) do
    config = Bonfire.Common.Config.get(:actor_shared_boundaries_by_stereotype, %{})

    # one lookup per kind of circle, shared by the entries
    circle_ids =
      for {_stereotype, entry} <- config,
          {_name, %{stereotype: circle}} <- e(entry, :circles, %{}),
          uniq: true,
          into: %{},
          do: {circle, Circles.resolve_id(circle, creator)}

    for {stereotype, entry} <- config,
        own =
          Map.new(e(entry, :circles, %{}), fn {name, %{stereotype: c}} ->
            {name, circle_ids[c]}
          end),
        not Enum.any?(Map.values(own), &is_nil/1),
        {acl_name, _} <- e(entry, :acls, %{}),
        do:
          {{:actor, stereotype},
           e(entry, :grants, acl_name, %{})
           |> grant_rows(&(own[&1] || Circles.get_id!(&1)))
           |> MapSet.new(&to_id_row/1)}
  end

  # The ids of `creator`'s ACLs for `stereotypes` (keys of `:actor_shared_boundaries_by_stereotype`), creating those they don't have yet
  defp actor_shared_acl_ids(_creator, []), do: []

  defp actor_shared_acl_ids(creator, stereotypes) do
    config = Bonfire.Common.Config.get!(:actor_shared_boundaries_by_stereotype)

    acl_stereotype_ids =
      for stereotype <- stereotypes,
          {_name, %{stereotype: acl_stereotype}} <- e(config, stereotype, :acls, %{}),
          do: get_id!(acl_stereotype)

    existing = Boundaries.find_caretaker_stereotypes(creator, acl_stereotype_ids, Acl)

    created =
      if length(existing) < length(acl_stereotype_ids),
        do:
          Scaffold.create_missing_boundaries_by_stereotype(creator, stereotypes,
            config_key: :actor_shared_boundaries_by_stereotype
          ),
        else: []

    Enum.map(existing ++ created, & &1.id)
  end

  defp to_id_row({circle_id, verb, value}), do: {circle_id, Verbs.get_id!(verb), value}

  # The grants of the named config ACLs as `{circle_id, verb, value}`, read from config, not the database. Grants to `:SELF` are left out.
  defp acl_grant_rows(acl_names) do
    config_grants = Map.new(Grants.grants())

    for acl_name <- acl_names,
        row <- grant_rows(Map.get(config_grants, acl_name, %{}), &Circles.get_id!/1),
        uniq: true,
        do: row
  end

  # A config ACL's grants (`%{circle => verbs}`) as `{circle_id, verb, value}`, with `circle_id_fun` giving each circle's id. Grants to `:SELF` are left out.
  defp grant_rows(grants, circle_id_fun) do
    for {circle, verbs} <- grants,
        circle != :SELF,
        verb <- Scaffold.Instance.list_verbs(verbs),
        uniq: true,
        do:
          {circle_id_fun.(circle), Enums.maybe_elem(verb, 0) || verb,
           Enums.maybe_elem(verb, 1, true)}
  end

  # Whether the preset already grants every verb a reply-to or mention recipient would get to both the local and the remote users' circles. Every user is checked as one of those two, so the recipient's own grants would add nothing, and no lookup of their locality is needed. All or nothing: a preset that covers only some of the verbs leaves the recipients all of theirs.
  defp preset_covers_recipients?(preset, opts) when is_binary(preset) do
    granted =
      for {circle_id, verb, true} <- preset_grant_rows(preset),
          into: MapSet.new(),
          do: {circle_id, Verbs.get_id!(verb)}

    circle_ids = [Circles.get_id!(:local), Circles.get_id!(:activity_pub)]

    (e(opts, :verbs_to_grant, nil) || Config.get!([:verbs_to_grant, :default]))
    |> Enum.all?(fn verb ->
      verb_id = Verbs.get_id!(verb)
      Enum.all?(circle_ids, &MapSet.member?(granted, {&1, verb_id}))
    end)
  end

  defp preset_covers_recipients?(_preset, _opts), do: false

  defp preset_acls_tuple(creator, to_boundaries, opts) do
    {preset, base_acls, direct_acl_ids} =
      preset_stereotypes_and_acls(
        creator,
        to_boundaries,
        opts
        |> Keyword.put_new_lazy(:universal_boundaries, fn ->
          Config.get!([:object_default_boundaries, :acls])
        end)
      )

    debug(base_acls, "base_acls")
    debug(direct_acl_ids, "direct_acl_ids")

    {preset,
     (find_acls(base_acls, creator) ++ direct_acl_ids)
     |> Enum.map(&%{acl_id: id(&1)})}
  end

  def acls_from_preset(creator, to_boundaries, opts \\ []) do
    {_preset, base_acls, direct_acl_ids} =
      preset_stereotypes_and_acls(
        creator,
        to_boundaries,
        opts
      )

    find_acls(base_acls, creator) ++ list(ids: direct_acl_ids, current_user: creator)
  end

  def grant_tuples_from_preset(creator, to_boundaries, opts \\ []) do
    {_preset, base_acls, direct_acl_ids} =
      preset_stereotypes_and_acls(
        creator,
        to_boundaries,
        opts
      )

    # list(ids: direct_acl_ids, current_user: creator)
    # |> repo().maybe_preload(:grants)
    (Grants.get(base_acls)
     |> Enum.flat_map(
       &Enum.map(
         &1,
         fn {slug, role} ->
           {Circles.get_built_in(slug), role}
         end
       )
     )) ++
      (Grants.list_for_acl(direct_acl_ids, current_user: creator, skip_boundary_check: true)
       |> Grants.grants_to_tuples(creator, ...))
  end

  defp preset_stereotypes_and_acls(creator, to_boundaries, opts) do
    {direct_boundaries, preset} = Boundaries.Presets.boundaries_to_preset_tuple(to_boundaries)

    # add ACLs based on any boundary presets (eg. public/local/mentions)
    # + add any ACLs directly specified in input

    {preset, base_acls(creator, preset, opts), maybe_add_direct_acl_ids(direct_boundaries)}
  end

  def base_acls_from_preset(creator, preset, opts \\ []) do
    {_preset, control_acls} = preset_acls_tuple(creator, preset, opts)
    control_acls
  end

  # when the user picks a preset, this maps to a set of base acls
  defp base_acls(_user, preset, opts) do
    (List.wrap(opts[:universal_boundaries]) ++
       Boundaries.Presets.acls_from_preset_boundary_names(preset))
    |> debug("preset ACLs to set (based on preset #{preset}) ")
  end

  defp maybe_add_direct_acl_ids(acls) do
    uids(acls)
    |> filter_empty([])
  end

  # Who a post grants beyond its preset, from three sources, and the rule they add up to:
  # - @-mentions (`mentions_grants/3`) only NOTIFY, and grant only under the `public` and `mentions` presets (`local` too, for local accounts). A mention in a members-private group post does not add the person to the group's audience
  # - the person being answered IS granted the answer, whatever the preset, even outside the audience. That grant comes through `to_circles`, which the reply composer (`Threads.LiveHandler.prepare_reply_assigns/4`) fills with whoever is being answered, not through `reply_to_grants/3`, which covers only `public` and `local`
  # - `to_circles` itself is granted unconditionally, since it is also how a group's top-level posts carry their audience (the group, its members and moderators)
  # - the person replied to and the mentions get nothing of their own where the preset already gives every local and remote user what they would get (`preset_covers_recipients?/2`), unless the post changes what single actions allow (`per_action_changes?`), since then its grants are no longer the preset's
  defp custom_recipients(changeset_or_obj, preset, to_circles, creator, per_action_changes?, opts) do
    reply_and_mentions =
      if not per_action_changes? and preset_covers_recipients?(preset, opts),
        do: [],
        else:
          List.wrap(reply_to_grants(changeset_or_obj, preset, opts)) ++
            List.wrap(mentions_grants(changeset_or_obj, preset, opts))

    (reply_and_mentions ++
       List.wrap(maybe_custom_circles_or_users(to_circles, creator)))
    |> debug("custom_recipients input")
    |> Enum.map(fn
      nil -> nil
      {nil, nil} -> nil
      {subject, role} -> {subject, if(preset != "mentions", do: Types.maybe_to_atom!(role))}
      subject -> {subject, nil}
    end)
    # |> debug()
    |> Enum.reject(&is_nil/1)
    # |> debug()
    # NOTE: cannot do this or we don't allow same user with multiple roles:
    # |> Enum.sort_by(fn {_subject, role} -> role end, :desc)
    # |> Enum.uniq_by(fn {subject, _role} -> subject end)
    # we just keep a unique combo then:
    |> Enum.uniq()
    # |> debug()
    |> debug("custom_recipients output")
  end

  defp maybe_custom_circles_or_users(to_circles, creator)
       when is_list(to_circles) or is_map(to_circles) do
    to_circles
    |> debug("to_circles input")
    |> Enum.map(fn
      {circle, val} when is_atom(circle) ->
        if circle_id = Circles.resolve_id(circle, creator), do: {circle_id, val}

      {key, val} ->
        # with custom role
        case uid(key) do
          nil -> {uid(val), key}
          subject_id -> {subject_id, val}
        end

      val ->
        uid(val)
    end)
    |> debug("maybe_custom_circles_or_users output")
  end

  defp maybe_custom_circles_or_users(to_circles, creator),
    do: maybe_custom_circles_or_users(List.wrap(to_circles), creator)

  defp reply_to_grants(changeset_or_obj, preset, _opts) do
    reply_to_creator =
      e(
        changeset_or_obj,
        :changes,
        :replied,
        :changes,
        :replying_to,
        :created,
        :creator,
        nil
      ) ||
        e(
          changeset_or_obj,
          :replied,
          :reply_to,
          :created,
          :creator,
          nil
        )

    if reply_to_creator do
      # debug(reply_to_creator, "creators of reply_to should be added to a new ACL")

      case preset do
        "public" ->
          id(reply_to_creator)

        "local" ->
          if is_local?(reply_to_creator),
            do: id(reply_to_creator),
            else: []

        _ ->
          []
      end
    else
      []
    end
  end

  defp mentions_grants(changeset_or_obj, preset, _opts) do
    mentions =
      e(changeset_or_obj, :changes, :post_content, :changes, :mentions, nil) ||
        e(changeset_or_obj, :post_content, :mentions, nil)

    if mentions && mentions != [] do
      # debug(mentions, "mentions/tags may be added to a new ACL")

      case preset do
        "public" ->
          uids(mentions)

        "mentions" ->
          uids(mentions) ++ moderator_ids_if_service_character_mentioned(mentions)

        "local" ->
          # include only if local. As `Feeds.within_boundary/3` does: a bare id is not someone to grant to (a group page names its group with `mentions: [group_id]`, which only puts the post in the group), and locality needs `:peered` loaded rather than guessed from an id
          mentions
          |> Enum.reject(&(is_nil(&1) || is_binary(&1)))
          |> repo().maybe_preload([character: [:peered]], prune: true)
          |> Enum.filter(&is_local?/1)
          |> uids()

        _ ->
          # do not grant to mentions by default
          []
      end
    else
      []
    end
  end

  # A post that mentions the instance's federation bot is for the people who can moderate the instance. They are granted to read it here, and not added to the mentions, which would tag them on it and show them to the sender. The bot's id lives in `bonfire_federate_activitypub`.
  defp moderator_ids_if_service_character_mentioned(mentions) do
    maybe_apply(
      Bonfire.Federate.ActivityPub.AdapterUtils,
      :moderators_if_service_character,
      [mentions],
      fallback_return: []
    )
    |> List.wrap()
    |> uids()
  end

  defp find_acls(acls, user)
       when is_list(acls) and length(acls) > 0 and
              (is_binary(user) or is_map(user)) do
    # is_local? = is_local?(user, exclude_service_character: true)
    is_local? = true

    # # FIXME: making this correct remote causes `Missing default acl: :my_ghosted_cannot_anything`

    acls =
      acls
      |> Enum.map(&identify(is_local?, &1))
      |> filter_empty([])
      |> Enum.group_by(&elem(&1, 0))
      |> debug("identified")

    globals =
      acls
      |> Map.get(:global, [])
      |> Enum.map(&elem(&1, 1))
      |> debug("globals")

    # |> info("globals")
    stereo =
      case Map.get(acls, :stereo, []) do
        [] ->
          []

        stereo ->
          stereo
          |> Enum.map(&elem(&1, 1).id)
          |> Boundaries.find_caretaker_stereotypes(user, ..., Acl)
          |> debug("stereos")
      end

    globals ++ stereo
  end

  defp find_acls(_acls, _) do
    warn("You need to provide an object creator to properly set ACLs")
    []
  end

  defp identify(local?, name) do
    case user_default_acl(local?, name) do
      # seems to be a global ACL
      nil ->
        {:global, get!(name)}

      # should be a user-level stereotyped ACL
      default ->
        case default[:stereotype] do
          nil ->
            raise RuntimeError,
              message: "Boundaries: Unstereotyped user acl in config: #{inspect(name)}"

          stereo ->
            {:stereo, get!(stereo)}
        end
    end
  end

  defp grant_to(subject, acl_id, default_verbs, value, opts)

  defp grant_to({subject_id, nil}, acl_id, default_verbs, value, opts),
    do: grant_to(subject_id, acl_id, default_verbs, value, opts)

  defp grant_to({subject_id, roles}, acl_id, default_verbs, value, opts) when is_list(roles) do
    Enum.flat_map(roles, &grant_to({subject_id, &1}, acl_id, default_verbs, value, opts))
  end

  defp grant_to({subject_id, role}, acl_id, _default_verbs, _value, opts) do
    with {:ok, can_verbs, cannot_verbs} <- Roles.verbs_for_role(role, opts) do
      grant_to(subject_id, acl_id, can_verbs, true, opts) ++
        grant_to(subject_id, acl_id, cannot_verbs, false, opts)
    else
      e ->
        error(e)
        []
    end
  end

  defp grant_to(user_etc, acl_id, verbs, value, opts) when is_list(verbs),
    do: Enum.flat_map(verbs, &grant_to(user_etc, acl_id, &1, value, opts))

  defp grant_to(users_etc, acl_id, verb, value, opts) when is_list(users_etc),
    do: Enum.flat_map(users_etc, &grant_to(&1, acl_id, verb, value, opts))

  defp grant_to(user_etc, acl_id, verb, value, _opts) do
    debug(user_etc)

    [
      %{
        id: Needle.UID.generate(Grant),
        acl_id: acl_id,
        subject_id: user_etc,
        verb_id: Verbs.get_id!(verb),
        value: value
      }
    ]
  end

  def get_object_custom_acl(object) do
    object_custom_acl_q(object)
    |> preload([stereotyped: s], stereotyped: s)
    |> repo().single()

    # |> debug("custom acl")
  end

  @doc "All of `object`'s own (custom) ACLs. There should be one at most, but some objects were left with two, so what takes access away has to cover them all."
  def list_object_custom_acls(object), do: object_custom_acl_q(object) |> repo().many()

  @doc """
  Whether `object`'s own (custom) ACL grants `verb` with `value` (`true` for a grant, `false` for a denial) to any of `subject_ids`.

  ## Examples

      iex> Bonfire.Boundaries.Acls.object_custom_acl_grants?(post, [circle_id], :reply, false)
      false
  """
  def object_custom_acl_grants?(object, subject_ids, verb, value) when is_boolean(value) do
    if id = uid(object) do
      object_custom_acl_grants_q(id, subject_ids, verb, value)
      |> repo().exists?()
    else
      false
    end
  end

  def object_custom_acl_grants_q(object, subject_ids, verb, value) when is_boolean(value) do
    verb_id = Verbs.get_id!(verb)
    subject_ids = uids(subject_ids)

    object_custom_acl_q(object)
    |> join(:inner, [acl: acl], grant in assoc(acl, :grants), as: :grant)
    |> where(
      [grant: grant],
      grant.subject_id in ^subject_ids and grant.verb_id == ^verb_id and grant.value == ^value
    )
  end

  @doc "Query for `object`'s own (custom) ACL, as `:acl`, for callers to narrow further."
  def object_custom_acl_q(object) do
    from(a in Acl,
      as: :acl,
      join: c in Controlled,
      on: a.id == c.acl_id and c.id == ^uid(object),
      join: s in Stereotyped,
      as: :stereotyped,
      on: a.id == s.id and s.stereotype_id == ^Scaffold.Instance.custom_acl()
    )
  end

  @doc "The ACL an editor writes a grant to: the one it is editing, or else `object`'s custom ACL, created now if it has none. So opening an editor on an object writes nothing until a grant is actually changed."
  def acl_to_grant_on(%{} = acl, _object, _caretaker), do: acl

  def acl_to_grant_on(_acl, object, caretaker) when not is_nil(object) do
    case get_or_create_object_custom_acl(object, current_user: caretaker) do
      {:ok, acl} -> acl
      _ -> nil
    end
  end

  def acl_to_grant_on(_acl, _object, _caretaker), do: nil

  @doc """
  The object's own (custom) ACL, created now if it has none, with the acting user as its caretaker. Requires `current_user:` (who must be able to configure the object) or `skip_boundary_check: true` for system paths, and returns `{:error, :not_permitted}` otherwise. A user struct in place of the options stands for `current_user:`.
  """
  def get_or_create_object_custom_acl(object, opts \\ [])

  def get_or_create_object_custom_acl(object, opts) when is_list(opts) do
    opts = Keyword.take(opts, [:current_user, :current_account, :skip_boundary_check])

    with :ok <- check_configure_object(object, opts) do
      case get_object_custom_acl(object) do
        {:ok, acl} ->
          {:ok, acl}

        _ ->
          with {:ok, acl} <-
                 create(
                   prepare_custom_acl_maps(Needle.UID.generate(Acl)),
                   current_user: current_user(opts) || %{id: object_caretaker_id(object)}
                 ),
               # the new ACL is the caller's own, and the object's configuring was checked above
               {:ok, _} <- Controlleds.do_add_acls(object, acl) do
            {:ok, acl}
          end
      end
    end
  end

  def get_or_create_object_custom_acl(object, %{} = caretaker),
    do: get_or_create_object_custom_acl(object, current_user: caretaker)

  def get_or_create_object_custom_acl(object, _no_caretaker),
    do: get_or_create_object_custom_acl(object, [])

  # who owns the new ACL when no user acts (an explicit skip): the object's caretaker, else its creator, else the object itself
  defp object_caretaker_id(object) do
    object_id = uid(object)

    repo().one(from(c in Caretaker, where: c.id == ^object_id, select: c.caretaker_id)) ||
      repo().one(
        from(c in Bonfire.Data.Social.Created, where: c.id == ^object_id, select: c.creator_id)
      ) || object_id
  end

  defp check_configure_object(object, opts) do
    if skip_check?(opts) or Controlleds.may_configure?(current_user(opts), object),
      do: :ok,
      else: {:error, :not_permitted}
  end

  # defp insert_custom_acl_and_grants(repo_or_changeset, acl_id, custom_grants)

  defp insert_custom_acl_and_grants(%Ecto.Changeset{} = changeset, acl_id, custom_grants) do
    insert_custom_acl_and_grants(changeset.repo, acl_id, custom_grants)
  end

  defp insert_custom_acl_and_grants(repo, acl_id, custom_grants) when is_binary(acl_id) do
    # Check if ACL already exists before attempting to insert
    case repo.exists?(from a in Acl, where: a.id == ^acl_id) do
      false ->
        # ACL doesn't exist, create it
        prepare_custom_acl(acl_id)
        |> debug("custom acl")
        |> repo.insert!()
        |> debug("inserted custom acl")

      true ->
        # ACL already exists, skip creation
        debug("ACL #{acl_id} already exists, skipping creation")
    end

    # Always insert grants (they might be different even for existing ACLs)
    repo.insert_all_or_ignore(Grant, custom_grants)
    |> debug("inserted custom grants")
  end

  defp prepare_custom_acl(acl_id) do
    %Acl{
      id: acl_id,
      stereotyped: %Stereotyped{id: acl_id, stereotype_id: Scaffold.Instance.custom_acl()}
    }
  end

  defp prepare_custom_acl_maps(acl_id) do
    %{
      id: acl_id,
      stereotyped: %{id: acl_id, stereotype_id: Scaffold.Instance.custom_acl()}
    }
  end

  @doc "The boundary a caller requested, resolved like `prepare_cast/3` does (`:boundary`, else `:to_boundaries`), as a single slug or tuple."
  def requested_boundary(options) do
    (maybe_from_opts(options, :boundary, nil) || maybe_from_opts(options, :to_boundaries, nil))
    |> List.wrap()
    |> List.first()
  end

  @doc "Reply options inheriting the immediate parent's audience by attaching its ACLs (so later changes to them apply to the reply too), plus `retained_acl_ids`. Denial-only ACLs such as ghosting are left out of that clone, so they are shared explicitly."
  def inherit_reply_options(parent, retained_acl_ids \\ []) do
    {acl_ids, _denials} = split_parent_acls(parent, retained_acl_ids)
    reply_options(parent, {:clone, uid(parent)}, acl_ids, [])
  end

  @doc "Reply options private to the parent's author, the replier and `retained_acl_ids`. The parent's other ACLs are not attached, so their denials are copied, otherwise removing their positive grants could expose excluded readers. Callers must validate the narrower audience against the parent and its publication context."
  def narrow_reply_options(parent, retained_acl_ids) do
    {acl_ids, denials} = split_parent_acls(parent, retained_acl_ids)
    reply_options(parent, "private", acl_ids, denials)
  end

  @doc "Keeps a reply's own addressed-only boundary (eg. `mentions`, or `private` with explicit recipients) and adds the parent's denials, so addressing a reply narrowly can't readmit people the parent excludes."
  def retain_reply_denials(parent, options) do
    {acl_ids, denials} = split_parent_acls(parent, [])

    [
      verb_grants: List.wrap(options[:verb_grants]) ++ denials,
      acl_ids: Enum.uniq(List.wrap(options[:acl_ids]) ++ acl_ids)
    ]
  end

  # `verb_grants` is always set, so merging these over a caller's options replaces theirs
  defp reply_options(parent, boundary, acl_ids, verb_grants) do
    [
      boundary: boundary,
      to_circles: reply_author_recipients(parent),
      verb_grants: verb_grants,
      acl_ids: acl_ids
    ]
  end

  # the parent's author keeps access to replies, since the parent's own admin ACL is never cloned
  defp reply_author_recipients(parent) do
    case e(parent, :created, :creator_id, nil) ||
           e(repo().get(Bonfire.Data.Social.Created, uid(parent)), :creator_id, nil) do
      nil -> []
      author_id -> [{author_id, :participate}]
    end
  end

  # The parent's ACLs to attach (retained or denial-only), and the denials within the rest.
  defp split_parent_acls(parent, retained_acl_ids) do
    {shared, other} =
      parent
      |> Controlleds.list_all_acls_on_object()
      |> Enum.split_with(fn acl ->
        acl.id in retained_acl_ids or Enum.all?(acl.grants, &denial?/1)
      end)

    denials =
      for acl <- other, grant <- acl.grants, denial?(grant), uniq: true do
        {grant.subject_id, grant.verb_id, false}
      end

    {Enum.uniq(retained_acl_ids ++ Enum.map(shared, & &1.id)), denials}
  end

  defp denial?(grant), do: grant.value == false

  # The copied object's ACLs, plus the creator's own defaults (`:object_default_boundaries`, eg. "I may administer" and their ghost and silence ACLs), as a preset would add. `Controlleds.list_on_object/1` leaves out those of the copied object's creator, so without this the creator of eg. a reply that inherits its parent's audience could not edit or delete it, and whoever they ghosted could see it.
  defp apply_same_acls_as_existing_object(controlled_object_id, creator, opts) do
    copied =
      Controlleds.list_on_object(controlled_object_id)
      |> Enum.map(&Map.take(&1, [:acl_id]))

    creator_defaults =
      (opts[:universal_boundaries] || Config.get!([:object_default_boundaries, :acls]))
      |> find_acls(creator)
      |> Enum.map(&%{acl_id: id(&1)})

    {nil, Enum.uniq_by(copied ++ creator_defaults, & &1.acl_id) |> debug()}
  end

  ## invariants:

  ## * All a user's ACLs will have the user as an administrator but it
  ##   will be hidden from the user

  @doc """
  Creates a new ACL.

  ## Examples

      iex> Bonfire.Boundaries.Acls.create(%{named: %{name: "New ACL"}}, current_user: user)
      {:ok, %Acl{}}
  """
  def create(attrs \\ %{}, opts) do
    attrs
    |> input_to_atoms()
    |> changeset(:create, ..., opts)
    |> repo().insert()
  end

  @doc """
  Creates a simple ACL with a name.

  ## Examples

      iex> Bonfire.Boundaries.Acls.simple_create(user, "My ACL")
      {:ok, %Acl{}}
  """
  def simple_create(caretaker, name) do
    create(%{named: %{name: name}}, current_user: caretaker)
  end

  def changeset(:create, attrs, opts) do
    changeset(:create, attrs, opts, Keyword.fetch!(opts, :current_user))
  end

  defp changeset(:create, attrs, _opts, :system), do: changeset_cast(attrs)

  defp changeset(:create, attrs, opts, instance) when instance in [:instance, :instance_wide],
    do:
      changeset(:create, attrs, opts, %{
        id: Bonfire.Boundaries.Scaffold.Instance.admin_circle()
      })

  defp changeset(:create, attrs, _opts, %{id: id}) do
    Changesets.cast(%Acl{}, %{caretaker: %{caretaker_id: id}}, [])
    |> changeset_cast(attrs)
  end

  defp changeset_cast(acl \\ %Acl{}, attrs) do
    Acl.changeset(acl, attrs)
    # |> IO.inspect(label: "cs")
    |> Changesets.cast_assoc(:named, with: &Named.changeset/2)
    |> Changesets.cast_assoc(:extra_info, with: &ExtraInfo.changeset/2)
    |> Changesets.cast_assoc(:caretaker, with: &Caretaker.changeset/2)
    |> Changesets.cast_assoc(:stereotyped)
  end

  @doc """
  Retrieves an ACL for a caretaker.

  ## Examples

      iex> Bonfire.Boundaries.Acls.get_for_caretaker("ACL_ID", user)
      {:ok, %Acl{}}
  """
  def get_for_caretaker(id, caretaker, opts \\ []) do
    with {:ok, acl} <- repo().single(get_for_caretaker_q(id, caretaker, opts)) do
      {:ok, acl}
    else
      {:error, :not_found} ->
        if Bonfire.Boundaries.can?(current_account_or_id(opts) || caretaker, :assign, :instance,
             ensure_admin_check: true
           ),
           do:
             repo().single(
               get_for_caretaker_q(
                 id,
                 Bonfire.Boundaries.Scaffold.Instance.admin_circle(),
                 opts
               )
             ),
           else: {:error, :not_found}
    end
  end

  def get_for_caretaker_q(id, caretaker, opts \\ []) do
    list_q(opts ++ [skip_boundary_check: true])
    # |> reusable_join(:inner, [circle: circle], caretaker in assoc(circle, :caretaker), as: :caretaker)
    |> maybe_for_caretaker(id, caretaker)
  end

  defp maybe_for_caretaker(query, id, caretaker) do
    if is_built_in?(id) do
      where(query, [acl], acl.id == ^uid!(id))
    else
      # |> reusable_join(:inner, [circle: circle], caretaker in assoc(circle, :caretaker), as: :caretaker)
      where(
        query,
        [acl, caretaker: caretaker],
        acl.id == ^uid!(id) and caretaker.caretaker_id == ^uid!(caretaker)
      )
    end
  end

  @doc """
  Lists ACLs the current user is permitted to see.

  ## Examples

      iex> Bonfire.Boundaries.Acls.list(current_user: user)
      [%Acl{}, %Acl{}]
  """
  def list(opts \\ []) do
    list_q(opts)
    |> where(
      [caretaker: caretaker],
      caretaker.caretaker_id in ^[current_user_id(opts), Scaffold.Instance.admin_circle()]
    )
    |> many_with_opts(opts)
  end

  def list_q(opts \\ []) do
    from(acl in Acl, as: :acl)
    # |> boundarise(acl.id, opts)
    |> proload([
      :caretaker,
      :named,
      :extra_info,
      stereotyped: {"stereotype_", [:named]}
    ])
    |> maybe_by_ids(opts[:ids])
    |> maybe_search(opts[:search])
  end

  def maybe_by_ids(query, ids) when is_binary(ids) or is_list(ids) do
    query
    |> where(
      [acl],
      acl.id in ^Types.uids(ids)
    )
  end

  def maybe_by_ids(query, _), do: query

  def maybe_search(query, text) when is_binary(text) and text != "" do
    query
    |> where(
      [named: named, stereotype_named: stereotype_named],
      ilike(named.name, ^"#{text}%") or
        ilike(named.name, ^"% #{text}%") or
        ilike(stereotype_named.name, ^"#{text}%") or
        ilike(stereotype_named.name, ^"% #{text}%")
    )
  end

  def maybe_search(query, _), do: query

  # def list_all do
  #   from(u in Acl, as: :acl)
  #   |> proload([:named, :controlled, :stereotyped, :caretaker])
  # |> many_with_opts(opts)
  # end

  @doc """
  Returns a list of built-in ACL IDs.

  ## Examples

      iex> Bonfire.Boundaries.Acls.built_in_ids()
      ["BUILT_IN_ACL_ID1", "BUILT_IN_ACL_ID2"]
  """
  def built_in_ids do
    acls()
    |> Keyword.values()
    |> Enums.ids()
  end

  @doc """
  Returns a list of stereotype ACL IDs.

  ## Examples

      iex> Bonfire.Boundaries.Acls.stereotype_ids()
      ["STEREOTYPE_ACL_ID1", "STEREOTYPE_ACL_ID2"]
  """
  def stereotype_ids do
    acls()
    |> Keyword.values()
    |> Enum.filter(&e(&1, :stereotype, nil))
    |> Enums.ids()
  end

  @doc """
  Checks if an ACL is stereotyped.

  ## Examples

      iex> Bonfire.Boundaries.Acls.is_stereotyped?(%Acl{stereotyped: %{stereotype_id: "STEREOTYPE_ID"}})
      true

      iex> Bonfire.Boundaries.Acls.is_stereotyped?("STEREOTYPE_ID")
      true

      iex> Bonfire.Boundaries.Acls.is_stereotyped?(%Acl{})
      false
  """
  def is_stereotyped?(%{stereotyped: %{stereotype_id: stereotype_id}} = _acl)
      when is_binary(stereotype_id) do
    true
  end

  def is_stereotyped?(_acl) do
    false
  end

  def is_stereotype?(acl) do
    # debug(acl)
    uid(acl) in stereotype_ids()
  end

  @doc """
  Checks if an ACL is built-in.

  ## Examples

      iex> Bonfire.Boundaries.Acls.is_built_in?("BUILT_IN_ACL_ID")
      true

      iex> Bonfire.Boundaries.Acls.is_built_in?("CUSTOM_ACL_ID")
      false
  """
  def is_built_in?(acl) do
    # debug(acl)
    uid(acl) in built_in_ids()
  end

  @doc """
  Whether the caller (`current_user:`, or `skip_boundary_check: true` for system paths) may change the ACL or its grants. Only its caretaker, an instance admin, or (for an object's own custom ACL) someone who may configure that object. A built-in ACL is only for instance admins.
  """
  def may_edit?(acl, opts) do
    acl_id = uid(acl)
    user = current_user(opts)

    cond do
      skip_check?(opts) -> true
      is_nil(acl_id) or is_nil(user) -> false
      # a built-in ACL is only for instance admins
      is_built_in?(acl_id) -> instance_admin?(user, acl_id)
      # one cheap query, before the instance's permissions
      caretaker_of?(acl_id, user) -> true
      instance_admin?(user, acl_id) -> true
      true -> may_configure_controlled?(acl_id, user)
    end
  end

  @doc "Like `may_edit?/2`, but returns `:ok` or `{:error, :not_permitted}`."
  def check_edit(acl, opts) do
    if may_edit?(acl, opts), do: :ok, else: {:error, :not_permitted}
  end

  @doc """
  Whether the caller may attach the ACL to an object they configure: one of their own, a built-in one (such as a preset meant to be attached), or anything for an instance admin. Never another user's custom ACL.
  """
  def may_attach?(acl, opts) do
    acl_id = if is_atom(acl) and not is_nil(acl), do: get_id!(acl), else: uid(acl)
    user = current_user(opts)

    cond do
      skip_check?(opts) -> true
      is_nil(acl_id) or is_nil(user) -> false
      is_built_in?(acl_id) -> true
      instance_admin?(user, acl_id) -> true
      true -> caretaker_of?(acl_id, user)
    end
  end

  defp skip_check?(opts), do: Bonfire.Boundaries.Queries.skip_boundary_check?(opts) == true

  defp instance_admin?(user, acl_id) do
    verbs =
      if acl_id == Scaffold.Instance.instance_acl(),
        do: [:configure, :assign, :grant],
        else: [:configure, :assign]

    Enum.any?(verbs, &(Boundaries.can?(user, &1, :instance) == true))
  end

  defp caretaker_of?(acl_id, user) do
    repo().exists?(from(c in Caretaker, where: c.id == ^acl_id and c.caretaker_id == ^uid(user)))
  end

  # an object's own ACL may be changed by anyone who may configure that object
  defp may_configure_controlled?(acl_id, user) do
    from(c in Controlled,
      join: s in Stereotyped,
      on: s.id == c.acl_id and s.stereotype_id == ^Scaffold.Instance.custom_acl(),
      where: c.acl_id == ^acl_id,
      select: c.id,
      limit: 1
    )
    |> repo().one()
    |> case do
      nil -> false
      object_id -> Controlleds.may_configure?(user, object_id)
    end
  end

  @doc """
  Checks if an ACL is a custom ACL for an object.

  ## Examples

      iex> Bonfire.Boundaries.Acls.is_object_custom?(%Acl{stereotyped: %{stereotype_id: "CUSTOM_ACL_ID"}})
      true

      iex> Bonfire.Boundaries.Acls.is_object_custom?(%Acl{})
      false
  """
  def is_object_custom?(%{stereotyped: %{stereotype_id: stereotype_id}} = _acl)
      when is_binary(stereotype_id) do
    is_object_custom?(stereotype_id)
    |> debug(stereotype_id)
  end

  def is_object_custom?(acl) do
    id(acl) == Scaffold.Instance.custom_acl()
  end

  @doc """
  Lists built-in ACLs.

  ## Examples

      iex> Bonfire.Boundaries.Acls.list_built_ins()
      [%Acl{}, %Acl{}]
  """
  def list_built_ins(opts \\ []) do
    list_q(skip_boundary_check: true)
    |> where([acl], acl.id in ^built_in_ids())
    |> many_with_opts(opts)
  end

  # TODO
  defp built_ins_for_dropdown do
    filter = Config.get(:acls_for_dropdown)

    acls()
    |> Enum.filter(fn {name, _acl} -> name in filter end)
    |> Enum.map(fn {_name, acl} -> acl.id end)
  end

  @doc """
  Returns options to use when querying for ACLs to show in a dropdown in the UI.

  ## Examples

      iex> Bonfire.Boundaries.Acls.opts_for_dropdown()
      [exclude_ids: [...], extra_ids_to_include: [...]]
  """
  def opts_for_dropdown() do
    opts_for_list() ++
      [
        extra_ids_to_include: built_ins_for_dropdown()
      ]
  end

  @doc """
  Returns options to use when querying for ACLs to show in a list.

  ## Examples

      iex> Bonfire.Boundaries.Acls.opts_for_list()
      [exclude_ids: [...]]
  """
  def opts_for_list() do
    [
      exclude_ids: default_exclude_ids()
    ]
  end

  # def for_dropdown(opts) do
  #   list_my_with_counts(current_user(opts), opts ++ opts_for_dropdown())
  # end

  defp many_with_opts(query, opts) do
    query
    |> many(opts[:paginate?], opts)
    |> maybe_preload_n_subjects(opts[:preload_n_subjects])
  end

  @doc """
  Lists ACLs for a specific user.

  Includes the ACLs we are the registered caretakers of that we are
  permitted to see. If any are created without permitting the
  user to see them, they will not be shown.

  ## Examples

      iex> Bonfire.Boundaries.Acls.list_my(user)
      [%Acl{}, %Acl{}]
  """
  def list_my(user, opts \\ [])

  def list_my(:instance, opts),
    do: list_my(Bonfire.Boundaries.Scaffold.Instance.admin_circle(), opts)

  def list_my(user, opts),
    do:
      list_my_q(user, opts)
      |> many_with_opts(opts)

  @doc """
  Lists ACLs for a specific user with grant counts (how many rules ).

  ## Examples

      iex> Bonfire.Boundaries.Acls.list_my_with_counts(user)
      [%{acl: %Acl{}, grants_count: 5}, %{acl: %Acl{}, grants_count: 2}]
  """
  def list_my_with_counts(user, opts \\ []) do
    list_my_q(user, opts)
    |> join(
      :left,
      [acl],
      grants in subquery(
        from(g in Grant,
          group_by: g.acl_id,
          select: %{acl_id: g.acl_id, count: count()}
        )
      ),
      on: grants.acl_id == acl.id,
      as: :grants
    )
    |> select_merge([grants: grants], %{
      grants_count: grants.count
    })
    # because otherwise we need to handle special cursors for pagination
    |> q_maybe_order(!opts[:paginate?])
    |> many_with_opts(opts)
  end

  defp q_maybe_order(query, true) do
    query
    |> join(
      :left,
      [acl],
      controlled in subquery(
        from(c in Controlled,
          group_by: c.acl_id,
          select: %{acl_id: c.acl_id, count: count()}
        )
      ),
      on: controlled.acl_id == acl.id,
      as: :controlled
    )
    |> select_merge([controlled: controlled], %{
      controlled_count: controlled.count
    })
    |> order_by(
      [
        controlled: controlled,
        grants: grants
      ],
      desc_nulls_last: controlled.count,
      desc_nulls_last: grants.count
    )
  end

  defp q_maybe_order(query, _), do: query

  @doc "query for `list_my`"
  def list_my_q(user, opts \\ []) do
    exclude =
      e(
        opts,
        :exclude_ids,
        exclude_stereotypes(
          e(
            opts,
            :exclude_stereotypes,
            nil
          )
        )
      )

    # ARRAY(subquery) runs once as an InitPlan, so both sides of the OR become primary key lookups. Filtering on the joined caretaker, or a plain `IN (subquery)` inside the OR, scans the whole ACL table instead (one ACL is created per post with custom grants)
    caretaken_ids =
      from(c in Caretaker, where: c.caretaker_id == ^uid!(user), select: c.id)

    list_q(skip_boundary_check: true)
    |> where(
      [acl],
      fragment("? = ANY(ARRAY(?))", acl.id, subquery(caretaken_ids)) or
        (acl.id in ^e(opts, :extra_ids_to_include, []) and
           acl.id not in ^exclude)
    )
    |> where(
      [stereotyped: stereotyped],
      is_nil(stereotyped.id) or
        stereotyped.stereotype_id not in ^exclude
    )
  end

  defp maybe_preload_n_subjects(acls, limit) when is_integer(limit) and limit > 0 do
    grant_query = from g in Grant, limit: ^limit
    pointer_query = from p in Pointer, limit: ^limit

    repo().maybe_preload(
      acls,
      grants:
        {grant_query,
         [
           # :verb,
           subject:
             {pointer_query,
              [
                :named,
                :profile,
                # encircle_subjects: [:profile],
                stereotyped: [:named]
              ]}
         ]}
    )
  end

  defp maybe_preload_n_subjects(acls, _), do: acls

  def user_default_acl(local?, name), do: user_default_acls(local?)[name]

  # FIXME: this vs acls/0 ?
  def user_default_acls(local?) do
    Map.fetch!(Boundaries.user_default_boundaries(local?), :acls)
    # |> debug
  end

  def acl_grants_to_tuples(creator, acls) when is_list(acls) do
    acls
    |> Enum.flat_map(fn %{grants: grants} -> grants end)
    |> Grants.grants_to_tuples(creator, ...)
  end

  def acl_grants_to_tuples(creator, %{grants: grants}),
    do: Grants.grants_to_tuples(creator, grants)

  @doc """
  Edits an existing ACL.

  ## Examples

      iex> Bonfire.Boundaries.Acls.edit(acl_id, user, %{name: "Updated ACL"})

      iex> Bonfire.Boundaries.Acls.edit(%Acl{}, user, %{name: "Updated ACL"})
  """
  def edit(%Acl{} = acl, %User{} = user, params) do
    with :ok <- check_edit(acl, current_user: user) do
      acl = repo().maybe_preload(acl, [:named, :extra_info])

      params
      |> input_to_atoms()
      |> Changesets.put_id_on_mixins([:named, :extra_info], acl)
      |> changeset_cast(acl, ...)
      |> repo().update()
    end
  end

  def edit(id, %User{} = user, params) do
    with {:ok, acl} <- get_for_caretaker(id, user) do
      edit(acl, user, params)
    end
  end

  @doc """
  Fully delete the ACL, including permissions/grants and controlled information. This will affect all objects previously shared with this ACL.
  """
  def delete(%Acl{} = acl, opts) do
    with :ok <- check_edit(acl, opts) do
      assocs = [
        :grants,
        :controlled,
        :caretaker,
        :named,
        :extra_info,
        :stereotyped
      ]

      Bonfire.Common.Utils.maybe_apply(
        Bonfire.Social.Objects,
        :maybe_generic_delete,
        [Acl, acl, [current_user: current_user(opts), delete_associations: assocs]]
      )
    end
  end

  def delete(id, opts) do
    with {:ok, acl} <- get_for_caretaker(id, current_user(opts)) do
      delete(acl, opts)
    end
  end

  @doc """
  Soft-delete the ACL, meaning it will not be displayed anymore, but permissions/grants and controlled information will be preserved. This will not affect objects previously shared with this ACL.
  """
  def soft_delete(%Acl{} = acl, opts) do
    with :ok <- check_edit(acl, opts) do
      # FIXME
      Bonfire.Common.Repo.Delete.soft_delete(acl)

      # acl |> repo().delete()
    end
  end

  def soft_delete(id, opts) do
    with {:ok, acl} <- get_for_caretaker(id, current_user(opts)) do
      soft_delete(acl, opts)
    end
  end
end
