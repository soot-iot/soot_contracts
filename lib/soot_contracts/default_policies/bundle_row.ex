defmodule SootContracts.DefaultPolicies.BundleRow do
  @moduledoc """
  Default policies of a `BundleRow` resource, as a `Spark.Dsl.Fragment`.

  `SootContracts.BundleRow` and the module `mix soot_contracts.install`
  generates both pull their policies from here, so there is exactly one
  definition:

      use Ash.Resource,
        domain: SootContracts.Domain,
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootContracts.Resource.BundleRow],
        fragments: [SootContracts.DefaultPolicies.BundleRow]

  ## Who may do what

  A call without an actor is forbidden.

  | Actor | Access |
  | --- | --- |
  | Admin (`role: :admin`) | Every action. Bundle rows are global, not tenant-scoped. |
  | `SootContracts.Actors.system(:publisher)` | Every action. Used by `SootContracts.Publisher`. |
  | `SootContracts.Actors.system(:public_reader)` | Read actions only. Used by `SootContracts.Plug.WellKnown` and `mix soot.contracts.diff`. |
  | Anything else, including device actors | Nothing. Devices get bundles through the plug, which reads as `:public_reader`. |

  A `policies` block in the resource itself adds to these. To replace
  them, drop the fragment from `fragments:` and write the whole
  `policies` block in the resource; keep
  `authorizers: [Ash.Policy.Authorizer]`, because a resource without an
  authorizer is not protected at all.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    authorizers: [Ash.Policy.Authorizer]

  policies do
    bypass actor_attribute_equals(:role, :admin) do
      authorize_if always()
    end

    policy action_type(:read) do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :publisher)
      authorize_if actor_attribute_equals(:part, :public_reader)
    end

    policy action_type([:create, :update, :destroy]) do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :publisher)
    end
  end
end
