defmodule SootContracts.MixTasksTest do
  use ExUnit.Case, async: false

  alias SootContracts.{Bundle, Publisher}
  alias SootContracts.Test.Fixtures.{Device, DeviceShadow, Vibration}
  alias SootContracts.Test.Helpers

  @tmp Path.join(System.tmp_dir!(), "soot_contracts_mix_test")

  setup do
    File.rm_rf!(@tmp)
    File.mkdir_p!(@tmp)
    Helpers.reset_ets!()
    on_exit(fn -> File.rm_rf!(@tmp) end)
    {:ok, ca: Helpers.fresh_ca!()}
  end

  describe "mix soot.contracts.build" do
    test "publishes the bundle and writes assets to disk", %{ca: ca} do
      out = Path.join(@tmp, "current")

      Mix.Tasks.Soot.Contracts.Build.run([
        "--signing-ca",
        ca.name,
        "--mqtt",
        "SootContracts.Test.Fixtures.Device",
        "--mqtt",
        "SootContracts.Test.Fixtures.DeviceShadow",
        "--stream",
        "SootContracts.Test.Fixtures.Vibration",
        "--out",
        out
      ])

      assert Publisher.current() != nil
      assert File.exists?(Path.join(out, "manifest.json"))
      assert File.exists?(Path.join(out, "topics.json"))
      assert File.exists?(Path.join(out, "streams/vibration.json"))
      assert File.exists?(Path.join(out, "pki/trust_chain.pem"))
    end

    test "without --stream and --mqtt it bundles what the application declares", %{ca: ca} do
      domains = Application.get_env(:soot_contracts, :ash_domains)

      Application.put_env(
        :soot_contracts,
        :ash_domains,
        domains ++ [SootContracts.Test.Fixtures.Domain]
      )

      Application.put_env(:soot_telemetry, :streams, [Vibration])

      on_exit(fn ->
        Application.put_env(:soot_contracts, :ash_domains, domains)
        Application.delete_env(:soot_telemetry, :streams)
      end)

      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", ca.name])

      assert_received {:mix_shell, :info, ["    streams: SootContracts.Test.Fixtures.Vibration"]}
      assert_received {:mix_shell, :info, ["    mqtt:    " <> mqtt]}
      assert mqtt =~ inspect(Device)
      assert mqtt =~ inspect(DeviceShadow)

      assets = Publisher.current().assets
      assert Map.has_key?(assets, "streams/vibration.json")
      assert Jason.decode!(assets["topics.json"]) |> Map.has_key?(inspect(Device))

      # Naming one kind replaces what is found for that kind only...
      Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", ca.name, "--mqtt", inspect(Device)])
      assert_received {:mix_shell, :info, ["    streams: SootContracts.Test.Fixtures.Vibration"]}
      assert_received {:mix_shell, :info, ["    mqtt:    SootContracts.Test.Fixtures.Device"]}

      # ...and --no-discover leaves only what is named.
      Mix.Tasks.Soot.Contracts.Build.run([
        "--signing-ca",
        ca.name,
        "--no-discover",
        "--mqtt",
        inspect(Device)
      ])

      assert_received {:mix_shell, :info, ["    streams: (none)"]}
      refute Map.has_key?(Publisher.current().assets, "streams/vibration.json")
    end

    test "without --out or :output_dir, only persists in-DB", %{ca: ca} do
      Mix.Tasks.Soot.Contracts.Build.run([
        "--signing-ca",
        ca.name,
        "--mqtt",
        "SootContracts.Test.Fixtures.Device"
      ])

      assert Publisher.current() != nil
      assert File.ls!(@tmp) == []
    end

    test "without --out, writes to current/ under the configured :output_dir", %{ca: ca} do
      Application.put_env(:soot_contracts, :output_dir, @tmp)
      on_exit(fn -> Application.delete_env(:soot_contracts, :output_dir) end)

      Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", ca.name, "--crl-url", "https://c/crl"])

      row = Publisher.current()
      out = Path.join(@tmp, "current")

      assert File.read!(Path.join(out, "manifest.json")) == Bundle.manifest_json(row.manifest)
      assert File.read!(Path.join(out, "pki/crl_url.txt")) == "https://c/crl\n"

      for {path, body} <- row.assets do
        assert File.read!(Path.join(out, path)) == body
      end
    end

    test "the bundle it publishes verifies against the signing CA and trusts it", %{ca: ca} do
      Mix.Tasks.Soot.Contracts.Build.run([
        "--signing-ca",
        ca.name,
        "--stream",
        "SootContracts.Test.Fixtures.Vibration"
      ])

      row = Publisher.current()
      assert {:ok, _} = Bundle.verify(row, ca)
      assert row.assets["pki/trust_chain.pem"] == ca.certificate_pem <> "\n"
      assert row.signed_by_ca_id == ca.id
    end

    test "the trust chain is the signing CA followed by its parents up to the root", %{ca: root} do
      intermediate =
        AshPki.CertificateAuthority.create_intermediate!(
          "signing",
          root.id,
          "/CN=signing/O=SootContracts Test",
          %{validity_days: 30},
          authorize?: false
        )

      Application.put_env(:ash_pki, :crl_base_url, "https://pki.example.com/crl")
      Application.put_env(:soot_contracts, :broker, host: "mqtt.example.com")

      on_exit(fn ->
        Application.delete_env(:ash_pki, :crl_base_url)
        Application.delete_env(:soot_contracts, :broker)
      end)

      Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", "signing"])

      row = Publisher.current()
      assert {:ok, _} = Bundle.verify(row, intermediate)

      assert row.assets["pki/trust_chain.pem"] ==
               intermediate.certificate_pem <> "\n" <> root.certificate_pem <> "\n"

      assert Jason.decode!(row.assets["pki/fingerprints.json"]) ==
               %{"fingerprints" => [intermediate.fingerprint, root.fingerprint]}

      assert row.assets["pki/crl_url.txt"] ==
               "https://pki.example.com/crl/#{intermediate.id}.crl\n" <>
                 "https://pki.example.com/crl/#{root.id}.crl\n"

      assert %{"host" => "mqtt.example.com", "port" => 8883} =
               Jason.decode!(row.assets["broker.json"])
    end

    test "a signing CA under a revoked root is refused", %{ca: root} do
      AshPki.CertificateAuthority.create_intermediate!(
        "signing",
        root.id,
        "/CN=signing/O=SootContracts Test",
        %{validity_days: 30},
        authorize?: false
      )

      AshPki.CertificateAuthority.revoke!(root, authorize?: false)

      assert_raise ArgumentError, ~r/is revoked, not active/, fn ->
        Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", "signing"])
      end
    end

    test "raises a usable error without --signing-ca" do
      assert_raise Mix.Error, ~r/--signing-ca <name> is required/, fn ->
        Mix.Tasks.Soot.Contracts.Build.run(["--mqtt", "SootContracts.Test.Fixtures.Device"])
      end
    end

    test "raises a usable error for an unknown CA or module", %{ca: ca} do
      assert_raise Mix.Error, ~r/no certificate authority named "nope"/, fn ->
        Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", "nope"])
      end

      assert_raise Mix.Error, ~r/could not load No.Such.Module/, fn ->
        Mix.Tasks.Soot.Contracts.Build.run(["--signing-ca", ca.name, "--mqtt", "No.Such.Module"])
      end
    end
  end

  describe "mix soot.contracts.diff" do
    test "prints structured JSON of the diff", %{ca: ca} do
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
          mqtt_resources: [Device, DeviceShadow],
          telemetry_streams: [Vibration],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 13:00:00Z]
        )
        |> Bundle.sign(ca)
        |> Publisher.publish!(ca)

      output =
        ExUnit.CaptureIO.capture_io(fn ->
          Mix.Tasks.Soot.Contracts.Diff.run([
            "--before",
            first.fingerprint,
            "--after",
            second.fingerprint
          ])
        end)

      decoded = Jason.decode!(output)

      assert decoded["before"] == first.fingerprint
      assert decoded["after"] == second.fingerprint
      assert "streams/vibration.json" in decoded["added"]
      assert "topics.json" in decoded["changed"]
    end

    test "without --before everything is added; without --after the current bundle is used",
         %{ca: ca} do
      row =
        Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca])
        |> Bundle.sign(ca)
        |> Publisher.publish!(ca)

      run = fn args ->
        ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Soot.Contracts.Diff.run(args) end)
        |> Jason.decode!()
      end

      assert %{"before" => nil, "added" => added, "removed" => [], "changed" => []} =
               run.(["--after", row.fingerprint])

      assert added == Enum.sort(Map.keys(row.assets))

      assert %{"before" => fp, "after" => fp, "added" => [], "removed" => [], "changed" => []} =
               run.(["--before", row.fingerprint])

      assert fp == row.fingerprint
    end

    test "errors out on unknown fingerprint", %{ca: ca} do
      _ = ca

      ExUnit.CaptureIO.capture_io(fn ->
        assert_raise Mix.Error, fn ->
          Mix.Tasks.Soot.Contracts.Diff.run(["--before", "abc123"])
        end
      end)
    end
  end
end
