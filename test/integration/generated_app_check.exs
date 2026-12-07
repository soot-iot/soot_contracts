# Usage: mix run generated_app_check.exs <first fingerprint> <second fingerprint>
#
# Runs inside the generated application after two bundles were published
# by `mix soot.contracts.build` in earlier BEAMs.
import Plug.Test

alias SootContracts.{Bundle, Publisher}
alias SootContracts.Plug.WellKnown

[first_fp, second_fp] = System.argv()

check = fn label, fun ->
  case fun.() do
    true -> IO.puts("  ok  #{label}")
    other -> raise "FAILED: #{label}: #{inspect(other)}"
  end
end

row_module = SootContracts.bundle_row()
publisher = SootContracts.Actors.system(:publisher)
ca_module = AshPki.certificate_authority()
{:ok, ca} = ca_module.get_by_name("intermediate", actor: AshPki.Actors.system(:trust_loader))

check.("the configured BundleRow is the generated one", fn ->
  row_module == ContractsHost.BundleRow
end)

check.("it is backed by Postgres", fn ->
  Ash.Resource.Info.data_layer(row_module) == AshPostgres.DataLayer
end)

current = Publisher.current()
{:ok, first} = row_module.get_by_fingerprint(first_fp, actor: publisher)

check.("the second build is current, version 2", fn ->
  current.fingerprint == second_fp and current.version == 2 and current.status == :current
end)

check.("the first build is superseded, version 1", fn ->
  first.version == 1 and first.status == :superseded
end)

check.("rows read back from Postgres verify against the CA", fn ->
  match?({:ok, _}, Bundle.verify(current, ca)) and match?({:ok, _}, Bundle.verify(first, ca))
end)

check.("signed_by_ca loads the host's CertificateAuthority", fn ->
  %{signed_by_ca: signer} = Ash.load!(current, :signed_by_ca, actor: %{role: :admin})
  signer.__struct__ == ContractsHost.CertificateAuthority and signer.id == ca.id
end)

check.("no actor, no access", fn ->
  match?({:error, %Ash.Error.Forbidden{}}, Ash.read(row_module))
end)

get = fn path -> WellKnown.call(conn(:get, path), WellKnown.init([])) end

check.("the plug serves the current manifest", fn ->
  conn = get.("/.well-known/soot/contract")
  conn.status == 200 and Jason.decode!(conn.resp_body)["fingerprint"] == second_fp
end)

check.("the served manifest is byte for byte what the build wrote to disk", fn ->
  get.("/.well-known/soot/contract").resp_body ==
    File.read!("priv/contracts/current/manifest.json")
end)

check.("every asset is served byte for byte as written to disk", fn ->
  Enum.all?(current.assets, fn {path, body} ->
    conn = get.("/.well-known/soot/contract/#{second_fp}/#{path}")

    conn.status == 200 and conn.resp_body == body and
      body == File.read!(Path.join("priv/contracts/current", path))
  end)
end)

check.("the superseded bundle is still served by fingerprint", fn ->
  get.("/.well-known/soot/contract/#{first_fp}").status == 200
end)

check.("the stream fingerprint is soot_telemetry's", fn ->
  meta = Jason.decode!(current.assets["streams/vibration.json"])
  meta["schema_fingerprint"] == SootTelemetry.Schema.Fingerprint.compute(ContractsHost.Vibration)
end)

# Roll back: the same inputs as the first build give the first fingerprint.
rolled_back =
  Bundle.assemble(telemetry_streams: [ContractsHost.Vibration], trust_chain: [ca])
  |> Bundle.sign(ca)
  |> Publisher.publish!(ca)

check.("re-publishing the first bundle reinstates its row", fn ->
  rolled_back.id == first.id and rolled_back.status == :current and rolled_back.version == 1
end)

check.("exactly one row is current afterwards", fn ->
  rows = Ash.read!(row_module, actor: publisher)
  length(rows) == 2 and Enum.count(rows, &(&1.status == :current)) == 1
end)

check.("the unique fingerprint identity holds in the database", fn ->
  match?(
    {:error, _},
    row_module.create(first_fp, 9, first.manifest, first.assets, ca.id, actor: publisher)
  )
end)

retired = row_module.retire!(rolled_back, actor: publisher)

check.("a retired bundle is no longer served", fn ->
  retired.status == :retired and
    get.("/.well-known/soot/contract/#{first_fp}").status == 404 and
    get.("/.well-known/soot/contract").status == 404
end)
