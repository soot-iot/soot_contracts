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
        assert topic.retain == true
        assert topic.payload_format == :json
        refute is_nil(topic.acl)
      end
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
    test "only resources that declare actions appear" do
      commands = Sources.commands([Device, DeviceShadow])

      assert Map.has_key?(commands, inspect(Device))
      refute Map.has_key?(commands, inspect(DeviceShadow))
    end

    test "an action without its own settings carries the section's values" do
      [reboot, _ping] = Sources.commands([Device])[inspect(Device)]

      assert reboot == %{
               name: :reboot,
               topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot",
               reply: false,
               timeout: 5_000,
               payload_format: :json,
               qos: 1,
               acl: :tenant_isolated
             }
    end

    test "an action's own settings win over the section's" do
      [_reboot, ping] = Sources.commands([Device])[inspect(Device)]

      assert ping == %{
               name: :ping,
               topic: "tenants/:tenant_id/devices/:device_id/cmd/ping",
               reply: true,
               timeout: 1_000,
               payload_format: :cbor,
               qos: 0,
               acl: :device_owned,
               reply_topic: "tenants/:tenant_id/devices/:device_id/cmd/ping/reply/+"
             }
    end

    test "empty input returns empty map" do
      assert Sources.commands([]) == %{}
    end
  end

  describe "shadows/1" do
    test "only resources using the Shadow extension appear" do
      shadows = Sources.shadows([Device, DeviceShadow])

      assert Map.has_key?(shadows, inspect(DeviceShadow))
      refute Map.has_key?(shadows, inspect(Device))
    end

    test "renders desired/reported attributes from the DSL" do
      shadow = Sources.shadows([DeviceShadow])[inspect(DeviceShadow)]

      assert :led in shadow.desired_attributes
      assert :uptime_s in shadow.reported_attributes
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
    test "joins PEMs and lists fingerprints", %{ca: ca} do
      result = Sources.trust_chain([ca])

      assert result.trust_chain_pem =~ "BEGIN CERTIFICATE"
      assert result.fingerprints == [ca.fingerprint]
      refute Map.has_key?(result, :crl_url)
    end

    test "includes :crl_url when provided", %{ca: ca} do
      result = Sources.trust_chain([ca], crl_url: "https://crl.example/root.crl")

      assert result.crl_url == "https://crl.example/root.crl"
    end

    test "empty chain → empty PEM and empty fingerprints" do
      assert Sources.trust_chain([]) == %{trust_chain_pem: "", fingerprints: []}
    end
  end
end
