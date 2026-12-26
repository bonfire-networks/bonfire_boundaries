defmodule Bonfire.Boundaries.GrantsUniqueIndexTest do
  @moduledoc """
  There is one grant for each ACL, subject and verb. The unique index that keeps it so starts with the subject, so that deleting something finds the grants to it without reading the whole table (8 GB and 3.8 s for each delete on a big instance).
  """
  use Bonfire.Boundaries.DataCase, async: true
  @moduletag :backend

  import Ecto.Query

  alias Bonfire.Boundaries.Acls
  alias Bonfire.Boundaries.Grants
  alias Bonfire.Boundaries.Verbs
  alias Bonfire.Data.AccessControl.Grant

  setup do
    me = Bonfire.Me.Fake.fake_user!()
    subject = Bonfire.Me.Fake.fake_user!()
    {:ok, acl} = Acls.simple_create(me, "unique grants")

    {:ok, attrs: %{acl_id: acl.id, subject_id: subject.id, verb_id: Verbs.get_id!(:read)}}
  end

  defp values(attrs) do
    from(g in Grant,
      where:
        g.acl_id == ^attrs.acl_id and g.subject_id == ^attrs.subject_id and
          g.verb_id == ^attrs.verb_id,
      select: g.value
    )
    |> repo().all()
  end

  test "the table has one unique index besides its primary key, valid and starting with the subject" do
    %{rows: rows} =
      repo().query!("""
      SELECT i.indisvalid, pg_get_indexdef(i.indexrelid)
      FROM pg_index i
      WHERE i.indrelid = 'bonfire_data_access_control_grant'::regclass
      AND i.indisunique AND NOT i.indisprimary
      """)

    assert [[true, definition]] = rows
    assert definition =~ "(subject_id, acl_id, verb_id)"
  end

  test "a second grant for the same ACL, subject and verb is refused with an error on the changeset",
       %{attrs: attrs} do
    insert = fn value ->
      %Grant{} |> Grant.changeset(Map.put(attrs, :value, value)) |> repo().insert()
    end

    assert {:ok, _} = insert.(true)
    assert {:error, %Ecto.Changeset{valid?: false}} = insert.(false)
  end

  test "setting a grant again replaces its value", %{attrs: attrs} do
    for value <- [true, false] do
      assert {:ok, _} = Grants.upsert_or_delete(Map.put(attrs, :value, value), nil)
      assert values(attrs) == [value]
    end
  end
end
