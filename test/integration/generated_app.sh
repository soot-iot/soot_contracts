#!/usr/bin/env bash
# End-to-end check of `mix soot_contracts.install` and the
# `mix soot.contracts.*` tasks in a freshly generated application on
# Postgres.
#
#   DATABASE_URL=ecto://postgres:postgres@127.0.0.1:5432/soot_contracts_generated_app \
#     test/integration/generated_app.sh
#
# Creates a throwaway Mix project in a temp directory whose only
# dependencies are this checkout and igniter (no ash_postgres, no config:
# the installers have to bring all of that), runs `mix ash_pki.install`
# and `mix soot_contracts.install`, runs the migrations they generated,
# runs the installer again, creates a CA, publishes a bundle
# with `mix soot.contracts.build`, and then runs
# test/integration/generated_app_check.exs inside the app, in a separate
# BEAM, so everything it sees comes from Postgres. The database named in
# DATABASE_URL is created by the script and dropped again at the end.
set -euo pipefail

: "${DATABASE_URL:?set DATABASE_URL to a database this script may create and drop}"

repo="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
app="$work/contracts_host"
export MIX_ENV=dev

cleanup() {
  status=$?
  if [ -d "$app/_build" ]; then (cd "$app" && mix ecto.drop --quiet >/dev/null 2>&1 || true); fi
  rm -rf "$work"
  exit $status
}
trap cleanup EXIT

step() { printf '\n==> %s\n' "$*"; }
fail() { echo "FAILED: $*"; exit 1; }

step "Generating host application in $app"
(cd "$work" && mix new contracts_host --sup >/dev/null)
cd "$app"

cat > mix.exs <<MIX
defmodule ContractsHost.MixProject do
  use Mix.Project

  def project do
    [app: :contracts_host, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], mod: {ContractsHost.Application, []}]
  end

  defp deps do
    [
      {:soot_contracts, path: "$repo"},
      {:igniter, "~> 0.9"}
    ]
  end
end
MIX

# A telemetry stream and an MQTT resource for the bundle to describe.
cat > lib/contracts_host/vibration.ex <<'STREAM'
defmodule ContractsHost.Vibration do
  use SootTelemetry.Stream.Definition

  telemetry_stream do
    name :vibration
    tenant_scope :per_tenant

    fields do
      field :ts, :timestamp_us, required: true
      field :tenant_id, :string, server_set: true, required: true
      field :device_id, :string, server_set: true, required: true
      field :axis_x, :float32
      field :sequence, :uint64, monotonic: true
    end

    clickhouse do
      engine "MergeTree"
      order_by [:tenant_id, :device_id, :ts]
    end
  end
end
STREAM

mix deps.get >/dev/null

step "mix ash_pki.install, mix soot_contracts.install"
mix ash_pki.install --yes
mix soot_contracts.install --yes

grep -q "fragments: \[SootContracts.DefaultPolicies.BundleRow\]" lib/contracts_host/bundle_row.ex ||
  { echo "generated BundleRow does not use the policy fragment"; exit 1; }
grep -q "certificate_authority ContractsHost.CertificateAuthority" lib/contracts_host/bundle_row.ex ||
  { echo "generated BundleRow does not point at the host's CertificateAuthority"; exit 1; }

# Point the generated Repo at the database under test.
cat >> config/dev.exs <<'CONFIG'

config :contracts_host, ContractsHost.Repo, url: System.fetch_env!("DATABASE_URL"), pool_size: 20
config :logger, level: :warning

# Where the host serves CRLs (AshPki.Plug.CRL) and where devices reach MQTT.
config :ash_pki, crl_base_url: "https://pki.example.com/crl"
config :soot_contracts, broker: [host: "mqtt.example.com", port: 8883, tls: true]
CONFIG

