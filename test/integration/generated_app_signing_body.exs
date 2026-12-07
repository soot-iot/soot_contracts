# Usage: mix run generated_app_signing_body.exs <bundle dir> <out dir>
#
# Writes the bytes the manifest signature covers and the raw signature,
# derived from manifest.json alone, for an independent check with
# openssl.
[dir, out] = System.argv()

manifest = dir |> Path.join("manifest.json") |> File.read!() |> Jason.decode!()

File.mkdir_p!(out)
File.write!(Path.join(out, "body.json"), SootContracts.Bundle.signing_body(manifest))
File.write!(Path.join(out, "signature.der"), Base.decode64!(manifest["signature"]))
