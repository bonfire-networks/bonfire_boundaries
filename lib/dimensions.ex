defmodule Bonfire.Boundaries.Dimensions do
  @moduledoc """
  Applies a dimension slug (the options of `:preset_dimensions`, eg. the membership slugs `open`, `local:members`, `on_request` and `invite_only`) to any object, not only a group: a group, an event, a post.

  A slug is a named bundle of preset ACLs (`:preset_acls`). Applying one means taking off the ACLs of the slug the object has now and attaching those of the new one, so nothing of the old choice is left behind. A slug that grants nothing globally (`invite_only`) still takes the old one off.

  What belongs to one kind of object stays with it: a group's members circle, its caretaker and its other two dimensions are the callers' business (`Bonfire.Classify.Boundaries`). This module only deals in slugs and the ACLs they stand for.

  Every write takes the options of `Bonfire.Boundaries.Controlleds`: `current_user:` (who must be able to configure the object), or `skip_boundary_check: true` for system paths such as incoming federation.
  """
  use Bonfire.Common.Utils
  import Untangle
  import Ecto.Query
  import Bonfire.Boundaries.Integration

  alias Bonfire.Boundaries.Acls
  alias Bonfire.Boundaries.Controlleds
  alias Bonfire.Boundaries.Grants
  alias Bonfire.Boundaries.Presets
  alias Bonfire.Boundaries.Verbs
  alias Bonfire.Data.AccessControl.Grant

  @doc """
  Whether each slug is one its dimension offers, for a keyword list of `dimension: slug`. Returns `:ok` or `{:error, reason}` for the first that is not.

  `boundaries_normalise_direct/1` reads anything it does not recognise as an ACL id, so a slug the dimension does not offer would silently become no boundary at all: every write of a dimension goes through this check.
  """
  def validate_slugs(dims) do
    Enum.find_value(dims, :ok, fn {dim, slug} ->
      if slug not in Presets.dimension_slug_order(dim),
        do: error(slug, "Not an available option for #{dim}")
    end)
  end

  @doc """
  Sets the membership of an object: validates the slug against the membership dimension, takes off the ACLs of the membership the object has now, and attaches those of `slug`.

  Options: those of `Bonfire.Boundaries.Controlleds.add_acls/3` (`current_user:` or `skip_boundary_check: true`), and `replace: false` to skip taking off the current membership, for an object that has just been made and has none (the ACLs it was made with can overlap a membership's, eg. a public post's `everyone_may_request`).

  Returns `:ok`, or `{:error, reason}` and then the object keeps what it had if the slug was refused.
  """
  def apply_membership(object, slug, opts \\ []) do
    with :ok <- validate_slugs(membership: slug),
         :ok <- maybe_remove_current_membership(object, opts),
         :ok <- add_slugs(object, [slug], opts) do
      :ok
    end
  end

  defp maybe_remove_current_membership(object, opts) do
    if Keyword.get(opts, :replace, true),
      do: remove_slugs(object, [Presets.membership_slug(object)], opts),
      else: :ok
  end

  @doc """
  Takes off an object the ACLs the given slugs stand for (`nil`s and slugs with no ACL are ignored). Returns `:ok`, or the refusal.
  """
  def remove_slugs(object, slugs, opts \\ []) do
    acls_to_remove =
      slugs
      |> Enum.reject(&is_nil/1)
      |> Presets.acls_from_preset_boundary_names()
      |> Enum.uniq()

    case acls_to_remove do
      [] ->
        :ok

      acls ->
        with {_count, _} <- Controlleds.remove_acls(object, acls, opts), do: :ok
    end
  end

  @doc "Attaches to an object the ACLs the given slugs stand for. Returns `:ok`, or the refusal."
  def add_slugs(object, slugs, opts \\ []) do
    acls =
      slugs
      |> Enum.reject(&is_nil/1)
      |> Presets.acls_from_preset_boundary_names()
      |> Enum.uniq()
      |> Enum.map(&Acls.get_id!/1)

    case Controlleds.add_acls(object, acls, opts) do
      {:error, _} = error -> error
      results when is_list(results) -> Enum.find(results, :ok, &match?({:error, _}, &1))
      _ -> :ok
    end
  end

  @doc """
  Grants a verb to the audience of an object: the people and circles its own ACL addresses (the ones picked as recipients, and those mentioned, whom the boundary lets read it).

  E.g. `invite_only` grants `:join` to nobody, so an object that only those invited may join needs this on top of it. A custom or mentions boundary gives its recipients the participation verbs, which leave the verb out, so it is added per subject to the same per-object ACL. An object with no such ACL has no audience, and nothing is granted. Call it after the recipients are known: someone addressed later is not covered.

  Takes the options of `Bonfire.Boundaries.Grants.grant/5` (`current_user:`, who must be the ACL's caretaker, or `skip_boundary_check: true`). Returns `:ok`, or the first refusal.
  """
  def grant_to_audience(object, verb \\ :join, opts \\ []) do
    case Acls.get_object_custom_acl(object) do
      {:ok, acl} ->
        acl
        |> audience_ids()
        |> Enum.map(&Grants.grant(&1, uid!(acl), verb, true, opts))
        |> Enum.find(:ok, &match?({:error, _}, &1))

      _ ->
        :ok
    end
  end

  # whoever the ACL lets read: the recipients named when the object was made, as opposed to a subject that only has a single verb or a denial
  defp audience_ids(acl) do
    read_id = Verbs.get_id!(:read)
    acl_id = uid!(acl)

    repo().all(
      from(g in Grant,
        where: g.acl_id == ^acl_id and g.verb_id == ^read_id and g.value == true,
        select: g.subject_id,
        distinct: true
      )
    )
  end
end
