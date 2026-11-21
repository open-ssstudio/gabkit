#!/usr/bin/env bash
# Builds libgabkit and the bindings, then runs the C# smoke test against them with the repo-local .NET SDK.
# DOTNET_DIR (required) is a .NET SDK 11.0+ directory that contains `dotnet` (resss02 used to provide one; it no longer
# does); all CLI and NuGet state lives in gitignored artifacts/.
# Usage: DOTNET_DIR=/path/to/dotnet scripts/csharp-smoke.sh [zig build args, e.g. -Doptimize=ReleaseSafe]
#
# The target framework is the single `GabKitTargetFramework` property in tests/csharp/GabKitSmoke.csproj (net11.0).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
zig="${ZIG:-$HOME/.local/bin/zig}"
dn="${DOTNET_DIR:-}"
[[ -n "$dn" && -x "$dn/dotnet" ]] || { echo "DOTNET_DIR must name a .NET SDK directory containing 'dotnet' (got '${dn}')" >&2; exit 2; }

"$zig" build abi "$@"
"$zig" build bindings "$@"
"$zig" build gum-fixture "$@"
(cd gum && "$zig" build bake -- ../zig-out/gum-bindings-fixture.bin --root Bindings --emit-cs Smoke.Ui ../zig-out/BindingsNodes.g.cs)

export DOTNET_ROOT="$dn" DOTNET_CLI_HOME="$root/artifacts/dotnet-home" DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 \
  DOTNET_CLI_TELEMETRY_OPTOUT=1 NUGET_PACKAGES="$root/artifacts/packages" \
  NUGET_HTTP_CACHE_PATH="$root/artifacts/nuget-http-cache"
# The library is copied next to the test dll by the project; LD_LIBRARY_PATH covers `dotnet run` layouts too.
export LD_LIBRARY_PATH="$root/zig-out/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
props=(-c Release -p:GabKitBindings="$root/zig-out/bindings" -p:GabKitLib="$root/zig-out/lib")
"$dn/dotnet" run --project tests/csharp/GabKitSmoke.csproj "${props[@]}"
