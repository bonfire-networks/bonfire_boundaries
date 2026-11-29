defmodule Bonfire.Boundaries.ManagedCircles do
  @moduledoc """
  Instance circles that an outside source owns by name prefix, for example one circle per Ghost tier (`ghost_tier:<slug>`) or per paid membership (`membership:<slug>`).

  Every function takes the source's prefix. A circle is the source's when its name starts with that prefix, so one source never changes the circles of another source, or circles an admin made by hand.

  - `get_or_create/4` makes the circle for a slug, or refreshes its summary and info.
  - `archive_missing/2` marks the circles whose slug is no longer offered.
  - `reconcile/4` and `revoke_all/2` set a user's circles of the prefix to match a list of slugs, or to none.

  Nothing is ever deleted: an archived circle keeps its members' history and its place in boundaries, and gets " (archived)" added to its summary.
  """

  alias Bonfire.Boundaries.Circles
  alias Bonfire.Boundaries.Scaffold.Instance, as: InstanceScaffold
  alias Bonfire.Common.Repo
  alias Bonfire.Data.Identity.ExtraInfo
  alias Ecto.Changeset

  @archived_marker " (archived)"

  @type diff :: %{added: non_neg_integer(), removed: non_neg_integer()}
  @type get_or_create_state :: :created | :updated | :unchanged

  @doc """
  Makes sure the instance circle `prefix <> slug` exists with the given summary and info.

  `info` is a map with atom keys: `Circles.create/2` drops string keys whose atom is not yet registered, so literal atom keys written by the caller are the safe form.

  Returns `{:ok, circle, :created | :updated | :unchanged}`. Calling it again with the same arguments changes nothing.
  """
  @spec get_or_create(String.t(), String.t(), String.t(), map()) ::
          {:ok, struct(), get_or_create_state()} | {:error, term()}
  def get_or_create(prefix, slug, summary, %{} = info)
      when is_binary(prefix) and is_binary(slug) do
    circle_name = prefix <> slug

    case Circles.get_by_name(circle_name, InstanceScaffold.admin_circle()) do
      {:ok, circle} ->
        maybe_refresh(circle, summary, info)

      {:error, :not_found} ->
        attrs = %{
          named: %{name: circle_name},
          extra_info: %{summary: summary, info: info}
        }

        with {:ok, circle} <- Circles.create(:instance, attrs) do
          {:ok, circle, :created}
        end
    end
  end

  @doc """
  Marks every circle of the prefix whose slug is not in `active_slugs` by adding " (archived)" to its summary.

  Returns one `{slug, result}` per circle of the prefix that is not active, where result is `{:ok, :archived}`, `{:ok, :unchanged}` (already marked) or `{:error, reason}`.
  """
  @spec archive_missing(String.t(), [String.t()]) :: [
          {String.t(), {:ok, atom()} | {:error, term()}}
        ]
  def archive_missing(prefix, active_slugs) when is_binary(prefix) and is_list(active_slugs) do
    Circles.list_my(:instance)
    |> Enum.filter(&managed?(&1, prefix))
    |> Enum.map(&{circle_slug(&1, prefix), &1})
    |> Enum.reject(fn {slug, _circle} -> slug in active_slugs end)
    |> Enum.map(fn {slug, circle} -> {slug, mark_archived(circle)} end)
  end

  @doc """
  Resolves the circles for `slugs` in one query, as a `%{slug => circle_id}` map. Slugs with no circle are left out.

  Pass the result as `circle_map:` to `reconcile/4` so a run over many users does not repeat the lookup per user.
  """
  @spec circle_map(String.t(), [String.t()]) :: %{String.t() => String.t()}
  def circle_map(prefix, slugs) when is_binary(prefix) and is_list(slugs) do
    slugs
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(prefix <> &1))
    |> Circles.list_by_names(InstanceScaffold.admin_circle())
    |> Enum.flat_map(fn
      %{id: id, named: %{name: name}} when is_binary(name) ->
        if String.starts_with?(name, prefix),
          do: [{String.replace_prefix(name, prefix, ""), id}],
          else: []

      _ ->
        []
    end)
    |> Map.new()
  end

  @doc """
  Sets the user's circles of the prefix to exactly those for `slugs`: adds the missing ones and removes the others. The user's circles outside the prefix are not touched.

  Slugs with no circle yet are skipped. Options: `:circle_map`, the result of `circle_map/2`.
  """
  @spec reconcile(struct(), String.t(), [String.t()], keyword()) :: {:ok, diff()}
  def reconcile(user, prefix, slugs, opts \\ []) when is_binary(prefix) and is_list(slugs) do
    target_ids = target_circle_ids(prefix, slugs, opts[:circle_map])
    current_ids = MapSet.new(current(user, prefix), & &1.id)

    to_add = MapSet.difference(target_ids, current_ids) |> MapSet.to_list()
    to_remove = MapSet.difference(current_ids, target_ids) |> MapSet.to_list()

    with {:ok, added} <- do_add(user, to_add),
         {:ok, removed} <- do_remove(user, to_remove) do
      {:ok, %{added: added, removed: removed}}
    end
  end

  @doc """
  Removes the user from every circle of the prefix. The user and their account are kept. Returns `{:ok, removed_count}`.
  """
  @spec revoke_all(struct(), String.t()) :: {:ok, non_neg_integer()}
  def revoke_all(user, prefix) when is_binary(prefix),
    do: do_remove(user, Enum.map(current(user, prefix), & &1.id))

  @doc "The instance circles of the prefix that the user is in."
  @spec current(struct(), String.t()) :: [struct()]
  def current(user, prefix) when is_binary(prefix) do
    InstanceScaffold.admin_circle()
    |> Circles.circles_containing_subject(user)
    |> Enum.filter(&managed?(&1, prefix))
  end

  # --- Circle ---------------------------------------------------------------

  defp maybe_refresh(circle, summary, info) do
    # `Circles.get_by_name` preloads `:named` + `:caretaker` but not `:extra_info`
    circle = Repo.maybe_preload(circle, :extra_info)
    current = extra_info(circle)

    if current.summary == summary and maps_equivalent?(current.info, info) do
      {:ok, circle, :unchanged}
    else
      update_extra_info(circle, summary, info)
    end
  end

  # Side-steps `Circles.edit/3`: that path re-casts every Circle has-one association and requires a `%User{}`, neither of which a metadata-only sync from a webhook worker with no current user wants.
  defp update_extra_info(circle, summary, info) do
    extra = circle.extra_info || %ExtraInfo{id: circle.id}

    changeset =
      extra
      |> Changeset.cast(%{summary: summary, info: info}, [:summary, :info])
      |> Changeset.force_change(:id, circle.id)

    with {:ok, updated_extra} <- Repo.insert_or_update(changeset) do
      {:ok, %{circle | extra_info: updated_extra}, :updated}
    end
  end

  defp extra_info(%{extra_info: %{summary: summary, info: info}}) when is_map(info),
    do: %{summary: summary, info: info}

  defp extra_info(%{extra_info: %{summary: summary}}), do: %{summary: summary, info: %{}}
  defp extra_info(_), do: %{summary: nil, info: %{}}

  # jsonb roundtrips give string keys even if we wrote atoms: normalise before comparing so a repeat call is `:unchanged`.
  defp maps_equivalent?(a, b) when is_map(a) and is_map(b),
    do: stringify_keys(a) == stringify_keys(b)

  defp maps_equivalent?(a, b), do: a == b

  defp stringify_keys(%{} = map),
    do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp managed?(%{named: %{name: name}}, prefix) when is_binary(name),
    do: String.starts_with?(name, prefix)

  defp managed?(_, _prefix), do: false

  defp circle_slug(%{named: %{name: name}}, prefix) when is_binary(name),
    do: String.replace_prefix(name, prefix, "")

  defp mark_archived(circle) do
    # already preloaded by `Circles.list_my/1`
    %{summary: summary, info: info} = extra_info(circle)
    summary = summary || ""

    if String.ends_with?(summary, @archived_marker) do
      {:ok, :unchanged}
    else
      case update_extra_info(circle, summary <> @archived_marker, info) do
        {:ok, _circle, :updated} -> {:ok, :archived}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # --- Membership -----------------------------------------------------------

  defp target_circle_ids(_prefix, slugs, circle_map) when is_map(circle_map) do
    slugs
    |> Enum.flat_map(fn
      slug when is_binary(slug) ->
        case Map.fetch(circle_map, slug) do
          {:ok, id} -> [id]
          :error -> []
        end

      _ ->
        []
    end)
    |> MapSet.new()
  end

  defp target_circle_ids(prefix, slugs, _circle_map) do
    caretaker = InstanceScaffold.admin_circle()

    slugs
    |> Enum.flat_map(fn
      slug when is_binary(slug) ->
        case Circles.get_by_name(prefix <> slug, caretaker) do
          {:ok, circle} -> [circle.id]
          _ -> []
        end

      _ ->
        []
    end)
    |> MapSet.new()
  end

  defp do_add(_user, []), do: {:ok, 0}

  defp do_add(user, circle_ids) do
    _ = Circles.add_to_circles(user, circle_ids, skip_boundary_check: true)
    {:ok, length(circle_ids)}
  end

  defp do_remove(_user, []), do: {:ok, 0}

  defp do_remove(user, circle_ids) do
    case Circles.remove_from_circles(user, circle_ids, skip_boundary_check: true) do
      {count, _} -> {:ok, count}
      _ -> {:ok, length(circle_ids)}
    end
  end
end
