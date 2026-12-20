defmodule Bonfire.Boundaries.Presets do
  @moduledoc """
  Helpers for looking up boundary preset metadata (label, icon, description) from config.

  Merges general content boundary presets (`config :bonfire_boundaries, :presets`) with
  dimensional group boundary options (`config :bonfire_boundaries, :preset_dimensions`),
  producing a flat slug → metadata map usable by display components.
  """

  use Bonfire.Common.Utils
  use Bonfire.Common.Config
  use Bonfire.Common.Settings
  use Bonfire.Common.Localise
  use Bonfire.Common.E
  import Untangle
  alias Bonfire.Data.AccessControl.Acl
  alias Bonfire.Boundaries.Acls
  alias Bonfire.Boundaries.Controlleds
  alias Bonfire.Boundaries.Roles
  alias Needle

  @doc "The general preset slugs offered when choosing who can see a post, in display order."
  def preset_order,
    do:
      Bonfire.Common.Config.get(
        :preset_order,
        ["public", "local", "mentions"],
        :bonfire_boundaries
      )

  @doc """
  Returns a flat map of all known slug → metadata, merging general presets and all
  dimension options. General presets take priority on slug conflicts.
  """
  def all do
    general = Bonfire.Common.Config.get(:presets, %{}, :bonfire_boundaries)

    dimension_flat =
      Bonfire.Common.Config.get(:preset_dimensions, %{}, :bonfire_boundaries)
      |> Enum.flat_map(fn
        {_dim, %{options: opts}} -> Map.to_list(opts || %{})
        {_dim, _} -> []
      end)
      |> Map.new()

    Map.merge(dimension_flat, general)
    # `label`/`description`/`tooltip` use `l/1` in config, evaluated once at boot under the default
    # locale — re-localise per-request for display via the shared `localise_tree/3`.
    |> localise_tree(Bonfire.Boundaries)
  end

  @doc """
  Returns the name of a preset boundary given a list of boundaries or other boundary representation.

  ## Examples

      iex> preset_name(["admins", "mentions"])
      "admins"

      iex> preset_name("public_remote", true)
      "public_remote"
  """
  def preset_name(boundaries, include_remote? \\ false)

  def preset_name(boundaries, include_remote?) when is_list(boundaries) do
    debug(boundaries, "inputted")
    preset_acls = Config.get!(:preset_acls)

    # a group's dimension slugs arrive together (eg. `["open", "unlisted", "anyone"]`), and each has to keep its own ACLs, where a post names one preset plus direct ACL ids. So `local` and `unlisted`, which are also group visibility slugs, only collapse to a single preset when no other preset slug is beside them
    multi_preset? =
      Enum.count(boundaries, &(is_binary(&1) and Map.has_key?(preset_acls, &1))) > 1

    # Note: only one applies, in priority from most to least restrictive
    cond do
      "admins" in boundaries ->
        "admins"

      "mentions" in boundaries ->
        "mentions"

      "local" in boundaries and not multi_preset? ->
        "local"

      "unlisted" in boundaries and not multi_preset? ->
        "unlisted"

      "public" in boundaries ->
        "public"

      "public_remote" in boundaries ->
        # TODO: better
        if include_remote?, do: "public_remote", else: "public"

      "open" in boundaries or "request" in boundaries or "invite" in boundaries or
          "visible" in boundaries ->
        boundaries

      "private" in boundaries ->
        "private"

      Enum.any?(boundaries, &Map.has_key?(preset_acls, to_string(&1))) ->
        boundaries

      true ->
        # debug(boundaries, "No preset boundary set")
        nil
    end
    |> debug("computed")
  end

  def preset_name(other, include_remote?) do
    boundaries_normalise(other)
    |> preset_name(include_remote?)
  end

  @doc """
  Returns custom boundaries or a default set of boundaries to use

  ## Examples

      iex> boundaries_or_default(["local"])
      ["local"]

      iex> boundaries_or_default(nil, current_user: me)
      [{"public", "Public"}]
  """
  def boundaries_or_default(to_boundaries, context \\ [])

  def boundaries_or_default(to_boundaries, _)
      when is_list(to_boundaries) and to_boundaries != [] do
    to_boundaries
  end

  def boundaries_or_default(to_boundaries, _)
      when is_tuple(to_boundaries) do
    [to_boundaries]
  end

  def boundaries_or_default(_, context) do
    default_boundaries(context)
  end

  @doc """
  Returns default boundaries to use based on the provided context.

  ## Examples

      iex> default_boundaries()
      [{"public", "Public"}]

      iex> default_boundaries(current_user: me)
      [{"local", "Local"}]
  """
  def default_boundaries(context \\ []) do
    # default boundaries for new stuff
    case Settings.get([:bonfire_boundaries, :default_boundary_preset], :public, context) do
      :public ->
        [{"public", l("Public")}]

      :local ->
        [{"local", l("Local")}]

      :mentions ->
        [{"mentions", l("Mentions")}]

      :private ->
        [{"private", l("Private")}]

      other when is_binary(other) or is_atom(other) ->
        # a custom ACL id (user-created preset or "Follows") - resolve its name
        other = to_string(other)
        [{other, acl_name_from_my_acls(context, other) || other}]

      other ->
        other
    end
  end

  # `my_acls` is a list of `{acl_id, %{name: ...}}` tuples, not a map keyed by id
  defp acl_name_from_my_acls(context, acl_id) do
    case List.keyfind(e(context, :my_acls, []), acl_id, 0) do
      {_id, meta} -> e(meta, :name, nil)
      _ -> nil
    end
  end

  @doc """
  Normalizes boundaries represented as text or list.

  ## Examples

      iex> boundaries_normalise("local,public")
      ["local", "public"]

      iex> boundaries_normalise(["local", "public"])
      ["local", "public"]
  """
  def boundaries_normalise(text) when is_binary(text) do
    text
    |> String.split(",")
    |> Enum.map(&String.trim/1)
  end

  def boundaries_normalise(list) when is_list(list) do
    list
  end

  def boundaries_normalise(%Bonfire.Data.AccessControl.Acl{id: id}) do
    [id]
  end

  def boundaries_normalise(other) do
    warn(other, "Invalid boundaries set")
    []
  end

  @doc """
  Like `boundaries_normalise/1` but filters out recognized preset slug strings so only
  direct ACL references (ULIDs / `%Acl{}` structs) remain. Preset slugs are handled
  separately via `acls_from_preset_boundary_names/1` and should not be passed to
  `maybe_add_direct_acl_ids`.
  """
  def boundaries_normalise_direct(list) when is_list(list) do
    preset_acls = Config.get!(:preset_acls)

    # `public_remote` is no preset of its own (`preset_name/2` applies `public` for it) but is not an ACL either
    Enum.reject(list, fn b ->
      is_binary(b) and (Map.has_key?(preset_acls, b) or b == "public_remote")
    end)
  end

  def boundaries_normalise_direct(other) do
    boundaries_normalise(other) |> boundaries_normalise_direct()
  end

  @doc """
  Normalises `to_boundaries` input and splits it into `{direct_acl_ids, preset}` where:
  - `direct_acl_ids` — real ACL references (ULIDs / `%Acl{}` structs) that should be
    added directly to the controlled object
  - `preset` — the resolved preset name (or list of preset slugs) for `base_acls` lookup

  Used by `Acls.preset_stereotypes_and_acls/3`.
  """
  def boundaries_to_preset_tuple(to_boundaries) do
    normalized = boundaries_normalise(to_boundaries) |> debug("validated to_boundaries")
    preset = preset_name(normalized) |> debug("preset_name")

    direct =
      boundaries_normalise_direct(normalized) |> debug("direct_boundaries (non-preset IDs)")

    {direct, preset}
  end

  @doc """
  Returns ACLs for a set of preset boundary names.

  ## Examples

      iex> acls_from_preset_boundary_names(["public"])
  """
  def acls_from_preset_boundary_names(presets) when is_list(presets),
    do: Enum.flat_map(presets, &acls_from_preset_boundary_names/1)

  def acls_from_preset_boundary_names(preset) do
    case preset do
      preset when is_binary(preset) ->
        acls = Config.get!(:preset_acls)[preset]

        if acls do
          acls
        else
          []
        end

      _ ->
        []
    end
  end

  @doc """
  Converts an ACL to a preset boundary name based on the object type.

  ## Examples

      iex> preset_boundary_from_acl(%Bonfire.Data.AccessControl.Acl{id: 1})
      {"public", "Public"}
      
  """
  def preset_boundary_from_acl(acl, object_type \\ nil)

  # a loaded boundary (`Boundaries.boundaries_on_objects/3`): the role from its verbs, the name from its preset
  def preset_boundary_from_acl(%{object_id: _, verbs: verbs, preset: preset}, object_type)
      when is_list(verbs) do
    {Roles.preset_boundary_role_from_acl(%{verbs: verbs}),
     preset_boundary_tuple_from_acl(preset, object_type)}
  end

  def preset_boundary_from_acl(%{object_id: _, preset: preset}, object_type),
    do: preset_boundary_tuple_from_acl(preset, object_type)

  def preset_boundary_from_acl(
        %{verbs: verbs, __typename: Bonfire.Data.AccessControl.Acl, id: acl_id} = _summary,
        object_type
      ) do
    {Roles.preset_boundary_role_from_acl(%{verbs: verbs}),
     preset_boundary_tuple_from_acl(%Acl{id: acl_id}, object_type)}

    # |> debug("merged ACL + verbs")
  end

  def preset_boundary_from_acl(%{verbs: verbs} = _summary, _object_type) do
    Roles.preset_boundary_role_from_acl(%{verbs: verbs})
  end

  def preset_boundary_from_acl(acl, object_type) do
    preset_boundary_tuple_from_acl(acl, object_type)
  end

  @doc """
  Converts an ACL to a preset boundary tuple based on the object type.

  ## Examples

      iex> preset_boundary_tuple_from_acl(%Bonfire.Data.AccessControl.Acl{id: 1})
      {"public", "Public"}

      iex> preset_boundary_tuple_from_acl(%Bonfire.Data.AccessControl.Acl{id: 1}, :group)
      {"open", "Open"}
  """
  def preset_boundary_tuple_from_acl(acl, object_type \\ nil, opts \\ [])

  def preset_boundary_tuple_from_acl(acl, %{__struct__: schema} = _object, opts),
    do: preset_boundary_tuple_from_acl(acl, schema, opts)

  # a loaded boundary (`Boundaries.boundaries_on_objects/3`) names its boundary by the preset it holds
  # a type that names its boundary by its own presets (`:object_types` config: `visibility: :post`) is named by who can see the object and who can join it
  def preset_boundary_tuple_from_acl(
        %{object_id: object_id, preset: preset} = boundary,
        object_type,
        opts
      ) do
    if object_type_config(object_type)[:visibility] == :post do
      visibility =
        if preset,
          do: preset_boundary_tuple_from_acl(preset, nil, opts),
          else: {"mentions", l("Mentions")}

      acl_ids =
        Map.get(boundary, :membership_acl_ids) ||
          Map.get(Controlleds.list_acl_ids_on_objects([object_id]), object_id, MapSet.new())

      type_boundary_tuple(object_type, visibility, membership_slug_from_acl_ids(acl_ids))
    else
      preset_boundary_tuple_from_acl(preset, object_type, opts)
    end
  end

  # TODO: groups still name their membership here rather than their group preset, and hardcode their type; move them onto the per-type registry path (`object_type_config/1`, `preset_slug_for_dims/2`, `preset_meta/2`) as events are, once groups should show their preset's name
  def preset_boundary_tuple_from_acl(%Acl{id: acl_id} = _acl, object_type, opts)
      when object_type in [Bonfire.Classify.Category, :group] do
    preset_dimensions = Config.get(:preset_dimensions, %{}, :bonfire_boundaries)
    membership_opts = get_in(preset_dimensions, [:membership, :options]) || %{}

    membership_slugs =
      get_in(preset_dimensions, [:membership, :slug_order]) || Map.keys(membership_opts)

    matched = match_membership_slug(acl_id, membership_slugs)

    if matched do
      label = get_in(membership_opts, [matched, :label]) || matched
      {matched, label}
    else
      # invite_only has no ACL grants — most restrictive fallback
      last_slug = List.last(membership_slugs) || "invite_only"
      label = get_in(membership_opts, [last_slug, :label]) || last_slug
      opts[:custom_tuple] || {last_slug, label}
    end
  end

  def preset_boundary_tuple_from_acl(%Acl{id: acl_id} = _acl, _object_type, opts) do
    preset_acls = Config.get!(:preset_acls_match)

    public_acl_ids = Acls.preset_acl_ids("public", preset_acls)
    unlisted_acl_ids = Acls.preset_acl_ids("unlisted", preset_acls)
    local_acl_ids = Acls.preset_acl_ids("local", preset_acls)

    cond do
      acl_id in public_acl_ids -> {"public", l("Public")}
      acl_id in unlisted_acl_ids -> {"unlisted", l("Unlisted")}
      acl_id in local_acl_ids -> {"local", l("Local Instance")}
      true -> opts[:custom_tuple] || {"mentions", l("Mentions")}
    end
  end

  def preset_boundary_tuple_from_acl(
        %{__typename: Bonfire.Data.AccessControl.Acl, id: acl_id} = _summary,
        object_type,
        opts
      ) do
    preset_boundary_tuple_from_acl(%Acl{id: acl_id}, object_type, opts)
  end

  def preset_boundary_tuple_from_acl(%{acl: %{id: _} = acl}, object_type, opts),
    do: preset_boundary_tuple_from_acl(acl, object_type, opts)

  def preset_boundary_tuple_from_acl(%{acl_id: acl}, object_type, opts),
    do: preset_boundary_tuple_from_acl(acl, object_type, opts)

  def preset_boundary_tuple_from_acl([acl], object_type, opts),
    do: preset_boundary_tuple_from_acl(acl, object_type, opts)

  def preset_boundary_tuple_from_acl(acls, object_type, opts) when is_list(acls) do
    # TODO: optimise
    presets =
      Enum.map(acls, fn acl ->
        preset_boundary_tuple_from_acl(acl, object_type, opts)
      end)
      |> Enum.uniq()

    cond do
      {"public", l("Public")} in presets -> {"public", l("Public")}
      {"local", l("Local Instance")} in presets -> {"local", l("Local Instance")}
      true -> opts[:custom_tuple] || {"mentions", l("Mentions")}
    end
  end

  def preset_boundary_tuple_from_acl(other, object_type, opts) do
    case Types.uid(other) do
      nil ->
        warn(other, "No boundary pattern matched")

        opts[:custom_tuple] || {"mentions", l("Mentions")}

      id ->
        preset_boundary_tuple_from_acl(%Acl{id: id}, object_type, opts)
    end
  end

  # the tuple of the type's preset that matches who can see the object and who can join it, with the preset's name, icon and description; for a pair no preset has, the visibility's slug with both labels
  defp type_boundary_tuple(object_type, {visibility_slug, visibility_label}, membership) do
    case preset_slug_for_dims(object_type, %{visibility: visibility_slug, membership: membership}) do
      nil ->
        {visibility_slug,
         %{
           name: "#{visibility_label}, #{dimension_meta(:membership, membership)[:label]}",
           icon: for_preset(visibility_slug)[:icon]
         }}

      slug ->
        meta = preset_meta(object_type, slug)
        {slug, %{name: meta[:label], icon: meta[:icon], description: meta[:description]}}
    end
  end

  @doc """
  Derives the boundary preset tuple from an object's ACL, using the given object type for
  context-specific matching. Falls back to `default` (or `nil`) when undetected.
  """
  def boundary_preset(object_boundary, object_type \\ nil, default \\ nil) do
    case preset_boundary_tuple_from_acl(object_boundary, object_type) do
      {"private", _} -> {"private", l("Private")}
      {id, name} -> {id, name}
      other when not is_nil(default) -> warn(other, "no preset detected, falling back") && default
      _ -> nil
    end
  end

  @doc """
  Detects the membership dimension slug for a group by scanning all its ACLs.
  Uses `Controlleds.list_acls_on_object/1` so it finds global preset ACLs
  (not just per-object stereotype ACLs). Falls back to the most restrictive slug.
  """
  def membership_slug(group) do
    # Matches the WHOLE signature, the same way `group_dimension_slugs/1` does, rather than returning the first slug that claims any one of the group's ACLs. One ACL is not enough to identify a membership: `everyone_may_request` belongs to `open`, `local:members` and `on_request` alike, so the per-ACL lookup answered with whichever came first in `slug_order` and read every `on_request` group as `open`. That decides whether a joiner is auto-added to the members circle (`Categories.do_join_group/4`), so it has to be the sound matcher.
    Controlleds.list_acls_on_object(group)
    |> Enum.map(&(e(&1, :acl_id, nil) || e(&1, :acl, :id, nil)))
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
    |> membership_slug_from_acl_ids()
  end

  @doc """
  The membership dimension slug for a set of ACL ids (a `MapSet`) already loaded for the object, as `membership_slug/1` reads it after fetching them. Falls back to the most restrictive slug.
  """
  def membership_slug_from_acl_ids(%MapSet{} = acl_ids) do
    membership_slugs =
      get_in(Config.get(:preset_dimensions, %{}, :bonfire_boundaries), [:membership, :slug_order]) ||
        []

    match_dimension(expected_dimension_acl_ids()[:membership], acl_ids) ||
      List.last(membership_slugs) || "invite_only"
  end

  # Returns the first membership slug whose ACL IDs include acl_id, or nil.
  defp match_membership_slug(nil, _slugs), do: nil

  defp match_membership_slug(acl_id, slugs) do
    # `dim_acls/0` answers with an ordered list of `{slug, acls}` per dim, so look up by key rather than by `[]` access
    membership_acls = Map.get(dim_acls(), :membership, [])

    Enum.find(slugs, fn slug ->
      expected =
        case List.keyfind(membership_acls, slug, 0) do
          {_slug, acls} -> Enum.map(acls, &Acls.get_id!/1)
          _ -> []
        end

      acl_id in expected
    end)
  end

  @doc """
  Per-dim ACL signatures for back-translating a group's stored boundaries into its (membership, visibility, participation) slugs. Derived from `:preset_acls` and the per-dim `:slug_order` list in `:preset_dimensions`, there's no separate `:group_dim_acls` config to keep in sync.

  Slugs with empty ACL signatures (e.g. `archipelago`, `archipelago:contributors`) are filtered out, they're forward-declared but federation-gated, and including them would make every dim ambiguous (an empty subset matches anything). Slugs whose ACL signatures are circle-controlled (e.g. `members:private`,
  `group_members`, `moderators`, `invite_only`) are also absent from `:preset_acls` and so naturally don't appear here; they're detected by absence/fallback in the caller.
  """
  def dim_acls do
    preset_dimensions = Config.get(:preset_dimensions, %{}, :bonfire_boundaries)
    preset_acls = Config.get!(:preset_acls)

    for dim <- [:membership, :visibility, :participation], into: %{} do
      slugs = get_in(preset_dimensions, [dim, :slug_order]) || []

      # Kept as an ordered LIST, in `slug_order`, rather than collapsed into a map: two signatures of equal size can both match a group, and `match_dimension/2` breaks that tie by taking the earliest, which is only meaningful while the order survives, so eg. `nonfederated` and `local` (both two ACLs) are not wrongly decided alphabetically.
      dim_signatures =
        for slug <- slugs,
            acls = Map.get(preset_acls, slug, []),
            acls != [],
            do: {slug, acls}

      {dim, dim_signatures}
    end
  end

  @doc """
  Looks up metadata for a preset value.

  Handles the shapes `{slug, _}`, `slug` (binary), `%{slug: slug}`, and
  circle/ACL tuples that already carry their own icon data (returns `nil` for
  those so the caller falls through to its own rendering logic).

  Returns `nil` when no config entry is found.
  """
  # Circle/ACL with its own icon — don't override with config
  def for_preset({_id, %{icon: _}}), do: nil
  def for_preset({id, _name}), do: Map.get(all(), id)
  def for_preset(slug) when is_binary(slug), do: Map.get(all(), slug)
  def for_preset(%{slug: slug}), do: Map.get(all(), to_string(slug))
  def for_preset(_), do: nil

  @doc """
  Walks a group's ACLs once and derives its membership / visibility / participation slugs
  by matching each ACL id against the slug orderings in `preset_dimensions` config.

  Returns `%{membership: slug | nil, visibility: slug | nil, participation: slug | nil}`.
  Membership falls back to the most-restrictive slug (`invite_only` by default) when no ACL matches, mirroring `membership_slug/1`; visibility and participation return `nil` so callers
  can hide the row.
  """
  def group_dimension_slugs(group) do
    group_acl_ids =
      Controlleds.list_acls_on_object(group)
      |> Enum.map(&(e(&1, :acl_id, nil) || e(&1, :acl, :id, nil)))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    group_acl_ids
    |> dimension_slugs_from_acl_ids()
    |> Map.update!(:participation, &(&1 || detect_circle_participation(group)))
  end

  @doc """
  Derives the list-facing membership and visibility dimensions for several groups in one query.

  Participation that depends on a group-owned circle is intentionally left as `nil`; list cards
  only need membership and visibility, and resolving those circles would reintroduce per-group queries.
  """
  def group_listing_dimension_slugs(groups) when is_list(groups) do
    acl_ids_by_group = Controlleds.list_acl_ids_on_objects(groups)
    expected = expected_dimension_acl_ids()

    groups
    |> Enum.map(&uid/1)
    |> Enum.reject(&is_nil/1)
    |> Map.new(fn group_id ->
      {group_id,
       acl_ids_by_group
       |> Map.get(group_id, MapSet.new())
       |> dimension_slugs_from_acl_ids(expected)}
    end)
  end

  @doc "Per dimension, the ordered `{slug, MapSet of ACL ids}` signatures, as `dim_acls/0` gives them, with the ACLs as ids."
  def expected_dimension_acl_ids do
    dim_acls()
    |> Map.new(fn {dimension, slugs} ->
      # `Enum.map`, not `Map.new`, so the per-dim signatures stay in `slug_order` so `match_dimension/2` can break ties by it
      {dimension,
       Enum.map(slugs, fn {slug, acls} -> {slug, MapSet.new(acls, &Acls.get_id!/1)} end)}
    end)
  end

  defp dimension_slugs_from_acl_ids(group_acl_ids, expected \\ expected_dimension_acl_ids()) do
    membership = match_dimension(expected[:membership], group_acl_ids)
    visibility = match_dimension(expected[:visibility], group_acl_ids)
    participation = match_dimension(expected[:participation], group_acl_ids)

    membership_slugs =
      get_in(Config.get(:preset_dimensions, %{}, :bonfire_boundaries), [:membership, :slug_order]) ||
        []

    %{
      membership: membership || List.last(membership_slugs) || "invite_only",
      visibility: visibility,
      participation: participation
    }
  end

  # Whole-set matching disambiguates slugs whose ACL signatures overlap. For example,
  # `local:contributors` is a subset of `anyone`, so the most specific complete set wins.
  #
  # Sizes can still TIE, because one ACL may legitimately appear in signatures for different dims: a group with `visibility: nonfederated` and `membership: local:members` carries `locals_may_reply` for the first reason and `everyone_may_request` for the second, which together also satisfy the two-ACL `local` visibility signature. `expected_slugs` arrives in `slug_order` and `Enum.max_by/3` returns the FIRST maximal element, so the tie goes to the earlier slug (eg. `nonfederated` over `local`) which is the more general audience and the one the group was actually created with.
  defp match_dimension(expected_slugs, group_acl_ids) do
    expected_slugs
    |> Enum.filter(fn {_slug, ids} ->
      MapSet.size(ids) > 0 and MapSet.subset?(ids, group_acl_ids)
    end)
    |> Enum.max_by(fn {_slug, ids} -> MapSet.size(ids) end, fn -> nil end)
    |> case do
      {slug, _} -> slug
      nil -> nil
    end
  end

  defp detect_circle_participation(group) do
    scaffold_groups = maybe_module(Bonfire.Boundaries.Scaffold.Groups)

    cond do
      scaffold_groups &&
          circle_contributes?(group, scaffold_groups.members_circle(group)) ->
        "group_members"

      scaffold_groups &&
          circle_contributes?(group, scaffold_groups.moderators_circle(group)) ->
        "moderators"

      true ->
        nil
    end
  end

  defp circle_contributes?(group, {:ok, circle}) do
    Controlleds.subject_has_verb_on_object?(group, circle, :create)
  end

  defp circle_contributes?(_, _), do: false

  @doc """
  Infers the group preset slug (e.g. `"private_club"`) from a dimension-slug map by matching
  against `:bonfire_classify, :group_presets` config. Returns `nil` when no preset matches, so
  callers can distinguish "known preset" from "custom / unresolvable".
  """
  def preset_slug_from_dims(%{} = dims), do: preset_slug_for_dims(Bonfire.Classify.Category, dims)

  @doc """
  The settings of an object type in `:bonfire_boundaries, :object_types` config, where the extension that owns the type declares what it is named by:
  - `presets`: `{app, key}` of its presets, a map of slug to `membership`, `visibility` and optionally `participation` dimensions, with a `label`, `icon` and `description`
  - `visibility: :post`: the presets' visibility is a post boundary preset (`public`, `local`…), which is how the object's boundary is read, instead of a visibility dimension
  - `dimensions`: the dimensions loaded with the object's boundary on a card
  An empty list for a type with none.
  """
  def object_type_config(object_type) when is_atom(object_type),
    do: Keyword.get(Config.get(:object_types, [], :bonfire_boundaries), object_type, [])

  def object_type_config(_object_type), do: []

  @doc """
  Infers the slug of the preset of an object type (e.g. `"ask_to_attend"` for an event) from a dimension-slug map, by matching against the type's `presets` (see `object_type_config/1`). Returns `nil` when no preset matches.
  """
  def preset_slug_for_dims(object_type, %{} = dims) do
    m = dims[:membership]
    v = dims[:visibility]
    p = dims[:participation]

    # Circle-controlled participation slugs (`group_members`, `moderators`) have no
    # global ACL signature, so `group_dimension_slugs/1` returns `nil` for them. When
    # that happens, accept a (membership, visibility) match — the configured presets
    # are unique on that pair, so it's an unambiguous resolve.
    # a preset may also list `legacy_dims`: the dimensions of groups made before it changed, which still resolve to it
    type_presets(object_type)
    |> Enum.find_value(fn {slug, meta} ->
      if Enum.any?([meta | List.wrap(e(meta, :legacy_dims, []))], &dims_match?(&1, m, v, p)),
        do: slug
    end)
  end

  defp dims_match?(preset_dims, m, v, p) do
    e(preset_dims, :membership, nil) == m and e(preset_dims, :visibility, nil) == v and
      (is_nil(p) or e(preset_dims, :participation, nil) == p)
  end

  @doc """
  Audience-preset metadata (label + icon + description) for a group preset slug, from
  `:bonfire_classify, :group_presets` config. Returns `nil` when slug is `nil` or has no entry.
  """
  def group_preset_meta(slug), do: preset_meta(Bonfire.Classify.Category, slug)

  @doc """
  Preset metadata (label, icon, description…) for a preset slug of an object type, from the type's `presets` (see `object_type_config/1`). Returns `nil` when slug is `nil` or has no entry.
  """
  def preset_meta(_object_type, nil), do: nil

  def preset_meta(object_type, slug) do
    # The stored `[:preset_slug]` setting comes back as EITHER a string or an atom: the Settings
    # funnel atomises string values whose atom is already interned, so under a warm VM (e.g. the
    # full test battery) `"private_club"` is stored/read as `:private_club`, while a cold VM keeps
    # it a string. The presets are keyed by string, so normalise before the lookup.
    case Map.get(type_presets(object_type), to_string(slug)) do
      # `label`/`description`/`help` use `l/1` in config, evaluated once at boot under the default
      # locale — re-localise per-request for display via the shared `localise_tree/3`.
      %{} = meta when map_size(meta) > 0 -> localise_tree(meta, object_type)
      _ -> nil
    end
  end

  defp type_presets(object_type) do
    case object_type_config(object_type)[:presets] do
      {app, key} -> Config.get(key, %{}, app)
      _ -> %{}
    end
  end

  @doc """
  Iconify name for a group's preset, falling back to `default` for custom groups whose dimensions match no preset.

  Derived from the group's current dimensions rather than read from a stored slug, so it follows a boundary edit. For a LIST of groups use `group_icons/2`, which resolves them all in one query.
  """
  def group_icon(group, default \\ "ph:users-three-duotone") do
    group
    |> group_dimension_slugs()
    |> icon_from_dims(default)
  end

  @doc """
  Same as `group_icon/2` for several groups at once, returning a map of group id to icon.

  `group_listing_dimension_slugs/1` resolves the whole list in one query, and leaves circle-dependent participation as `nil` — which `preset_slug_from_dims/1` accepts as a wildcard, since the configured presets are unique on (membership, visibility).
  """
  def group_icons(groups, default \\ "ph:users-three-duotone") when is_list(groups) do
    groups
    |> group_listing_dimension_slugs()
    |> Map.new(fn {group_id, dims} -> {group_id, icon_from_dims(dims, default)} end)
  end

  @doc "The preset icon for dimensions already fetched with `group_listing_dimension_slugs/1`."
  def icon_from_dims(dims, default \\ "ph:users-three-duotone") do
    with slug when is_binary(slug) <- preset_slug_from_dims(dims),
         %{icon: icon} when is_binary(icon) <- group_preset_meta(slug) do
      icon
    else
      _ -> default
    end
  end

  @doc """
  Dimension option metadata (label + icon + description) for a given dimension and slug, from
  `:bonfire_boundaries, :preset_dimensions` config.
  """
  def dimension_meta(_dim, nil), do: nil

  def dimension_meta(dim, slug) do
    Config.get([:preset_dimensions, dim, :options, slug], nil, :bonfire_boundaries)
    # `label`/`description` use `l/1` in config, evaluated once at boot under the default locale —
    # re-localise per-request for display via the shared `localise_tree/3`.
    |> localise_tree(Bonfire.Boundaries)
  end

  @doc """
  Full `:bonfire_boundaries, :preset_dimensions` config (dimension → options/slug_order), with
  the `l/1` display strings re-localised per-request for the current locale.
  """
  def preset_dimensions do
    preset_dimensions_config()
    |> localise_tree(Bonfire.Boundaries)
  end

  defp preset_dimensions_config,
    do: Config.get(:preset_dimensions, %{}, :bonfire_boundaries)

  @doc "Options map (slug → metadata) for a single dimension, with `l/1` display strings re-localised."
  def dimension_options(dim),
    do:
      (get_in(preset_dimensions_config(), [dim, :options]) || %{})
      |> localise_tree(Bonfire.Boundaries)

  @doc "Ordered slug list for a single dimension (identifiers only — no display strings to localise)."
  def dimension_slug_order(dim),
    do: get_in(preset_dimensions_config(), [dim, :slug_order]) || []

  @doc """
  Raw metadata for ONE dimension slug, unlocalised.

  For reading the non-display keys (`role:`, `join_mode:`) without paying to re-localise every label and description in the dimension, which `dimension_options/1` does on each call. Use that one when rendering.
  """
  def dimension_slug_meta(dim, slug),
    do: get_in(preset_dimensions_config(), [dim, :options, slug]) || %{}

  @doc "`:bonfire_boundaries, :scopes` config, with `l/1` display strings re-localised per-request."
  def scopes do
    Config.get(:scopes, %{}, :bonfire_boundaries)
    |> localise_tree(Bonfire.Boundaries)
  end

  @doc "`:bonfire, :role_verbs` config, with `l/1` display strings re-localised per-request."
  def role_verbs do
    Config.get(:role_verbs, %{}, :bonfire)
    |> localise_tree(Bonfire.Boundaries)
  end

  @doc """
  Resolves a single glanceable chip for a group in list contexts (directory rows, feed cards).

  Prefers the matching audience preset (e.g. `"Private club"`); falls back to the membership
  dimension label (e.g. `"On request"`, `"Invite only"`) for custom combinations.
  """
  def group_row_chip(group) do
    dims = group_dimension_slugs(group)

    group_preset_meta(preset_slug_from_dims(dims)) ||
      dimension_meta(:membership, dims[:membership])
  end

  @doc """
  Returns the scope portion of a dimension slug (the part before the first `:`).
  E.g. `"local:preview"` → `"local"`, `"nonfederated"` → `"nonfederated"`.
  Falls back to `"global"` when the prefix is not a known scope.
  """
  def slug_scope(slug) when is_binary(slug) do
    known_scopes =
      Config.get(:scopes, %{}, :bonfire_boundaries)
      |> Map.keys()
      |> Enum.map(&to_string/1)

    case String.split(slug, ":", parts: 2) do
      [scope | _] -> if scope in known_scopes, do: scope, else: "global"
    end
  end

  def slug_scope(_), do: nil
end
