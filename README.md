# `soot_contracts`

Builds, signs, stores and serves the **contract bundle**: the device's
read-only view of what the backend declares. A device fetches it from
`/.well-known/soot/contract` to learn which telemetry streams exist and
what their schemas are, which MQTT topics, commands, actions and shadows
the backend declares, where the MQTT broker is, and which CA certificates
to trust.

Depends on [`ash_pki`](https://github.com/soot-iot/ash_pki) (the signing
CA), [`ash_mqtt`](https://github.com/soot-iot/ash_mqtt) (topic, command,
action and shadow declarations), [`soot_telemetry`](https://github.com/soot-iot/soot_telemetry)
(stream schemas) and [`soot_core`](https://github.com/soot-iot/soot_core).
The device-side consumer is
[`soot_device_protocol`](https://github.com/soot-iot/soot_device_protocol).

## Installation

```sh
mix igniter.install soot_contracts@github:soot-iot/soot_contracts
```

`mix soot_contracts.install` (see its docs) generates an
AshPostgres-backed `BundleRow` resource and the `<App>.Contracts` domain
that lists it, and mounts the plug in the router scope that pipes
through `:device_mtls`. When it generated the resource it finishes with
`mix ash.codegen install_soot_contracts`, which writes the migration for
`bundle_rows`; a re-run writes none. It is also composed by
`mix soot.install`.

A host that compiles Ash resources needs
`config :ash, default_string_length_count: :codepoints`; the installer
writes it.

## Building and publishing a bundle

```elixir
ca = ...  # an AshPki.CertificateAuthority record whose key can sign

SootContracts.Bundle.assemble(
  mqtt_resources: [MyApp.Device, MyApp.DeviceShadow],
  telemetry_streams: [MyApp.Telemetry.Vibration],
  trust_chain: [ca]
)
|> SootContracts.Bundle.sign(ca)
|> SootContracts.Publisher.publish!(ca)
```

or, with the trust chain being the signing CA and its parents up to the
root:

```sh
mix soot.contracts.build --signing-ca acme-root [--out priv/contracts/current]
```

The task bundles what the application declares: the telemetry streams
listed under `config :soot_telemetry, streams: [...]` and the resources
of the application's Ash domains that use `AshMqtt.Resource` or
`AshMqtt.Shadow`, and prints which. `--stream MyApp.Telemetry.Vibration`
and `--mqtt MyApp.Device` (both repeatable) name the modules of one
kind instead; `--no-discover` bundles only what is named. The broker
endpoint and the CRL URLs come from configuration:

```elixir
config :soot_contracts, broker: [host: "mqtt.example.com", port: 8883, tls: true]
config :ash_pki, crl_base_url: "https://pki.example.com/crl"
```

## Bundle layout

A bundle is a manifest plus assets. Every asset is text. The JSON assets
are objects with sorted keys; a key is only ever added to these shapes,
never renamed or removed, so a consumer should ignore keys it does not
know.

| path | present | contents |
|---|---|---|
| `topics.json` | always | plain MQTT topics, per resource |
| `commands.json` | always | commands the backend sends and the device handles, per resource |
| `actions.json` | always | requests the device sends and the backend serves, per resource |
| `shadow.json` | always | device shadow declarations, per resource |
| `broker.json` | when a broker is configured | how to connect to the MQTT broker |
| `streams/<name>.json` | per stream | fingerprint, ingest endpoint, sequence field |
| `streams/<name>.arrow_schema` | per stream | the schema descriptor (JSON) |
| `pki/trust_chain.pem` | always | CA certificates, PEM |
| `pki/fingerprints.json` | always | their SHA-256 fingerprints |
| `pki/crl_url.txt` | when CRLs are published | where their CRLs are |

The four MQTT assets are `{}` when no module passed as `:mqtt_resources`
declares anything for them. Topic patterns keep their `:tenant_id` and
`:device_id` placeholders: the device substitutes its own tenant id and
device id. `direction` is always from the device's side: `inbound` means
the device subscribes, `outbound` that it publishes. Values a declaration
leaves to its `mqtt do ... end` section are published resolved.

### `topics.json`

```json
{
  "MyApp.Device": [
    {
      "pattern": "tenants/:tenant_id/devices/:device_id/up",
      "as": "events_out",
      "direction": "outbound",
      "qos": 1,
      "retain": false,
      "payload_format": "json",
      "acl": "tenant_isolated"
    }
  ]
}
```

One entry per `topic` of the `mqtt` section, and four per `mqtt_shadow`
section (the shadow topics, which `shadow.json` describes better).
`direction` is `inbound`, `outbound` or `bidirectional`; `payload_format`
is `json`, `cbor`, `arrow_ipc`, `opaque` or `empty`; `acl` is
`tenant_isolated`, `device_owned`, `public_subscribe` or `public_publish`.
Commands and actions are not listed here.

### `commands.json`

Commands are declared with `command` in the `mqtt` section. The backend
publishes them (`AshMqtt.Runtime.send_command/6`); the device subscribes
to `topic` and handles them.

```json
{
  "MyApp.Device": [
    {
      "name": "reboot",
      "topic": "tenants/:tenant_id/devices/:device_id/cmd/reboot",
      "reply": false,
      "reply_topic": null,
      "timeout": 5000,
      "payload_format": "json",
      "reply_format": null,
      "qos": 1,
      "acl": "device_owned"
    },
    {
      "name": "ping",
      "topic": "tenants/:tenant_id/devices/:device_id/cmd/ping",
      "reply": true,
      "reply_topic": "tenants/:tenant_id/devices/:device_id/cmd/ping/reply/+",
      "timeout": 1000,
      "payload_format": "empty",
      "reply_format": "cbor",
      "qos": 0,
      "acl": "tenant_isolated"
    }
  ]
}
```

Each entry is `AshMqtt.BrokerConfig.command_descriptors/1` as it is, and
every entry has all nine keys. Only resources that declare commands
appear. With `reply: true` the request carries an MQTT 5 response topic
`<topic>/reply/<id>` and correlation data; the device publishes its
answer, in `reply_format`, to that response topic with the same
correlation data. `reply_topic` is the pattern those response topics
match, and what the device is allowed to publish to. `timeout` is how
many milliseconds the backend waits. `payload_format` and `reply_format`
are `json`, `cbor`, `arrow_ipc`, `opaque` or `empty` (no payload).

### `actions.json`

Actions are declared with `action` in the `mqtt` section and are Ash
actions the backend runs (`AshMqtt.Runtime.Listener`). They are the
other direction: the device publishes the request to `topic`.

```json
{
  "MyApp.Device": [
    {
      "name": "claim_config",
      "topic": "tenants/:tenant_id/devices/:device_id/config/claim",
      "reply": true,
      "reply_topic": "tenants/:tenant_id/devices/:device_id/config/claim/reply/+",
      "timeout": 1000,
      "payload_format": "cbor",
      "reply_format": "cbor",
      "qos": 0,
      "acl": "device_owned"
    }
  ]
}
```

The keys are the same nine as in `commands.json`. To get an answer from
a `reply: true` action the device picks an id, subscribes to
`<topic>/reply/<id>` (or to `reply_topic` once), and publishes the
request with that topic as MQTT 5 response topic. The reply has the
request's format, so `reply_format` equals `payload_format` (`json` or
`cbor`), and both `reply_topic` and `reply_format` are `null` for an
action without a reply. `timeout` is how long a caller should wait.

### `shadow.json`

```json
{
  "MyApp.DeviceShadow": {
    "base": "tenants/:tenant_id/devices/:device_id/shadow",
    "topics": {
      "desired":  {"topic": "<base>/desired",  "direction": "inbound",  "qos": 1, "retain": true},
      "delta":    {"topic": "<base>/delta",    "direction": "inbound",  "qos": 1, "retain": false},
      "reported": {"topic": "<base>/reported", "direction": "outbound", "qos": 1, "retain": true},
      "get":      {"topic": "<base>/get",      "direction": "outbound", "qos": 1, "retain": false}
    },
    "qos": 1,
    "retain": true,
    "payload_format": "json",
    "acl": "device_owned",
    "desired_attributes": ["led", "sample_rate"],
    "reported_attributes": ["led", "sample_rate", "uptime_s"]
  }
}
```

One entry per resource with an `mqtt_shadow` section (`topic` values are
written out in full in the asset). This is the protocol of
`AshMqtt.Runtime.ShadowListener`: the device subscribes to `desired` (the
complete desired state) and `delta` (the desired attributes whose
reported value differs), publishes its complete state to `reported`, and
publishes to `get` to be sent the desired state. `retain` at the top is
the section's setting and applies to `desired` and `reported`; `delta`
and `get` are never retained. `payload_format` is `json` or `cbor`. The
attribute lists name what the backend sends on `desired`/`delta` and
accepts on `reported`; an empty list means any attribute.

### `broker.json`

```json
{
  "host": "mqtt.example.com",
  "port": 8883,
  "tls": true,
  "client_certificate": true,
  "mqtt_version": 5,
  "client_id": "device_id",
  "username": "tenant_id"
}
```

From configuration (or the `:broker` option of `Bundle.assemble/1`):

```elixir
config :soot_contracts, broker: [host: "mqtt.example.com", port: 8883, tls: true]
```

`host` is required; `tls` defaults to `true` and `port` to `8883` with
TLS and `1883` without. Without the configuration the asset is absent.
The other four values are fixed, because the broker rules `ash_mqtt`
generates depend on them: the device connects with MQTT 5, presents its
enrolled client certificate when `tls` is `true`
(`client_certificate`), uses its device id as MQTT client id and its
tenant id as MQTT username. Those are the two values the
`:device_id` and `:tenant_id` placeholders of every topic stand for. The
server certificate is verified against `pki/trust_chain.pem`.

### Trust material

`pki/trust_chain.pem` holds the certificates of the certificate
authorities passed as `:trust_chain`, in the order given, each PEM block
ending in a newline. `mix soot.contracts.build` passes the signing CA
followed by its parents up to the root. An authority that is not
`:active` (rotated or revoked) or has no certificate makes
`Bundle.assemble/1` raise.

`pki/fingerprints.json` is `{"fingerprints": ["<hex>", ...]}`: the
lowercase hex SHA-256 of each certificate's DER encoding, in the same
order, computed from the certificates in the PEM.

`pki/crl_url.txt` has one URL per line. By default these are the CRL
distribution points of the trust-chain authorities, in the same order:
`<crl_base_url>/<ca id>.crl`, where `AshPki.Plug.CRL` serves the DER CRL
and which `ash_pki` writes into every certificate the authority issues.
That needs

```elixir
config :ash_pki, crl_base_url: "https://pki.example.com/crl"
```

and without it the asset is absent. `crl_url: "https://..."` (or a list;
`--crl-url` on the mix task) replaces the derived URLs for CRLs published
elsewhere, and `crl_url: false` leaves the asset out. A CRL only exists
at its URL once `AshPki.RevocationList.publish/1` has run for the
authority.

### Telemetry streams

`streams/<name>.arrow_schema` is, despite the name, a JSON document and
not an Arrow IPC schema. It is exactly
`SootTelemetry.Schema.Fingerprint.descriptor/1`:

```json
{
  "name": "vibration",
  "tenant_scope": "per_tenant",
  "fields": [
    {"name": "ts", "type": "timestamp_us", "required": true,
     "dictionary": false, "server_set": false, "monotonic": false},
    {"name": "sequence", "type": "uint64", "required": false,
     "dictionary": false, "server_set": false, "monotonic": true}
  ]
}
```

`fields` is in declaration order. Together with
`streams/<name>.json` this is everything a device needs to encode and
upload a batch: `schema_fingerprint` goes in the `x-schema-fingerprint`
header and equals the fingerprint `SootTelemetry.Registry` stores for the
stream; `ingest_endpoint` is `/ingest/<name>`, the path
`mix soot_telemetry.install` mounts `SootTelemetry.Plug.Ingest` at (a host
that mounts it elsewhere must tell its devices); `sequence_field` names
the `monotonic` field, or is `null`.

### Manifest

```json
{
  "version": 1,
  "generated_at": "2026-04-26T12:00:00Z",
  "fingerprint": "<sha256 hex>",
  "signed_by": "<SHA-256 fingerprint of the signing CA certificate>",
  "signature": "<base64>",
  "assets": {
    "<path>": {"sha256": "<hex>", "size": 123}
  }
}
```

`version` is the manifest format version (always `1`), not the bundle's
version number; that is `BundleRow.version`.

## Canonical JSON, fingerprint, signature

`SootContracts.CanonicalJSON` encodes maps with keys sorted as strings at
every level, lists in order, atoms as strings and `DateTime`/`Date` as
ISO 8601, with no insignificant whitespace (`encode!/1`). Assets are the
pretty-printed variant plus a trailing newline.

* **Fingerprint**: lowercase hex SHA-256 of the canonical JSON of the
  manifest's `assets` object. It identifies the bundle and changes
  exactly when an asset's bytes change. `generated_at` is not part of it.
* **Signature**: over the canonical JSON of the manifest without
  `signature` and `signed_by`, SHA-256, made with the CA's private key
  through its `AshPki.KeyStrategy`; DER as `:public_key.sign/3` produces
  it, then Base64. Any strategy that implements `sign/3` works; a CA
  whose strategy holds no private key (`:imported`) makes
  `Bundle.sign/2` raise.

All manifest values are JSON-native, so a consumer that decodes the
served manifest and re-encodes it canonically gets the signed bytes back.

`SootContracts.Bundle.verify/2` checks what a device checks: every asset
matches its declared hash and size and no undeclared asset is attached;
the fingerprint is the hash of the asset index; the signature verifies
against the CA certificate.

The device and the backend implement canonical JSON and verification
separately. `test/soot_contracts/device_seam_test.exs` runs
`soot_device_protocol`'s refresher, verifier, stream parser, Arrow
encoder and upload pipeline against a bundle published here and against
`SootTelemetry.Plug.Ingest`.

## Persistence

`SootContracts.Publisher.publish!/2` verifies the bundle and stores it
as a `BundleRow` with status `:current`; the previous current row becomes
`:superseded`. Publishing the current fingerprint again is a no-op;
publishing an older fingerprint again (a rollback) makes that row current
again. `BundleRow.retire/2` marks a row `:retired`; nothing calls it for
you.

On Postgres a publish is one transaction and there is one current bundle
at a time, enforced by a partial unique index (identity `one_current`;
`fingerprint` and `version` are unique too). A publish that fails leaves
the previous bundle current, readers never see a moment without a current
bundle, and concurrent publishes run one after another: the last to
commit is current. The ETS default has neither transactions nor unique
indexes, so publish from one process there.

`SootContracts.BundleRow` is an ETS-backed default so the library runs
without a database. The schema lives in the
`SootContracts.Resource.BundleRow` extension and the policies in the
`SootContracts.DefaultPolicies.BundleRow` fragment; a host uses both in
its own AshPostgres resource, lists that resource in one of its own
domains (so `mix ash.codegen` creates the table), and registers it:

```elixir
config :soot_contracts, bundle_row: MyApp.BundleRow
```

The installer generates all three. The extension adds the
`identity_wheres_to_sql` entry AshPostgres needs for the `one_current`
index, so the host resource's `postgres` block only names table and repo.

Manifest and assets are stored as map attributes (`jsonb` on Postgres),
which is why assets must be text.

### Policies

A call without an actor is forbidden. `role: :admin` actors and
`SootContracts.Actors.system(:publisher)` may do everything;
`SootContracts.Actors.system(:public_reader)` may only read. The
publisher, the plug and the mix tasks pass these actors themselves.

## Serving

`SootContracts.Plug.WellKnown`:

```
GET /.well-known/soot/contract                            manifest of the current bundle
GET /.well-known/soot/contract/<fingerprint>              manifest of that bundle
GET /.well-known/soot/contract/<fingerprint>/<asset-path> asset bytes
```

The `ETag` is the fingerprint (`<fingerprint>:<asset-path>` for assets);
a matching `If-None-Match` gets `304`. Superseded bundles stay available
by fingerprint. An unknown or retired fingerprint, an unknown asset, or
no current bundle is `404`; anything but `GET` is `405`.

The plug does not authenticate. Mount it behind `AshPki.Plug.MTLS`:

```elixir
# Phoenix router (what the installer generates)
scope "/" do
  pipe_through :device_mtls
  forward "/.well-known/soot/contract", SootContracts.Plug.WellKnown
end
```

```elixir
# Plug only
defmodule MyApp.ContractsPipeline do
  use Plug.Builder

  plug AshPki.Plug.MTLS, require_known_certificate: true
  plug SootContracts.Plug.WellKnown
end

# in a Plug.Router:
forward "/.well-known/soot/contract", to: MyApp.ContractsPipeline
```

## Diff

`SootContracts.Diff.between(before, after)` compares two bundles (the
output of `Bundle.assemble/1`, `BundleRow` records, or `nil`) by asset
path and bytes:

```elixir
%{
  before: "<fingerprint or nil>",
  after: "<fingerprint or nil>",
  added: ["<path>", ...],
  removed: ["<path>", ...],
  changed: [%{path: "<path>", before: "<bytes>", after: "<bytes>"}]
}
```

```sh
mix soot.contracts.diff --before <fingerprint> [--after <fingerprint>]
```

prints the same as JSON with only the paths under `changed`. Without
`--after` the comparison is against the current bundle; without
`--before`, against nothing.

## Not provided

* Bundles are served whole; there is no compression or delta update.
* There is no scheduled or automatic republish: a bundle changes when
  you publish one.
* The manifest signature is made with a CA key directly; there is no
  separate bundle-signing certificate.

## Development

```sh
mix test

# installer and tasks in a generated app on Postgres (creates and drops
# the database it is given)
DATABASE_URL=ecto://postgres:postgres@127.0.0.1:5432/soot_contracts_generated_app \
  test/integration/generated_app.sh
```

The checks CI runs are listed in `.github/workflows/elixir.yml`.
