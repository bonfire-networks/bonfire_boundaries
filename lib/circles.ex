defmodule Bonfire.Boundaries.Circles do
  @moduledoc """
  Functions to create, query, and manage circles, which are used to group users (for the purpose of control access to various resources).

  Circles are a way of categorizing users. Each user can have their own set of circles to categorize other users. Circles allow a user to group work colleagues differently from friends for example, and to allow different interactions for users in each circle or limit content visibility on a per-item basis.

  > Circles are a tool that can be used to establish relationships. They are representations of multifaceted relationships that you have with people in your life. Circles can help you understand the different levels of intimacy and trust that you have with different people, as well the different contexts or topics which are relevant to particular relationships, and can help build stronger, healthier relationships.

  > In Bonfire, you can define circles based on your unique style of relationships and interests. For example, you might create a circle for your colleagues, which can help you keep track of work-related content and collaborate with them more efficiently. You could also have a locals circle, with which you may share and discover local events, news, and recommendations. You might also create a comrades circle, to stay connected with fellow activists and organise around shared goals. Finally, you could create a happy hour circle, to coordinate social gatherings with local friends or colleagues, and the crew for your inner circle. With circles, you have the flexibility to manage your relationships and social activities in a way that makes sense for you.

  The corresponding Ecto schema are `Bonfire.Data.AccessControl.Circle` and `Bonfire.Data.AccessControl.Encircle` which is defined in a [seperate repo](https://github.com/bonfire-networks/bonfire_data_access_control).

  """

  use Bonfire.Common.Utils
  import Bonfire.Boundaries.Integration
  import Bonfire.Boundaries.Queries
  import Ecto.Query
  import EctoSparkles

  alias Bonfire.Data.Identity.User
  alias Bonfire.Boundaries.Circles
  alias Bonfire.Data.AccessControl.Stereotyped
  alias Bonfire.Data.Identity.ExtraInfo
  alias Bonfire.Data.Identity.Named
  alias Bonfire.Data.AccessControl.Circle
  alias Bonfire.Data.AccessControl.Encircle

  alias Bonfire.Data.Identity.Caretaker
  alias Ecto.Changeset, as: EctoChangeset
  alias Needle.Changesets
  # alias Needle.Pointer

  # don't show "others who silenced me" in circles
  @reverse_stereotypes ["0KF1NEY0VD0N0TWANTT0HEARME"]
  @default_q_opts [exclude_circles: @reverse_stereotypes]
  @block_stereotypes ["7N010NGERWANTT011STENT0Y0V", "7N010NGERC0NSENTT0Y0VN0WTY"]
  # @exclude_stereotypes ["7N010NGERWANTT011STENT0Y0V", "7N010NGERC0NSENTT0Y0VN0WTY", "4THEPE0P1ES1CH00SET0F0110W", "7DAPE0P1E1PERM1TT0F0110WME"]
  @follow_stereotypes [
    "7DAPE0P1E1PERM1TT0F0110WME",
    "4THEPE0P1ES1CH00SET0F0110W"
  ]

  @circle_settings_types %{
    name: :string,
    description: :string
  }

  @doc """
  Returns a list of special built-in circles (e.g., guest, local, activity_pub).
  """
  def circles, do: Config.get([:bonfire_boundaries, :circles], [])

  @doc """
  Returns the localised name of a circle, preferring its own name and falling back to the name of the built-in stereotype it is based on ("Anyone on the internet", "Local users", ...).

  Use this rather than localising a stereotype name at the call site. Those names are declared here (in `Bonfire.Boundaries.RuntimeConfig`), so they are extracted into the `bonfire_boundaries` gettext domain — and a gettext lookup only ever searches one domain, so localising from a `bonfire_ui_boundaries` component asks the wrong one and silently yields untranslated English. Only the stereotype name goes through gettext: a user's own circle name is their text, not a translatable string.
  """
  def circle_name(circle) do
    e(circle, :named, :name, nil) || e(circle, :name, nil) ||
      stereotype_name(circle)
  end

  @doc """
  Returns the localised name of the built-in stereotype a circle is based on, or nil.

  See `circle_name/1` for why localising this at the call site does not work.
  """
  def stereotype_name(circle) do
    case e(circle, :stereotyped, :named, :name, nil) do
      name when is_binary(name) and name != "" -> localise_dynamic(name, __MODULE__)
      _ -> nil
    end
  end

  @doc """
  Returns a list of stereotype circle IDs.
  """
  def stereotype_ids do
    circles()
    |> Keyword.values()
    |> Enum.filter(&e(&1, :stereotype, nil))
    |> Enum.map(& &1.id)
  end

  @doc """
  Returns a list of stereotype IDs for a specific category.

  ## Examples

      iex> Bonfire.Boundaries.Circles.stereotypes(:follow)

      iex> Bonfire.Boundaries.Circles.stereotypes(:block)
  """
  def stereotypes(:follow), do: @follow_stereotypes
  def stereotypes(:block), do: @block_stereotypes ++ @reverse_stereotypes

  @doc """
  Returns a list of built-in circle IDs.
  """
  def built_in_ids do
    circles()
    |> Keyword.values()
    |> Enums.ids()
  end

  @doc """
  Lists all built-in circles. Returns Circle structs.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_built_ins()
      [%Circle{id: "guest_circle_id", name: "Guest"}, %Circle{id: "local_circle_id", name: "Local"}]
  """
  def list_built_ins() do
    Enum.map(circles(), fn {_slug, %{id: id}} ->
      id
    end)
    |> list_by_ids()
  end

  @doc """
  Checks if a circle is a built-in circle.
  """
  def is_built_in?(circle, built_in_ids \\ built_in_ids()) do
    # debug(acl)
    uid(circle) in built_in_ids
  end

  @doc "What a built-in circle's config says about changing its members with a plain add or remove: `{verb, :instance}` (that verb on the instance), `{verb, :circle}` (that verb on the circle, through its own ACLs), or `false` for nobody, which is also the answer for a built-in that doesn't say and for any other circle."
  def encircle_requires(circle) do
    id = uid(circle)

    Enum.find_value(circles(), false, fn
      {_name, %{id: ^id} = built_in} -> Map.get(built_in, :encircle_requires) || false
      _ -> nil
    end)
  end

  @doc "Whether `user` may change the members of the built-in `circles` with a plain add or remove, as each one's `encircle_requires/1` says. Answers for all of them at once: one that doesn't allow it refuses the lot. A change of members is an admin action, so an acting user whose admin flag isn't loaded is an error in tests rather than a silent refusal (see `Bonfire.Boundaries.can?/4`'s `ensure_admin_check`)."
  def may_encircle_built_ins?(circles, user)
  def may_encircle_built_ins?(_circles, nil), do: false

  def may_encircle_built_ins?(circles, user) do
    rules = circles |> List.wrap() |> Enum.map(&{uid(&1), encircle_requires(&1)})

    # loaded together, for the circles whose rule is a verb on the circle itself
    on_circle = for {id, {_verb, :circle}} <- rules, do: id

    boundaries =
      if on_circle != [],
        do: Bonfire.Boundaries.boundaries_on_objects(on_circle, user),
        else: %{}

    rules != [] and
      Enum.all?(rules, fn
        {_id, {verb, :instance}} ->
          Bonfire.Boundaries.can?(user, verb, :instance, ensure_admin_check: true) == true

        {id, {verb, :circle}} ->
          boundary = boundaries[id]
          not is_nil(boundary) and Bonfire.Boundaries.can?(user, verb, boundary) == true

        _ ->
          false
      end)
  end

  @doc """
  Checks if a circle is a stereotype circle.

  ## Examples

      iex> Bonfire.Boundaries.Circles.is_stereotype?("7DAPE0P1E1PERM1TT0F0110WME")
      true

      iex> Bonfire.Boundaries.Circles.is_stereotype?("custom_circle_id")
      false
  """
  def is_stereotype?(circle, stereotype_ids \\ stereotype_ids()) do
    uid(circle) in stereotype_ids
  end

  @doc "The id of a circle given by name, where a stereotype (eg. `:followers`) means `owner`'s own circle of that kind, since nobody is a member of the stereotype itself. `nil` when the owner has none."
  def resolve_id(circle, owner) do
    circle_id = get_id!(circle)

    if is_stereotype?(circle_id),
      do: List.first(get_stereotype_circle_ids(owner, [%{id: circle_id}])),
      else: circle_id
  end

  @doc """
  Retrieves a circle by its slug or ID.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_built_in(:guest)
      %{id: "guest_circle_id", name: "Guest"}

      iex> Bonfire.Boundaries.Circles.get_built_in("circle_id")
      %{id: "circle_id", name: "Custom Circle"}
  """
  def get_built_in(id_or_slug, all_circles \\ circles())
  def get_built_in(slug, all_circles) when is_atom(slug), do: (all_circles || circles())[slug]

  def get_built_in(id, all_circles) when is_binary(id),
    do: get_tuple(id, all_circles) |> Enums.maybe_elem(1)

  def get_built_in!(slug) when is_atom(slug) do
    get_built_in(slug) ||
      raise RuntimeError, message: "Missing built-in circle: #{inspect(slug)}"
  end

  @doc "The circle ids, of those given, that `user` may read (as `get/2` opens a circle, with `:read`); a guest (`nil`) reads only circles shared with guests, and anything that is not an id is dropped. For filters that narrow a feed to a circle's members: anyone else's list or block circle would show who is in it."
  def readable_ids(ids, user) do
    case ids |> List.wrap() |> Enum.filter(&Types.is_uid?/1) |> Enum.uniq() do
      [] ->
        []

      ids ->
        # one query for all of them, with the same rule as `get/2`
        opts = [current_user: user, verbs: [:read]] ++ @default_q_opts

        readable =
          query(opts)
          |> where([circle], circle.id in ^ids)
          |> where_readable(opts)
          |> exclude(:preload)
          |> select([circle], circle.id)
          |> repo().all()

        Enum.filter(ids, &(&1 in readable))
    end
  end

  @doc "Gets a circle by ID, after checking boundaries to see if this is a list shared with me"
  def get(id, opts) do
    if Types.uid(id) do
      # one circle is OPENED, so `[:read]` unless the caller asks otherwise
      opts = (opts ++ @default_q_opts) |> Keyword.put_new(:verbs, [:read])

      with {:ok, circle} <-
             query(opts)
             |> query_by_id(id, opts)
             |> where_readable(opts)
             |> repo().single() do
        {:ok, circle}
      end
    else
      # not an ID (such as a path word in place of one), so there is no circle to look up
      {:error, :not_found}
    end
  end

  # who may open a circle: anyone its boundary lets `opts[:verbs]`, its caretaker, or an id the caller adds
  defp where_readable(query, opts) do
    caretaker = current_user(opts)

    where(
      query,
      [circle, caretaker: caretaker],
      exists(boundarise(circle.id, opts)) or
        caretaker.caretaker_id in ^uids(caretaker) or
        circle.id in ^e(opts, :extra_ids_to_include, [])
    )
  end

  @doc """
  Retrieves the ID of a circle by its slug.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_id(:guest)
      "guest_circle_id"

      iex> Bonfire.Boundaries.Circles.get_id(:nonexistent)
      nil
  """
  def get_id(slug), do: ed(circles(), slug, :id, nil)

  def get_id!(slug) when is_atom(slug), do: get_built_in!(slug).id

  @doc """
  The built-in circle a viewer counts as, for content loaded once and shared by everyone in that circle (eg. a widget's cache), and the opts to load it as that circle: `{:guest, []}` with no viewer, `{:local, [current_user_id: <the local users circle's id>]}` for a signed-in one. Key the cache on the circle, and check what each viewer may see when rendering (eg. `Bonfire.UI.Boundaries.IfCan`), since a viewer may have blocked someone in it.

  ## Examples

      iex> Bonfire.Boundaries.Circles.query_as_circle(nil)
      {:guest, []}
  """
  def query_as_circle(current_user) do
    if current_user_id(current_user),
      do: {:local, [current_user_id: get_id!(:local)]},
      else: {:guest, []}
  end

  @doc """
  Retrieves a tuple containing the name and ID of a circle by its slug or ID.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_tuple(:guest)
      {"Guest", "guest_circle_id"}

      iex> Bonfire.Boundaries.Circles.get_tuple("circle_id")
      {:my_circle, %{id: "circle_id", name: "My Circle"}}
  """
  def get_tuple(id, all_circles \\ circles())

  def get_tuple(slug, _all_circles) when is_atom(slug) do
    {Config.get!([:bonfire_boundaries, :circles, slug, :name]),
     Config.get!([:bonfire_boundaries, :circles, slug, :id])}
  end

  def get_tuple(id, all_circles) when is_binary(id) do
    Enum.find(all_circles || circles(), fn {_slug, c} ->
      c[:id] == id
    end)
  end

  @doc """
  Retrieves a circle slug by its ID or name.

    ## Examples

      iex> get_slug("guest_circle_id")
      :guest
  """
  def get_slug(id_or_name, all_circles \\ circles()) do
    case get_tuple(id_or_name, all_circles) do
      {slug, _verb} -> slug
      _ -> nil
    end
  end

  def get_slugs(circles, all_circles \\ circles()) do
    circles
    |> Enum.map(fn
      %{stereotyped: %{stereotype_id: stereotype_id}} ->
        Circles.get_slug(stereotype_id, all_circles)

      %{id: id} ->
        Circles.get_slug(id, all_circles)
    end)
  end

  @doc """
  Retrieves a circle for a caretaker by ID.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_for_caretaker("circle_id", user)
      {:ok, %Circle{id: "circle_id", name: "My Circle"}}
  """
  def get_for_caretaker(id, caretaker, opts \\ []) do
    opts = opts ++ @default_q_opts

    with {:ok, circle} <-
           repo().single(query_my_by_id(id, caretaker, opts)) do
      {:ok, circle}
    else
      # a circle the admin circle takes care of: for whoever may assign on the instance, or, for a built-in, whoever its `encircle_requires` lets change its members (eg. moderators on Suggested Profiles)
      {:error, :not_found} ->
        if Bonfire.Boundaries.can?(current_account_or_id(opts) || caretaker, :assign, :instance,
             ensure_admin_check: true
           ) ||
             opts[:scope] == :instance_wide ||
             (is_built_in?(id) and may_encircle_built_ins?(id, caretaker)),
           do:
             repo().single(
               query_my_by_id(
                 id,
                 Bonfire.Boundaries.Scaffold.Instance.admin_circle(),
                 opts
               )
             ),
           else: {:error, :not_found}
    end
  end

  @doc "Gets a circle that the current user owns or is permitted to configure. Refuses built-in and stereotype circles (e.g. follower/followed bookkeeping), which must not be edited or deleted from management UIs."
  def get_for_manager(id, user, opts \\ []) do
    opts = Keyword.put_new(opts, :current_user, user)

    case get_for_caretaker(id, user, opts) do
      {:ok, circle} ->
        check_editable(circle)

      {:error, :not_found} ->
        with {:ok, circle} <- get(id, opts),
             object_boundary <- Bonfire.Boundaries.boundary_on_object(id, user),
             true <- Bonfire.Boundaries.can?(user, :configure, object_boundary) do
          check_editable(circle)
        else
          permission when permission in [false, nil] -> {:error, :not_permitted}
          other -> other
        end

      other ->
        other
    end
  end

  defp check_editable(circle) do
    circle = repo().maybe_preload(circle, :stereotyped)

    if is_built_in?(circle) or e(circle, :stereotyped, :stereotype_id, nil) do
      {:error, :not_permitted}
    else
      {:ok, circle}
    end
  end

  def get_for_instance(id, opts \\ []) do
    get_for_caretaker(id, Bonfire.Boundaries.Scaffold.Instance.admin_circle(), opts)
  end

  @doc """
  Retrieves a circle by name for a caretaker.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_by_name("My Circle", user)
      {:ok, %Circle{id: "circle_id", name: "My Circle"}}
  """
  def get_by_name(name, caretaker) do
    repo().single(
      query_basic_my(caretaker || Bonfire.Boundaries.Scaffold.Instance.admin_circle(), name: name)
    )
  end

  @doc "Batch version of `get_by_name/2`: load circles for a list of names owned by the caretaker (reuses the same `query_basic_my`)."
  def list_by_names(names, caretaker) when is_list(names) do
    case names |> Enum.filter(&is_binary/1) |> Enum.uniq() do
      [] ->
        []

      names ->
        repo().many(
          query_basic_my(caretaker || Bonfire.Boundaries.Scaffold.Instance.admin_circle(),
            name: names
          )
        )
    end
  end

  @doc """
  Lists default circles for a user.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_my_defaults()
      [{"Guest", "guest_circle_id"}, {"Local", "local_circle_id"}, {"ActivityPub", "activity_pub_circle_id"}]
  """
  def list_my_defaults(_user \\ nil) do
    # TODO make configurable
    Enum.map([:guest, :local, :activity_pub], &Circles.get_tuple/1)
  end

  # def list, do: repo().many(from(u in Circle, left_join: named in assoc(u, :named), preload: [:named]))

  @doc """
  Lists circles by their IDs.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_by_ids(["circle_id1", "circle_id2"])
      [%Circle{id: "circle_id1", name: "Circle 1"}, %Circle{id: "circle_id2", name: "Circle 2"}]
  """
  def list_by_ids(ids),
    do:
      repo().many(
        from(c in Circle,
          left_join: named in assoc(c, :named),
          where: c.id in ^Types.uids(ids),
          preload: [:named]
        )
        # |> query_with_counts() 
      )

  @doc """
  Converts a list of circles to circle IDs.

  ## Examples

      iex> Bonfire.Boundaries.Circles.circle_ids([:guest, :local])
      ["guest_circle_id", "local_circle_id"]

      iex> Bonfire.Boundaries.Circles.circle_ids(%{id: "user_id"})
      "user_id"
  """
  def circle_ids(subjects) when is_list(subjects),
    do: subjects |> Enum.flat_map(&circle_ids/1) |> Enum.uniq()

  def circle_ids(circle_name)
      when is_atom(circle_name) and not is_nil(circle_name),
      do: [get_id(circle_name)]

  def circle_ids(%{id: subject_id}), do: [subject_id]
  def circle_ids(subject_id) when is_binary(subject_id), do: [uid(subject_id)]
  def circle_ids(_), do: []

  @doc """
  Converts a list of circles to circle IDs, including adding default circles (such as local or activity_pub when relevant)

  ## Examples

      iex> Bonfire.Boundaries.Circles.to_circle_ids([:guest, :custom])
      ["guest_circle_id", "custom_circle_id", "local_circle_id", "activity_pub_circle_id"]
  """
  def to_circle_ids(subjects) do
    public = get_id(:guest)
    selected_circles = circle_ids(subjects)
    # public/guests defaults to also being visible to local users and federating
    if public in selected_circles or :guest in selected_circles do
      selected_circles ++
        [
          get_id!(:local),
          get_id!(:activity_pub)
        ]
    else
      selected_circles
    end
    |> Enum.uniq()
  end

  # def create(%{}=attrs) do
  #   repo().insert(changeset(:create, attrs))
  # end

  @doc """
  Creates a new circle for the provided user.

  ## Examples

      iex> Bonfire.Boundaries.Circles.create(caretaker, %{named: %{name: "My Circle"}})
      {:ok, %Circle{id: "new_circle_id", name: "My Circle"}}
  """
  def create(caretaker, %{} = attrs) when is_map(caretaker) or is_binary(caretaker) do
    with {:ok, circle} <-
           repo().insert(
             changeset(
               :create,
               attrs
               |> input_to_atoms()
               |> deep_merge(%{
                 caretaker: %{caretaker_id: uid!(caretaker)}
                 # encircles: [%{subject_id: user.id}] # add myself to circle?
               })
             )
           ) do
      # Bonfire.Boundaries.Boundaries.maybe_make_visible_for(user, circle) # make visible to myself - FIXME
      {:ok, circle}
    end
  end

  def create(:instance, %{} = attrs) do
    create(
      Bonfire.Boundaries.Scaffold.Instance.admin_circle(),
      attrs
    )
  end

  def create(caretaker, name) when is_binary(name) do
    create(caretaker, %{named: %{name: name}})
  end

  def changeset(circle \\ %Circle{}, attrs)

  def changeset(:create, attrs),
    do:
      changeset(attrs)
      |> Changesets.cast_assoc(:caretaker, with: &Caretaker.changeset/2)

  def changeset(%Circle{} = circle, attrs) do
    Circle.changeset(circle, attrs)
    |> Changesets.cast(attrs, [])
    |> Changesets.cast_assoc(:named, with: &Named.changeset/2)
    |> Changesets.cast_assoc(:stereotyped, with: &Stereotyped.changeset/2)
    |> Changesets.cast_assoc(:extra_info, with: &ExtraInfo.changeset/2)
    |> Changesets.cast_assoc(:encircles, with: &Encircle.changeset/2)
  end

  def changeset(:update, circle, params) do
    # Ecto doesn't like mixed keys so we convert them all to strings
    params = for {k, v} <- params, do: {to_string(k), v}, into: %{}
    # debug(params)

    changeset(circle, params)
  end

  @doc """
  Checks if a subject is encircled by a circle or list of circles.

  ## Examples

      iex> Bonfire.Boundaries.Circles.is_encircled_by?(user, circle)
      true

      iex> Bonfire.Boundaries.Circles.is_encircled_by?(user, [circle1, circle2])
      false
  """
  def is_encircled_by?(subject, circle)
      when is_nil(subject) or is_nil(circle) or subject == [] or circle == [],
      do: nil

  def is_encircled_by?(subject, circle) when is_atom(circle) and not is_nil(circle),
    do: is_encircled_by?(subject, get_id!(circle))

  def is_encircled_by?(subject, %{__struct__: schema, display_hostname: display_hostname})
      when schema == Bonfire.Data.ActivityPub.Peer do
    with {:ok, circle} <-
           get_by_name(
             display_hostname,
             Bonfire.Boundaries.Scaffold.Instance.activity_pub_circle()
           )
           |> debug("circle for peer") do
      is_encircled_by?(subject, circle)
    else
      _ ->
        nil
    end
  end

  def is_encircled_by?(subject, circles)
      when is_list(circles) or is_binary(circles) or is_map(circles),
      do: repo().exists?(is_encircled_by_q(subject, circles))

  # @doc "query for `is_encircled_by`"
  defp is_encircled_by_q(subject, circles) do
    encircled_by_q(subject)
    |> where(
      [encircle: encircle],
      encircle.circle_id in ^uids(circles)
    )
  end

  @doc """
  Batch version of `is_encircled_by?/2`: given many `subjects` and many `circles`, returns a `MapSet`
  of the subject IDs that are encircled by **any** of the circles, in a single query. Use to
  pre-resolve membership for a whole set (e.g. allowlist checks) and avoid per-subject n+1.
  """
  def encircled_subset(subjects, circles) when is_list(subjects) do
    with subject_ids when subject_ids != [] <- uids(subjects),
         circle_ids when circle_ids != [] <- uids(circles) do
      is_encircled_by_q(subject_ids, circle_ids)
      |> select([encircle: encircle], encircle.subject_id)
      |> distinct(true)
      |> repo().all()
      |> MapSet.new()
    else
      _ -> MapSet.new()
    end
  end

  @doc """
  A query of the names of the circles owned by `caretaker` that any of the circles `holder_circles` (ids or circles) holds as a member. Meant to be used as a subquery, eg. `where: name in subquery(query)` or `not in`, to compare names in the database instead of sending them as parameters. Circles with no name are left out.
  """
  def names_encircled_by_query(caretaker, holder_circles) do
    from(encircle in Encircle,
      join: named in Named,
      on: named.id == encircle.subject_id,
      join: caretaker_mixin in Caretaker,
      on: caretaker_mixin.id == encircle.subject_id,
      where:
        encircle.circle_id in ^uids(holder_circles) and
          caretaker_mixin.caretaker_id == ^uid!(caretaker) and not is_nil(named.name),
      select: named.name
    )
  end

  defp encircled_by_q(subject) do
    from(encircle in Encircle, as: :encircle)
    |> where(
      [encircle: encircle],
      encircle.subject_id in ^uids(subject)
    )
  end

  # def preload_encircled_by(subject, circles, opts \\ []) do
  #   circles
  #   |> repo().preload([encircles: encircled_by_q(subject)], opts)
  # end

  @doc """
  Batch-checks which of the given objects (e.g. groups) the subject is a member of,
  via a named stereotype circle owned by each object.

  Returns a map of `%{object_id => true}` for each object whose stereotype circle
  contains the subject. Single query.

  ## Examples

      iex> encircled_by_objects_stereoptypes?(user, group_ids, :group_members)
      %{"group1_id" => true, "group3_id" => true}
  """
  def encircled_by_objects_stereoptypes?(subject, object_ids, stereotype)
      when is_list(object_ids) do
    if is_nil(Types.uid(subject)) or Enum.empty?(object_ids) do
      %{}
    else
      query_object_ids_for_member(subject, stereotype)
      |> where([caretaker: c], c.caretaker_id in ^Types.uids(object_ids))
      |> repo().all()
      |> Map.new(&{&1, true})
    end
  end

  @doc "Returns a subquery of owner IDs whose named stereotype circle contains the subject; callers must check access to the owners."
  def query_object_ids_for_member(subject, stereotype) do
    subject_id = Types.uid(subject)
    stereotype_id = get_id!(stereotype)

    from(e in Encircle,
      join: s in Bonfire.Data.AccessControl.Stereotyped,
      on: s.id == e.circle_id,
      join: c in Caretaker,
      as: :caretaker,
      on: c.id == e.circle_id,
      where: e.subject_id == ^subject_id and s.stereotype_id == ^stereotype_id,
      select: c.caretaker_id
    )
  end

  @doc """
  Counts the members of the same named stereotype circle across several owner objects.

  Returns `%{object_id => count}`, including zero for empty circles and omitting owners without a matching circle.
  """
  def count_members_of_objects(object_ids, stereotype) when is_list(object_ids) do
    owner_ids = Types.uids(object_ids)

    if Enum.empty?(owner_ids) do
      %{}
    else
      stereotype_id = get_id!(stereotype)

      repo().all(
        from(s in Bonfire.Data.AccessControl.Stereotyped,
          join: c in Bonfire.Data.Identity.Caretaker,
          on: c.id == s.id,
          left_join: e in Bonfire.Data.AccessControl.Encircle,
          on: e.circle_id == s.id,
          where: c.caretaker_id in ^owner_ids and s.stereotype_id == ^stereotype_id,
          group_by: c.caretaker_id,
          select: {c.caretaker_id, count(e.subject_id, :distinct)}
        )
      )
      |> Map.new()
    end
  end

  @doc """
  Determines if a user is in specific circles.
  Returns the original circles list with a boolean field added to each circle.
  """
  def list_subject_in_circles(subject_id, circles, opts \\ []) when is_list(circles) do
    subject_ids = Types.uids(subject_id)

    if Enum.empty?(subject_ids) or Enum.empty?(circles) do
      circles
    else
      field = opts[:boolean_field] || :encircle_subjects
      reload_circle_id = opts[:reload_circle_id]
      # Can be :increment, :decrement, or nil
      inc_reload_count = opts[:inc_reload_count]

      # Single split_with that determines which circles need checking
      {circles_to_check, other_circles} =
        Enum.split_with(circles, fn %{id: id} = circle ->
          # Check if this is the circle to reload OR if it doesn't have the field set yet
          id == reload_circle_id || not is_boolean(ed(circle, field, nil))
        end)

      if Enum.empty?(circles_to_check) do
        # No circles need membership status checked
        circles
      else
        # Get all membership pairs in a single query
        memberships =
          from(e in Encircle,
            where: e.subject_id in ^subject_ids and e.circle_id in ^Types.uids(circles_to_check),
            select: e.circle_id
          )
          |> repo().all()
          |> MapSet.new()

        # Annotate circles with membership status
        updated_circles =
          Enum.map(circles_to_check, fn %{id: id} = circle ->
            # Add the membership boolean flag
            circle = Map.put(circle, field, MapSet.member?(memberships, id))

            # Update count only if requested and this is the specific circle being reloaded
            if id == reload_circle_id && inc_reload_count &&
                 Map.has_key?(circle, :encircles_count) do
              # Update the count, ensuring it never goes below zero
              Map.put(
                circle,
                :encircles_count,
                max(0, (circle.encircles_count || 0) + inc_reload_count)
              )
            else
              circle
            end
          end)

        # Combine updated circles with other circles that weren't checked
        updated_circles ++ other_circles
      end
    end
  end

  ## invariants:
  ## * Created circles will have the user as a caretaker

  @doc """
  Returns a list of built-in and stereotyped circle structs for the user.

  ## Options

    * `:include_circles` - restrict which built-in circles to include (list of atoms, defaults to all)

  ## Examples

      iex> list_user_built_ins(user)
      [%Circle{id: "0AND0MSTRANGERS0FF1NTERNET", name: l("Guests")}, ...]

      iex> list_user_built_ins(user, include_circles: [:followers, :public])
      [%Circle{id: "0AND0MSTRANGERS0FF1NTERNET", name: l("Guests")}, %Circle{id: "XYZ", name: l("Followers")}, ...]

  """
  def list_user_built_ins(user, opts \\ []) do
    all_circles = circles()

    # 1. Built-in circles, optionally filtered by opts[:include_circles]
    built_in_circles =
      case opts[:include_circles] do
        nil ->
          # TODO: optionally also include user's public circles?
          list_built_ins()

        slugs when is_list(slugs) ->
          slugs
          |> Enum.map(&get_built_in(&1, all_circles))
          |> Enum.filter(& &1)
      end

    stereotype_ids = stereotype_ids()

    {stereotyped, built_in_circles} =
      Enum.split_with(built_in_circles, &is_stereotype?(&1, stereotype_ids))

    # 2. Stereotype circles for the user 
    stereotype_structs = get_stereotype_circles(user, stereotyped)

    # 3. Combine and return
    built_in_circles ++ stereotype_structs
  end

  @doc """
  Retrieves stereotype circles for a subject.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_stereotype_circles(user, [:follow, :block])
      [%Circle{id: "follow_circle_id", name: "Follow"}, %Circle{id: "block_circle_id", name: "Block"}]
  """

  # def get_stereotype_circles(%{__struct__: schema, display_hostname: display_hostname}, stereotypes) when schema == Bonfire.Data.ActivityPub.Peer do
  #   raise "Instance stereotypes not implemented"
  # end

  def get_stereotype_circles(subject, stereotypes)
      when is_list(stereotypes) and stereotypes != [] do
    stereotype_ids = stereotype_ids(stereotypes)

    if is_list(subject) do
      Enum.flat_map(subject, &do_get_stereotype_circles(&1, stereotype_ids))
    else
      do_get_stereotype_circles(subject, stereotype_ids)
    end
  end

  def get_stereotype_circles(subject, stereotype)
      when not is_nil(stereotype) and stereotype != [],
      do: get_stereotype_circles(subject, [stereotype])

  @doc """
  Which of `caretaker_ids` have a circle of this stereotype (eg. `:group_members`), in one query, without creating any (unlike `get_or_create_stereotype_circle/2`).

  ## Examples

      iex> Bonfire.Boundaries.Circles.caretakers_with_stereotype([group_id, topic_id], :group_members)
      [group_id]
  """
  def caretakers_with_stereotype([], _stereotypes), do: []

  def caretakers_with_stereotype(caretaker_ids, stereotypes) do
    query_my(caretaker_ids, skip_boundary_check: true)
    |> where(
      [stereotyped: stereotyped],
      stereotyped.stereotype_id in ^stereotype_ids(List.wrap(stereotypes))
    )
    # only the ids, so none of `query/1`'s preloads
    |> exclude(:preload)
    |> select([caretaker: caretaker], caretaker.caretaker_id)
    |> repo().all()
  end

  @doc """
  The circles of these stereotypes (eg. `:group_members`) that each of `caretaker_ids` has, as `{caretaker_id, stereotype_id, circle_id}`, in one query, without creating any (as `caretakers_with_stereotype/2`). For `list_member_previews/2`, which is keyed by circle.
  """
  def stereotype_circle_ids_by_caretaker(caretaker_ids, stereotypes) do
    query_my(caretaker_ids, skip_boundary_check: true)
    |> where(
      [stereotyped: stereotyped],
      stereotyped.stereotype_id in ^stereotype_ids(List.wrap(stereotypes))
    )
    # only the ids, so none of `query/1`'s preloads
    |> exclude(:preload)
    |> select(
      [circle: circle, caretaker: caretaker, stereotyped: stereotyped],
      {caretaker.caretaker_id, stereotyped.stereotype_id, circle.id}
    )
    |> repo().all()
  end

  defp do_get_stereotype_circles(subject, stereotype_ids)
       when is_list(stereotype_ids) and stereotype_ids != [] do
    # skip boundaries since we should only use this query internally
    query_my(subject, skip_boundary_check: true)
    |> where(
      [circle: circle, stereotyped: stereotyped],
      stereotyped.stereotype_id in ^stereotype_ids
    )
    |> repo().all()
  end

  defp do_get_stereotype_circles(_subject, _stereotype_ids) do
    []
  end

  def stereotype_ids(stereotypes),
    do:
      Enum.map(stereotypes, fn
        %{id: id} when is_binary(id) -> id
        stereo -> Bonfire.Boundaries.Circles.get_id!(stereo)
      end)
      |> Enums.ids()

  @doc """
  Fast lookup of user's stereotype circle IDs (for block checking).

  Unlike `get_stereotype_circles/2`, this function returns only circle IDs without loading full circle structs or associations. Use this when you only need IDs for membership checks.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_stereotype_circle_ids(user, [:ghost_them, :silence_them])
      ["circle_id_1", "circle_id_2"]
  """
  def get_stereotype_circle_ids(subjects, stereotypes)
      when is_list(stereotypes) and stereotypes != [] do
    stereotype_ids = stereotype_ids(stereotypes)

    caretaker_ids = Enums.ids(subjects)

    if is_list(caretaker_ids) and caretaker_ids != [] and is_list(stereotype_ids) and
         stereotype_ids != [] do
      from(c in Circle,
        join: ct in assoc(c, :caretaker),
        join: st in assoc(c, :stereotyped),
        where: ct.caretaker_id in ^caretaker_ids,
        where: st.stereotype_id in ^stereotype_ids,
        select: c.id
      )
      |> repo().all()
    else
      []
    end
  end

  def get_stereotype_circle_ids(subject, stereotype)
      when not is_nil(stereotype) and stereotype != [],
      do: get_stereotype_circle_ids(subject, [stereotype])

  def get_stereotype_circle_ids(_subject, _stereotypes), do: []

  @doc """
  Returns full Circle structs for the given user's stereotype circles, with nil/Circle guard handling.
  When given a `%Circle{}` directly (e.g. already-resolved instance circle), returns it as-is.
  """
  def stereotype_circles_for(%Circle{} = circle, _stereotypes) do
    warn(circle, "Received a Circle instead of a user — returning as-is")
    [circle]
  end

  def stereotype_circles_for(nil, _stereotypes) do
    warn("no user provided")
    []
  end

  def stereotype_circles_for(user, stereotypes), do: get_stereotype_circles(user, stereotypes)

  @doc """
  Returns IDs of stereotype circles for a user, with nil-safe handling.
  """
  def stereotype_circle_ids_for(nil, _stereotypes), do: []

  def stereotype_circle_ids_for(user, stereotypes),
    do: get_stereotype_circle_ids(user, stereotypes)

  @doc """
  Returns IDs of built-in circles matching the given stereotype slugs (e.g. `[:allow_them, :ghost_them]`).
  Used to look up instance-wide singleton circles by stereotype.
  """
  def ids_for_stereotypes(stereotypes) when is_list(stereotypes) do
    Enum.map(stereotypes, &get_id/1) |> Enum.reject(&is_nil/1)
  end

  def ids_for_stereotypes(stereotype), do: ids_for_stereotypes([stereotype])

  # TODO: not safe against two callers at once, as nothing keeps the pair of caretaker and stereotype unique (they are in two mixin tables, so one unique index cannot cover them): both read none and both create, and every later call returns the error below. `Instances.create/2` avoids it for a new Peer by letting only the job that made the Peer make its circles; `DuplicateStereotypeCirclesDataMigration` merges the ones already made
  def get_or_create_stereotype_circle(caretaker, stereotype) do
    case get_stereotype_circles(caretaker, [stereotype]) do
      [] ->
        create_stereotype_circle(caretaker, stereotype)

      [existing] ->
        {:ok, existing}

      other ->
        error(other, "Unexpected number of stereotypes")
    end
  end

  def create_stereotype_circle(caretaker, stereotype) do
    create(caretaker, %{
      stereotyped: %{stereotype_id: Bonfire.Boundaries.Circles.get_id!(stereotype)}
    })
  end

  @doc """
  Lists visible circles for a user.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_visible(user)
      [%Circle{id: "circle_id1", name: "Circle 1"}, %Circle{id: "circle_id2", name: "Circle 2"}]
  """
  def list_visible(user, opts \\ []),
    do: repo().many(query_visible(user, opts ++ @default_q_opts))

  @doc """
  Lists circles owned by a user.

  Includes circles we are the registered caretakers of that we are
  permitted to see. If any circles are created without permitting the
  user to see them, they will not be shown.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_my(user)
      [%Circle{id: "circle_id1", name: "My Circle 1"}, %Circle{id: "circle_id2", name: "My Circle 2"}]
  """
  def list_my(user, opts \\ []) do
    all_circles = circles()

    repo().many(query_my(user, opts ++ @default_q_opts))
    |> Enum.map(fn
      %{stereotyped: %{stereotype_id: stereotype_id} = stereotyped} = circle
      when not is_nil(stereotype_id) ->
        config =
          get_built_in(stereotype_id, all_circles)
          |> debug("config for stereotype #{stereotype_id}")

        # Merge name and icon from config 
        if is_map(config) or Keyword.keyword?(config) do
          circle
          |> Map.put(
            :stereotyped,
            stereotyped
            |> update_meta_from_config(config[:icon], config[:name])
          )
        else
          circle
        end

      %{id: id} = circle ->
        config =
          get_built_in(id, all_circles)
          |> debug("config for #{id}")

        # Merge name and icon from config 
        if is_map(config) or Keyword.keyword?(config) do
          circle
          |> update_meta_from_config(config[:icon], config[:name])
        else
          circle
        end

      circle ->
        circle
    end)
    |> debug("updated_circles_list")
  end

  defp update_meta_from_config(object, icon, name) do
    named = %{name: name}
    extra_info = %{icon: icon}

    object
    |> Map.update(:named, named, fn val -> if(name, do: named, else: val) end)
    |> Map.update(:extra_info, extra_info, fn
      %{} = val -> if(icon, do: Map.merge(val, extra_info), else: val)
      val -> if(icon, do: extra_info, else: val)
    end)
  end

  @doc """
  Fast query for sidebar - uses indexed lookup on caretaker_id first.
  Only preloads :named and :stereotyped (what sidebar actually uses).

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_my_for_sidebar(user, exclude_stereotypes: true)
      [%Circle{id: "circle_id1", named: %{name: "My Circle"}}]
  """
  def list_my_for_sidebar(user, opts \\ []) do
    user_id = uid!(user)

    exclude_circles =
      e(opts, :exclude_circles, []) ++
        if opts[:exclude_built_ins],
          do: built_in_ids(),
          else:
            if(opts[:exclude_stereotypes],
              do: stereotype_ids(),
              else: []
            )

    # Step 1: Get circle IDs for this user (fast - uses caretaker_id index)
    circle_ids =
      from(c in Caretaker,
        where: c.caretaker_id == ^user_id,
        select: c.id
      )
      |> repo().all()
      |> Enum.reject(&(&1 in exclude_circles))

    # Step 2: Fetch those specific circles with minimal preloads
    from(circle in Circle, as: :circle)
    |> where([circle], circle.id in ^circle_ids)
    |> proload([
      :named,
      stereotyped: {"stereotype_", [:named]}
    ])
    |> where(
      [stereotyped: stereotyped],
      is_nil(stereotyped.id) or stereotyped.stereotype_id not in ^exclude_circles
    )
    |> order_by([circle: circle], desc: circle.id)
    |> repo().all()
    |> merge_stereotype_config()
  end

  defp merge_stereotype_config(circles) do
    all_circles = circles()

    Enum.map(circles, fn
      %{stereotyped: %{stereotype_id: stereotype_id} = stereotyped} = circle
      when not is_nil(stereotype_id) ->
        config = get_built_in(stereotype_id, all_circles)

        if is_map(config) or Keyword.keyword?(config) do
          Map.put(
            circle,
            :stereotyped,
            update_meta_from_config(stereotyped, config[:icon], config[:name])
          )
        else
          circle
        end

      %{id: id} = circle ->
        config = get_built_in(id, all_circles)

        if is_map(config) or Keyword.keyword?(config) do
          update_meta_from_config(circle, config[:icon], config[:name])
        else
          circle
        end

      circle ->
        circle
    end)
  end

  @doc """
  Lists circles owned by a user and global/built-in circles.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_my_with_global(user)
      [%Circle{id: "circle_id1", name: "My Circle"}, %Circle{id: "global_circle_id", name: "Global Circle"}]
  """
  def list_my_with_global(user, opts \\ []) do
    list_my(
      user,
      opts ++
        [
          extra_ids_to_include:
            opts[:global_circles] || Bonfire.Boundaries.Scaffold.Instance.global_circles()
        ]
    )
  end

  @doc """
  Lists circles owned by a user with member counts.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_my_with_counts(user)
      [%Circle{id: "circle_id1", name: "My Circle", encircles_count: 5}]
  """
  def list_my_with_counts(user, opts \\ []) do
    query_my(user, opts ++ @default_q_opts)
    |> query_with_counts()
    |> many(opts[:paginate?], opts)
  end

  @doc """
  Lists a user's editable circles with member counts for management interfaces.

  Results exclude built-in and stereotype circles when requested and are returned newest first.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_my_for_manager(user, exclude_built_ins: true)
      [%Circle{encircles_count: 2}]
  """
  def list_my_for_manager(user, opts \\ []) do
    list_my_with_counts(user, Keyword.put(opts, :paginate?, false))
    |> Enum.sort_by(&uid/1, :desc)
  end

  defp query_with_counts(query) do
    query
    |> join(
      :left,
      [circle],
      encircles in subquery(
        from(ec in Encircle,
          group_by: ec.circle_id,
          select: %{circle_id: ec.circle_id, count: count()}
        )
      ),
      on: encircles.circle_id == circle.id,
      as: :encircles
    )
    |> select_merge([encircles: encircles], %{encircles_count: encircles.count})

    # |> order_by([encircles: encircles], desc_nulls_last: encircles.count) # FIXME: custom order messes with pagination
  end

  @doc """
  Generates a query for circles 

  ## Examples

      iex> Bonfire.Boundaries.Circles.query(exclude_built_ins: true)
  """
  def query(opts \\ []) do
    exclude_circles =
      e(opts, :exclude_circles, []) ++
        if opts[:exclude_built_ins],
          do: built_in_ids(),
          else:
            if(opts[:exclude_stereotypes],
              do: stereotype_ids(),
              else:
                if(opts[:exclude_block_stereotypes],
                  do: stereotypes(:block),
                  else: []
                )
            )
            |> debug("excluding circles")

    from(circle in Circle, as: :circle)
    |> proload([
      :named,
      :extra_info,
      :caretaker,
      # :stereotyped
      stereotyped: {"stereotype_", [:named]}
    ])
    |> where(
      [circle, stereotyped: stereotyped],
      circle.id not in ^exclude_circles and
        (is_nil(stereotyped.id) or
           stereotyped.stereotype_id not in ^exclude_circles)
    )
    |> maybe_by_name(opts[:name])
    |> maybe_search(opts[:search])
  end

  defp maybe_by_name(query, text) when is_binary(text) and text != "" do
    query
    |> where(
      [named: named, stereotype_named: stereotype_named],
      named.name == ^text or
        stereotype_named.name == ^text
    )
  end

  defp maybe_by_name(query, _), do: query

  defp maybe_by_name_basic(query, text) when is_binary(text) and text != "" do
    query
    |> where(
      [named: named],
      named.name == ^text
    )
  end

  defp maybe_by_name_basic(query, names) when is_list(names) and names != [] do
    query
    |> where(
      [named: named],
      named.name in ^names
    )
  end

  defp maybe_by_name_basic(query, _), do: query

  defp maybe_search(query, text) when is_binary(text) and text != "" do
    query
    |> where(
      [named: named, stereotype_named: stereotype_named],
      ilike(named.name, ^"#{text}%") or
        ilike(named.name, ^"% #{text}%") or
        ilike(stereotype_named.name, ^"#{text}%") or
        ilike(stereotype_named.name, ^"% #{text}%")
    )
  end

  defp maybe_search(query, _), do: query

  @doc """
  Generates a query for visible circles for a user.

  ## Examples

      iex> Bonfire.Boundaries.Circles.query_visible(user)
      #Ecto.Query<...>
  """
  def query_visible(user, opts \\ []) do
    opts = to_options(opts)

    query(opts)
    |> boundarise(circle.id, opts ++ [current_user: user])
  end

  defp query_basic(opts) do
    from(circle in Circle, as: :circle)
    |> proload([
      :named,
      :caretaker
    ])
    |> maybe_by_name_basic(opts[:name])
    |> maybe_search(opts[:search])
  end

  defp query_basic_my(user, opts) when not is_nil(user) do
    query_basic(opts)
    |> where(
      [circle, caretaker: caretaker],
      caretaker.caretaker_id == ^uid!(user) or
        circle.id in ^e(opts, :extra_ids_to_include, [])
    )
  end

  @doc """
  Generates a query for circles owned by a user.

  ## Examples

      iex> Bonfire.Boundaries.Circles.query_my(user)
  """
  def query_my(caretaker, opts \\ [])

  def query_my(caretaker, opts)
      when (is_binary(caretaker) or is_map(caretaker) or is_list(caretaker)) and caretaker != [] do
    opts = to_options(opts)

    query(opts)
    |> where_caretaker_or_extra(uids(caretaker), e(opts, :extra_ids_to_include, []))
  end

  def query_my(:instance, opts),
    do: Bonfire.Boundaries.Scaffold.Instance.admin_circle() |> query_my(opts)

  # with no extra ids there is no `or`: one between two tables keeps Postgres from starting at the `caretaker_id` index
  defp where_caretaker_or_extra(query, caretaker_ids, []),
    do: where(query, [caretaker: caretaker], caretaker.caretaker_id in ^caretaker_ids)

  defp where_caretaker_or_extra(query, caretaker_ids, extra_ids) do
    where(
      query,
      [circle, caretaker: caretaker],
      caretaker.caretaker_id in ^caretaker_ids or circle.id in ^extra_ids
    )
  end

  @doc """
  Generates a query for a specific circle owned by a user.

  ## Examples

      iex> Bonfire.Boundaries.Circles.query_my_by_id("circle_id", user)
  """
  def query_my_by_id(id, caretaker, opts \\ []) do
    query_my(caretaker, opts)
    # |> reusable_join(:inner, [circle: circle], caretaker in assoc(circle, :caretaker), as: :caretaker)
    |> query_by_id(
      id,
      opts
    )
  end

  def exists?(id, opts \\ []) do
    query(opts)
    # |> reusable_join(:inner, [circle: circle], caretaker in assoc(circle, :caretaker), as: :caretaker)
    |> query_by_id(
      id,
      opts
    )
    |> repo().exists?()
  end

  defp query_by_id(query, id, _opts) do
    query
    |> where(
      [circle: circle],
      circle.id == ^uid!(id)
    )
  end

  @doc """
  The members of a circle as users, in one query, with their character (and its `peered`) loaded, which is what a notification feed is looked up from. Not paginated. `list_members/2` returns the `Encircle` rows instead, with the subject not loaded.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_member_users(circle)
      [%Bonfire.Data.Identity.User{}, ...]
  """
  def list_member_users(circle) do
    circle_id = Types.uid!(circle)

    from(u in User,
      join: e in Encircle,
      on: e.subject_id == u.id,
      where: e.circle_id == ^circle_id
    )
    |> repo().many()
    |> repo().maybe_preload(character: [:peered])
  end

  @doc """
  Lists members of a circle with cursor-based pagination using Paginator. Pass `:search` to match a substring of their name or username, case-insensitively, before pagination.

  ## Options
    * `:cursor` - The cursor for pagination (optional)
    * `:limit` - The maximum number of members to return (default: 12)
    * `:preload` - Associations to preload (optional)

  ## Examples
      iex> list_members("circle_id", limit: 10)
      %Paginator.Page{entries: [%Encircle{}, ...], metadata: %{...}}
  """
  def list_members(circle, opts \\ []) do
    query =
      from e in Encircle,
        where: e.circle_id == ^Types.uid!(circle)

    query =
      case opts[:exclude_subject_ids] do
        [_ | _] = ids -> where(query, [e], e.subject_id not in ^ids)
        _ -> query
      end

    query =
      case opts[:exclude_from_circle_ids] do
        [_ | _] = circle_ids ->
          mod_subquery =
            from(ec in Encircle, where: ec.circle_id in ^circle_ids, select: ec.subject_id)

          where(query, [e], e.subject_id not in subquery(mod_subquery))

        _ ->
          query
      end

    query =
      case opts[:search] do
        search when is_binary(search) and search != "" ->
          from [e] in query,
            join: subject in assoc(e, :subject),
            left_join: profile in assoc(subject, :profile),
            left_join: character in assoc(subject, :character),
            where:
              fragment("strpos(lower(coalesce(?, '')), lower(?)) > 0", profile.name, ^search) or
                fragment(
                  "strpos(lower(coalesce(?, '')), lower(?)) > 0",
                  character.username,
                  ^search
                )

        _ ->
          query
      end

    opts = Keyword.put_new(opts, :skip_boundary_check, :admins)
    query = members_seen_by(query, opts)

    # Order by insertion time for consistent cursor pagination
    query =
      query
      # `character.peered` for member locality (is_local? / display_username)
      |> proload(subject: [:profile, :named, character: [:peered]])

    # Use Paginator for cursor-based pagination
    many(
      query,
      Keyword.get(opts, :paginate, true),
      opts
    )

    # TODO: return just the subjects?
  end

  @doc """
  The ids of all of a circle's members that `current_user` may `:see` (a guest without one), as `list_members/2` checks them, in one query, not paginated. For filtering by who is in a circle (eg. the events of its members) without leaving out anyone past a page.

  ## Examples

      iex> Bonfire.Boundaries.Circles.visible_member_ids(circle, current_user: nil)
      ["01J...", ...]
  """
  def visible_member_ids(circle, opts \\ []) do
    from(e in Encircle, where: e.circle_id == ^Types.uid!(circle), select: e.subject_id)
    |> members_seen_by(opts)
    |> repo().all()
  end

  # members as `current_user` may `:see` them (a guest without one), as `get/2` checks the circle: its caretaker sees every member they added, instance admins too (`skip_boundary_check: :admins` by default), anyone else not someone who chose to be undiscoverable. Internal uses that need every member pass `skip_boundary_check: true`
  defp members_seen_by(query, opts) do
    opts = Keyword.put_new(opts, :skip_boundary_check, :admins)

    if Bonfire.Boundaries.Queries.skip_boundary_check?(opts) == true do
      query
    else
      see_opts = Keyword.put(opts, :verbs, [:see])

      from([e] in query,
        join: member in Needle.Pointer,
        as: :member,
        on: member.id == e.subject_id,
        left_join: circle_caretaker in Caretaker,
        as: :circle_caretaker,
        on: circle_caretaker.id == e.circle_id,
        where:
          circle_caretaker.caretaker_id in ^uids(current_user(opts)) or
            exists(boundarise(member.id, see_opts))
      )
    end
  end

  @doc """
  Lists a small, preloaded member preview for each requested circle in one query.

  The result is keyed by circle ID and each value contains at most `:limit` encircle records.

  ## Examples

      iex> Bonfire.Boundaries.Circles.list_member_previews([], limit: 3)
      %{}
  """
  def list_member_previews(circle_ids, opts \\ []) when is_list(circle_ids) do
    circle_ids = uids(circle_ids)
    limit = Keyword.get(opts, :limit, 3)

    if circle_ids == [] or limit < 1 do
      %{}
    else
      ranked_members =
        from encircle in Encircle,
          where: encircle.circle_id in ^circle_ids,
          select: %{
            id: encircle.id,
            member_rank:
              over(row_number(),
                partition_by: encircle.circle_id,
                order_by: [desc: encircle.id]
              )
          }

      limited_members =
        from member in subquery(ranked_members),
          where: member.member_rank <= ^limit,
          select: member

      from(encircle in Encircle)
      |> join(:inner, [encircle], member in subquery(limited_members),
        as: :member_preview,
        on: member.id == encircle.id
      )
      |> proload(subject: [:profile, :named, character: [:peered]])
      |> order_by(
        [encircle, member_preview: member],
        asc: encircle.circle_id,
        asc: member.member_rank
      )
      |> repo().all()
      |> Enum.group_by(& &1.circle_id)
    end
  end

  @doc """
  Builds the validation changeset for editable circle details.

  ## Examples

      iex> Bonfire.Boundaries.Circles.details_changeset(%{name: "Friends"}).valid?
      true

      iex> Bonfire.Boundaries.Circles.details_changeset(%{name: ""}).valid?
      false
  """
  def details_changeset(params \\ %{}) do
    # :description defaults to nil in the data so apply_changes always includes the key (Ecto cast drops "" params as empty values) and clearing the field persists nil
    {%{description: nil}, @circle_settings_types}
    |> EctoChangeset.cast(params, [:name, :description])
    |> EctoChangeset.update_change(:name, &String.trim/1)
    |> EctoChangeset.update_change(:description, &String.trim/1)
    |> EctoChangeset.validate_required([:name])
    |> EctoChangeset.validate_length(:name, max: 64)
    |> EctoChangeset.validate_length(:description, max: 240)
  end

  # 6h — the curated suggested-profiles list is public, instance-wide data that rarely changes
  @suggested_profiles_cache_ttl 1_000 * 60 * 60 * 6

  @doc """
  Lists the curated "suggested profiles" — the members (subjects) of the instance's
  suggested-profiles circle, which admins/mods manage at `settings/instance/suggested_profiles`.

  The result is cached for 6h, and is the single shared loader used by both the "Who to follow"
  widget and the Masto `/api/v2/suggestions` API. Subjects come with `:profile`, `:named` and
  `character: [:peered]` preloaded (for locality).

  Pass the standard `:cache` opt to control caching: `cache: false` bypasses it, `cache: :refresh`
  busts + recomputes (what the widget's manual "refresh" button calls), `cache: :reset` only clears.
  """
  def list_suggested_profiles(opts \\ []) do
    Cache.maybe_apply_cached(
      &do_list_suggested_profiles/0,
      [],
      Keyword.put_new(opts, :expire, @suggested_profiles_cache_ttl)
    )
  end

  defp do_list_suggested_profiles do
    circle_id = Bonfire.Boundaries.Scaffold.Instance.suggested_profiles_circle()

    case list_members(circle_id, paginate: false, skip_boundary_check: true) do
      members when is_list(members) -> extract_subjects(members)
      %{edges: members} -> extract_subjects(members)
      _ -> []
    end
  end

  defp extract_subjects(members) do
    members
    |> Enum.map(&e(&1, :subject, nil))
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Lists members that appear in ALL of the given circles (intersection).
  Supports cursor-based pagination.

  This is used for the "blocked" tab which requires users to be in both
  the ghost_them AND silence_them circles.

  ## Examples

      iex> list_members_in_all_circles(["circle_id_1", "circle_id_2"])
      %{edges: [%Encircle{}, ...], page_info: %{...}}
  """
  def list_members_in_all_circles(circle_ids, opts \\ []) when is_list(circle_ids) do
    uid_list = Enum.map(circle_ids, &Types.uid!/1)
    first_circle_id = List.first(uid_list)

    from(e in Encircle,
      where: e.circle_id == ^first_circle_id,
      where: e.subject_id in subquery(intersection_subject_ids_query(uid_list))
    )
    |> proload(subject: [:character, :profile, :named])
    |> many(Keyword.get(opts, :paginate, true), opts)
  end

  @doc """
  Counts the total number of members in a circle.
  """
  def count_members(circle) do
    query =
      from e in Encircle,
        where: e.circle_id == ^Types.uid!(circle),
        select: count(e.id)

    repo().one(query) || 0
  end

  @doc """
  The ids of a circle's members who are `:remote` (their character has a `Peered` row) or `:local`, except those given in `:except` (eg. a group, which is a member of its own circle and is peered when mirrored).

  One query, with no member loaded.
  """
  def member_ids(circle, locality, opts \\ []) when locality in [:local, :remote] do
    circle
    |> members_by_locality_query(locality, opts)
    |> select([e], e.subject_id)
    |> repo().all()
  end

  @doc "Whether a circle has a `:remote` or `:local` member (see `member_ids/3`), as one `exists?` query."
  def member_exists?(circle, locality, opts \\ []) when locality in [:local, :remote] do
    circle
    |> members_by_locality_query(locality, opts)
    |> repo().exists?()
  end

  defp members_by_locality_query(circle, locality, opts) do
    except = Types.uids(opts[:except] || [])

    query =
      from(e in Encircle,
        left_join: p in Bonfire.Data.ActivityPub.Peered,
        on: p.id == e.subject_id,
        where: e.circle_id == ^Types.uid!(circle) and e.subject_id not in ^except
      )

    case locality do
      :remote -> where(query, [_e, p], not is_nil(p.id))
      :local -> where(query, [_e, p], is_nil(p.id))
    end
  end

  @doc """
  Counts the total number of subjects present in ALL of the given circles (intersection count).
  Used to get the total blocked count for the blocked tab where a subject must be in both ghost_them and silence_them circles.
  """
  def count_members_in_all_circles(circle_ids) when is_list(circle_ids) do
    circle_ids
    |> Enum.map(&Types.uid!/1)
    |> intersection_subject_ids_query()
    |> subquery()
    |> repo().aggregate(:count)
  end

  # Builds a query for subject_ids present in ALL of the given circles (intersection).
  defp intersection_subject_ids_query(uid_list) do
    num_circles = length(uid_list)

    from e in Encircle,
      where: e.circle_id in ^uid_list,
      group_by: e.subject_id,
      having: count(e.circle_id) == ^num_circles,
      select: e.subject_id
  end

  @doc """
  Retrieves or creates a circle by name for a caretaker.

  ## Examples

      iex> Bonfire.Boundaries.Circles.get_or_create("New Circle", user)
      {:ok, %Circle{id: "new_circle_id", name: "New Circle"}}
  """
  def get_or_create(name, caretaker \\ nil) when is_binary(name) do
    # instance-wide circle if not user provided
    caretaker = caretaker || Bonfire.Boundaries.Scaffold.Instance.admin_circle()

    case get_by_name(name, caretaker) do
      {:ok, circle} ->
        {:ok, circle}

      _none ->
        debug(name, "circle unknown, create it now")
        create(caretaker, name)
    end
  end

  @doc """
  Edits a circle's attributes.

  ## Examples

      iex> Bonfire.Boundaries.Circles.edit(circle, user, %{name: "Updated Circle"})
      {:ok, %Circle{id: "circle_id", name: "Updated Circle"}}
  """
  def edit(circle_or_id, %User{} = user, params) do
    # the same standing as changing who is in a circle: its caretaker or someone who may configure it, never a built-in or stereotype circle (whose members follow from who follows whom)
    with {:ok, circle} <- get_for_manager(uid(circle_or_id), user) do
      do_edit(circle, params)
      |> purge_members_embed()
    end
  end

  # the write, once the caller has established that the user may edit this circle
  defp do_edit(%Circle{} = circle, params) do
    circle = repo().maybe_preload(circle, [:encircles, :named, :extra_info])

    params
    |> input_to_atoms()
    |> put_circle_id_on_entries(:encircles, circle)
    |> Changesets.put_id_on_mixins([:named, :extra_info], circle)
    |> changeset(:update, circle, ...)
    |> repo().update()
  end

  # a member entry always belongs to the circle being edited, whatever `circle_id` the client sent
  defp put_circle_id_on_entries(params, key, circle) do
    case params do
      %{^key => entries} when is_list(entries) ->
        Map.put(
          params,
          key,
          Enum.map(entries, fn
            %{} = entry -> Map.put(entry, :circle_id, circle.id)
            other -> other
          end)
        )

      _ ->
        params
    end
  end

  @doc """
  Adds subject(s) to circle(s).

  ## Examples

      iex> Bonfire.Boundaries.Circles.add_to_circles(user, circle)
      {:ok, %Encircle{}}

      iex> Bonfire.Boundaries.Circles.add_to_circles([user1, user2], [circle1, circle2])
      [{{:ok, %Encircle{}}, {:ok, %Encircle{}}}, {{:ok, %Encircle{}}, {:ok, %Encircle{}}}]
  """
  def add_to_circles(subject, circles, opts \\ [])

  def add_to_circles(_subject, circles, _opts)
      when is_nil(circles) or (is_list(circles) and length(circles) == 0),
      do: error(circles, "No circle provided to add to")

  def add_to_circles(subjects, _circles, _opts)
      when is_nil(subjects) or (is_list(subjects) and length(subjects) == 0),
      do: error(subjects, "No subject provided to add to a circle")

  def add_to_circles(subjects, circles, opts) do
    with :ok <- check_may_manage_circles(circles, opts) do
      do_add_to_circles(subjects, circles)
      |> purge_members_embed()
    end
  end

  # who a circle shows changed; passes the result through
  defp purge_members_embed(result) do
    purge_members_embeds()
    result
  end

  @doc "Removes the saved copies of the embeds that depend on who a circle shows (its members, and their events), every circle's, as each widget's copies share one tag. Called when membership, someone's discoverability or a circle's boundary changes, so the list of those widgets lives here only."
  def purge_members_embeds do
    for widget <- [:circle_members, :upcoming_events] do
      Bonfire.Common.Utils.maybe_apply(Bonfire.UI.Common.Widgets, :bust_embed, [widget],
        fallback_return: nil
      )
    end
  end

  defp do_add_to_circles(subjects, circle) when is_list(subjects) do
    # TODO: optimise
    Enum.map(subjects, &do_add_to_circles(&1, circle))
  end

  defp do_add_to_circles(subject, circles) when is_list(circles) do
    # TODO: optimise
    Enum.map(circles, &do_add_to_circles(subject, &1))
  end

  defp do_add_to_circles(subject, circle) when not is_nil(circle) do
    # a re-add (eg. a mirrored group's moderators synced again) is a no-op answering with the membership they already have: a plain insert hit the unique index, and Postgres aborts the transaction around a violated constraint even when Ecto turns it into a changeset error. `{:replace, [:subject_id]}` writes back the same value, which is what makes `returning` give the existing row's id
    repo().insert(Encircle.changeset(%{circle_id: uid!(circle), subject_id: uid!(subject)}),
      on_conflict: {:replace, [:subject_id]},
      conflict_target: [:subject_id, :circle_id],
      returning: true
    )
  end

  @doc """
  Removes a user from circles.

  ## Examples

      iex> Bonfire.Boundaries.Circles.remove_from_circles(user, circle)
      {1, nil}

      iex> Bonfire.Boundaries.Circles.remove_from_circles(user, [circle1, circle2])
      {2, nil}
  """
  def remove_from_circles(subject, circles, opts \\ [])

  def remove_from_circles(_subject, circles, _opts)
      when is_nil(circles) or circles == [],
      do: error("No circle provided, so could not remove")

  def remove_from_circles(subject, _circles, _opts)
      when is_nil(subject) or subject == [],
      do: error("No subject provided, so could not remove")

  def remove_from_circles(subject, circles, opts) do
    with :ok <- check_may_manage_circles(circles, opts) do
      do_remove_from_circles(subject, circles)
      |> purge_members_embed()
    end
  end

  defp do_remove_from_circles(subject, circles) do
    from(e in Encircle,
      where: e.subject_id in ^Types.uids(subject) and e.circle_id in ^Types.uids(circles)
    )
    |> repo().delete_many()
  end

  # Membership changes need `current_user` to manage every circle, or an explicit `skip_boundary_check: true` from system code that has established standing another way. A built-in circle is managed as its config's `encircle_requires` says (`may_encircle_built_ins?/2`), nobody when it doesn't say. Any other circle as `get_for_manager/3` allows: its caretaker or someone who may configure it, never a stereotype circle, whose members change through their own context (eg. block lists through `Blocks`, a group's through its Categories)
  defp check_may_manage_circles(circles, opts) do
    user = current_user(opts)

    cond do
      Keyword.get(opts, :skip_boundary_check) == true ->
        :ok

      is_nil(user) ->
        error(:not_permitted, "Changing who is in a circle needs a user or skip_boundary_check")

      true ->
        ids = circles |> List.wrap() |> Enum.map(&uid/1) |> Enum.uniq()

        if ids != [] and Enum.all?(ids, &is_binary/1) and may_manage_ids?(ids, user, opts),
          do: :ok,
          else: error(:not_permitted, "You cannot change who is in this circle")
    end
  end

  defp may_manage_ids?(ids, user, opts) do
    built_in_ids = built_in_ids()
    {built_ins, rest} = Enum.split_with(ids, &(&1 in built_in_ids))

    (built_ins == [] or may_encircle_built_ins?(built_ins, user)) and
      (rest == [] or may_manage_all?(rest, user, opts))
  end

  # The same standing as `get_for_manager/3`, for all the circles at once, in a fixed number of queries however many there are: the ones the user is caretaker of (one query), then for the rest the ones the instance admin circle is caretaker of when they may assign on the instance (one), then the rest loaded (one) and checked for `:configure` (two). Any circle that is built-in, a stereotype, missing or not manageable refuses the whole call
  defp may_manage_all?(ids, user, opts) do
    owned = managed_by_caretaker(ids, [user])

    with true <- all_editable?(owned),
         [_ | _] = rest <- ids -- Enum.map(owned, & &1.id) do
      may_manage_rest?(rest, user, opts)
    else
      [] -> true
      _ -> false
    end
  end

  defp may_manage_rest?(ids, user, opts) do
    admin_owned =
      if Bonfire.Boundaries.can?(current_account_or_id(opts) || user, :assign, :instance,
           ensure_admin_check: true
         ),
         do: managed_by_caretaker(ids, [Bonfire.Boundaries.Scaffold.Instance.admin_circle()]),
         else: []

    with true <- all_editable?(admin_owned),
         [_ | _] = rest <- ids -- Enum.map(admin_owned, & &1.id) do
      may_configure_all?(rest, user)
    else
      [] -> true
      _ -> false
    end
  end

  defp managed_by_caretaker(ids, caretakers) do
    caretakers
    |> query_my(@default_q_opts)
    |> where([circle], circle.id in ^ids)
    |> repo().all()
  end

  defp may_configure_all?(ids, user) do
    # loaded as `get/2` loads one, so a circle the user may not `:read` counts as missing even when they may `:configure` it
    opts = [current_user: user, verbs: [:read]] ++ @default_q_opts

    circles =
      query(opts)
      |> where([circle], circle.id in ^ids and exists(boundarise(circle.id, opts)))
      |> repo().all()

    boundaries = Bonfire.Boundaries.boundaries_on_objects(ids, user)

    length(circles) == length(ids) and all_editable?(circles) and
      Enum.all?(ids, fn id ->
        boundary = boundaries[id]
        not is_nil(boundary) and Bonfire.Boundaries.can?(user, :configure, boundary) == true
      end)
  end

  defp all_editable?(circles) do
    built_in_ids = built_in_ids()

    circles
    |> repo().maybe_preload(:stereotyped)
    |> Enum.all?(
      &(not is_built_in?(&1, built_in_ids) and is_nil(e(&1, :stereotyped, :stereotype_id, nil)))
    )
  end

  @doc """
  Empties circles by removing all members.

  ## Examples

      iex> Bonfire.Boundaries.Circles.empty_circles([circle1, circle2])
      {10, nil}
  """
  def empty_circles(circles) do
    from(e in Encircle,
      where: e.circle_id in ^uids(circles)
    )
    |> repo().delete_many()
    |> purge_members_embed()
  end

  @doc """
  Removes user(s) from all circles.

  ## Examples

      iex> Bonfire.Boundaries.Circles.empty_circles([circle1, circle2])
      {10, nil}
  """
  def leave_all_circles(users) do
    from(e in Encircle,
      where: e.subject_id in ^uids(users)
    )
    |> repo().delete_many()
  end

  @doc """
  Deletes a circle and its associated data, including membership and boundary information. This will affect all objects previously shared with members of this circle

  ## Examples

      iex> Bonfire.Boundaries.Circles.delete(circle, [current_user: user])

      iex> Bonfire.Boundaries.Circles.delete("circle_id", [current_user: user])
  """
  def delete(%Circle{} = circle, opts) do
    Bonfire.Common.Utils.maybe_apply(
      Bonfire.Social.Objects,
      :maybe_generic_delete,
      [
        Circle,
        circle,
        [
          current_user: current_user(opts),
          delete_associations: [:encircles, :caretaker, :named, :extra_info, :stereotyped]
        ]
      ]
    )
    |> purge_members_embed()
  end

  def delete(id, opts) do
    with {:ok, circle} <- get_for_caretaker(id, current_user(opts)) do
      delete(circle, opts)
    end
  end

  @doc """
  Returns the IDs of subjects that are members of any of the given circles.

  ## Examples

      iex> Bonfire.Boundaries.Circles.subject_ids_in_circles([user1, user2], [circle1, circle2])
      ["user1_id"]

  This is useful for efficiently filtering blocked users in batch.
  """
  def subject_ids_in_circles(subjects, circles) do
    subject_ids = Types.uids(subjects)
    circle_ids = Types.uids(circles)

    if Enum.empty?(subject_ids) or Enum.empty?(circle_ids) do
      []
    else
      from(e in Encircle,
        where: e.subject_id in ^subject_ids and e.circle_id in ^circle_ids,
        select: e.subject_id
      )
      |> repo().all()
      |> Enum.uniq()
    end
  end

  @doc """
  Returns circles owned by `owner` that contain `subject` as a member.

  Excludes stereotypes and built-in circles (only returns user-created circles).

  ## Examples

      iex> Bonfire.Boundaries.Circles.circles_containing_subject(owner, subject_id)
      [%Circle{id: "circle_id", named: %{name: "Friends"}}, ...]
  """
  def circles_containing_subject(owner, subject) do
    owner_id = Types.uid!(owner)
    subject_id = Types.uid!(subject)

    stereotype_ids = stereotype_ids()
    built_in_ids = built_in_ids()
    exclude_ids = stereotype_ids ++ built_in_ids

    from(c in Circle,
      join: ct in Caretaker,
      on: ct.id == c.id,
      join: e in Encircle,
      on: e.circle_id == c.id,
      where: ct.caretaker_id == ^owner_id,
      where: e.subject_id == ^subject_id,
      where: c.id not in ^exclude_ids
    )
    |> proload([:named])
    |> repo().many()
  end
end
