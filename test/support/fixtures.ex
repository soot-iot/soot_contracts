defmodule SootContracts.Test.Fixtures.Device do
  @moduledoc false

  use Ash.Resource,
    domain: SootContracts.Test.Fixtures.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshMqtt.Resource]

  attributes do
    uuid_primary_key :id
  end

  actions do
    defaults [:read, :destroy, :create]

    action :report_fault, :boolean do
      run fn _input, _context -> {:ok, true} end
    end

    action :claim_config, :string do
      run fn _input, _context -> {:ok, "config"} end
    end
  end

  mqtt do
    qos(1)
    payload_format(:json)
    acl(:tenant_isolated)

    topic("tenants/:tenant_id/devices/:device_id/cmd",
      as: :cmd_in,
      direction: :inbound
    )

    topic("tenants/:tenant_id/devices/:device_id/up",
      as: :events_out,
      direction: :outbound
    )

    topic "tenants/:tenant_id/devices/:device_id/blob",
      as: :blob_out,
      direction: :outbound,
      qos: 0,
      retain: true,
      payload_format: :opaque,
      acl: :device_owned

    # Served by the backend, called by the device.
    action :report_fault, topic: "tenants/:tenant_id/devices/:device_id/fault"

    action :claim_config,
      topic: "tenants/:tenant_id/devices/:device_id/config/claim",
      reply: true,
      timeout: 1_000,
      qos: 0,
      payload_format: :cbor,
      acl: :device_owned

    # Sent by the backend, handled by the device.
    command :reboot, topic: "tenants/:tenant_id/devices/:device_id/cmd/reboot"

    command :ping,
      topic: "tenants/:tenant_id/devices/:device_id/cmd/ping",
      reply: true,
      timeout: 1_000,
      qos: 0,
      payload_format: :empty,
      reply_format: :cbor,
      acl: :tenant_isolated
  end
end

defmodule SootContracts.Test.Fixtures.DeviceShadow do
  @moduledoc false

  use Ash.Resource,
    domain: SootContracts.Test.Fixtures.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshMqtt.Shadow]

  attributes do
    uuid_primary_key :id
  end

  actions do
    defaults [:read, :destroy, :create]
  end

  mqtt_shadow do
    base("tenants/:tenant_id/devices/:device_id/shadow")
    as(:device_shadow)
    qos(1)
    retain(true)
    payload_format(:json)

    desired_attributes([:led, :sample_rate])
    reported_attributes([:led, :sample_rate, :uptime_s])
  end
end

defmodule SootContracts.Test.Fixtures.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    allow_unregistered? true

    resource SootContracts.Test.Fixtures.Device
    resource SootContracts.Test.Fixtures.DeviceShadow
  end
end

defmodule SootContracts.Test.Fixtures.Vibration do
  @moduledoc false
  use SootTelemetry.Stream.Definition

  telemetry_stream do
    name :vibration
    tenant_scope(:per_tenant)
    retention(months: 12)

    fields do
      field :ts, :timestamp_us, required: true
      field :ingest_ts, :timestamp_us, server_set: true
      field :device_id, :string, dictionary: true, server_set: true, required: true
      field :tenant_id, :string, dictionary: true, server_set: true, required: true
      field :axis_x, :float32
      field :sequence, :uint64, monotonic: true
    end

    clickhouse do
      engine("MergeTree")
      order_by([:tenant_id, :device_id, :ts])
    end
  end
end

defmodule SootContracts.Test.Helpers do
  @moduledoc false

  def fresh_ca!(name \\ "test-root") do
    {:ok, ca} =
      AshPki.CertificateAuthority.create_root(
        name,
        "/CN=#{name}/O=SootContracts Test",
        %{validity_days: 365},
        authorize?: false
      )

    ca
  end

  def reset_ets! do
    for resource <- [
          AshPki.Certificate,
          AshPki.CertificateAuthority,
          AshPki.RevocationList,
          AshPki.EnrollmentToken,
          SootContracts.BundleRow,
          SootTelemetry.Schema,
          SootTelemetry.StreamRow,
          SootTelemetry.IngestSession
        ] do
      try do
        :ets.delete_all_objects(resource)
      rescue
        _ -> :ok
      end
    end
  end
end

defmodule SootContracts.Test.CapturingWriter do
  @moduledoc """
  `SootTelemetry.Writer` that hands each accepted batch to the process
  registered in the application env, so a test can look at the body the
  device sent.
  """
  @behaviour SootTelemetry.Writer

  @impl true
  def write(batch) do
    case Application.get_env(:soot_contracts, :capturing_writer_pid) do
      nil -> :ok
      pid -> send(pid, {:ingested, batch})
    end

    :ok
  end
end

defmodule SootContracts.Test.AssignDevice do
  @moduledoc """
  Stands in for the `:device_mtls` pipeline (`AshPki.Plug.MTLS` and
  `SootCore.Plug.MTLS.Resolver`): assigns the authenticated device the
  ingest plug reads.
  """
  @behaviour Plug

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    Plug.Conn.assign(
      conn,
      :soot_core_device,
      Application.fetch_env!(:soot_contracts, :test_device)
    )
  end
end

defmodule SootContracts.Test.Backend do
  @moduledoc """
  The backend as a device sees it, minus TLS: a router that forwards to
  the contract endpoint and the telemetry ingest endpoint the way the
  installers mount them.
  """
  use Plug.Router

  plug(SootContracts.Test.AssignDevice)
  plug(:match)
  plug(:dispatch)

  forward("/.well-known/soot/contract", to: SootContracts.Plug.WellKnown)
  forward("/ingest", to: SootTelemetry.Plug.Ingest)

  match _ do
    send_resp(conn, 404, "")
  end
end
