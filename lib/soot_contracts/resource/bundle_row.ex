defmodule SootContracts.Resource.BundleRow do
  @moduledoc """
  `Ash.Resource` extension that injects the bundle-row schema into a
  resource module:

    * attributes `id`, `fingerprint`, `version`, `manifest`, `assets`,
      `status` (`:current | :superseded | :retired`), timestamps;
    * identity `unique_fingerprint`;
    * `belongs_to :signed_by_ca`;
    * actions `create`, `read`, `destroy`, `supersede`, `retire`,
      `reinstate`, `get_by_fingerprint`, `current`, each with a code
      interface function of the same name.

  Anything the resource already declares under the same name is left
  alone, so a host can replace a single attribute or action.

  The `:signed_by_ca` relationship points at
  `AshPki.CertificateAuthority` unless the resource says otherwise:

      defmodule MyApp.BundleRow do
        use Ash.Resource,
          otp_app: :my_app,
          domain: MyApp.Contracts,
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [SootContracts.Resource.BundleRow],
          fragments: [SootContracts.DefaultPolicies.BundleRow]

        postgres do
          table "bundle_rows"
          repo MyApp.Repo
        end

        soot_contracts do
          certificate_authority MyApp.CertificateAuthority
        end
      end

  List the resource in a domain of your own (`MyApp.Contracts` above)
  that is in your app's `:ash_domains`: `mix ash.codegen` only creates
  tables for resources it finds that way. Then register the module with
  `config :soot_contracts, bundle_row: MyApp.BundleRow`.
  `mix soot_contracts.install` does all of this.
  """

  @soot_contracts %Spark.Dsl.Section{
    name: :soot_contracts,
    describe: """
    Sibling-resource references for this BundleRow resource.
    """,
    schema: [
      certificate_authority: [
        type: :atom,
        default: AshPki.CertificateAuthority,
        doc: "The `CertificateAuthority` resource that signs bundles."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@soot_contracts],
    transformers: [SootContracts.Resource.BundleRow.Transformers.Inject]
end
