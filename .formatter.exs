spark_locals_without_parens = [
  certificate_authority: 1
]

[
  import_deps: [:ash, :spark, :ash_mqtt, :soot_telemetry],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: spark_locals_without_parens,
  export: [
    locals_without_parens: spark_locals_without_parens
  ]
]
