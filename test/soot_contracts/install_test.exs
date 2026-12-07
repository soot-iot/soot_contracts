defmodule Mix.Tasks.SootContracts.InstallTest do
  use ExUnit.Case, async: false

  import Igniter.Test

  # Igniter evaluates the consumer project's `config/config.exs` into
  # the live `Application` env so installer steps can inspect it. That
  # means our "register the BundleRow module" step leaks
  # `Test.BundleRow` into the soot_contracts app env for the rest of
  # this test run, which can break any subsequent test that resolves
  # `SootContracts.bundle_row()` via config. Snapshot the relevant
  # keys before each test and restore on exit.
  setup do
    keys = [
      :bundle_row,
      :output_dir
    ]

    snapshot =
      for key <- keys,
          {:ok, value} <- [Application.fetch_env(:soot_contracts, key)],
          do: {key, value}

    on_exit(fn ->
      for key <- keys do
        Application.delete_env(:soot_contracts, key)
      end

      for {key, value} <- snapshot do
        Application.put_env(:soot_contracts, key, value)
      end
    end)

    :ok
  end

  defp generated_source(igniter, path) do
    source = igniter.rewrite.sources[path]

    assert source,
           "expected #{inspect(path)} to have been generated, but it was not. " <>
             "Created files: #{inspect(Map.keys(igniter.rewrite.sources))}"

    Rewrite.Source.get(source, :content)
  end

  defp generated_router(igniter) do
    Rewrite.Source.get(igniter.rewrite.sources["lib/test_web/router.ex"], :content)
  end

  defp project_with_router(extra_files \\ %{}) do
    test_project(
      files:
        Map.merge(extra_files, %{
          "lib/test_web/router.ex" => """
          defmodule TestWeb.Router do
            use Phoenix.Router

            pipeline :device_mtls do
              plug AshPki.Plug.MTLS, require_known_certificate: true
            end

            scope "/" do
              pipe_through :device_mtls

              forward "/enroll", SootCore.Plug.Enroll
            end
          end
          """,
          "lib/test_web.ex" => """
          defmodule TestWeb do
            def router do
              quote do
                use Phoenix.Router
              end
            end
          end
          """
        })
    )
  end

  describe "info/2" do
    test "exposes the documented option schema" do
      info = Mix.Tasks.SootContracts.Install.info([], nil)
      assert info.group == :soot
      assert info.schema == [yes: :boolean]
      assert info.aliases == [y: :yes]
    end
  end

  describe "composed by an umbrella installer" do
    test "ignores flags meant for other installers" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", ["--example", "--yes"])

      assert igniter.issues == []
      assert Enum.any?(igniter.notices, &(&1 =~ "soot_contracts installed"))
    end
  end

  describe "info/2 composes" do
    test "composes ash_postgres.install" do
      info = Mix.Tasks.SootContracts.Install.info([], nil)
      assert info.composes == ["ash_postgres.install"]
    end

    test "has igniter.install fetch ash_postgres first" do
      info = Mix.Tasks.SootContracts.Install.info([], nil)
      assert [{:ash_postgres, _}] = info.installs
    end
  end

  describe "codegen" do
    defp queued_codegen(igniter) do
      for {"ash.codegen", args} <- igniter.tasks, do: args
    end

    test "queues one codegen named after this installer" do
      igniter = Igniter.compose_task(project_with_router(), "soot_contracts.install", [])
      assert queued_codegen(igniter) == [["install_soot_contracts"]]
    end

    test "takes the `initialize` of ash_postgres.install out and stands in for earlier names" do
      igniter =
        project_with_router()
        |> Igniter.add_task("ash.codegen", ["initialize_and_install_ash_pki"])
        |> Igniter.compose_task("soot_contracts.install", [])

      assert queued_codegen(igniter) == [["install_soot_contracts"]]
    end

    test "running it again queues nothing, and leaves what others queued" do
      installed =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])
        |> apply_igniter!()

      assert installed |> Igniter.compose_task("soot_contracts.install", []) |> queued_codegen() ==
               []

      assert installed
             |> Igniter.add_task("ash.codegen", ["initialize"])
             |> Igniter.add_task("ash.codegen", ["install_other"])
             |> Igniter.compose_task("soot_contracts.install", [])
             |> queued_codegen() == [["install_other"]]
    end

    test "generating the resource when a migration already carries the name: a suffix" do
      queued = fn names ->
        names
        |> Map.new(&{"priv/repo/migrations/#{&1}.exs", "# migration\n"})
        |> project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])
        |> queued_codegen()
      end

      assert queued.(["20260101000000_install_soot_contracts_extensions_1"]) ==
               [["install_soot_contracts"]]

      assert queued.(["20260101000001_install_soot_contracts"]) == [["install_soot_contracts_2"]]

      assert queued.([
               "20260101000001_install_soot_contracts",
               "20260201000000_install_soot_contracts_2"
             ]) == [["install_soot_contracts_3"]]
    end
  end

  describe "domain registration" do
    test "generates the app's Contracts domain listing the BundleRow" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      content = generated_source(result, "lib/test/contracts.ex")

      assert content =~ "defmodule Test.Contracts"
      assert content =~ "use Ash.Domain, otp_app: :test"
      assert content =~ "resource(Test.BundleRow)"
    end

    test "registers that domain, not the library's, in the app's :ash_domains" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "ash_domains: [Test.Contracts]"
      refute diff =~ "SootContracts.Domain"
    end

    test "running the installer twice does not churn the domain" do
      project_with_router()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> assert_unchanged("lib/test/contracts.ex")
    end
  end

  describe "formatter wiring" do
    test "imports the soot_contracts formatter rules" do
      project_with_router()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> assert_has_patch(".formatter.exs", """
      + |  import_deps: [:soot_contracts]
      """)
    end
  end

  describe "config wiring" do
    test "sets config :ash, default_string_length_count: :codepoints" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      assert diff(result, only: "config/config.exs") =~ "default_string_length_count: :codepoints"
    end

    test "sets :soot_contracts, :output_dir to priv/contracts" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ ":soot_contracts"
      assert diff =~ "output_dir:"
      assert diff =~ "priv/contracts"
    end
  end

  describe "contracts output directory" do
    test "creates priv/contracts/.gitkeep, with content (Igniter writes no empty file)" do
      igniter = Igniter.compose_task(project_with_router(), "soot_contracts.install", [])

      assert_creates(igniter, "priv/contracts/.gitkeep")
      assert generated_source(igniter, "priv/contracts/.gitkeep") =~ "soot.contracts.build"
    end
  end

  describe "router mount" do
    test "adds /.well-known/soot/contract forward to the :device_mtls scope" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      diff = diff(result, only: "lib/test_web/router.ex")
      assert diff =~ "/.well-known/soot/contract"
      assert diff =~ "SootContracts.Plug.WellKnown"

      router = generated_router(result)

      assert router =~
               ~r/pipe_through\(?:? ?\[?:device_mtls.*forward\(?\s*"\/\.well-known\/soot\/contract", SootContracts\.Plug\.WellKnown/s
    end

    test "warns when no router exists" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_contracts.install", [])

      assert Enum.any?(igniter.warnings, &(&1 =~ "No Phoenix router"))
      assert Enum.any?(igniter.notices, &(&1 =~ "soot_contracts installed"))
      assert Enum.any?(igniter.notices, &(&1 =~ "is NOT mounted"))
    end

    test "the notice says the endpoint is mounted when it is" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "is mounted in the router scope"))
      refute Enum.any?(igniter.notices, &(&1 =~ "NOT mounted"))
    end
  end

  describe "idempotency" do
    test "re-running the installer leaves the formatter untouched" do
      project_with_router()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> assert_unchanged(".formatter.exs")
    end

    test "re-running the installer leaves the router untouched" do
      project_with_router()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> assert_unchanged("lib/test_web/router.ex")
    end
  end

  describe "next-steps notice" do
    test "always emits a soot_contracts installed notice" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "soot_contracts installed"))
    end

    test "notice mentions the contract output dir" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "priv/contracts/current"))
    end

    test "notice mentions the generated AshPostgres-backed BundleRow" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "AshPostgres-backed"))
      assert Enum.any?(igniter.notices, &(&1 =~ "BundleRow"))
    end

    test "notice shows a build command with the required flag" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "mix soot.contracts.build --signing-ca"))
    end

    test "notice mentions the codegen it ran and ash.setup" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "mix ash.codegen install_soot_contracts"))
      assert Enum.any?(igniter.notices, &(&1 =~ "mix ash.setup"))
    end
  end

  describe "AshPostgres consumer resources" do
    @resource_path "lib/test/bundle_row.ex"

    test "generates the BundleRow consumer resource module under lib/<app>/" do
      project_with_router()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> assert_creates(@resource_path)
    end

    test "BundleRow module wires AshPostgres + the SootContracts.Resource.BundleRow extension" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      content = generated_source(result, @resource_path)

      assert content =~ "defmodule Test.BundleRow"
      assert content =~ "use Ash.Resource"
      assert content =~ "otp_app: :test"
      assert content =~ "domain: Test.Contracts"
      assert content =~ "data_layer: AshPostgres.DataLayer"
      assert content =~ "extensions: [SootContracts.Resource.BundleRow]"
      assert content =~ ~s|table("bundle_rows")|
      assert content =~ "repo(Test.Repo)"
    end

    test "BundleRow module takes its policies from the library's fragment" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      content = generated_source(result, @resource_path)

      assert content =~ "authorizers: [Ash.Policy.Authorizer]"
      assert content =~ "fragments: [SootContracts.DefaultPolicies.BundleRow]"
      refute content =~ "policies do"
    end

    test "points :signed_by_ca at the host's CertificateAuthority when there is one" do
      result =
        test_project(
          files: %{
            "lib/test/certificate_authority.ex" => """
            defmodule Test.CertificateAuthority do
            end
            """
          }
        )
        |> Igniter.compose_task("soot_contracts.install", [])

      content = generated_source(result, @resource_path)

      assert content =~ "soot_contracts do"
      assert content =~ "certificate_authority(Test.CertificateAuthority)"
    end

    test "leaves :signed_by_ca on the library default without a host CertificateAuthority" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      content = generated_source(result, @resource_path)

      refute content =~ "soot_contracts do"
      refute content =~ "Test.CertificateAuthority"
    end

    test "the generated module compiles and behaves like the library default" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      # AshPostgres is not a dependency of this library; swap the data
      # layer and keep everything else the installer wrote.
      source =
        result
        |> generated_source(@resource_path)
        |> String.replace("defmodule Test.BundleRow", "defmodule InstallTest.BundleRow")
        |> String.replace("domain: Test.Contracts", "domain: SootContracts.Domain")
        |> String.replace("AshPostgres.DataLayer", "Ash.DataLayer.Ets")
        |> String.replace(~r/postgres do.*?end\n/s, "")

      modules = source |> Code.compile_string() |> Enum.map(&elem(&1, 0))
      assert InstallTest.BundleRow in modules

      actions = InstallTest.BundleRow |> Ash.Resource.Info.actions() |> Enum.map(& &1.name)
      assert :reinstate in actions
      assert :get_by_fingerprint in actions

      assert Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(InstallTest.BundleRow)

      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(InstallTest.BundleRow)

      assert {:ok, []} =
               Ash.read(InstallTest.BundleRow,
                 actor: SootContracts.Actors.system(:public_reader)
               )
    end

    test "registers Test.BundleRow in config/config.exs under :soot_contracts" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_contracts.install", [])

      diff = diff(result, only: "config/config.exs")

      assert diff =~ "bundle_row: Test.BundleRow"
    end

    test "running the installer twice does not churn lib/test/bundle_row.ex" do
      project_with_router()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> assert_unchanged(@resource_path)
    end

    test "running the installer twice does not churn config/config.exs" do
      project_with_router()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_contracts.install", [])
      |> assert_unchanged("config/config.exs")
    end
  end
end
