defmodule SootContracts.Bundle do
  @moduledoc """
  Assemble, fingerprint, sign, and verify contract bundles.

  A bundle is a map:

      %{
        manifest: %{
          version: 1,
          generated_at: "<iso8601>",
          fingerprint: "<sha256-hex>",
          signed_by: nil | "<ca-fingerprint>",
          signature: nil | "<base64>",
          assets: %{ "<path>" => %{sha256: "<hex>", size: integer} }
        },
        assets: %{ "<path>" => binary }
      }

  `assemble/1` produces an unsigned bundle. `sign/2` adds the
  `signed_by` + `signature` fields. `verify/2` checks the assets, the
  fingerprint and the signature against a certificate authority's
  public key.

  The fingerprint is the SHA-256 over the canonical JSON of the
  per-asset content hashes (so it changes iff *any* asset's bytes
  change). The signature is over the manifest body excluding the
  `signature`/`signed_by` fields, again as canonical JSON
  (`signing_body/1`).

  ## The manifest is plain JSON data

  Every value in the manifest is a string, an integer, `nil` or a map
  of those, so the manifest survives a JSON round trip unchanged. That
  is what makes the signature checkable on the far side: a device (and
  `verify/2` on a row read back from a JSON column, which comes back
  with string keys) rebuilds the exact signed bytes from the decoded
  manifest. `sign/2`, `verify/2` and `signing_body/1` accept atom or
  string keys.

  ## Certificate authorities

  `sign/2` and `verify/2` take a certificate authority record: the
  library's `AshPki.CertificateAuthority` or the resource configured
  under `config :ash_pki, certificate_authority:`. Signing needs its
  `key_strategy`, `key_descriptor` and `fingerprint`; verifying needs
  only `certificate_pem`.

  The signature is ECDSA or RSA (whatever key the CA holds) over
  SHA-256, DER-encoded as `:public_key.sign/3` produces it, then
  Base64. Signing works with every `AshPki.KeyStrategy` that
  implements `sign/3`; strategies that hold no signing material
  (`:imported`) make `sign/2` raise.
  """

  alias SootContracts.CanonicalJSON
  alias SootContracts.Sources

  @bundle_version 1

  @doc """
  Build an unsigned bundle from input sources.

  Options:
    * `:mqtt_resources` — list of modules using `AshMqtt.Resource` /
      `AshMqtt.Shadow`. Default: `[]`.
    * `:telemetry_streams` — list of modules using
      `SootTelemetry.Stream`. Default: `[]`.
    * `:trust_chain` — list of `AshPki.CertificateAuthority` records
      to include in `pki/trust_chain.pem`. Default: `[]`.
      Each must be `:active` and have a certificate.
    * `:crl_url` — a URL or list of URLs for `pki/crl_url.txt`, or
      `false` for none. Default: the URL `AshPki.Plug.CRL` serves each
      trust-chain authority's CRL at, which needs
      `config :ash_pki, crl_base_url:` (see
      `SootContracts.Sources.trust_chain/2`).
    * `:broker` — the MQTT broker devices connect to, for
      `broker.json`: `[host: "mqtt.example.com", port: 8883, tls: true]`,
      or `false` for none. Default: `config :soot_contracts, :broker`
      (see `SootContracts.Sources.broker/1`).
    * `:generated_at` — `DateTime` to stamp into the manifest (as an
      ISO 8601 string). Default: `DateTime.utc_now/0`, truncated to the
      second. Override in tests for deterministic output.
  """
  @spec assemble(keyword()) :: map()
  def assemble(opts \\ []) do
    mqtt = Keyword.get(opts, :mqtt_resources, [])
    streams = Keyword.get(opts, :telemetry_streams, [])
    trust = Keyword.get(opts, :trust_chain, [])
    crl_url = Keyword.get(opts, :crl_url)
    now = Keyword.get_lazy(opts, :generated_at, &now/0)

    broker =
      case Keyword.get(opts, :broker) do
        nil -> Application.get_env(:soot_contracts, :broker)
        false -> nil
        config -> config
      end

    asset_blobs = build_assets(mqtt, streams, trust, crl_url) ++ broker_assets(broker)
    asset_index = Map.new(asset_blobs, fn {path, body} -> {path, asset_meta(body)} end)
    fingerprint = compute_fingerprint(asset_index)

    %{
      manifest: %{
        version: @bundle_version,
        generated_at: DateTime.to_iso8601(now),
        fingerprint: fingerprint,
        signed_by: nil,
        signature: nil,
        assets: asset_index
      },
      assets: Map.new(asset_blobs)
    }
  end

  @doc """
  Sign the bundle's manifest with `ca`'s key, through its
  `AshPki.KeyStrategy`. Returns the bundle with `manifest.signed_by`
  (the CA's certificate fingerprint) and `manifest.signature`
  populated.

  The CA record has to carry its key descriptor: read it as
  `AshPki.Actors.system(:issuer)`. Every other actor, admins and
  `:trust_loader` included, gets `%Ash.ForbiddenField{}` in its place.

  Raises `ArgumentError` when the key descriptor was withheld or the
  CA's key strategy cannot sign.
  """
  @spec sign(map(), map()) :: map()
  def sign(_bundle, %{key_descriptor: %Ash.ForbiddenField{}} = ca) do
    raise ArgumentError,
          "cannot sign with certificate authority #{inspect(Map.get(ca, :name))}: its key " <>
            "descriptor was withheld from the actor that read it. Read the signing CA as " <>
            "AshPki.Actors.system(:issuer)."
  end

  def sign(%{manifest: manifest} = bundle, %{key_strategy: _, key_descriptor: _} = ca) do
    signature = sign_body(ca, signing_body(manifest))

    manifest =
      manifest
      |> put_field(:signed_by, ca.fingerprint)
      |> put_field(:signature, Base.encode64(signature))

    %{bundle | manifest: manifest}
  end

  @doc """
  Check a bundle the way a device does:

    1. every asset listed in the manifest is present and its bytes match
       the declared SHA-256 and size, and no undeclared asset is attached;
    2. the manifest's `fingerprint` is the SHA-256 of the canonical JSON
       of its asset index;
    3. the signature verifies against the public key in `ca`'s
       certificate.

  `bundle` is anything with `:manifest` and `:assets`: the output of
  `assemble/1` + `sign/2`, or a `BundleRow` record.

  Returns `{:ok, bundle}` or `{:error, reason}` where reason is
  `{:asset_mismatch, path}`, `:extraneous_asset`,
  `:fingerprint_mismatch`, `:unsigned_bundle`, `:invalid_signature`, or
  the error from decoding the CA certificate.
  """
  @spec verify(map(), map()) :: {:ok, map()} | {:error, term()}
  def verify(%{manifest: manifest, assets: assets} = bundle, %{certificate_pem: pem}) do
    with :ok <- verify_assets(field(manifest, :assets), assets),
         :ok <- verify_fingerprint(manifest),
         {:ok, signature} <- decode_signature(field(manifest, :signature)),
         {:ok, public} <- public_key_for(pem),
         true <- :public_key.verify(signing_body(manifest), :sha256, signature, public) do
      {:ok, bundle}
    else
      false -> {:error, :invalid_signature}
      {:error, _} = err -> err
    end
  end

  defp verify_assets(index, blobs) do
    mismatch =
      Enum.find(Map.keys(index), fn path ->
        case Map.fetch(blobs, path) do
          {:ok, bytes} when is_binary(bytes) -> not same_meta?(index[path], asset_meta(bytes))
          _ -> true
        end
      end)

    cond do
      mismatch -> {:error, {:asset_mismatch, mismatch}}
      Enum.any?(Map.keys(blobs), &(not Map.has_key?(index, &1))) -> {:error, :extraneous_asset}
      true -> :ok
    end
  end

  defp same_meta?(declared, actual) do
    field(declared, :sha256) == actual.sha256 and field(declared, :size) == actual.size
  end

  defp verify_fingerprint(manifest) do
    if compute_fingerprint(field(manifest, :assets)) == field(manifest, :fingerprint) do
      :ok
    else
      {:error, :fingerprint_mismatch}
    end
  end

  @doc """
  SHA-256 (lowercase hex) over the canonical JSON of a manifest's
  asset index. This is the bundle fingerprint; devices recompute it
  the same way before they trust a manifest.
  """
  @spec compute_fingerprint(%{required(String.t()) => map()}) :: String.t()
  def compute_fingerprint(asset_index) do
    asset_index
    |> CanonicalJSON.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc """
  The bytes `sign/2` signs: the canonical JSON of the manifest without
  its `signature` and `signed_by` fields.
  """
  @spec signing_body(map()) :: binary()
  def signing_body(manifest) do
    manifest
    |> Map.drop([:signature, :signed_by, "signature", "signed_by"])
    |> CanonicalJSON.encode!()
  end

  @doc """
  The manifest as the JSON document served at
  `/.well-known/soot/contract` and written to `manifest.json` by
  `mix soot.contracts.build`.
  """
  @spec manifest_json(map()) :: binary()
  def manifest_json(manifest), do: CanonicalJSON.encode_pretty!(manifest) <> "\n"

  # Manifests built here have atom keys; one read back from a JSON
  # column, or decoded from the served document, has string keys.
  defp field(map, key) when is_atom(key) do
    case map do
      %{^key => value} -> value
      _ -> Map.get(map, Atom.to_string(key))
    end
  end

  defp put_field(map, key, value) when is_atom(key) do
    string_key = Atom.to_string(key)

    if is_map_key(map, string_key),
      do: Map.put(map, string_key, value),
      else: Map.put(map, key, value)
  end

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)

  # ─── assembly helpers ──────────────────────────────────────────────────

  defp build_assets(mqtt, streams, trust, crl_url) do
    mqtt_assets =
      [
        {"topics.json", encode_pretty(Sources.topics(mqtt))},
        {"commands.json", encode_pretty(Sources.commands(mqtt))},
        {"actions.json", encode_pretty(Sources.actions(mqtt))},
        {"shadow.json", encode_pretty(Sources.shadows(mqtt))}
      ]

    stream_descriptors = Sources.streams(streams)

    stream_assets =
      Enum.flat_map(stream_descriptors, fn {name, desc} ->
        [
          {"streams/#{name}.json", encode_pretty(Map.drop(desc, [:schema]))},
          {"streams/#{name}.arrow_schema", encode_pretty(desc.schema)}
        ]
      end)

    chain = Sources.trust_chain(trust, crl_url: crl_url)

    trust_assets =
      [
        {"pki/trust_chain.pem", chain.trust_chain_pem},
        {"pki/fingerprints.json", encode_pretty(%{fingerprints: chain.fingerprints})}
      ] ++
        case chain.crl_urls do
          [] -> []
          urls -> [{"pki/crl_url.txt", Enum.map_join(urls, &(&1 <> "\n"))}]
        end

    mqtt_assets ++ stream_assets ++ trust_assets
  end

  defp broker_assets(config) do
    case Sources.broker(config) do
      nil -> []
      broker -> [{"broker.json", encode_pretty(broker)}]
    end
  end

  defp encode_pretty(value), do: CanonicalJSON.encode_pretty!(value) <> "\n"

  defp asset_meta(body) when is_binary(body) do
    %{
      sha256: :crypto.hash(:sha256, body) |> Base.encode16(case: :lower),
      size: byte_size(body)
    }
  end

  # ─── signing ──────────────────────────────────────────────────────────

  defp sign_body(ca, body) do
    strategy = AshPki.key_strategy(ca.key_strategy)

    case strategy.sign(ca.key_descriptor, body, digest_alg: :sha256) do
      {:ok, signature} ->
        signature

      {:error, reason} ->
        raise ArgumentError,
              "could not sign contract bundle with #{ca.key_strategy} CA: #{inspect(reason)}"
    end
  end

  defp decode_signature(nil), do: {:error, :unsigned_bundle}

  defp decode_signature(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, _} = ok -> ok
      :error -> {:error, :invalid_signature}
    end
  end

  defp public_key_for(pem) when is_binary(pem) do
    case X509.Certificate.from_pem(pem) do
      {:ok, cert} -> {:ok, X509.Certificate.public_key(cert)}
      {:error, reason} -> {:error, {:invalid_ca_certificate, reason}}
    end
  end

  defp public_key_for(_), do: {:error, {:invalid_ca_certificate, :missing}}
end
