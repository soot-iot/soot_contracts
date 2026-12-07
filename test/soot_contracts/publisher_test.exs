defmodule SootContracts.PublisherTest do
  use ExUnit.Case, async: false

  alias SootContracts.{Bundle, BundleRow, Publisher}
  alias SootContracts.Test.Fixtures.Device
  alias SootContracts.Test.Helpers

  setup do
    Helpers.reset_ets!()
    {:ok, ca: Helpers.fresh_ca!()}
  end

  test "publish! persists a row and marks it current", %{ca: ca} do
    bundle =
      Bundle.assemble(
        mqtt_resources: [Device],
        trust_chain: [ca],
        generated_at: ~U[2026-04-26 12:00:00Z]
      )
      |> Bundle.sign(ca)

    row = Publisher.publish!(bundle, ca)

    assert row.fingerprint == bundle.manifest.fingerprint
    assert row.version == 1
    assert row.status == :current
    assert row.signed_by_ca_id == ca.id
  end

  test "publish! is idempotent on fingerprint", %{ca: ca} do
    bundle =
      Bundle.assemble(
        mqtt_resources: [Device],
        trust_chain: [ca],
        generated_at: ~U[2026-04-26 12:00:00Z]
      )
      |> Bundle.sign(ca)

    a = Publisher.publish!(bundle, ca)
    b = Publisher.publish!(bundle, ca)

    assert a.id == b.id
  end

  test "a new fingerprint supersedes the previous current", %{ca: ca} do
    first =
      Bundle.assemble(
        mqtt_resources: [Device],
        trust_chain: [ca],
        generated_at: ~U[2026-04-26 12:00:00Z]
      )
      |> Bundle.sign(ca)
      |> Publisher.publish!(ca)

    second =
      Bundle.assemble(
        mqtt_resources: [Device],
        trust_chain: [ca],
        crl_url: "https://crl.example.com/root.crl",
        generated_at: ~U[2026-04-26 13:00:00Z]
      )
      |> Bundle.sign(ca)
      |> Publisher.publish!(ca)

    assert second.version == 2

    {:ok, refreshed_first} = Ash.get(BundleRow, first.id, authorize?: false)
    assert refreshed_first.status == :superseded

    assert Publisher.current().id == second.id
  end

  test "re-publishing an earlier fingerprint makes that row current again", %{ca: ca} do
    build = fn crl_url ->
      Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca], crl_url: crl_url)
      |> Bundle.sign(ca)
    end

    first = Publisher.publish!(build.(nil), ca)
    second = Publisher.publish!(build.("https://crl.example.com/root.crl"), ca)
    assert Publisher.current().id == second.id

    # Roll back: same inputs as the first bundle, so the same fingerprint.
    rolled_back = Publisher.publish!(build.(nil), ca)

    assert rolled_back.id == first.id
    assert rolled_back.status == :current
    assert rolled_back.version == 1
    assert rolled_back.manifest == first.manifest
    assert Publisher.current().id == first.id

    {:ok, refreshed_second} = Ash.get(BundleRow, second.id, authorize?: false)
    assert refreshed_second.status == :superseded

    {:ok, rows} = Ash.read(BundleRow, authorize?: false)
    assert Enum.count(rows, &(&1.status == :current)) == 1

    third = Publisher.publish!(build.("https://crl.example.com/other.crl"), ca)
    assert third.version == 3
  end

  test "re-publishing a retired fingerprint reinstates it", %{ca: ca} do
    bundle = Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca]) |> Bundle.sign(ca)

    row = Publisher.publish!(bundle, ca)
    {:ok, _} = BundleRow.retire(row, authorize?: false)
    assert Publisher.current() == nil

    assert %{status: :current, id: id} = Publisher.publish!(bundle, ca)
    assert id == row.id
  end

  test "publish! refuses an unsigned bundle", %{ca: ca} do
    bundle = Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca])

    assert_raise ArgumentError, ~r/does not verify: :unsigned_bundle/, fn ->
      Publisher.publish!(bundle, ca)
    end

    assert Publisher.current() == nil
  end

  test "publish! refuses a bundle signed by a different CA than the one named", %{ca: ca} do
    other = Helpers.fresh_ca!("other-root")
    bundle = Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca]) |> Bundle.sign(other)

    assert_raise ArgumentError, ~r/:invalid_signature/, fn -> Publisher.publish!(bundle, ca) end
  end

  test "publish! refuses a bundle whose assets were changed after signing", %{ca: ca} do
    bundle = Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca]) |> Bundle.sign(ca)
    tampered = put_in(bundle.assets["topics.json"], "{}\n")

    assert_raise ArgumentError, ~r/asset_mismatch/, fn -> Publisher.publish!(tampered, ca) end
  end

  test "current/0 returns nil before any publish" do
    assert Publisher.current() == nil
  end
end
