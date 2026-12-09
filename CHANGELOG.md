# Changelog

All notable changes to `soot_contracts` are documented here. The
format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the project adheres to semantic versioning.

## [Unreleased]

### Changed
- `mix soot.contracts.build` no longer needs every module named. Without
  `--stream` it bundles the streams under
  `config :soot_telemetry, streams: [...]`, without `--mqtt` the
  resources of the application's Ash domains that use
  `AshMqtt.Resource` or `AshMqtt.Shadow`, and it prints what it
  bundled. Naming modules of a kind still replaces the found ones for
  that kind; `--no-discover` restores the old behaviour (only what is
  named).

### Fixed
- `mix soot_contracts.install` left the project without a migration for
  `bundle_rows` unless `mix ash.codegen` was run by hand, and run after
  another installer it left two migrations named `initialize`, which do
  not run. It now queues one `mix ash.codegen install_soot_contracts`
  when (and only when) it generated the resource, drops the
  `initialize` that `ash_postgres.install` queues, and picks
  `install_soot_contracts_2`, `_3`, ... when a migration with the name
  exists already. Run directly in a project without `:ash_postgres` it
  adds and fetches the dependency (and declares it in `installs:` for
  `mix igniter.install`) instead of generating a resource that cannot
  compile. `priv/contracts/.gitkeep` was never written (Igniter skips
  empty files); it has a line of content now.

### Security
- `mix soot.contracts.build` read the signing CA as ash_pki's
  `:trust_loader` system actor, the only reason that actor was allowed
  to see CA private keys. It now reads it as `:issuer`, and ash_pki no
  longer shows the key descriptor to `:trust_loader`. `Bundle.sign/2`
  raises an `ArgumentError` naming the fix when it is handed a CA whose
  key descriptor was withheld.

### Fixed
- `Plug.WellKnown` answered `404 no_route` for every request when mounted
  with `forward "/.well-known/soot/contract", ...`, which is how the
  installer mounts it: it matched on `path_info` only, and `forward`
  moves the prefix to `script_name`. It now works forwarded (also from a
  nested router) and called with the full path.
- `topics.json` and `commands.json` published `null` for `qos`, `retain`,
  `payload_format` and `acl` wherever a topic or action relied on its
  `mqtt` section's value. The resolved values are published.
- `Publisher.publish!/2` with a fingerprint published earlier but no
  longer current (a rollback) returned the old row and left the newer
  bundle current. It now makes that row current again (new `reinstate`
  action on the `BundleRow` extension).
