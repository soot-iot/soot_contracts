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
{:ok, root} = Ash.get(ca_module, ca.parent_id, actor: AshPki.Actors.system(:trust_loader))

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
  Bundle.assemble(telemetry_streams: [ContractsHost.Vibration], trust_chain: [ca, root])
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

check.("a second current row is refused by the database", fn ->
  second = Enum.find(Ash.read!(row_module, actor: publisher), &(&1.status == :superseded))

  match?({:error, %Ash.Error.Invalid{}}, row_module.reinstate(second, actor: publisher)) and
    Publisher.current().id == rolled_back.id
end)

check.("a publish that fails half way leaves the current bundle in place", fn ->
  # Signed and valid, but the row cannot be stored: the CA id does not exist.
  bundle =
    Bundle.assemble(
      telemetry_streams: [ContractsHost.Vibration],
      trust_chain: [ca, root],
      crl_url: "https://crl.example.com/never-stored.crl"
    )
    |> Bundle.sign(ca)

  failed =
    try do
      Publisher.publish!(bundle, %{ca | id: Ash.UUID.generate()})
      false
    rescue
      _ -> true
    end

  failed and Publisher.current().id == rolled_back.id and
    Publisher.current().status == :current
end)

# Concurrent publishes: twelve different bundles, each published from
# three processes at once.
before = Ash.read!(row_module, actor: publisher)

bundles =
  for n <- 1..12 do
    Bundle.assemble(
      telemetry_streams: [ContractsHost.Vibration],
      trust_chain: [ca, root],
      crl_url: "https://crl.example.com/concurrent-#{n}.crl"
    )
    |> Bundle.sign(ca)
  end

# Readers running throughout must always find exactly one current bundle.
reader =
  Task.async(fn ->
    Stream.repeatedly(fn ->
      rows = Ash.read!(row_module, actor: publisher)
      Enum.count(rows, &(&1.status == :current))
    end)
    |> Enum.reduce_while(MapSet.new(), fn count, seen ->
      receive do
        :stop -> {:halt, MapSet.put(seen, count)}
      after
        0 -> {:cont, MapSet.put(seen, count)}
      end
    end)
  end)

published =
  bundles
  |> List.duplicate(3)
  |> List.flatten()
  |> Enum.shuffle()
  |> Task.async_stream(&Publisher.publish!(&1, ca), max_concurrency: 36, timeout: 60_000)
  |> Enum.map(fn {:ok, row} -> row end)

send(reader.pid, :stop)
current_counts = Task.await(reader, 60_000)
rows = Ash.read!(row_module, actor: publisher)

check.("36 concurrent publishes of 12 bundles all return a row", fn ->
  length(published) == 36 and
    MapSet.new(published, & &1.fingerprint) == MapSet.new(bundles, & &1.manifest.fingerprint)
end)

check.("they added exactly 12 rows", fn -> length(rows) == length(before) + 12 end)

check.("exactly one row is current after them", fn ->
  Enum.count(rows, &(&1.status == :current)) == 1
end)

check.("the current row is one of the twelve and is what current/0 and the plug serve", fn ->
  [current] = Enum.filter(rows, &(&1.status == :current))

  current.fingerprint in Enum.map(bundles, & &1.manifest.fingerprint) and
    Publisher.current().id == current.id and
    Jason.decode!(get.("/.well-known/soot/contract").resp_body)["fingerprint"] ==
      current.fingerprint
end)

check.("versions are unique and without gaps", fn ->
  Enum.sort(Enum.map(rows, & &1.version)) == Enum.to_list(1..length(rows))
end)

check.("no reader ever saw zero or two current bundles", fn ->
  MapSet.to_list(current_counts) == [1]
end)

# Back to the first bundle once more, then retire it.
rolled_back =
  Bundle.assemble(telemetry_streams: [ContractsHost.Vibration], trust_chain: [ca, root])
  |> Bundle.sign(ca)
  |> Publisher.publish!(ca)

retired = row_module.retire!(rolled_back, actor: publisher)

check.("a retired bundle is no longer served", fn ->
  retired.id == first.id and retired.status == :retired and
    get.("/.well-known/soot/contract/#{first_fp}").status == 404 and
    get.("/.well-known/soot/contract").status == 404
end)

# First publishes racing on an empty table: there is no row to queue up
# on yet, so the unique indexes decide and the losers run again.
row_module |> Ash.read!(actor: publisher) |> Enum.each(&Ash.destroy!(&1, actor: publisher))

first_rows =
  bundles
  |> Enum.take(8)
  |> Task.async_stream(&Publisher.publish!(&1, ca), max_concurrency: 8, timeout: 60_000)
  |> Enum.map(fn {:ok, row} -> row end)

rows = Ash.read!(row_module, actor: publisher)

check.("8 first publishes racing on an empty table all succeed, one is current", fn ->
  length(first_rows) == 8 and length(rows) == 8 and
    Enum.count(rows, &(&1.status == :current)) == 1 and
    Enum.sort(Enum.map(rows, & &1.version)) == Enum.to_list(1..8)
end)
