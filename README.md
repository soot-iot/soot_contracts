# `soot_contracts`

Builds, signs, stores and serves the **contract bundle**: the device's
read-only view of what the backend declares. A device fetches it from
`/.well-known/soot/contract` to learn which telemetry streams exist and
what their schemas are, which MQTT topics, commands and shadows the
backend declares, and which CA certificates to trust.

Depends on [`ash_pki`](https://github.com/soot-iot/ash_pki) (the signing
CA), [`ash_mqtt`](https://github.com/soot-iot/ash_mqtt) (topic, action and
shadow declarations), [`soot_telemetry`](https://github.com/soot-iot/soot_telemetry)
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
through `:device_mtls`. It is also composed by `mix soot.install`.

A host that compiles Ash resources needs
`config :ash, default_string_length_count: :codepoints`; the installer
writes it.

## Building and publishing a bundle

```elixir
ca = ...  # an AshPki.CertificateAuthority record whose key can sign

SootContracts.Bundle.assemble(
  mqtt_resources: [MyApp.Device, MyApp.DeviceShadow],
  telemetry_streams: [MyApp.Telemetry.Vibration],
  trust_chain: [ca],
  crl_url: "https://crl.example.com/root.crl"
)
|> SootContracts.Bundle.sign(ca)
|> SootContracts.Publisher.publish!(ca)
```

or, for the common case of one signing CA that is also the trust chain:

```sh
mix soot.contracts.build \
      --signing-ca acme-root \
      --mqtt MyApp.Device --mqtt MyApp.DeviceShadow \
      --stream MyApp.Telemetry.Vibration \
      [--crl-url https://crl.example.com/root.crl] \
      [--out priv/contracts/current]
```

The bundle only contains the modules you name. Nothing is discovered
automatically.

## Bundle layout

A bundle is a manifest plus assets. Every asset is text.

| path | contents |
|---|---|
| `topics.json` | `{"<Resource module>": [topic, ...]}`; each topic has `pattern`, `as`, `direction`, `qos`, `retain`, `payload_format`, `acl` |
| `commands.json` | `{"<Resource module>": [action, ...]}` for resources that declare `mqtt` actions; each has `name`, `topic`, `reply`, `timeout` (ms), `payload_format`, `qos`, `acl`, and with `reply: true` also `reply_topic` (`<topic>/reply/+`) |
| `shadow.json` | `{"<Resource module>": {...}}` for resources using `AshMqtt.Shadow`: `base`, `qos`, `retain`, `payload_format`, `desired_attributes`, `reported_attributes` |
| `streams/<name>.json` | per stream: `name`, `schema_fingerprint`, `ingest_endpoint`, `sequence_field`, `tenant_scope`, `retention` |
| `streams/<name>.arrow_schema` | per stream: the schema descriptor the fingerprint is computed from (JSON, see below) |
| `pki/trust_chain.pem` | the certificates passed as `:trust_chain`, concatenated in the order given |
| `pki/fingerprints.json` | `{"fingerprints": [...]}`: the SHA-256 fingerprints of those certificates |
| `pki/crl_url.txt` | only with `:crl_url`: the URL and a newline |

Topic and action values that a declaration leaves to its `mqtt do ... end`
section (`qos`, `retain`, `payload_format`, `acl`) are published resolved.
Topic patterns keep their `:tenant_id` / `:device_id` placeholders; the
device substitutes its own identity.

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
you. Publishing is not transactional, so run it from one place.

`SootContracts.BundleRow` is an ETS-backed default so the library runs
without a database. The schema lives in the
`SootContracts.Resource.BundleRow` extension and the policies in the
`SootContracts.DefaultPolicies.BundleRow` fragment; a host uses both in
its own AshPostgres resource, lists that resource in one of its own
domains (so `mix ash.codegen` creates the table), and registers it:

```elixir
config :soot_contracts, bundle_row: MyApp.BundleRow
```

The installer generates all three.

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
