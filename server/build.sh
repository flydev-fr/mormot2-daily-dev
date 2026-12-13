#!/usr/bin/env bash
# Build the MCP server with Free Pascal, on Linux or Windows (Git Bash).
#
#   MORMOT2=/path/to/mORMot2 MORMOT2_AI=/path/to/mormot2-ai server/build.sh
#
# FPC selects the compiler (default: fpc on the PATH), OUT the output folder,
# MORMOT2_STATIC the mormot2static folder when it is not $MORMOT2/static.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if command -v cygpath >/dev/null; then
  here="$(cygpath -m "$here")"     # fpc.exe needs C:/..., not /c/...
  export MSYS2_ARG_CONV_EXCL='*'   # and Git Bash must leave -FUC:/... alone
fi
: "${MORMOT2:?path of a mORMot2 source tree}"
: "${MORMOT2_AI:?path of a mormot2-ai source tree}"
FPC="${FPC:-fpc}"
OUT="${OUT:-$here/bin}"
target="$("$FPC" -iTP)-$("$FPC" -iTO)"
src="$MORMOT2/src"
mkdir -p "$OUT/lib"

units=()
for d in core lib crypt net db rest orm soa app misc; do
  units+=("-Fu$src/$d")
done

"$FPC" -MDelphi -Sci -Ci -O2 -g -gl -B \
  "-Fi$src" "-Fi$src/core" "-Fi$src/net" "-Fu$MORMOT2_AI/src" "-Fu$here" \
  "${units[@]}" "-Fl${MORMOT2_STATIC:-$MORMOT2/static}/$target" \
  "-FU$OUT/lib" "-FE$OUT" "$here/mormot2daily.mcp.lpr"
