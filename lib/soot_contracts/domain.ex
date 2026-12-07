defmodule SootContracts.Domain do
  @moduledoc """
  Ash domain of the library's ETS-backed `SootContracts.BundleRow`.

  A host's own bundle-row resource belongs in a domain of the host
  (`mix soot_contracts.install` generates `<App>.Contracts`) so that
  `mix ash.codegen` sees it. `allow_unregistered? true` remains so a
  resource may also name this domain directly, which is enough for tests
  and ETS-backed setups but gets no migrations.
  """

  # validate_config_inclusion?: false — this domain ships in a library;
  # the host app may not list it under :ash_domains in its own config.
  use Ash.Domain, otp_app: :soot_contracts, validate_config_inclusion?: false

  resources do
    allow_unregistered? true

    resource SootContracts.BundleRow
  end
end
