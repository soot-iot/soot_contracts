defmodule SootContracts.Domain do
  @moduledoc """
  Ash domain of the `BundleRow` resource. A host's own bundle-row
  resource (see `SootContracts.Resource.BundleRow`) names this domain
  too; `allow_unregistered? true` lets it.
  """

  # validate_config_inclusion?: false — this domain ships in a library;
  # the host app may not list it under :ash_domains in its own config.
  use Ash.Domain, otp_app: :soot_contracts, validate_config_inclusion?: false

  resources do
    allow_unregistered? true

    resource SootContracts.BundleRow
  end
end
