defmodule SootContracts.Plug.WellKnownTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias SootContracts.{Bundle, BundleRow, Plug.WellKnown, Publisher}
  alias SootContracts.Test.Fixtures.Device
  alias SootContracts.Test.Helpers

  setup do
    Helpers.reset_ets!()
    ca = Helpers.fresh_ca!()

    bundle =
      Bundle.assemble(
        mqtt_resources: [Device],
        trust_chain: [ca],
        generated_at: ~U[2026-04-26 12:00:00Z]
      )
      |> Bundle.sign(ca)

    row = Publisher.publish!(bundle, ca)
    {:ok, ca: ca, bundle: bundle, row: row}
  end

  defp run_get(path, headers \\ []) do
    conn(:get, path)
    |> apply_headers(headers)
    |> WellKnown.call(WellKnown.init([]))
  end

  defp apply_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
  end

  describe "GET /.well-known/soot/contract" do
    test "200 returns the current manifest", ctx do
      conn = run_get("/.well-known/soot/contract")
      assert conn.status == 200
      decoded = Jason.decode!(conn.resp_body)
      assert decoded["fingerprint"] == ctx.bundle.manifest.fingerprint
      assert get_resp_header(conn, "etag") == [~s("#{ctx.bundle.manifest.fingerprint}")]
    end

    test "If-None-Match returns 304" do
      first = run_get("/.well-known/soot/contract")
      [etag] = get_resp_header(first, "etag")

      second = run_get("/.well-known/soot/contract", [{"if-none-match", etag}])
      assert second.status == 304
      assert second.resp_body == ""
    end

    test "If-None-Match with unquoted etag returns 200, not 304" do
      first = run_get("/.well-known/soot/contract")
      [quoted_etag] = get_resp_header(first, "etag")
      unquoted = String.trim(quoted_etag, ~s("))

      second = run_get("/.well-known/soot/contract", [{"if-none-match", unquoted}])
      assert second.status == 200
    end

    test "404 when no current bundle exists" do
      Helpers.reset_ets!()
      conn = run_get("/.well-known/soot/contract")
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "no_current_bundle"
    end
  end

  describe "GET /.well-known/soot/contract/:fingerprint" do
    test "200 with the manifest of that bundle", ctx do
      conn = run_get("/.well-known/soot/contract/#{ctx.bundle.manifest.fingerprint}")
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["fingerprint"] == ctx.bundle.manifest.fingerprint
    end

    test "404 on unknown fingerprint" do
      conn = run_get("/.well-known/soot/contract/abc123")
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "unknown_fingerprint"
    end
  end

  describe "GET /.well-known/soot/contract/:fingerprint/:asset" do
    test "200 with the asset bytes and the right content-type", ctx do
      fp = ctx.bundle.manifest.fingerprint

      conn = run_get("/.well-known/soot/contract/#{fp}/topics.json")
      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
      assert is_binary(conn.resp_body)
      assert byte_size(conn.resp_body) == ctx.bundle.manifest.assets["topics.json"].size
    end

    test "200 .pem with x-pem-file content-type", ctx do
      fp = ctx.bundle.manifest.fingerprint
      conn = run_get("/.well-known/soot/contract/#{fp}/pki/trust_chain.pem")
      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["application/x-pem-file; charset=utf-8"]
    end

    test "404 on unknown asset path", ctx do
      fp = ctx.bundle.manifest.fingerprint
      conn = run_get("/.well-known/soot/contract/#{fp}/no/such.json")
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "unknown_asset"
    end

    test "ETag for asset is fingerprint:path; If-None-Match returns 304", ctx do
      fp = ctx.bundle.manifest.fingerprint
      first = run_get("/.well-known/soot/contract/#{fp}/topics.json")
      [etag] = get_resp_header(first, "etag")
      assert etag == ~s("#{fp}:topics.json")

      second = run_get("/.well-known/soot/contract/#{fp}/topics.json", [{"if-none-match", etag}])
      assert second.status == 304
    end
  end

  describe "non-GET" do
    test "405 method not allowed" do
      conn =
        conn(:post, "/.well-known/soot/contract")
        |> WellKnown.call(WellKnown.init([]))

      assert conn.status == 405
      assert Jason.decode!(conn.resp_body)["error"] == "method_not_allowed"
    end
  end

  describe "unrecognised paths" do
    test "404 with no_route" do
      conn = run_get("/something/else")
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "no_route"
    end
  end

  describe "behind a router forward" do
    defmodule Router do
      use Plug.Router

      plug(:match)
      plug(:dispatch)

      forward("/.well-known/soot/contract", to: SootContracts.Plug.WellKnown)

      match _ do
        send_resp(conn, 418, "")
      end
    end

    defmodule NestedRouter do
      use Plug.Router

      plug(:match)
      plug(:dispatch)

      forward("/api", to: SootContracts.Plug.WellKnownTest.Router)
    end

    defp routed_get(router \\ Router, path), do: router.call(conn(:get, path), router.init([]))

    test "serves the current manifest, a manifest by fingerprint and a nested asset", ctx do
      conn = routed_get("/.well-known/soot/contract")
      assert conn.status == 200
      assert Jason.decode!(conn.resp_body)["fingerprint"] == ctx.row.fingerprint

      conn = routed_get("/.well-known/soot/contract/#{ctx.row.fingerprint}")
      assert conn.status == 200

      conn = routed_get("/.well-known/soot/contract/#{ctx.row.fingerprint}/pki/trust_chain.pem")
      assert conn.status == 200
      assert conn.resp_body == ctx.ca.certificate_pem <> "\n"
    end

    test "works when the router itself is mounted under a prefix", ctx do
      conn = routed_get(NestedRouter, "/api/.well-known/soot/contract/#{ctx.row.fingerprint}")
      assert conn.status == 200
    end

    test "unknown fingerprint is still a 404" do
      assert routed_get("/.well-known/soot/contract/nope").status == 404
    end
  end

  describe "retired bundles" do
    test "manifest endpoint 404s on a retired fingerprint", ctx do
      {:ok, _retired} = BundleRow.retire(ctx.row, authorize?: false)

      conn = run_get("/.well-known/soot/contract/#{ctx.bundle.manifest.fingerprint}")
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "unknown_fingerprint"
    end

    test "asset endpoint 404s on a retired fingerprint", ctx do
      {:ok, _retired} = BundleRow.retire(ctx.row, authorize?: false)

      fp = ctx.bundle.manifest.fingerprint
      conn = run_get("/.well-known/soot/contract/#{fp}/topics.json")
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["error"] == "unknown_fingerprint"
    end
  end
end
