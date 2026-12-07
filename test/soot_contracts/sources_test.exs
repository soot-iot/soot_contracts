defmodule SootContracts.SourcesTest do
  use ExUnit.Case, async: false

  alias SootContracts.Sources
  alias SootContracts.Test.Fixtures.{Device, DeviceShadow, Vibration}
  alias SootContracts.Test.Helpers

  setup do
    Helpers.reset_ets!()
    {:ok, ca: Helpers.fresh_ca!()}
  end

  describe "topics/1" do
    test "keys topics by inspected resource module name" do
      topics = Sources.topics([Device])

      assert Map.keys(topics) == [inspect(Device)]
    end

    test "a topic without its own settings carries the section's values" do
      [cmd_in, events_out, _blob] = Sources.topics([Device])[inspect(Device)]

      assert cmd_in == %{
               pattern: "tenants/:tenant_id/devices/:device_id/cmd",
               as: :cmd_in,
               direction: :inbound,
               qos: 1,
               retain: false,
               payload_format: :json,
               acl: :tenant_isolated
             }

      assert %{as: :events_out, direction: :outbound, qos: 1, retain: false} = events_out
    end

    test "a topic's own settings win over the section's" do
      blob = Enum.find(Sources.topics([Device])[inspect(Device)], &(&1.as == :blob_out))

      assert %{qos: 0, retain: true, payload_format: :opaque, acl: :device_owned} = blob
    end

    test "shadow topics are listed with resolved settings" do
      topics = Sources.topics([DeviceShadow])[inspect(DeviceShadow)]

      assert Enum.map(topics, & &1.as) |> Enum.sort() ==
               ~w(device_shadow_delta device_shadow_desired device_shadow_get device_shadow_reported)a

      for topic <- topics do
        assert topic.qos == 1
        assert topic.payload_format == :json
        assert topic.acl == :tenant_isolated
      end

      # delta is only valid when computed and get is a request
      assert Map.new(topics, &{&1.as, &1.retain}) == %{
               device_shadow_desired: true,
               device_shadow_reported: true,
               device_shadow_delta: false,
               device_shadow_get: false
             }
    end

    test "no value in the rendered JSON is null" do
      json = SootContracts.CanonicalJSON.encode!(Sources.topics([Device, DeviceShadow]))
      refute json =~ "null"
    end

    test "empty input returns empty map" do
      assert Sources.topics([]) == %{}
    end
  end

  describe "commands/1" do
    test "only resources that declare commands appear" do
      commands = Sources.commands([Device, DeviceShadow])

      assert Map.keys(commands) == [inspect(Device)]
    end

    test "lists the declared commands, not the backend-served actions" do
      assert Enum.map(Sources.commands([Device])[inspect(Device)], & &1.name) == [:reboot, :ping]
    end

    test "a command without its own settings is device-owned, with the section's qos and format" do
      [reboot, _ping] = Sources.commands([Device])[inspect(Device)]

      assert reboot == %{
               name: :reboot,
               topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot",
               reply: false,
               reply_topic: nil,
               timeout: 5_000,
               payload_format: :json,
               reply_format: nil,
               qos: 1,
               acl: :device_owned
             }
    end

    test "a command's own settings and its reply topic and format" do
      [_reboot, ping] = Sources.commands([Device])[inspect(Device)]

      assert ping == %{
               name: :ping,
               topic: "tenants/:tenant_id/devices/:device_id/cmd/ping",
               reply: true,
               reply_topic: "tenants/:tenant_id/devices/:device_id/cmd/ping/reply/+",
               timeout: 1_000,
               payload_format: :empty,
               reply_format: :cbor,
               qos: 0,
               acl: :tenant_isolated
             }
    end

    test "is exactly ash_mqtt's command descriptors" do
      assert Sources.commands([Device])[inspect(Device)] ==
               AshMqtt.BrokerConfig.command_descriptors(Device)
    end

    test "empty input returns empty map" do
      assert Sources.commands([]) == %{}
    end
  end

  describe "actions/1" do
    test "only resources that declare actions appear" do
      assert Map.keys(Sources.actions([Device, DeviceShadow])) == [inspect(Device)]
    end

    test "an action without its own settings carries the section's values" do
      [report_fault, _claim] = Sources.actions([Device])[inspect(Device)]

      assert report_fault == %{
               name: :report_fault,
               topic: "tenants/:tenant_id/devices/:device_id/fault",
               reply: false,
               reply_topic: nil,
               timeout: 5_000,
               payload_format: :json,
               reply_format: nil,
               qos: 1,
               acl: :tenant_isolated
             }
    end

    test "an action's own settings and its reply topic and format" do
      [_report_fault, claim] = Sources.actions([Device])[inspect(Device)]

      assert claim == %{
               name: :claim_config,
               topic: "tenants/:tenant_id/devices/:device_id/config/claim",
               reply: true,
               reply_topic: "tenants/:tenant_id/devices/:device_id/config/claim/reply/+",
               timeout: 1_000,
               payload_format: :cbor,
               reply_format: :cbor,
               qos: 0,
               acl: :device_owned
             }
    end

    test "commands and actions have the same keys" do
      [command | _] = Sources.commands([Device])[inspect(Device)]
      [action | _] = Sources.actions([Device])[inspect(Device)]

      assert Map.keys(command) == Map.keys(action)
    end

    test "the topics are the ones ash_mqtt grants devices publish and subscribe on" do
      grants = AshMqtt.BrokerConfig.grants(Device)

      for action <- Sources.actions([Device])[inspect(Device)] do
        assert Enum.any?(grants, &(&1.access == :publish and &1.pattern == action.topic))

        if action.reply do
          assert Enum.any?(
                   grants,
                   &(&1.access == :subscribe and &1.pattern == action.reply_topic)
                 )
        end
      end

      for command <- Sources.commands([Device])[inspect(Device)] do
        assert Enum.any?(grants, &(&1.access == :subscribe and &1.pattern == command.topic))

        if command.reply do
          assert Enum.any?(grants, &(&1.access == :publish and &1.pattern == command.reply_topic))
        end
      end
    end
  end

  describe "shadows/1" do
    test "only resources using the Shadow extension appear" do
      assert Map.keys(Sources.shadows([Device, DeviceShadow])) == [inspect(DeviceShadow)]
    end

    test "carries everything the device's shadow needs" do
      base = "tenants/:tenant_id/devices/:device_id/shadow"

      assert Sources.shadows([DeviceShadow])[inspect(DeviceShadow)] == %{
               base: base,
               topics: %{
                 "desired" => %{
                   topic: base <> "/desired",
                   direction: :inbound,
                   qos: 1,
                   retain: true
                 },
                 "delta" => %{topic: base <> "/delta", direction: :inbound, qos: 1, retain: false},
                 "reported" => %{
                   topic: base <> "/reported",
                   direction: :outbound,
                   qos: 1,
                   retain: true
                 },
                 "get" => %{topic: base <> "/get", direction: :outbound, qos: 1, retain: false}
               },
               qos: 1,
               retain: true,
               payload_format: :json,
               acl: :tenant_isolated,
               desired_attributes: [:led, :sample_rate],
               reported_attributes: [:led, :sample_rate, :uptime_s]
             }
    end

    test "the topics are the ones ash_mqtt's shadow listener uses" do
      shadow = Sources.shadows([DeviceShadow])[inspect(DeviceShadow)]

      assert shadow.topics |> Map.values() |> Enum.map(& &1.topic) |> Enum.sort() ==
               DeviceShadow
               |> AshMqtt.Shadow.Info.topics()
               |> Enum.map(& &1.pattern)
               |> Enum.sort()
    end

    test "no shadow resource, empty map" do
      assert Sources.shadows([Device]) == %{}
    end
  end

  describe "broker/1" do
    test "nil stays nil" do
      assert Sources.broker(nil) == nil
    end

    test "TLS on 8883 with the client certificate by default" do
      assert Sources.broker(host: "mqtt.example.com") == %{
               host: "mqtt.example.com",
               port: 8883,
               tls: true,
               client_certificate: true,
               mqtt_version: 5,
               client_id: :device_id,
               username: :tenant_id
             }
    end

    test "without TLS the port defaults to 1883 and no client certificate is presented" do
      assert %{port: 1883, tls: false, client_certificate: false} =
               Sources.broker(%{host: "localhost", tls: false})
    end

    test "an explicit port is kept" do
      assert %{port: 443} = Sources.broker(host: "mqtt.example.com", port: 443)
    end

    test "the identity is the one ash_mqtt's rules bind" do
      broker = Sources.broker(host: "mqtt.example.com")

      assert Enum.sort([broker.client_id, broker.username]) ==
               Enum.sort(AshMqtt.Topic.identity_variables())
    end

    test "a missing host, a bad port, a bad tls flag and an unknown key raise" do
      assert_raise ArgumentError, ~r/:host/, fn -> Sources.broker(port: 8883) end
      assert_raise ArgumentError, ~r/:port/, fn -> Sources.broker(host: "h", port: 70_000) end
      assert_raise ArgumentError, ~r/:tls/, fn -> Sources.broker(host: "h", tls: "yes") end
      assert_raise ArgumentError, ~r/unknown broker option/, fn -> Sources.broker(hots: "h") end
    end
  end

  describe "streams/1" do
    test "keys descriptors by stringified stream name" do
      streams = Sources.streams([Vibration])

      assert Map.has_key?(streams, "vibration")
    end

    test "carries fingerprint, schema, and ingest endpoint" do
      desc = Sources.streams([Vibration])["vibration"]

      assert desc.tenant_scope == :per_tenant
      assert desc.ingest_endpoint == "/ingest/vibration"
      assert desc.sequence_field == :sequence
      assert is_binary(desc.schema_fingerprint)
      assert is_map(desc.schema)
    end
  end

  describe "trust_chain/2" do
    setup do
      on_exit(fn -> Application.delete_env(:ash_pki, :crl_base_url) end)
    end

    defp intermediate!(root) do
      AshPki.CertificateAuthority.create_intermediate!(
        "test-intermediate",
        root.id,
        "/CN=test-intermediate/O=SootContracts Test",
        %{validity_days: 30},
        authorize?: false
      )
    end

    test "joins PEMs in the order given, one certificate per block", %{ca: root} do
      intermediate = intermediate!(root)
      result = Sources.trust_chain([intermediate, root])

      assert [{:Certificate, first, _}, {:Certificate, second, _}] =
               :public_key.pem_decode(result.trust_chain_pem)

      assert first ==
               intermediate.certificate_pem
               |> X509.Certificate.from_pem!()
               |> X509.Certificate.to_der()

      assert second ==
               root.certificate_pem |> X509.Certificate.from_pem!() |> X509.Certificate.to_der()
    end

    test "fingerprints are the SHA-256 of each certificate, as ash_pki records them", %{ca: root} do
      intermediate = intermediate!(root)
      result = Sources.trust_chain([intermediate, root])

      assert result.fingerprints == [intermediate.fingerprint, root.fingerprint]

      ders = for {:Certificate, der, _} <- :public_key.pem_decode(result.trust_chain_pem), do: der

      assert result.fingerprints ==
               Enum.map(ders, &Base.encode16(:crypto.hash(:sha256, &1), case: :lower))
    end

    test "a fingerprint comes from the certificate, not from the record's field", %{ca: ca} do
      assert Sources.trust_chain([%{ca | fingerprint: "stale"}]).fingerprints == [ca.fingerprint]
    end

    test "no CRL URLs without a configured crl_base_url", %{ca: ca} do
      assert Sources.trust_chain([ca]).crl_urls == []
    end

    test "CRL URLs are ash_pki's distribution points, one per authority", %{ca: root} do
      Application.put_env(:ash_pki, :crl_base_url, "https://pki.example.com/crl/")
      intermediate = intermediate!(root)

      assert Sources.trust_chain([intermediate, root]).crl_urls == [
               "https://pki.example.com/crl/#{intermediate.id}.crl",
               "https://pki.example.com/crl/#{root.id}.crl"
             ]
    end

    test "the derived URL is the one AshPki.Plug.CRL serves and certificates name", %{ca: ca} do
      Application.put_env(:ash_pki, :crl_base_url, "https://pki.example.com/crl")
      AshPki.RevocationList.publish!(ca.id, authorize?: false)

      [url] = Sources.trust_chain([ca]).crl_urls
      "https://pki.example.com/crl/" <> file = url

      conn =
        :get
        |> Plug.Test.conn("/" <> file)
        |> AshPki.Plug.CRL.call(AshPki.Plug.CRL.init([]))

      assert conn.status == 200
      assert Plug.Conn.get_resp_header(conn, "content-type") == ["application/pkix-crl"]
      assert {:ok, crl} = X509.CRL.from_der(conn.resp_body)
      assert X509.CRL.valid?(crl, X509.Certificate.from_pem!(ca.certificate_pem))

      # A certificate issued by this CA points at the same URL.
      issued = intermediate!(ca)

      assert issued.certificate_pem
             |> X509.Certificate.from_pem!()
             |> X509.Certificate.extension(:crl_distribution_points)
             |> inspect(limit: :infinity) =~ url
    end

    test ":crl_url replaces the derived URLs; false leaves them out", %{ca: ca} do
      Application.put_env(:ash_pki, :crl_base_url, "https://pki.example.com/crl")

      assert Sources.trust_chain([ca], crl_url: "https://crl.example/root.crl").crl_urls ==
               ["https://crl.example/root.crl"]

      assert Sources.trust_chain([ca], crl_url: ["https://a/1.crl", "https://a/2.crl"]).crl_urls ==
               ["https://a/1.crl", "https://a/2.crl"]

      assert Sources.trust_chain([ca], crl_url: false).crl_urls == []
    end

    test "a revoked or rotated authority is refused", %{ca: ca} do
      revoked = AshPki.CertificateAuthority.revoke!(ca, authorize?: false)

      assert_raise ArgumentError, ~r/is revoked, not active/, fn ->
        Sources.trust_chain([revoked])
      end
    end

    test "an authority without a certificate is refused", %{ca: ca} do
      assert_raise ArgumentError, ~r/has no certificate/, fn ->
        Sources.trust_chain([%{ca | certificate_pem: nil}])
      end
    end

    test "empty chain" do
      assert Sources.trust_chain([]) == %{trust_chain_pem: "", fingerprints: [], crl_urls: []}
    end
  end
end