# Each installer composes `ash_postgres.install`, which queues
# `mix ash.codegen initialize`; two migrations of that name would not
# run. Each installer names its own instead.
step "The installers' codegen: install_ash_pki, then install_soot_contracts with bundle_rows"
ls priv/repo/migrations/*_install_ash_pki.exs >/dev/null ||
  fail "no migration named install_ash_pki: $(ls priv/repo/migrations 2>/dev/null)"
ls priv/repo/migrations/*_install_soot_contracts.exs >/dev/null ||
  fail "no migration named install_soot_contracts: $(ls priv/repo/migrations)"
if ls priv/repo/migrations | grep -v -E '_install_(ash_pki|soot_contracts)(_extensions_[0-9]+)?\.exs$'; then
  fail "migrations not named after the two installers"
fi
grep -q "create table(:bundle_rows" priv/repo/migrations/*_install_soot_contracts.exs ||
  fail "install_soot_contracts does not create table bundle_rows"
grep -q "bundle_rows_one_current_index" priv/repo/migrations/*_install_soot_contracts.exs ||
  fail "install_soot_contracts does not create the one-current unique index"
empty="$(find . -path ./deps -prune -o -path ./_build -prune -o -type f -empty -print)"
test -z "$empty" || fail "empty files generated: $empty"
test -s priv/contracts/.gitkeep || fail "priv/contracts/.gitkeep was not written"

step "mix ash.setup"
mix ash.setup

step "mix ash.codegen --check (nothing left to generate)"
mix ash.codegen --check

step "running the installer again changes nothing and generates no migration"
before="$(find lib config priv mix.exs .formatter.exs -type f | sort | xargs cat | sha256sum)"
mix soot_contracts.install --yes >/dev/null
after="$(find lib config priv mix.exs .formatter.exs -type f | sort | xargs cat | sha256sum)"
test "$before" = "$after" || fail "second installer run changed files"
mix ash.codegen --check

step "mix ash_pki.init"
mix ash_pki.init --out priv/pki >/dev/null

step "mix soot.contracts.build (writes to the installer's :output_dir)"
mix soot.contracts.build --signing-ca intermediate --stream ContractsHost.Vibration
for file in manifest.json topics.json commands.json actions.json shadow.json broker.json \
  streams/vibration.json streams/vibration.arrow_schema \
  pki/trust_chain.pem pki/fingerprints.json pki/crl_url.txt; do
  test -s "priv/contracts/current/$file" || { echo "priv/contracts/current/$file missing"; exit 1; }
done

step "the trust chain is the signing CA and its root, and openssl accepts it"
test "$(grep -c 'BEGIN CERTIFICATE' priv/contracts/current/pki/trust_chain.pem)" = 2 ||
  { echo "pki/trust_chain.pem does not hold two certificates"; exit 1; }
openssl verify -CAfile priv/pki/root_ca.pem priv/contracts/current/pki/trust_chain.pem
test "$(wc -l < priv/contracts/current/pki/crl_url.txt)" = 2 ||
  { echo "pki/crl_url.txt does not hold one URL per certificate"; exit 1; }
grep -q '^https://pki.example.com/crl/[0-9a-f-]*\.crl$' priv/contracts/current/pki/crl_url.txt ||
  { echo "pki/crl_url.txt is not built from crl_base_url"; exit 1; }
grep -q '"host": "mqtt.example.com"' priv/contracts/current/broker.json ||
  { echo "broker.json does not carry the configured host"; exit 1; }
first="$(sed -n 's/.*"fingerprint": "\([0-9a-f]*\)".*/\1/p' priv/contracts/current/manifest.json)"

step "the signature in manifest.json verifies with openssl against the CA certificate"
mix run "$repo/test/integration/generated_app_signing_body.exs" priv/contracts/current "$work/sig"
openssl x509 -in priv/pki/intermediate_ca.pem -pubkey -noout > "$work/ca.pub"
openssl dgst -sha256 -verify "$work/ca.pub" -signature "$work/sig/signature.der" "$work/sig/body.json"

step "a second build with another CRL URL supersedes the first"
mix soot.contracts.build --signing-ca intermediate --stream ContractsHost.Vibration \
  --crl-url https://crl.example.com/intermediate.crl
second="$(sed -n 's/.*"fingerprint": "\([0-9a-f]*\)".*/\1/p' priv/contracts/current/manifest.json)"
test "$first" != "$second" || { echo "fingerprint did not change"; exit 1; }

step "mix soot.contracts.diff"
mix soot.contracts.diff --before "$first" | tee "$work/diff.json"
grep -q '"pki/crl_url.txt"' "$work/diff.json" || { echo "diff does not list pki/crl_url.txt"; exit 1; }
test "$(cat priv/contracts/current/pki/crl_url.txt)" = "https://crl.example.com/intermediate.crl" ||
  { echo "--crl-url did not replace the derived URLs"; exit 1; }

step "Checks inside the application (separate BEAM: rows come from Postgres)"
mix run "$repo/test/integration/generated_app_check.exs" "$first" "$second"

# Last, because it rewrites the schema: a resource that is gone (file,
# snapshot and table) is generated again by the installer, and the
# migration for it must not reuse the name of the first one, or Ecto
# refuses to migrate at all.
step "re-installing after the generated resource was deleted: a second, differently named migration"
rm lib/contracts_host/bundle_row.ex
rm -rf priv/resource_snapshots/repo/bundle_rows
mix run -e 'ContractsHost.Repo.query!("DROP TABLE bundle_rows")'
mix soot_contracts.install --yes >/dev/null
test -f lib/contracts_host/bundle_row.ex || fail "installer did not generate BundleRow again"
ls priv/repo/migrations/*_install_soot_contracts_2.exs >/dev/null ||
  fail "no migration named install_soot_contracts_2: $(ls priv/repo/migrations)"
test "$(ls priv/repo/migrations/*_install_soot_contracts.exs | wc -l)" = 1 ||
  fail "two migrations named install_soot_contracts"
mix ash.migrate
mix ash.codegen --check

step "generated app OK"
