defmodule SootContracts.BundleTest do
  use ExUnit.Case, async: false

  alias SootContracts.Bundle
  alias SootContracts.Test.Fixtures.{Device, DeviceShadow, Vibration}
  alias SootContracts.Test.Helpers

  setup do
    Helpers.reset_ets!()
    {:ok, ca: Helpers.fresh_ca!()}
  end

  describe "assemble/1" do
    test "produces every expected asset path", %{ca: ca} do
      bundle =
        Bundle.assemble(
          mqtt_resources: [Device, DeviceShadow],
          telemetry_streams: [Vibration],
          trust_chain: [ca],
          crl_url: "https://crl.example/root.crl",
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      paths = bundle.assets |> Map.keys() |> Enum.sort()

      assert "topics.json" in paths
      assert "commands.json" in paths
      assert "actions.json" in paths
      assert "shadow.json" in paths
      refute "broker.json" in paths
      assert "streams/vibration.json" in paths
      assert "streams/vibration.arrow_schema" in paths
      assert "pki/trust_chain.pem" in paths
      assert "pki/fingerprints.json" in paths
      assert "pki/crl_url.txt" in paths
    end

    test "produces a stamped ISO datetime in the manifest", %{ca: ca} do
      bundle =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      assert bundle.manifest.generated_at == "2026-04-26T12:00:00Z"
    end

    test "defaults generated_at to now, to the second" do
      bundle = Bundle.assemble()

      assert {:ok, at, 0} = DateTime.from_iso8601(bundle.manifest.generated_at)
      assert at.microsecond == {0, 0}
      assert DateTime.diff(DateTime.utc_now(), at) in 0..5
    end

    test "is deterministic across runs (same inputs → same fingerprint)", %{ca: ca} do
      a =
        Bundle.assemble(
          mqtt_resources: [Device, DeviceShadow],
          telemetry_streams: [Vibration],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      b =
        Bundle.assemble(
          mqtt_resources: [Device, DeviceShadow],
          telemetry_streams: [Vibration],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      assert a.manifest.fingerprint == b.manifest.fingerprint
    end

    test "fingerprint changes when any input changes", %{ca: ca} do
      a =
        Bundle.assemble(
          mqtt_resources: [Device, DeviceShadow],
          telemetry_streams: [Vibration],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      b =
        Bundle.assemble(
          mqtt_resources: [Device],
          telemetry_streams: [Vibration],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      refute a.manifest.fingerprint == b.manifest.fingerprint
    end

    test "manifest assets index lists each path with sha256 + size", %{ca: ca} do
      bundle =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      Enum.each(bundle.manifest.assets, fn {_path, meta} ->
        assert meta.sha256 =~ ~r/^[0-9a-f]{64}$/
        assert is_integer(meta.size) and meta.size > 0
      end)
    end

    test "crl_url is omitted when not provided and ash_pki has no crl_base_url", %{ca: ca} do
      bundle =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      refute Map.has_key?(bundle.assets, "pki/crl_url.txt")
    end

    test "crl_url.txt defaults to where ash_pki serves each authority's CRL", %{ca: ca} do
      Application.put_env(:ash_pki, :crl_base_url, "https://pki.example.com/crl")
      on_exit(fn -> Application.delete_env(:ash_pki, :crl_base_url) end)
      other = Helpers.fresh_ca!("other-root")

      assert Bundle.assemble(trust_chain: [ca, other]).assets["pki/crl_url.txt"] ==
               "https://pki.example.com/crl/#{ca.id}.crl\n" <>
                 "https://pki.example.com/crl/#{other.id}.crl\n"

      assert Bundle.assemble(trust_chain: [ca], crl_url: "https://x/y.crl").assets[
               "pki/crl_url.txt"
             ] == "https://x/y.crl\n"

      refute Map.has_key?(
               Bundle.assemble(trust_chain: [ca], crl_url: false).assets,
               "pki/crl_url.txt"
             )
    end

    test "the three pki assets line up", %{ca: ca} do
      Application.put_env(:ash_pki, :crl_base_url, "https://pki.example.com/crl")
      on_exit(fn -> Application.delete_env(:ash_pki, :crl_base_url) end)
      other = Helpers.fresh_ca!("other-root")
      assets = Bundle.assemble(trust_chain: [ca, other]).assets

      ders =
        for {:Certificate, der, _} <- :public_key.pem_decode(assets["pki/trust_chain.pem"]),
            do: der

      assert length(ders) == 2

      assert Jason.decode!(assets["pki/fingerprints.json"]) == %{
               "fingerprints" =>
                 Enum.map(ders, &Base.encode16(:crypto.hash(:sha256, &1), case: :lower))
             }

      assert length(String.split(assets["pki/crl_url.txt"], "\n", trim: true)) == 2
    end

    test "commands.json has the commands, actions.json the backend-served actions" do
      assets = Bundle.assemble(mqtt_resources: [Device, DeviceShadow]).assets
      device = inspect(Device)

      assert %{^device => [%{"name" => "reboot"} = reboot, %{"name" => "ping"} = ping]} =
               Jason.decode!(assets["commands.json"])

      assert reboot == %{
               "name" => "reboot",
               "topic" => "tenants/:tenant_id/devices/:device_id/cmd/reboot",
               "reply" => false,
               "reply_topic" => nil,
               "timeout" => 5000,
               "payload_format" => "json",
               "reply_format" => nil,
               "qos" => 1,
               "acl" => "device_owned"
             }

      assert %{"reply" => true, "reply_format" => "cbor", "payload_format" => "empty"} = ping

      assert %{^device => [%{"name" => "report_fault"}, %{"name" => "claim_config"} = claim]} =
               Jason.decode!(assets["actions.json"])

      assert Map.keys(claim) == Map.keys(reboot)

      assert claim["reply_topic"] ==
               "tenants/:tenant_id/devices/:device_id/config/claim/reply/+"
    end

    test "shadow.json as a device reads it" do
      assets = Bundle.assemble(mqtt_resources: [Device, DeviceShadow]).assets
      base = "tenants/:tenant_id/devices/:device_id/shadow"

      assert Jason.decode!(assets["shadow.json"]) == %{
               inspect(DeviceShadow) => %{
                 "base" => base,
                 "topics" => %{
                   "desired" => %{
                     "topic" => base <> "/desired",
                     "direction" => "inbound",
                     "qos" => 1,
                     "retain" => true
                   },
                   "delta" => %{
                     "topic" => base <> "/delta",
                     "direction" => "inbound",
                     "qos" => 1,
                     "retain" => false
                   },
                   "reported" => %{
                     "topic" => base <> "/reported",
                     "direction" => "outbound",
                     "qos" => 1,
                     "retain" => true
                   },
                   "get" => %{
                     "topic" => base <> "/get",
                     "direction" => "outbound",
                     "qos" => 1,
                     "retain" => false
                   }
                 },
                 "qos" => 1,
                 "retain" => true,
                 "payload_format" => "json",
                 "acl" => "device_owned",
                 "desired_attributes" => ["led", "sample_rate"],
                 "reported_attributes" => ["led", "sample_rate", "uptime_s"]
               }
             }
    end

    test "without MQTT resources the three MQTT assets are empty objects" do
      assets = Bundle.assemble().assets

      for path <- ~w(topics.json commands.json actions.json shadow.json) do
        assert assets[path] == "{}\n"
      end
    end

    test "broker.json comes from the :broker option" do
      assets = Bundle.assemble(broker: [host: "mqtt.example.com"]).assets

      assert Jason.decode!(assets["broker.json"]) == %{
               "host" => "mqtt.example.com",
               "port" => 8883,
               "tls" => true,
               "client_certificate" => true,
               "mqtt_version" => 5,
               "client_id" => "device_id",
               "username" => "tenant_id"
             }
    end

    test "broker.json defaults to config :soot_contracts, :broker; false leaves it out" do
      Application.put_env(:soot_contracts, :broker,
        host: "broker.internal",
        port: 1883,
        tls: false
      )

      on_exit(fn -> Application.delete_env(:soot_contracts, :broker) end)

      assert %{"host" => "broker.internal", "port" => 1883, "tls" => false} =
               Jason.decode!(Bundle.assemble().assets["broker.json"])

      assert %{"host" => "other"} =
               Jason.decode!(Bundle.assemble(broker: [host: "other"]).assets["broker.json"])

      refute Map.has_key?(Bundle.assemble(broker: false).assets, "broker.json")
    end

    test "a broker without a host raises" do
      assert_raise ArgumentError, ~r/:host/, fn -> Bundle.assemble(broker: [port: 8883]) end
    end
  end

  describe "sign/2 + verify/2" do
    test "only a CA read as a signing actor can sign", %{ca: ca} do
      bundle = Bundle.assemble(mqtt_resources: [Device], trust_chain: [ca])

      for actor <- [AshPki.Actors.system(:trust_loader), AshPki.Actors.admin()] do
        {:ok, withheld} = AshPki.CertificateAuthority.get_by_name(ca.name, actor: actor)
        assert %Ash.ForbiddenField{} = withheld.key_descriptor

        assert_raise ArgumentError,
                     ~r/Read the signing CA as\s+AshPki.Actors.system\(:issuer\)/,
                     fn ->
                       Bundle.sign(bundle, withheld)
                     end
      end

      {:ok, as_issuer} =
        AshPki.CertificateAuthority.get_by_name(ca.name, actor: AshPki.Actors.system(:issuer))

      signed = Bundle.sign(bundle, as_issuer)
      assert {:ok, ^signed} = Bundle.verify(signed, ca)
    end

    test "signed bundles verify against the same CA", %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      assert {:ok, ^signed} = Bundle.verify(signed, ca)
      assert signed.manifest.signed_by == ca.fingerprint
      assert signed.manifest.signature
    end

    test "tampering an asset's bytes (without updating the manifest) fails verify", %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      tampered = put_in(signed.assets["topics.json"], "tampered")
      assert {:error, {:asset_mismatch, "topics.json"}} = Bundle.verify(tampered, ca)
    end

    test "tampering the manifest also fails verify", %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      tampered = put_in(signed.manifest.assets["topics.json"][:size], 99_999)
      assert {:error, _} = Bundle.verify(tampered, ca)
    end

    test "verify against a different CA fails", %{ca: ca} do
      other_ca = Helpers.fresh_ca!("other")

      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      assert {:error, :invalid_signature} = Bundle.verify(signed, other_ca)
    end

    test "verify on an unsigned bundle errors", %{ca: ca} do
      bundle =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      assert {:error, :unsigned_bundle} = Bundle.verify(bundle, ca)
    end

    test "garbage base64 in signature returns :invalid_signature", %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      tampered = put_in(signed.manifest.signature, "not-base64-!!")
      assert {:error, :invalid_signature} = Bundle.verify(tampered, ca)
    end

    test "an extra asset blob not declared in the manifest fails verify", %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      tampered = put_in(signed.assets["extraneous.json"], "{}\n")
      assert {:error, :extraneous_asset} = Bundle.verify(tampered, ca)
    end

    test "a manifest fingerprint that is not the hash of its asset index fails verify",
         %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      tampered = put_in(signed.manifest.fingerprint, String.duplicate("0", 64))
      assert {:error, :fingerprint_mismatch} = Bundle.verify(tampered, ca)
    end

    test "tampering a signed manifest field fails verify by signature", %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )
        |> Bundle.sign(ca)

      for {key, value} <- [generated_at: "2030-01-01T00:00:00Z", version: 2] do
        tampered = put_in(signed.manifest[key], value)
        assert {:error, :invalid_signature} = Bundle.verify(tampered, ca)
      end
    end

    test "signed_by is the CA's certificate fingerprint", %{ca: ca} do
      signed = Bundle.assemble(trust_chain: [ca]) |> Bundle.sign(ca)
      assert signed.manifest.signed_by == ca.fingerprint
    end

    test "a manifest that went through JSON (string keys) still verifies", %{ca: ca} do
      signed =
        Bundle.assemble(
          mqtt_resources: [Device, DeviceShadow],
          telemetry_streams: [Vibration],
          trust_chain: [ca]
        )
        |> Bundle.sign(ca)

      decoded = signed.manifest |> Bundle.manifest_json() |> Jason.decode!()

      assert Bundle.signing_body(decoded) == Bundle.signing_body(signed.manifest)
      assert {:ok, _} = Bundle.verify(%{manifest: decoded, assets: signed.assets}, ca)

      tampered = Map.put(decoded, "generated_at", "2030-01-01T00:00:00Z")

      assert {:error, :invalid_signature} =
               Bundle.verify(%{manifest: tampered, assets: signed.assets}, ca)
    end

    test "a CA record without a usable certificate is an error, not a crash", %{ca: ca} do
      signed = Bundle.assemble(trust_chain: [ca]) |> Bundle.sign(ca)

      assert {:error, {:invalid_ca_certificate, _}} =
               Bundle.verify(signed, %{ca | certificate_pem: "not a pem"})

      assert {:error, {:invalid_ca_certificate, :missing}} =
               Bundle.verify(signed, %{ca | certificate_pem: nil})
    end

    test "imported key strategy raises ArgumentError (no signing material)", %{ca: ca} do
      bundle =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      imported = %{ca | key_strategy: :imported}

      assert_raise ArgumentError, ~r/no_signing_capability/, fn ->
        Bundle.sign(bundle, imported)
      end
    end

    test "PKCS11 strategy with a malformed descriptor surfaces the strategy's error",
         %{ca: ca} do
      bundle =
        Bundle.assemble(
          mqtt_resources: [Device],
          trust_chain: [ca],
          generated_at: ~U[2026-04-26 12:00:00Z]
        )

      # The CA's existing descriptor is software-shaped; flipping the
      # strategy to :pkcs11 means the PKCS11 strategy's descriptor
      # validation rejects it before any HSM call. Caller sees a
      # clean ArgumentError with the underlying reason.
      bogus = %{ca | key_strategy: :pkcs11}

      assert_raise ArgumentError, ~r/pkcs11/, fn -> Bundle.sign(bundle, bogus) end
    end
  end
end
