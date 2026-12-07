defmodule SootContracts do
  @moduledoc """
  Contract bundles: the device's read-only view of what the backend
  declares.

  A bundle is a signed manifest plus text assets: the MQTT topics,
  commands and shadows declared with `ash_mqtt`, the telemetry stream
  schemas declared with `soot_telemetry`, and the CA certificates a
  device should trust. Devices fetch it over mTLS from
  `/.well-known/soot/contract`.

    * `SootContracts.Bundle` — assemble, sign and verify a bundle.
    * `SootContracts.Sources` — what goes into each asset.
    * `SootContracts.Publisher` — store a signed bundle and make it
      current.
    * `SootContracts.Plug.WellKnown` — serve published bundles.
    * `SootContracts.Diff` — compare two bundles.
    * `mix soot.contracts.build`, `mix soot.contracts.diff`,
      `mix soot_contracts.install`.

  ## Configuration

      config :soot_contracts,
        # The BundleRow resource to store bundles in. Default:
        # SootContracts.BundleRow (ETS). See SootContracts.Resource.BundleRow.
        bundle_row: MyApp.BundleRow,
        # `mix soot.contracts.build` writes the published bundle to
        # <output_dir>/current. Default: unset, nothing is written.
        output_dir: "priv/contracts"
  """

  @doc "Configured `BundleRow` resource module."
  @spec bundle_row() :: module()
  def bundle_row,
    do: Application.get_env(:soot_contracts, :bundle_row, SootContracts.BundleRow)
end
