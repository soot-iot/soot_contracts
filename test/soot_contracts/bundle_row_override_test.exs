defmodule SootContracts.BundleRowOverrideTest do
  @moduledoc """
  `config :soot_contracts, bundle_row: MyApp.BundleRow` swaps the
  resource everything reads and writes: the publisher, the plug and the
  mix tasks.
  """
  use ExUnit.Case, async: false
  import Plug.Test

  alias SootContracts.{Bundle, Publisher}
  alias SootContracts.Plug.WellKnown
  alias SootContracts.Test.Fixtures.Device
  alias SootContracts.Test.Helpers

  defmodule HostBundleRow do
    @moduledoc false

    use Ash.Resource,
      otp_app: :soot_contracts,
      domain: SootContracts.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [SootContracts.Resource.BundleRow],
      fragments: [SootContracts.DefaultPolicies.BundleRow]

    ets do
      private? false
    end
  end

  setup do
    Helpers.reset_ets!()

    try do
      :ets.delete_all_objects(HostBundleRow)
    rescue
      _ -> :ok
    end

    Application.put_env(:soot_contracts, :bundle_row, HostBundleRow)
    on_exit(fn -> Application.delete_env(:soot_contracts, :bundle_row) end)

    {:ok, ca: Helpers.fresh_ca!()}
  end

  test "bundle_row/0 returns the configured module" do
    assert SootContracts.bundle_row() == HostBundleRow
  end

  test "publisher, plug and tasks use the configured resource", %{ca: ca} do
    row =
      Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca])
      |> Bundle.sign(ca)
      |> Publisher.publish!(ca)

    assert %HostBundleRow{status: :current} = row
    assert %HostBundleRow{} = Publisher.current()
    assert {:ok, []} = Ash.read(SootContracts.BundleRow, authorize?: false)

    conn = WellKnown.call(conn(:get, "/.well-known/soot/contract"), WellKnown.init([]))
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["fingerprint"] == row.fingerprint

    Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", ca.name, "--crl-url", "https://c/crl"])
    assert %HostBundleRow{version: 2} = second = Publisher.current()

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Soot.Contracts.Diff.run(["--before", row.fingerprint])
      end)

    assert %{"after" => after_fp, "added" => ["pki/crl_url.txt"]} = Jason.decode!(output)
    assert after_fp == second.fingerprint
  end

  test "the configured resource carries the default policies" do
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(HostBundleRow)
  end
end
