defmodule SootContracts.Actors do
  @moduledoc """
  Actors `soot_contracts` passes to Ash when it reads and writes
  `BundleRow`. `SootContracts.DefaultPolicies.BundleRow` grants access by
  the actor's `:part`:

    * `:publisher` — every action. Used by `SootContracts.Publisher`
      (and through it `mix soot.contracts.build`).

    * `:public_reader` — read actions only. Used by
      `SootContracts.Plug.WellKnown` and `mix soot.contracts.diff`.

  An admin (`%{role: :admin}`) may do everything.
  """

  alias SootContracts.Actors.System

  @type system_part :: System.part()

  @doc "Build a `System` actor for an internal subsystem."
  @spec system(system_part()) :: System.t()
  def system(part) when is_atom(part), do: %System{part: part}

  @spec system(system_part(), keyword() | binary() | nil) :: System.t()
  def system(part, tenant_id) when is_atom(part) and is_binary(tenant_id),
    do: %System{part: part, tenant_id: tenant_id}

  def system(part, nil) when is_atom(part), do: %System{part: part}

  def system(part, opts) when is_atom(part) and is_list(opts),
    do: %System{part: part, tenant_id: Keyword.get(opts, :tenant_id)}

  @doc """
  An admin actor, as the default policies understand one: a map with
  `role: :admin`. Bundle rows are not tenant-scoped, so `tenant_id` is
  carried along but not checked.
  """
  @spec admin() :: %{role: :admin}
  def admin, do: %{role: :admin}

  @spec admin(binary()) :: %{role: :admin, tenant_id: binary()}
  def admin(tenant_id) when is_binary(tenant_id),
    do: %{role: :admin, tenant_id: tenant_id}
end
