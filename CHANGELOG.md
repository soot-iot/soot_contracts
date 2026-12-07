# Changelog

All notable changes to `soot_contracts` are documented here. The
format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and the project adheres to semantic versioning.

## [Unreleased]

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

### Changed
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
- `commands.json` entries carry the action's `acl` and, for
  `reply: true` actions, `reply_topic` (`<topic>/reply/+`), following
  ash_mqtt's action ACLs and reply-topic rule.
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
