defmodule SootContracts.Plug.WellKnown do
  @moduledoc """
  Serves published contract bundles:

      GET /.well-known/soot/contract
        → 200 application/json — the manifest of the current bundle.

      GET /.well-known/soot/contract/:fingerprint
        → 200 application/json — the manifest of that bundle.

      GET /.well-known/soot/contract/:fingerprint/<asset-path>
        → 200 with the asset bytes; content type by file extension
          (`.json` and `.arrow_schema` are `application/json`).

  Call it with the full request path, or `forward` to it from a router:

      forward "/.well-known/soot/contract", SootContracts.Plug.WellKnown

  The plug does not authenticate anybody. Put `AshPki.Plug.MTLS` in
  front of it (`mix soot_contracts.install` mounts it in the
  `:device_mtls` scope) so only devices holding a certificate from your
  PKI can read contracts. Rows are read as
  `SootContracts.Actors.system(:public_reader)`.

  The manifest's `ETag` is the bundle fingerprint, an asset's is
  `<fingerprint>:<asset-path>`; a matching `If-None-Match` gets `304`.
  Superseded bundles are still served by fingerprint. `404` (with a
  JSON `error` code) for an unknown or retired fingerprint, an unknown
  asset, no current bundle, or a path outside the prefix; `405` for
  anything but `GET`.
  """

  @behaviour Plug
  import Plug.Conn

  alias SootContracts.Bundle

  @prefix [".well-known", "soot", "contract"]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "GET"} = conn, _opts) do
    case route(conn) do
      :current_manifest -> serve_current(conn)
      {:manifest, fp} -> serve_manifest(conn, fp)
      {:asset, fp, path} -> serve_asset(conn, fp, path)
      :not_matched -> not_found(conn, "no_route")
    end
  end

  def call(conn, _opts), do: send_json(conn, 405, %{error: "method_not_allowed"})

  # ─── routing ──────────────────────────────────────────────────────────

  # The plug is either called with the whole request path, or behind a
  # `forward "/.well-known/soot/contract"`, which moves the prefix from
  # `path_info` to `script_name`.
  defp route(%Plug.Conn{path_info: path_info, script_name: script_name}) do
    cond do
      List.starts_with?(path_info, @prefix) ->
        route_relative(Enum.drop(path_info, length(@prefix)))

      Enum.take(script_name, -length(@prefix)) == @prefix ->
        route_relative(path_info)

      true ->
        :not_matched
    end
  end

  defp route_relative([]), do: :current_manifest
  defp route_relative([fingerprint]), do: {:manifest, fingerprint}
  defp route_relative([fingerprint | asset]), do: {:asset, fingerprint, Enum.join(asset, "/")}

  # ─── handlers ─────────────────────────────────────────────────────────

  defp serve_current(conn) do
    case SootContracts.bundle_row().current(actor: reader(), not_found_error?: false) do
      {:ok, %_{} = row} -> serve_manifest_row(conn, row)
      {:ok, nil} -> not_found(conn, "no_current_bundle")
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end

  defp serve_manifest(conn, fingerprint) do
    case fetch_servable(fingerprint) do
      {:ok, row} -> serve_manifest_row(conn, row)
      :error -> not_found(conn, "unknown_fingerprint")
    end
  end

  defp serve_asset(conn, fingerprint, path) do
    case fetch_servable(fingerprint) do
      {:ok, %{assets: assets}} ->
        case Map.get(assets, path) do
          nil -> not_found(conn, "unknown_asset")
          body -> send_asset(conn, fingerprint, path, body)
        end

      :error ->
        not_found(conn, "unknown_fingerprint")
    end
  end

  defp fetch_servable(fingerprint) do
    case SootContracts.bundle_row().get_by_fingerprint(fingerprint,
           actor: reader(),
           not_found_error?: false
         ) do
      {:ok, nil} -> :error
      {:ok, %{status: :retired}} -> :error
      {:ok, %_{} = row} -> {:ok, row}
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end

  defp reader, do: SootContracts.Actors.system(:public_reader)

  defp serve_manifest_row(conn, %{manifest: manifest, fingerprint: fp}) do
    if etag_matches?(conn, fp) do
      conn |> put_resp_header("etag", quote_etag(fp)) |> send_resp(304, "") |> halt()
    else
      conn
      |> put_resp_content_type("application/json")
      |> put_resp_header("etag", quote_etag(fp))
      |> put_resp_header("cache-control", "no-cache")
      |> send_resp(200, Bundle.manifest_json(manifest))
      |> halt()
    end
  end

  defp send_asset(conn, fingerprint, path, body) do
    if etag_matches?(conn, fingerprint <> ":" <> path) do
      conn
      |> put_resp_header("etag", quote_etag(fingerprint <> ":" <> path))
      |> send_resp(304, "")
      |> halt()
    else
      conn
      |> put_resp_content_type(content_type_for(path))
      |> put_resp_header("etag", quote_etag(fingerprint <> ":" <> path))
      |> put_resp_header("cache-control", "public, max-age=86400, immutable")
      |> send_resp(200, body)
      |> halt()
    end
  end

  defp not_found(conn, code), do: send_json(conn, 404, %{error: code})

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  defp etag_matches?(conn, value) do
    quoted = quote_etag(value)

    Plug.Conn.get_req_header(conn, "if-none-match")
    |> Enum.any?(&(&1 == quoted))
  end

  defp quote_etag(value), do: ~s("#{value}")

  defp content_type_for(path) do
    cond do
      String.ends_with?(path, ".json") -> "application/json"
      String.ends_with?(path, ".pem") -> "application/x-pem-file"
      String.ends_with?(path, ".txt") -> "text/plain"
      String.ends_with?(path, ".arrow_schema") -> "application/json"
      true -> "application/octet-stream"
    end
  end
end
