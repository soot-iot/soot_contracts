defmodule Mix.Tasks.Soot.Contracts.Build do
  @shortdoc "Assemble + sign + publish a contract bundle"

  @moduledoc """
  Assemble a bundle from the application's telemetry streams and MQTT
  resources, sign it, and publish it as the current `BundleRow`.

      mix soot.contracts.build --signing-ca <CA-name>

      mix soot.contracts.build \\
            --signing-ca <CA-name> \\
            --mqtt MyApp.Device --mqtt MyApp.Device.Shadow \\
            --stream MyApp.Telemetry.Vibration --stream MyApp.Telemetry.Power \\
            [--crl-url https://crl.example.com/root.crl] \\
            [--out priv/contracts/current]

  ## What goes into the bundle

  Without `--stream`, the telemetry streams are the modules listed
  under `config :soot_telemetry, streams: [...]`, which is also what
  the backend registers and accepts uploads for. Without `--mqtt`, the
  MQTT resources are the resources of the application's Ash domains
  (`config :my_app, ash_domains: [...]`) that use `AshMqtt.Resource` or
  `AshMqtt.Shadow`. Naming modules of one kind replaces what would be
  found for that kind; `--no-discover` turns finding off, so the bundle
  holds exactly the named modules. The task prints what it bundled.

  ## Options

    * `--signing-ca` (required) — `name` of the certificate authority
      that signs the bundle. It is looked up in the resource returned by
      `AshPki.certificate_authority/0`, must hold a key that can sign
      (see `SootContracts.Bundle`). The bundle's `pki/trust_chain.pem`
      is this authority's certificate followed by its parents' up to
      the root; all of them must be `:active`.
    * `--mqtt` (repeatable) — a module using `AshMqtt.Resource` or
      `AshMqtt.Shadow`. Default: see above.
    * `--stream` (repeatable) — a module using
      `SootTelemetry.Stream.Definition`. Default: see above.
    * `--no-discover` — bundle only the modules named with `--mqtt` and
      `--stream`.
    * `--crl-url` — written to `pki/crl_url.txt` in place of the URLs
      derived from `config :ash_pki, crl_base_url:` (one per authority
      in the trust chain, where `AshPki.Plug.CRL` serves them).
    * `--out` — directory to write `manifest.json` and every asset to.
      The directory is replaced. Defaults to `current` under
      `config :soot_contracts, :output_dir` when that is set (the
      installer sets it to `priv/contracts`); without either, nothing is
      written to disk.

  `broker.json` comes from `config :soot_contracts, :broker`.

  For any other trust chain, call `SootContracts.Bundle.assemble/1`
  from your own code.
  """

  use Mix.Task

  @switches [
    signing_ca: :string,
    mqtt: [:string, :keep],
    stream: [:string, :keep],
    out: :string,
    crl_url: :string,
    discover: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    Mix.Task.run("app.start")
    {opts, _} = OptionParser.parse!(args, strict: @switches)

    ca_name =
      Keyword.get(opts, :signing_ca) ||
        Mix.raise(
          "--signing-ca <name> is required: the certificate authority that signs the bundle"
        )

    ca = fetch_ca!(ca_name)

    mqtt = modules(opts, :mqtt, &discover_mqtt/0)
    streams = modules(opts, :stream, &SootTelemetry.streams/0)

    bundle =
      SootContracts.Bundle.assemble(
        mqtt_resources: mqtt,
        telemetry_streams: streams,
        trust_chain: chain_to_root(ca),
        crl_url: Keyword.get(opts, :crl_url)
      )

    signed = SootContracts.Bundle.sign(bundle, ca)
    row = SootContracts.Publisher.publish!(signed, ca)

    Mix.shell().info("==> published bundle #{row.fingerprint} (v#{row.version})")
    Mix.shell().info("    streams: #{list(streams)}")
    Mix.shell().info("    mqtt:    #{list(mqtt)}")

    case Keyword.get(opts, :out) || default_out() do
      nil ->
        :ok

      dir ->
        write_to_disk(signed, dir)
        Mix.shell().info("    assets written to #{dir}")
    end
  end

  # The modules named with `--<kind>`, or else the ones the application
  # declares.
  defp modules(opts, kind, discover) do
    case {Keyword.get_values(opts, kind), Keyword.get(opts, :discover, true)} do
      {[], true} -> discover.()
      {names, _} -> Enum.map(names, &load_module/1)
    end
  end

  # Every resource of the project's Ash domains that carries an MQTT
  # declaration.
  defp discover_mqtt do
    app = Mix.Project.config()[:app]

    for domain <- Application.get_env(app, :ash_domains, []),
        resource <- Ash.Domain.Info.resources(domain),
        extensions = Spark.extensions(resource),
        AshMqtt.Resource in extensions or AshMqtt.Shadow in extensions,
        uniq: true,
        do: resource
  end

  defp list([]), do: "(none)"
  defp list(modules), do: Enum.map_join(modules, ", ", &inspect/1)

  defp default_out do
    case Application.get_env(:soot_contracts, :output_dir) do
      nil -> nil
      dir -> Path.join(dir, "current")
    end
  end

  # Read as the `:issuer` subsystem: signing needs the CA's key
  # descriptor, which ash_pki's field policy shows to the signing actors
  # only. The parents further down are read for their certificates and
  # stay with `:trust_loader`, which does not get to see keys.
  defp fetch_ca!(name) do
    case AshPki.certificate_authority().get_by_name(name,
           actor: AshPki.Actors.system(:issuer)
         ) do
      {:ok, %_{} = ca} -> ca
      _ -> Mix.raise("no certificate authority named #{inspect(name)}")
    end
  end

  # The signing authority, then its parent, and so on up to the root.
  defp chain_to_root(%{parent_id: nil} = ca), do: [ca]

  defp chain_to_root(%{parent_id: parent_id} = ca) do
    case Ash.get(AshPki.certificate_authority(), parent_id,
           actor: AshPki.Actors.system(:trust_loader)
         ) do
      {:ok, parent} ->
        [ca | chain_to_root(parent)]

      {:error, _} ->
        Mix.raise("certificate authority #{inspect(ca.name)} names a parent that does not exist")
    end
  end

  defp load_module(name) do
    mod = Module.concat([name])

    case Code.ensure_loaded(mod) do
      {:module, ^mod} -> mod
      {:error, _} -> Mix.raise("could not load #{name}: is it compiled and spelled in full?")
    end
  end

  defp write_to_disk(bundle, dir) do
    File.rm_rf!(dir)
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "manifest.json"),
      SootContracts.Bundle.manifest_json(bundle.manifest)
    )

    Enum.each(bundle.assets, fn {path, body} ->
      target = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, body)
    end)
  end
end
