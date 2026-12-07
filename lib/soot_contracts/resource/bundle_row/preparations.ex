defmodule SootContracts.Resource.BundleRow.Preparations do
  @moduledoc false

  defmodule GetByFingerprint do
    @moduledoc false
    use Ash.Resource.Preparation
    require Ash.Query

    @impl true
    def prepare(query, _opts, _context) do
      fingerprint = Ash.Query.get_argument(query, :fingerprint)
      Ash.Query.filter(query, fingerprint == ^fingerprint)
    end
  end

  defmodule Current do
    @moduledoc false
    use Ash.Resource.Preparation
    require Ash.Query

    @impl true
    def prepare(query, _opts, _context) do
      # The publisher keeps one row current. Should two ever be (two
      # publishes racing), serve the newer instead of failing the read.
      query
      |> Ash.Query.filter(status == :current)
      |> Ash.Query.sort(version: :desc)
      |> Ash.Query.limit(1)
    end
  end
end
