defmodule SootContracts.DeviceSeamTest do
  @moduledoc """
  The device/backend seam, exercised with the device's own code.

  `soot_device_protocol` (a test-only dependency, tracking its `main`)
  is what fetches, verifies and uses the bundle on a device. These
  tests publish a bundle with this library and let that code consume
  it: the refresher against `SootContracts.Plug.WellKnown`, the bundle
  verifier against our signature, the stream parser against our stream
  assets, and the telemetry pipeline against `SootTelemetry.Plug.Ingest`
  with the fingerprint and descriptor it got from the bundle.

  If one of these fails after a dependency update, the two sides have
  drifted apart.
  """
  use ExUnit.Case, async: false

  alias AshPki.Plug.MTLS.Actor
  alias SootContracts.{Bundle, Publisher}
  alias SootContracts.Test.{Backend, CapturingWriter, Helpers}
  alias SootContracts.Test.Fixtures.{Device, DeviceShadow, Vibration}
  alias SootDeviceProtocol.Contract.Bundle, as: DeviceBundle
  alias SootDeviceProtocol.Contract.CanonicalJSON, as: DeviceCanonicalJSON
  alias SootDeviceProtocol.Contract.Refresh
  alias SootDeviceProtocol.Storage.Memory
  alias SootDeviceProtocol.Telemetry.{Descriptor, Encoder, Pipeline}
  alias SootDeviceProtocol.Test.{PKI, PlugHTTP}

  @contract_url "https://backend.test/.well-known/soot/contract"

  setup do
    Helpers.reset_ets!()
    SootTelemetry.RateLimiter.reset_all()

    ca = Helpers.fresh_ca!()

    actor = %Actor{
      certificate_id: Ash.UUID.generate(),
      issuer_id: nil,
      subject_dn: "/CN=device-001",
      serial: "1",
      fingerprint: "deadbeef",
      san: [],
      pem: "",
      raw_cert: nil
    }

    Application.put_env(:soot_contracts, :test_actor, actor)
    on_exit(fn -> Application.delete_env(:soot_contracts, :test_actor) end)

    {:ok, ca: ca}
  end

  defp publish!(ca, opts \\ []) do
    [
      mqtt_resources: [Device, DeviceShadow],
      telemetry_streams: [Vibration],
      trust_chain: [ca],
      crl_url: "https://crl.example.com/root.crl"
    ]
    |> Keyword.merge(opts)
    |> Bundle.assemble()
    |> Bundle.sign(ca)
    |> Publisher.publish!(ca)
  end

  defp start_refresher(ctx, opts \\ []) do
    start_supervised!(
      {Refresh,
       Keyword.merge(
         [
           name: nil,
           url: @contract_url,
           storage: Memory.open!(),
           trust_pems: [ctx.ca.certificate_pem],
           http_client: PlugHTTP,
           http_opts: [plug: {Backend, []}],
           auto_refresh: false
         ],
         opts
       )}
    )
  end

  describe "canonical JSON" do
    test "both sides produce the same bytes" do
      values = [
        %{b: 1, a: %{z: [3, 2, 1], y: nil, x: true}},
        %{"streams/vibration.json" => %{sha256: String.duplicate("ab", 32), size: 123}},
        %{mixed: [%{b: 1, a: 2}, "é ü 日本", 1.5, -0.0, 12_345_678_901_234_567_890]},
        %{at: ~U[2026-04-26 12:00:00Z], on: ~D[2026-04-26], atom: :per_tenant},
        %{"quote\"d" => "line\nbreak", "</script>" => "\u2028 tab\t"},
        []
      ]

      for value <- values do
        assert SootContracts.CanonicalJSON.encode!(value) == DeviceCanonicalJSON.encode!(value)
      end
    end

    test "the bytes we sign are the bytes the device rebuilds from the served manifest", ctx do
      row = publish!(ctx.ca)

      conn = Backend.call(Plug.Test.conn(:get, "/.well-known/soot/contract"), [])
      served = Jason.decode!(conn.resp_body)

      device_body =
        served |> Map.drop(["signature", "signed_by"]) |> DeviceCanonicalJSON.encode!()

      assert device_body == Bundle.signing_body(row.manifest)

      {:ok, cert} = X509.Certificate.from_pem(ctx.ca.certificate_pem)

      assert :public_key.verify(
               device_body,
               :sha256,
               Base.decode64!(served["signature"]),
               X509.Certificate.public_key(cert)
             )
    end
  end

  describe "the device's bundle parser and verifier" do
    test "accept a bundle fetched from the well-known plug", ctx do
      row = publish!(ctx.ca)
      refresher = start_refresher(ctx)

      assert {:ok, :updated} = Refresh.refresh(refresher)
      assert {:ok, %DeviceBundle{} = bundle} = Refresh.current(refresher)

      assert bundle.fingerprint == row.fingerprint
      assert bundle.assets == row.assets
      assert bundle.manifest["signed_by"] == ctx.ca.fingerprint
      assert :ok = DeviceBundle.verify(bundle, [ctx.ca.certificate_pem])

      assert {:ok, :unchanged} = Refresh.refresh(refresher)
    end

    test "accept the trust chain asset of the bundle as trust for the next one", ctx do
      first = publish!(ctx.ca)
      second = publish!(ctx.ca, crl_url: "https://crl.example.com/other.crl")

      manifest = second.manifest |> Bundle.manifest_json() |> Jason.decode!()
      bundle = DeviceBundle.from_manifest(manifest, second.assets)

      assert :ok = DeviceBundle.verify(bundle, [first.assets["pki/trust_chain.pem"]])
    end

    test "reject a bundle signed by a CA the device does not trust", ctx do
      publish!(ctx.ca)
      other = Helpers.fresh_ca!("other-root")
      refresher = start_refresher(ctx, trust_pems: [other.certificate_pem])

      assert {:error, :signature_verification_failed} = Refresh.refresh(refresher)
      assert :error = Refresh.current(refresher)
    end

    test "reject an asset changed after signing", ctx do
      row = publish!(ctx.ca)
      manifest = row.manifest |> Bundle.manifest_json() |> Jason.decode!()

      tampered = Map.update!(row.assets, "streams/vibration.json", &(&1 <> " "))
      bundle = DeviceBundle.from_manifest(manifest, tampered)

      assert {:error, {:asset_mismatch, "streams/vibration.json"}} =
               DeviceBundle.verify(bundle, [ctx.ca.certificate_pem])
    end

    test "pick up a newly published bundle and keep serving the old one by fingerprint", ctx do
      first = publish!(ctx.ca)
      refresher = start_refresher(ctx)
      assert {:ok, :updated} = Refresh.refresh(refresher)

      second = publish!(ctx.ca, telemetry_streams: [])
      assert {:ok, :updated} = Refresh.refresh(refresher)
      assert {:ok, %DeviceBundle{fingerprint: fingerprint}} = Refresh.current(refresher)
      assert fingerprint == second.fingerprint

      conn =
        Backend.call(Plug.Test.conn(:get, "/.well-known/soot/contract/#{first.fingerprint}"), [])

      assert conn.status == 200
    end
  end

  describe "a bundle signed the way the device's test fixture signs" do
    test "verifies with SootContracts.Bundle.verify/2" do
      ca = PKI.build_ca()
      built = PKI.build_bundle(ca, streams: [%{name: "vibration", fingerprint: "fp"}])

      assert {:ok, _} =
               Bundle.verify(
                 %{manifest: built.manifest, assets: built.assets},
                 %{certificate_pem: ca.cert_pem}
               )
    end
  end

  describe "what the device needs per telemetry stream" do
    setup ctx do
      row = publish!(ctx.ca)
      manifest = row.manifest |> Bundle.manifest_json() |> Jason.decode!()
      {:ok, streams: DeviceBundle.streams(DeviceBundle.from_manifest(manifest, row.assets))}
    end

    test "fingerprint and ingest endpoint", %{streams: streams} do
      assert %{"vibration" => stream} = streams
      assert stream.fingerprint == SootTelemetry.Schema.Fingerprint.compute(Vibration)
      assert stream.ingest_endpoint == "/ingest/vibration"
    end

    test "the fingerprint is the one the backend's stream registry stores", %{streams: streams} do
      {:ok, %{schema: schema}} = SootTelemetry.Registry.register(Vibration)
      assert streams["vibration"].fingerprint == schema.fingerprint
    end

    test "the full field descriptor, in declaration order", %{streams: streams} do
      assert {:ok, fields} = Descriptor.normalize(streams["vibration"].descriptor)

      declared =
        for field <- SootTelemetry.Stream.Info.fields(Vibration) do
          %{
            name: Atom.to_string(field.name),
            type: field.type,
            required: field.required,
            dictionary: field.dictionary,
            server_set: field.server_set,
            monotonic: field.monotonic
          }
        end

      assert fields == declared
      assert Enum.map(fields, & &1.name) == ~w(ts ingest_ts device_id tenant_id axis_x sequence)
      assert Descriptor.monotonic_field(fields) == "sequence"

      assert Enum.map(Descriptor.client_fields(fields), & &1.name) ==
               ~w(ts device_id axis_x sequence)
    end

    test "is enough for the device's Arrow encoder", %{streams: streams} do
      row = %{"ts" => ~U[2026-04-26 12:00:00.000000Z], "device_id" => "d1", "axis_x" => 0.5}

      assert {:ok, %{body: body}} =
               Encoder.Arrow.encode(streams["vibration"].descriptor, [{7, row}])

      assert {:ok, [decoded]} = Encoder.Arrow.decode(body)

      assert Map.keys(decoded) |> Enum.sort() == ~w(axis_x device_id sequence ts)
      assert decoded["sequence"] == 7
      assert decoded["device_id"] == "d1"
    end
  end

  describe "end to end" do
    setup ctx do
      Application.put_env(:soot_telemetry, :writer, CapturingWriter)
      Application.put_env(:soot_contracts, :capturing_writer_pid, self())

      on_exit(fn ->
        Application.delete_env(:soot_telemetry, :writer)
        Application.delete_env(:soot_contracts, :capturing_writer_pid)
      end)

      {:ok, %{schema: schema}} = SootTelemetry.Registry.register(Vibration)
      publish!(ctx.ca)

      storage = Memory.open!()
      http = [http_client: PlugHTTP, http_opts: [plug: {Backend, []}]]

      pipeline =
        start_supervised!(
          {Pipeline,
           [
             name: nil,
             base_url: "https://backend.test",
             storage: storage,
             auto_flush?: false,
             streams: [{"vibration", %{mode: :immediate, static: %{"device_id" => "d1"}}}]
           ] ++ http}
        )

      refresher =
        start_refresher(ctx,
          storage: storage,
          on_change: &Pipeline.apply_contract(pipeline, &1)
        )

      {:ok, pipeline: pipeline, refresher: refresher, schema: schema}
    end

    test "a device that fetched the contract uploads a batch the ingest plug accepts", ctx do
      assert %{"vibration" => :awaiting_contract} = Pipeline.flush(ctx.pipeline)

      assert {:ok, :updated} = Refresh.refresh(ctx.refresher)

      assert {:ok, sequence} = Pipeline.report(ctx.pipeline, "vibration", %{"axis_x" => 0.25})
      # report/3 uploads straight away; flush/1 makes the outcome visible.
      result = Pipeline.flush(ctx.pipeline)["vibration"]
      assert result in [:empty] or match?({:ok, _, _}, result)

      assert_receive {:ingested, batch}
      assert batch.stream == :vibration
      assert batch.fingerprint == ctx.schema.fingerprint
      assert batch.sequence_start == sequence
      assert batch.sequence_end == sequence

      assert {:ok, [row]} = Encoder.Arrow.decode(batch.body)
      assert row["axis_x"] == 0.25
      assert row["device_id"] == "d1"
      assert row["sequence"] == sequence
      refute Map.has_key?(row, "tenant_id")
      refute Map.has_key?(row, "ingest_ts")
    end
  end
end