- `mix soot.contracts.build` looked the signing CA up without an actor
  (forbidden by `ash_pki`'s policies) and in `AshPki.CertificateAuthority`
  only. It uses `AshPki.certificate_authority/0` with a system actor.
- `Bundle.sign/2` and `Bundle.verify/2` only accepted
  `%AshPki.CertificateAuthority{}`; a host's own CA resource works now.
- `config :soot_contracts, :output_dir` was written by the installer and
  read by nothing. `mix soot.contracts.build` now writes the published
  bundle to `<output_dir>/current` unless `--out` says otherwise.
- The installer generated a `BundleRow` in `SootContracts.Domain`, which
  does not list it, so `mix ash.codegen` never produced the
  `bundle_rows` table. It now generates an `<App>.Contracts` domain that
  lists the resource and registers that domain in `:ash_domains`
  (instead of `SootContracts.Domain`).
- The installer generated a `BundleRow` pointing at
  `<App>.CertificateAuthority` even when the project has no such module.
- The installer's notice claimed the endpoint was mounted when no router
  was found, and suggested `mix ash.codegen --name ...`.

- `commands.json` listed the resource's `mqtt` actions, which the
  backend serves, as if they were commands for the device. It now lists
  the `command` declarations (`AshMqtt.BrokerConfig.command_descriptors/1`);
  actions are in the new `actions.json`.
- Certificates in `pki/trust_chain.pem` were joined without a newline
  between `-----END CERTIFICATE-----` and the next block.
- `pki/fingerprints.json` took each fingerprint from the CA record; it is
  now computed from the certificate in the chain.
- `Bundle.assemble/1` put any CA record into the trust chain, also a
  revoked or rotated one, and skipped one without a certificate while
  still listing its fingerprint. Both raise now.
- `Publisher.publish!/2` was several independent writes: a failure half
  way could leave no current bundle, and concurrent publishes two. With a
  transactional data layer it is one transaction; see "One current
  bundle" in `SootContracts.Publisher`.

### Changed
- `shadow.json` entries also carry `topics` (the `desired`, `reported`,
  `delta` and `get` topics with direction, qos and retain) and `acl`.
- `commands.json` entries always have all nine keys of a command
  descriptor (`reply_topic` and `reply_format` are `null` without a
  reply; `reply_format` is new).
- `pki/crl_url.txt` defaults to the URLs `AshPki.Plug.CRL` serves the
  trust chain's CRLs at (`config :ash_pki, crl_base_url:`), one per
  line. `:crl_url` / `--crl-url` replaces them; `crl_url: false` omits
  the asset.
- `mix soot.contracts.build` builds the trust chain from the signing CA
  and its parents up to the root, instead of the signing CA alone.
- The `BundleRow` extension adds the identities `unique_version` and, on
  data layers with unique indexes, `one_current` (at most one row with
  `status: :current`; a partial unique index on Postgres, for which the
  extension sets `identity_wheres_to_sql`). An existing host needs
  `mix ash.codegen` and a migration.
- Follows soot_telemetry (server-set `tenant_id`/`device_id`, tenant
  scope rules, authenticated-device assign, Arrow body validation),
  ash_mqtt (real Ash actions, commands, shadow protocol) and ash_pki
  (strict mTLS, CRL serving) as of their current `main`.
- Elixir 1.20.5 / OTP 29.1.3; `elixir: "~> 1.18"`; Ash 3.39, Plug 1.20,
  Igniter 0.9. `x509` is a declared dependency.
- `manifest.generated_at` is an ISO 8601 string (to the second by
  default) instead of a `DateTime`, so the manifest is the same data
  before and after a JSON round trip.
- `Bundle.verify/2` also checks that the manifest fingerprint is the hash
  of its asset index (`{:error, :fingerprint_mismatch}`), accepts
  string-keyed manifests (a row read back from Postgres, a decoded
  served manifest), and returns `{:error, {:invalid_ca_certificate, _}}`
  for an unusable CA certificate.
- `Publisher.publish!/2` verifies the bundle against the CA first and
  raises on an unsigned or inconsistent one. `Publisher.current/0`
  raises on a read error instead of returning `nil`.
- Policies moved to the `SootContracts.DefaultPolicies.BundleRow`
  fragment, used by both the library resource and the generated one.
  `:public_reader` is now read-only; it could previously run every
  action.
- The installer writes `config :ash, default_string_length_count:
  :codepoints`.
- `.formatter.exs` exports `certificate_authority: 1`.

### Removed
- `SootContracts.Application` (an empty supervisor).
- The installer's `--example` flag, which did nothing.
- `QUALITY-REVIEW.md`; its findings are resolved.
- The copied `priv/credo/checks/no_authorize_false.ex`; `.credo.exs` uses
  `AshPki.Credo.NoAuthorizeFalse`, which ash_pki now ships.

### Added
- `actions.json`: the backend-served `mqtt` actions a device may call,
  with the same keys as a command (`SootContracts.Sources.actions/1`).
- `broker.json`: MQTT host, port, TLS and the identity a device connects
  with, from `config :soot_contracts, broker: [host:, port:, tls:]` or
  the `:broker` option of `Bundle.assemble/1`
  (`SootContracts.Sources.broker/1`).
- Concurrency checks in `test/integration/generated_app_check.exs`:
  racing publishes, a failing publish, readers during publishes.
- `SootContracts.Bundle.manifest_json/1`.
- `test/soot_contracts/device_seam_test.exs`: `soot_device_protocol`'s
  contract refresher, bundle verifier, stream parser, Arrow encoder and
  telemetry pipeline run against bundles published by this library and
  against `SootTelemetry.Plug.Ingest`.
- `test/integration/generated_app.sh` (CI job `generated-app`): the
  installer, migrations, `mix soot.contracts.build` / `diff`, an
  `openssl` check of the manifest signature, and publisher and plug
  checks in a generated application on Postgres.
- `mix soot_contracts.install` generates an AshPostgres-backed
  `BundleRow` in the host app and registers it under
  `config :soot_contracts, bundle_row:`.
- `BundleRow` `belongs_to :signed_by_ca`.

## [0.1.0] - 2026-04-26

### Added
- Initial Phase 6 release: contract bundle assembly, canonical-JSON
  encoding, sign/verify against an `AshPki.CertificateAuthority`,
  `Publisher.publish!/2` with idempotent fingerprinting + supersession,
  `Plug.WellKnown` serving the bundle at `/.well-known/soot/contract`,
  `Diff.between/2` over manifests, and the `mix soot.contracts.build`
  / `mix soot.contracts.diff` tasks.
