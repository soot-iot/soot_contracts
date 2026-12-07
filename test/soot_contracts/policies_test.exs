defmodule SootContracts.PoliciesTest do
  @moduledoc """
  Boundary tests for the default `policies` block on
  `SootContracts.BundleRow`.
  """

  use ExUnit.Case, async: false

  alias SootContracts.{Actors, Bundle, BundleRow, Publisher}
  alias SootContracts.Test.Fixtures.Device
  alias SootContracts.Test.Helpers

  setup do
    Helpers.reset_ets!()
    ca = Helpers.fresh_ca!()

    bundle =
      Bundle.assemble(
        mqtt_resources: [Device],
        trust_chain: [ca],
        generated_at: ~U[2026-04-26 12:00:00Z]
      )
      |> Bundle.sign(ca)

    row = Publisher.publish!(bundle, ca)
    {:ok, row: row}
  end

  test ":publisher can read", %{row: row} do
    assert {:ok, ^row} = Ash.get(BundleRow, row.id, actor: Actors.system(:publisher))
  end

  test ":public_reader can read", %{row: row} do
    assert {:ok, ^row} = Ash.get(BundleRow, row.id, actor: Actors.system(:public_reader))
  end

  test "no actor is forbidden", %{row: row} do
    assert {:error, %Ash.Error.Forbidden{}} = Ash.get(BundleRow, row.id)
  end

  test "non-System actor is forbidden", %{row: row} do
    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.get(BundleRow, row.id, actor: %{type: :user})
  end

  test "System actor with an unknown :part is forbidden", %{row: row} do
    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.get(BundleRow, row.id, actor: %SootContracts.Actors.System{part: :stranger})
  end

  test ":public_reader cannot change or delete rows", %{row: row} do
    reader = Actors.system(:public_reader)

    assert {:error, %Ash.Error.Forbidden{}} = BundleRow.retire(row, actor: reader)
    assert {:error, %Ash.Error.Forbidden{}} = BundleRow.supersede(row, actor: reader)
    assert {:error, %Ash.Error.Forbidden{}} = BundleRow.reinstate(row, actor: reader)
    assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(row, actor: reader)

    assert {:error, %Ash.Error.Forbidden{}} =
             BundleRow.create("fp-x", 9, %{}, %{}, row.signed_by_ca_id, actor: reader)
  end

  test ":publisher can change rows", %{row: row} do
    publisher = Actors.system(:publisher)

    assert {:ok, %{status: :retired} = retired} = BundleRow.retire(row, actor: publisher)
    assert {:ok, %{status: :current}} = BundleRow.reinstate(retired, actor: publisher)
  end

  test "admin can change rows", %{row: row} do
    assert {:ok, %{status: :retired}} = BundleRow.retire(row, actor: Actors.admin())
  end

  test "admin can read", %{row: row} do
    assert {:ok, ^row} = Ash.get(BundleRow, row.id, actor: Actors.admin())
  end
end
