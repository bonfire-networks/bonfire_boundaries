if Application.compile_env(:bonfire_api_graphql, :modularity) != :disabled and
     Code.ensure_loaded?(Absinthe.Schema.Notation) do
  defmodule Bonfire.Boundaries.API.GraphQL do
    @moduledoc """
    GraphQL API for Circles (user groups for access control).

    Circles are used to organize users for boundaries/permissions and
    can also serve as lists (Mastodon-compatible).
    """
    use Absinthe.Schema.Notation
    use Absinthe.Relay.Schema.Notation, :modern
    use Bonfire.Common.Utils
    import Untangle

    alias Bonfire.API.GraphQL
    alias Bonfire.Boundaries.Acls
    alias Bonfire.Boundaries.Blocks
    alias Bonfire.Boundaries.Circles
    alias Bonfire.Boundaries.Presets

    @desc "A circle (group of users) for organizing boundaries"
    object :circle do
      field(:id, non_null(:id))

      field :name, :string do
        resolve(&resolve_circle_name/3)
      end

      field :summary, :string do
        resolve(&resolve_circle_summary/3)
      end
    end

    @desc "A circle member (user in a circle)"
    object :circle_member do
      field(:id, non_null(:id))
      field(:subject_id, non_null(:id))

      field :subject, :user do
        resolve(Absinthe.Resolution.Helpers.dataloader(Needle.Pointer))
      end
    end

    @desc "Paginated circle members result"
    object :circle_members_page do
      field(:entries, list_of(:circle_member))
      field(:page_info, :circle_page_info)
    end

    @desc "Page info for circle pagination"
    object :circle_page_info do
      field(:has_next_page, :boolean)
      field(:has_previous_page, :boolean)
      field(:start_cursor, :string)
      field(:end_cursor, :string)
    end

    @desc "A resolved boundary dimension value with display metadata from config"
    object :boundary_dimension_value do
      field(:key, non_null(:string))
      field(:slug, non_null(:string))
      field(:label, :string)
      field(:icon, :string)
      field(:description, :string)
    end

    @desc "Input for setting group boundary dimensions (write-only; read via category.boundaries)"
    input_object :boundary_dimensions_input do
      field(:preset, :string)
      field(:overrides, list_of(:key_boolean_input))
      field(:dimensions, list_of(:key_value_input))
    end

    # BoundaryLabelledOption lives here (not CommonSchema) — Boundary prefix signals it's a boundaries concept.
    object :boundary_labelled_option do
      field(:value, non_null(:string))
      field(:label, non_null(:string))
      field(:icon, :string)
      field(:description, :string)
    end

    object :boundaries do
      field(:context, non_null(:string))
      field(:presets, list_of(:boundary_preset))
      field(:overrides, list_of(:boundary_override_option))
      field(:dimensions, list_of(:boundary_dimension_group))

      @desc "Selectable post-audience options: built-in presets + the current user's custom ACLs. Each `id` is usable as `createPost(boundary:)`. Resolved lazily (only when selected)."
      field :options, list_of(:boundary_option) do
        resolve(&boundary_options/3)
      end
    end

    object :boundary_preset do
      field(:id, non_null(:string))
      field(:label, non_null(:string))
      field(:description, :string)
      field(:icon, :string)
      field(:dimensions, list_of(:key_value_entry))
      field(:overrides_locked, list_of(:string))
    end

    object :boundary_override_option do
      field(:key, non_null(:string))
      field(:label, non_null(:string))
      field(:help, :string)
    end

    object :boundary_dimension_group do
      field(:key, non_null(:string))
      field(:label, non_null(:string))
      field(:options, list_of(:boundary_dimension_option))
    end

    object :boundary_dimension_option do
      field(:value, non_null(:string))
      field(:label, non_null(:string))
      field(:icon, :string)
      field(:description, :string)
      # null = available; reason string = disabled (spec: disabled: String)
      field(:disabled, :string)
    end

    input_object :boundary_permission_input do
      field(:permission, :string)
      field(:can, list_of(:string))
      field(:cannot, list_of(:string))
    end

    object :boundary_permission do
      field(:permission, non_null(:string))
      field(:can, list_of(:subject))
      field(:cannot, list_of(:subject))
      # effective grant for the requesting user: true/false/nil
      field(:current_user_grant, :boolean)
    end

    @desc "Input for creating/updating a circle"
    input_object :circle_input do
      field(:name, non_null(:string))
      field(:summary, :string)
    end

    @desc "Filter for listing circles"
    input_object :circle_filters do
      field(:id, :id)
      field(:exclude_stereotypes, :boolean)
      field(:exclude_built_ins, :boolean)
    end

    @desc "A selectable post audience: a built-in preset (public/local/mentions), the current user's Follows audience, or one of their custom ACLs. The `id` can be passed as `createPost(boundary:)`."
    object :boundary_option do
      field(:id, non_null(:string))
      field(:label, :string)
      field(:description, :string)
      field(:icon, :string)

      @desc "Whether the `id` is that of one of the current user's ACLs, rather than a preset's name."
      field(:custom, :boolean)

      @desc "A name for the audience that is the same for every user and in every language: public, local, mentions or follows. Null for the boundaries a user made. Pass the `id`, not this, as `createPost(boundary:)`."
      field(:slug, :string)
    end

    object :boundaries_queries do
      @desc "Returns boundary config (presets, toggles, dimensions) for a given context. No auth required."
      field :boundaries, :boundaries do
        meta(public: true)
        arg(:context, :string)
        resolve(&boundaries_config/2)
      end

      @desc "List circles owned by current user"
      field :my_circles, list_of(:circle) do
        arg(:filter, :circle_filters)
        arg(:limit, :integer)

        resolve(&list_my_circles/3)
      end

      @desc "Get a specific circle by ID"
      field :circle, :circle do
        arg(:id, non_null(:id))

        resolve(&get_circle/3)
      end

      @desc "List members of a circle"
      field :circle_members, :circle_members_page do
        arg(:circle_id, non_null(:id))
        arg(:limit, :integer)
        arg(:after, :string)
        arg(:before, :string)

        resolve(&list_circle_members/3)
      end

      @desc "List users blocked by the current user (both ghosted and silenced), newest account id first"
      field :blocked_users, list_of(:user) do
        arg(:limit, :integer)
        @desc "Only accounts with an id older than this one"
        arg(:after, :id)
        @desc "Only accounts with an id newer than this one"
        arg(:before, :id)
        resolve(&list_blocked_users/3)
      end

      @desc "List users muted/silenced by the current user, newest account id first"
      field :muted_users, list_of(:user) do
        @desc "Leave out users who are also ghosted (fully blocked), as Mastodon keeps mutes and blocks apart"
        arg(:exclude_blocked, :boolean, default_value: false)
        arg(:limit, :integer)
        @desc "Only accounts with an id older than this one"
        arg(:after, :id)
        @desc "Only accounts with an id newer than this one"
        arg(:before, :id)
        resolve(&list_muted_users/3)
      end
    end

    object :boundaries_mutations do
      @desc "Create a new circle"
      field :create_circle, :circle do
        arg(:circle, non_null(:circle_input))

        resolve(&create_circle/2)
      end

      @desc "Update a circle"
      field :update_circle, :circle do
        arg(:id, non_null(:id))
        arg(:circle, non_null(:circle_input))

        resolve(&update_circle/2)
      end

      @desc "Delete a circle"
      field :delete_circle, :boolean do
        arg(:id, non_null(:id))

        resolve(&delete_circle/2)
      end

      @desc "Add accounts to a circle"
      field :add_to_circle, :boolean do
        arg(:circle_id, non_null(:id))
        arg(:subject_ids, non_null(list_of(non_null(:id))))

        resolve(&add_to_circle/2)
      end

      @desc "Remove accounts from a circle"
      field :remove_from_circle, :boolean do
        arg(:circle_id, non_null(:id))
        arg(:subject_ids, non_null(list_of(non_null(:id))))

        resolve(&remove_from_circle/2)
      end

      @desc "Block a user (ghost + silence them)"
      field :block_user, :user do
        arg(:id, non_null(:id))

        resolve(&block_user/2)
      end

      @desc "Unblock a user"
      field :unblock_user, :user do
        arg(:id, non_null(:id))

        resolve(&unblock_user/2)
      end

      @desc "Mute/silence a user (hide their content from you)"
      field :mute_user, :user do
        arg(:id, non_null(:id))

        resolve(&mute_user/2)
      end

      @desc "Unmute/unsilence a user"
      field :unmute_user, :user do
        arg(:id, non_null(:id))

        resolve(&unmute_user/2)
      end
    end

    defp boundaries_config(args, _info) do
      ctx = args[:context] || "group"

      # These context fns re-localise the config's `l/1` display strings for the current locale
      # (config is evaluated once at boot under the default locale).
      classify_boundaries = maybe_module(Bonfire.Classify.Boundaries)

      preset_order =
        if classify_boundaries, do: classify_boundaries.group_preset_order(), else: []

      toggles = if classify_boundaries, do: classify_boundaries.layer2_toggles(), else: []
      preset_dimensions = Bonfire.Boundaries.Presets.preset_dimensions()

      dim_keys = [:membership, :visibility, :participation, :default_content_visibility]

      presets =
        for id <- preset_order,
            preset = Bonfire.Boundaries.Presets.group_preset_meta(id),
            not is_nil(preset) do
          dimensions =
            for dim <- dim_keys, slug = preset[dim], not is_nil(slug) do
              %{key: dim, value: slug}
            end

          overrides_locked = preset[:layer2_locked] || []

          %{
            id: id,
            label: preset[:label] || id,
            description: preset[:description],
            icon: preset[:icon],
            dimensions: dimensions,
            overrides_locked: overrides_locked
          }
        end

      overrides =
        for %{key: key} = toggle <- toggles do
          %{
            key: key,
            label: toggle[:label] || key,
            help: toggle[:help]
          }
        end

      dimensions =
        for dim_key <- dim_keys,
            dim_config = Map.get(preset_dimensions, dim_key),
            not is_nil(dim_config) do
          slug_order = dim_config[:slug_order] || []
          opts_map = dim_config[:options] || %{}

          options =
            for slug <- slug_order do
              opt = Map.get(opts_map, slug) || %{}

              %{
                value: slug,
                label: opt[:label] || slug,
                icon: opt[:icon],
                description: opt[:description],
                disabled: opt[:disabled]
              }
            end

          %{
            key: dim_key,
            label: dim_config[:label] || dim_key,
            options: options
          }
        end

      {:ok, %{context: ctx, presets: presets, overrides: overrides, dimensions: dimensions}}
    end

    defp resolve_circle_name(%{named: %{name: name}}, _, _) when is_binary(name), do: {:ok, name}
    defp resolve_circle_name(%{name: name}, _, _) when is_binary(name), do: {:ok, name}
    defp resolve_circle_name(_, _, _), do: {:ok, nil}

    defp resolve_circle_summary(%{extra_info: %{summary: summary}}, _, _) when is_binary(summary),
      do: {:ok, summary}

    defp resolve_circle_summary(%{summary: summary}, _, _) when is_binary(summary),
      do: {:ok, summary}

    defp resolve_circle_summary(_, _, _), do: {:ok, nil}

    defp list_my_circles(_parent, args, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        filter = args[:filter] || %{}

        opts = [
          exclude_stereotypes: Map.get(filter, :exclude_stereotypes, false),
          exclude_built_ins: Map.get(filter, :exclude_built_ins, false),
          preload: [:named, :extra_info]
        ]

        circles = Circles.list_my(user, opts)
        {:ok, circles}
      end
    end

    defp boundary_options(_parent, _args, info) do
      presets =
        for slug <- Presets.preset_order(), meta = Presets.for_preset(slug) do
          preset_option(slug, slug, meta)
        end

      {:ok, presets ++ my_acl_options(GraphQL.current_user(info))}
    end

    defp my_acl_options(nil), do: []

    defp my_acl_options(user) do
      # the same exclusions as the web's audience picker, so the ACLs the system manages (eg. for blocks) aren't offered
      opts = Acls.opts_for_list() ++ [preload: [:named, :extra_info]]
      follows_id = Acls.get_id!(:followed_may_reply)

      for acl <- Acls.list_my(user, opts),
          option = acl_option(acl, e(acl, :stereotyped, :stereotype_id, nil) == follows_id),
          do: option
    end

    # each user has an ACL of their own for the people they follow: the `follows` preset only has a name and description, and grants nothing
    defp acl_option(acl, true),
      do: %{preset_option(id(acl), "follows", Presets.for_preset("follows")) | custom: true}

    defp acl_option(acl, false) do
      name = e(acl, :named, :name, nil) || e(acl, :stereotyped, :named, :name, nil)

      if is_binary(name) and name != "" do
        %{
          id: id(acl),
          label: name,
          description: e(acl, :extra_info, :summary, nil),
          icon: nil,
          custom: true,
          slug: nil
        }
      end
    end

    defp preset_option(id, slug, meta) do
      %{
        id: id,
        label: e(meta, :label, slug),
        description: e(meta, :description, nil),
        icon: e(meta, :icon, nil),
        custom: false,
        slug: slug
      }
    end

    defp get_circle(_parent, %{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, circle} <- Circles.get_for_caretaker(id, user, preload: [:named, :extra_info]) do
        {:ok, circle}
      end
    end

    defp list_circle_members(_parent, %{circle_id: circle_id} = args, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, circle} <- Circles.get_for_caretaker(circle_id, user) do
        opts =
          [
            # the caretaker (the only one who gets here) sees every member
            current_user: user,
            limit: args[:limit] || 40,
            after: args[:after],
            before: args[:before]
          ]
          |> Enum.reject(fn {_, v} -> is_nil(v) end)

        result = Circles.list_members(circle, opts)
        {entries, page_info} = extract_entries_and_page_info(result)

        {:ok,
         %{
           entries: entries,
           page_info: page_info
         }}
      end
    end

    # Handle Paginator.Page struct (has `edges` and `page_info`)
    defp extract_entries_and_page_info(%{edges: edges, page_info: page_info}) do
      page_info_map = %{
        has_next_page: page_info.end_cursor != nil,
        has_previous_page: page_info.start_cursor != nil,
        start_cursor: page_info.start_cursor,
        end_cursor: page_info.end_cursor
      }

      {edges, page_info_map}
    end

    defp extract_entries_and_page_info(%{entries: entries, metadata: metadata}) do
      page_info = %{
        has_next_page: Map.get(metadata, :after) != nil,
        has_previous_page: Map.get(metadata, :before) != nil,
        start_cursor: encode_cursor(List.first(entries)),
        end_cursor: encode_cursor(List.last(entries))
      }

      {entries, page_info}
    end

    defp extract_entries_and_page_info(%{entries: entries}) do
      {entries, %{has_next_page: false, has_previous_page: false}}
    end

    defp extract_entries_and_page_info(list) when is_list(list) do
      {list, %{has_next_page: false, has_previous_page: false}}
    end

    defp extract_entries_and_page_info(_), do: {[], %{}}

    defp encode_cursor(nil), do: nil

    defp encode_cursor(%{id: id}) when is_binary(id) do
      %{{:encircle, :id} => id}
      |> :erlang.term_to_binary()
      |> Base.url_encode64()
    end

    defp encode_cursor(_), do: nil

    defp create_circle(%{circle: %{name: name} = circle_input}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        attrs = %{
          named: %{name: name},
          extra_info: %{summary: Map.get(circle_input, :summary)}
        }

        case Circles.create(user, attrs) do
          {:ok, circle} ->
            circle = Bonfire.Common.Repo.maybe_preload(circle, [:named, :extra_info])
            {:ok, circle}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    defp update_circle(%{id: id, circle: %{name: name} = circle_input}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        attrs = %{
          named: %{name: name},
          extra_info: %{summary: Map.get(circle_input, :summary)}
        }

        case Circles.edit(id, user, attrs) do
          {:ok, circle} ->
            circle = Bonfire.Common.Repo.maybe_preload(circle, [:named, :extra_info])
            {:ok, circle}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end

    defp delete_circle(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, _} <- Circles.delete(id, current_user: user) do
        {:ok, true}
      end
    end

    defp add_to_circle(%{circle_id: circle_id, subject_ids: subject_ids}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, circle} <- Circles.get_for_caretaker(circle_id, user) do
        Circles.add_to_circles(subject_ids, circle, current_user: user)
        |> circle_membership_result("Could not add users to circle")
      end
    end

    defp remove_from_circle(%{circle_id: circle_id, subject_ids: subject_ids}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, circle} <- Circles.get_for_caretaker(circle_id, user) do
        Circles.remove_from_circles(subject_ids, circle, current_user: user)
        |> circle_membership_result("Could not remove users from circle")
      end
    end

    defp circle_membership_result(result, _message) when is_list(result) do
      if Enum.all?(result, &circle_membership_success?/1) do
        {:ok, true}
      else
        {:error, "Could not update circle members"}
      end
    end

    defp circle_membership_result(result, _message) when is_tuple(result) do
      if circle_membership_success?(result) do
        {:ok, true}
      else
        result
      end
    end

    defp circle_membership_result(_result, message), do: {:error, message}

    defp circle_membership_success?({:ok, _}), do: true
    defp circle_membership_success?({count, nil}) when is_integer(count) and count >= 0, do: true
    defp circle_membership_success?(_), do: false

    defp list_blocked_users(_parent, args, info), do: restricted_users(:block, args, info)

    defp list_muted_users(_parent, %{exclude_blocked: true} = args, info),
      do: restricted_users(:mute, args, info)

    # the field's own meaning: everyone silenced, blocked users included
    defp list_muted_users(_parent, args, info), do: restricted_users(:silenced, args, info)

    # a page of ids from `Blocks.restricted_ids/2`, then only those users, in that order
    defp restricted_users(kind, args, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        ids =
          Blocks.restricted_ids(kind,
            current_user: user,
            limit: args[:limit],
            after: args[:after],
            before: args[:before]
          )

        users = if module = maybe_module(Bonfire.Me.Users), do: module.by_ids(ids), else: []
        by_id = Map.new(users, &{&1.id, &1})
        {:ok, Enum.flat_map(ids, &List.wrap(by_id[&1]))}
      end
    end

    defp block_user(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        # one call for both, so one action leaves one `block` record (two calls left a `ghost` and a `silence` one)
        result = Blocks.block(id, :block, current_user: user)

        if blocked?(id, user) do
          case result do
            {:ok, _} ->
              :ok

            _ ->
              warn(
                result,
                "blockUser reached the desired final state with a failed operation result"
              )
          end

          if module = maybe_module(Bonfire.Me.Users), do: module.by_id(id)
        else
          {:error, "Could not block user"}
        end
      end
    end

    defp unblock_user(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        ghost_result = Blocks.unblock(id, :ghost, current_user: user)
        silence_result = Blocks.unblock(id, :silence, current_user: user)

        if not blocked?(id, user) do
          case {ghost_result, silence_result} do
            {{:ok, _}, {:ok, _}} ->
              :ok

            _ ->
              warn(
                {ghost_result, silence_result},
                "unblockUser reached the desired final state with partial operation results"
              )
          end

          if module = maybe_module(Bonfire.Me.Users), do: module.by_id(id)
        else
          {:error, "Could not unblock user"}
        end
      end
    end

    defp mute_user(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           # :silence block_type = mute only
           {:ok, _} <- Blocks.block(id, :silence, current_user: user) do
        if module = maybe_module(Bonfire.Me.Users), do: module.by_id(id)
      end
    end

    defp unmute_user(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           # :silence block_type = unmute only
           {:ok, _} <- Blocks.unblock(id, :silence, current_user: user) do
        if module = maybe_module(Bonfire.Me.Users), do: module.by_id(id)
      end
    end

    defp blocked?(id, user) do
      Blocks.is_blocked?(id, :ghost, current_user: user) and
        Blocks.is_blocked?(id, :silence, current_user: user)
    end
  end
end
