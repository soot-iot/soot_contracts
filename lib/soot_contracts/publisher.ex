defmodule SootContracts.Publisher do
  @moduledoc """
  Persist a signed bundle as the current `BundleRow`.

      bundle |> SootContracts.Bundle.sign(ca) |> SootContracts.Publisher.publish!(ca)

  - A new fingerprint is inserted with `status: :current` and the next
    version number; the previous current row becomes `:superseded`.
  - Publishing the fingerprint that is already current returns the
    existing row unchanged.
  - Publishing a fingerprint that was published before but is no longer
    current (a rollback to an earlier contract) makes that row
    `:current` again and supersedes the one it replaces. The row keeps
    its original version, manifest and signature.

  The bundle is checked with `SootContracts.Bundle.verify/2` first, so an
  unsigned or inconsistent bundle is never stored or served.

  The `BundleRow` resource module is resolved through
  `SootContracts.bundle_row/0`, so a module registered with
  `config :soot_contracts, bundle_row: MyApp.BundleRow` is used.

  Publishing is not wrapped in a transaction: run it from one place (a
  deploy step, `mix soot.contracts.build`), not concurrently.
  """

  alias SootContracts.{Actors, Bundle}

  @doc """
  Persist a signed bundle and make it current. `ca` is the signing
  certificate authority; its id is stored in `signed_by_ca_id`.

  Raises `ArgumentError` if the bundle does not verify against `ca`.
  """
  @spec publish!(map(), struct()) :: struct()
  def publish!(%{manifest: %{fingerprint: fingerprint}} = bundle, %_{id: ca_id} = ca) do
    case Bundle.verify(bundle, ca) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        raise ArgumentError,
              "refusing to publish a contract bundle that does not verify: #{inspect(reason)}"
    end

    case lookup(fingerprint) do
      %{status: :current} = existing -> existing
      %_{} = existing -> reinstate!(existing)
      nil -> create!(bundle, ca_id)
    end
  end

  @doc "The current bundle row, or `nil` when nothing has been published."
  @spec current() :: struct() | nil
  def current do
    case SootContracts.bundle_row().current(actor: actor(), not_found_error?: false) do
      {:ok, row} -> row
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end

  defp lookup(fingerprint) do
    case SootContracts.bundle_row().get_by_fingerprint(fingerprint,
           actor: actor(),
           not_found_error?: false
         ) do
      {:ok, row} -> row
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end

  defp create!(bundle, ca_id) do
    version = next_version()
    supersede_current!()

    Ash.create!(
      SootContracts.bundle_row(),
      %{
        fingerprint: bundle.manifest.fingerprint,
        version: version,
        manifest: bundle.manifest,
        assets: bundle.assets,
        signed_by_ca_id: ca_id
      },
      action: :create,
      actor: actor()
    )
  end

  defp reinstate!(row) do
    supersede_current!()
    SootContracts.bundle_row().reinstate!(row, actor: actor())
  end

  defp next_version do
    SootContracts.bundle_row()
    |> Ash.Query.select([:version])
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(actor: actor())
    |> case do
      [] -> 1
      [%{version: version}] -> version + 1
    end
  end

  defp supersede_current! do
    case current() do
      nil -> :ok
      row -> SootContracts.bundle_row().supersede!(row, actor: actor())
    end
  end

  defp actor, do: Actors.system(:publisher)
end
