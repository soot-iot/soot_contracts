defmodule SootContracts.Sources do
  @moduledoc """
  Turns the modules and records named for a bundle into the data of its
  assets. `SootContracts.Bundle.assemble/1` encodes what these functions
  return as JSON.

    * `topics/1`, `commands/1`, `shadows/1` take modules using
      `AshMqtt.Resource` and/or `AshMqtt.Shadow`.
    * `streams/1` takes modules using `SootTelemetry.Stream.Definition`.
    * `trust_chain/2` takes certificate authority records.

  Nothing here reads from a data layer: everything comes from the
  compiled DSL of the modules and from the records passed in.
  """

  alias AshMqtt.BrokerConfig
  alias AshMqtt.Resource.{Action, Topic}
  alias AshMqtt.Resource.Info, as: ResourceInfo
  alias SootTelemetry.Schema.Fingerprint, as: SchemaFingerprint
  alias SootTelemetry.Stream.Info, as: StreamInfo

  @doc """
  Map of inspected resource module name to its topics (those of the
  `mqtt` section and the ones `mqtt_shadow` derives), each with
  `pattern`, `as`, `direction`, `qos`, `retain`, `payload_format`, `acl`.
  Section defaults are resolved into every topic.
  """
  @spec topics([module()]) :: %{required(String.t()) => [map()]}
  def topics(resources) when is_list(resources) do
    for resource <- resources, into: %{} do
      {inspect(resource),
       Enum.map(BrokerConfig.topics(resource), &topic_descriptor(resource, &1))}
    end
  end

  @doc """
  Map of inspected resource module name to its `mqtt` actions, each with
  `name`, `topic`, `reply`, `timeout`, `payload_format`, `qos`, `acl`,
  and for `reply: true` actions `reply_topic`: the filter
  `<topic>/reply/+` under which `AshMqtt.Runtime.Listener` publishes the
  result. Only resources that declare actions appear.
  """
  @spec commands([module()]) :: %{required(String.t()) => [map()]}
  def commands(resources) when is_list(resources) do
    resources
    |> Enum.flat_map(fn resource ->
      case BrokerConfig.actions(resource) do
        [] -> []
        actions -> [{inspect(resource), Enum.map(actions, &action_descriptor(resource, &1))}]
      end
    end)
    |> Map.new()
  end

  @doc """
  Shadow descriptor map. Only resources that declared `mqtt_shadow do
  …` show up.
  """
  @spec shadows([module()]) :: %{required(String.t()) => map()}
  def shadows(resources) when is_list(resources) do
    resources
    |> Enum.filter(&BrokerConfig.uses_shadow_extension?/1)
    |> Enum.map(&{inspect(&1), shadow_descriptor(&1)})
    |> Map.new()
  end

  @doc """
  Per-stream map keyed by stream name. Each value has:

    * `:name`, `:tenant_scope`, `:retention` — from the stream DSL;
    * `:ingest_endpoint` — `"/ingest/<name>"`, where
      `mix soot_telemetry.install` mounts `SootTelemetry.Plug.Ingest`;
    * `:sequence_field` — name of the `monotonic` field, or `nil`;
    * `:schema` — `SootTelemetry.Schema.Fingerprint.descriptor/1`: the
      fields in declaration order with `name`, `type`, `required`,
      `dictionary`, `server_set`, `monotonic`;
    * `:schema_fingerprint` — `SootTelemetry.Schema.Fingerprint.compute/1`,
      the value the ingest endpoint expects in `x-schema-fingerprint`.
  """
  @spec streams([module()]) :: %{required(String.t()) => map()}
  def streams(stream_modules) when is_list(stream_modules) do
    for module <- stream_modules, into: %{} do
      name = StreamInfo.name(module)

      desc = %{
        name: name,
        tenant_scope: tenant_scope(module),
        retention: Map.new(StreamInfo.retention(module)),
        ingest_endpoint: "/ingest/#{name}",
        sequence_field: monotonic_field(module),
        schema: SchemaFingerprint.descriptor(module),
        schema_fingerprint: SchemaFingerprint.compute(module)
      }

      {Atom.to_string(name), desc}
    end
  end

  @doc """
  Trust-chain data: the `certificate_pem` of each record concatenated in
  the order given, and their fingerprints. `opts[:crl_url]`, when set, is
  passed through.
  """
  @spec trust_chain([map()], keyword()) :: %{
          required(:trust_chain_pem) => String.t(),
          required(:fingerprints) => [String.t()],
          optional(:crl_url) => String.t()
        }
  def trust_chain(cas, opts \\ []) when is_list(cas) do
    pem =
      cas
      |> Enum.map(& &1.certificate_pem)
      |> Enum.reject(&is_nil/1)
      |> Enum.join("")

    fingerprints = Enum.map(cas, & &1.fingerprint)

    base = %{trust_chain_pem: pem, fingerprints: fingerprints}

    case Keyword.get(opts, :crl_url) do
      nil -> base
      url -> Map.put(base, :crl_url, url)
    end
  end

  # ─── descriptors ──────────────────────────────────────────────────────

  # A topic or action that does not set qos / retain / payload_format /
  # acl itself takes the `mqtt do ... end` section's value. The bundle
  # carries the resolved values: a device cannot see the section.
  defp topic_descriptor(resource, %Topic{} = t) do
    %{
      pattern: t.pattern,
      as: t.as,
      direction: t.direction,
      qos: effective(resource, t, :qos),
      retain: effective(resource, t, :retain),
      payload_format: effective(resource, t, :payload_format),
      acl: effective(resource, t, :acl)
    }
  end

  defp action_descriptor(resource, %Action{} = a) do
    descriptor = %{
      name: a.name,
      topic: a.topic,
      reply: a.reply == true,
      timeout: a.timeout,
      payload_format: effective(resource, a, :payload_format),
      qos: effective(resource, a, :qos),
      acl: effective(resource, a, :acl)
    }

    # ash_mqtt's listener answers a `reply: true` action on
    # `<topic>/reply/<id>`, where the caller picks the id.
    if descriptor.reply,
      do: Map.put(descriptor, :reply_topic, a.topic <> "/reply/+"),
      else: descriptor
  end

  defp effective(resource, entity, key) do
    case Map.fetch!(entity, key) do
      nil -> section_default(resource, key)
      value -> value
    end
  end

  # Shadow topics always arrive fully resolved, so only the `mqtt`
  # section is consulted.
  defp section_default(resource, key) do
    if BrokerConfig.uses_resource_extension?(resource) do
      case key do
        :qos -> ResourceInfo.mqtt_qos!(resource)
        :retain -> ResourceInfo.mqtt_retain!(resource)
        :payload_format -> ResourceInfo.mqtt_payload_format!(resource)
        :acl -> ResourceInfo.mqtt_acl!(resource)
      end
    end
  end

  defp shadow_descriptor(resource) do
    info = AshMqtt.Shadow.Info

    %{
      base: info.mqtt_shadow_base!(resource),
      qos: info.mqtt_shadow_qos!(resource),
      retain: info.mqtt_shadow_retain!(resource),
      payload_format: info.mqtt_shadow_payload_format!(resource),
      desired_attributes: info.mqtt_shadow_desired_attributes!(resource),
      reported_attributes: info.mqtt_shadow_reported_attributes!(resource)
    }
  end

  defp tenant_scope(module) do
    if StreamInfo.per_tenant?(module), do: :per_tenant, else: :shared
  end

  defp monotonic_field(module) do
    case StreamInfo.monotonic_field(module) do
      nil -> nil
      field -> field.name
    end
  end
end
