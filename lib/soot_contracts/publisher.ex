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

  ## One current bundle

  `BundleRow` has three identities: the fingerprint, the version, and
  "at most one row with `status: :current`".

  On a data layer with transactions (AshPostgres) a publish runs in one
  transaction, and the identities are unique indexes (the last one a
  partial index). Whatever a publish does, it either happens completely
  or not at all, and no reader ever sees zero or two current bundles
  where there was one before. Concurrent publishes run one after the
  other: each waits on a row lock for the one before it to commit, and
  the last to commit is current. Before any row exists there is nothing
  to lock; of several first publishes racing each other one commits and
  the others fail on an index, are rolled back and run again (up to
  five times) against what the winner left behind.

  On `Ash.DataLayer.Ets` (the library's default `BundleRow`, meant for
  tests and trying things out) there are no transactions and no unique
  indexes: the steps run one after another, fingerprint and version are
  checked by reading first, and "one current" is not enforced at all.
  Do not publish concurrently there.
  """

  require Logger

  alias SootContracts.{Actors, Bundle}

  @attempts 5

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

    publish_with_retries(bundle, fingerprint, ca_id, @attempts)
  end

  # A publish that lost a race fails on one of the unique indexes and
  # its transaction is rolled back. Running it again sees what the
  # winner committed.
  defp publish_with_retries(bundle, fingerprint, ca_id, attempts_left) do
    case publish_in_transaction(bundle, fingerprint, ca_id) do
      {:ok, row} ->
        row

      {:error, error} ->
        if attempts_left > 1 and retryable?(error) do
          Logger.debug("contract bundle publish conflicted with another one, retrying")
          publish_with_retries(bundle, fingerprint, ca_id, attempts_left - 1)
        else
          raise Ash.Error.to_error_class(error)
        end
    end
  end

  defp publish_in_transaction(bundle, fingerprint, ca_id) do
    resource = SootContracts.bundle_row()

    if Ash.DataLayer.data_layer_can?(resource, :transact) do
      resource
      |> Ash.transact(fn -> publish_once(bundle, fingerprint, ca_id) end)
      |> unwrap_transaction()
    else
      publish_once(bundle, fingerprint, ca_id)
    end
  end

  # An `{:error, _}` from the function rolls the transaction back and is
  # returned as is; a success comes back wrapped once more.
  defp unwrap_transaction({:ok, {:ok, row}}), do: {:ok, row}
  defp unwrap_transaction({:error, _} = error), do: error

  # Unique-index violations surface as invalid changes, and a row
  # another publish changed or locked first as stale or as a
  # serialization failure wrapped in an unknown error.
  defp retryable?(error) do
    Ash.DataLayer.data_layer_can?(SootContracts.bundle_row(), :transact) and
      match?(
        %mod{} when mod in [Ash.Error.Invalid, Ash.Error.Unknown],
        Ash.Error.to_error_class(error)
      )
  end

  defp publish_once(bundle, fingerprint, ca_id) do
    with :ok <- wait_for_other_publishes() do
      case lookup(fingerprint) do
        {:ok, %{status: :current} = existing} -> {:ok, existing}
        {:ok, %_{} = existing} -> reinstate(existing)
        {:ok, nil} -> create(bundle, ca_id)
        {:error, _} = error -> error
      end
    end
  end

  # Publishes queue up on a row lock, so that each one reads what the one
  # before it committed instead of failing on an index and starting
  # over. The lock is on the oldest row because that row is always the
  # same one; the status of the current row changes under a waiter and a
  # lock taken by status would then find nothing. Before the first row
  # exists there is nothing to lock, and the indexes decide.
  defp wait_for_other_publishes do
    resource = SootContracts.bundle_row()

    if Ash.DataLayer.data_layer_can?(resource, {:lock, :for_update}) and
         Ash.DataLayer.in_transaction?(resource) do
      resource
      |> Ash.Query.select([:id])
      |> Ash.Query.sort(version: :asc)
      |> Ash.Query.limit(1)
      |> Ash.Query.lock(:for_update)
      |> Ash.read(actor: actor())
      |> case do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    else
      :ok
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
    SootContracts.bundle_row().get_by_fingerprint(fingerprint,
      actor: actor(),
      not_found_error?: false
    )
  end

  defp create(bundle, ca_id) do
    with {:ok, version} <- next_version(),
         :ok <- supersede_current() do
      Ash.create(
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
  end

  defp reinstate(row) do
    with :ok <- supersede_current() do
      SootContracts.bundle_row().reinstate(row, actor: actor())
    end
  end

  defp next_version do
    SootContracts.bundle_row()
    |> Ash.Query.select([:version])
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read(actor: actor())
    |> case do
      {:ok, []} -> {:ok, 1}
      {:ok, [%{version: version}]} -> {:ok, version + 1}
      {:error, _} = error -> error
    end
  end

  defp supersede_current do
    case SootContracts.bundle_row().current(actor: actor(), not_found_error?: false) do
      {:ok, nil} ->
        :ok

      {:ok, row} ->
        with {:ok, _} <- SootContracts.bundle_row().supersede(row, actor: actor()), do: :ok

      {:error, _} = error ->
        error
    end
  end

  defp actor, do: Actors.system(:publisher)
end
