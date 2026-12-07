import Config

# Ash 3.39 refuses to compile resources in the root project without this.
# A library's config is not inherited by its host: `mix soot_contracts.install`
# writes the same line into the host's config.
config :ash, default_string_length_count: :codepoints

config :soot_contracts,
  ash_domains: [SootContracts.Domain]

if File.exists?(Path.join([__DIR__, "#{config_env()}.exs"])) do
  import_config "#{config_env()}.exs"
end
