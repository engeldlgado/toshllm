#!/bin/bash
# On macOS 12 and 13 there is no architecture property, so `is_polaris` falls back to the GPU
# name, and the Polaris boards are picked out by full model name with a boundary check: a model
# number has to be followed by a non-digit, or "Radeon RX 550" would also match the RDNA
# "Radeon RX 5500 XT". The tuple "Polaris" has no number to bound, so it is matched as a plain
# substring and gives names like "Polaris11" a way through.
#
# Both halves of that decision live in the source, so this script extracts them from the patched
# tree instead of restating them: edit the list and this check follows the edit, restructure it
# and the script says it cannot find it rather than passing quietly.
#
#   ./scripts/test-polaris-names.sh
#
# Exit status is the number of names whose verdict differs from the expected one.
set -uo pipefail
cd "$(dirname "$0")/.."

SRC="vendor/llama.cpp/ggml/src/ggml-metal/ggml-metal-device.m"
if [ ! -f "$SRC" ]; then
    echo "build the engine first: ./scripts/build-engines.sh" >&2
    exit 2
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# the boundary check itself
awk '/^static bool ggml_metal_name_has_model/,/^}$/' "$SRC" > "$TMP/helper.c"
# the table, the family name check and the loop, verbatim, up to the log line that follows them
awk '/static const char \* const polaris_models\[\] = \{/, /snprintf\(how, sizeof\(how\), "name \(no architecture/' "$SRC" \
    | sed '$d' > "$TMP/chunk.c"

if [ ! -s "$TMP/helper.c" ] || [ ! -s "$TMP/chunk.c" ]; then
    echo "cannot find the name heuristic in $SRC" >&2
    exit 2
fi

{
    printf '#include <stdio.h>\n#include <string.h>\n#include <stdbool.h>\n\n'
    cat "$TMP/helper.c"
    printf '\nstatic bool is_polaris(const char * name) {\n    bool polaris = false;\n'
    cat "$TMP/chunk.c"
    printf '    return polaris;\n}\n\n'
    cat <<'CASES'
int main(void) {
    static const struct { const char * name; bool want; } cases[] = {
        // gfx803 boards: the tuned paths were measured on these
        { "AMD Radeon Pro 580X",        true  },  // the iMac 2019 this was measured on
        { "AMD Radeon Pro 570X",        true  },
        { "AMD Radeon RX 460",          true  },  // Polaris 11, macOS 12/13 fallback only
        { "AMD Radeon RX 580",          true  },
        { "AMD Radeon Pro 450",         true  },
        { "AMD Radeon Pro 555",         true  },
        { "AMD Radeon Pro 560X",        true  },
        { "AMD Radeon Pro WX 7100",     true  },
        // the family name, which carries no number to bound
        { "AMD Radeon Polaris",         true  },
        { "AMD Radeon Polaris 10",      true  },
        { "AMD Radeon Polaris10",       true  },
        { "AMD Radeon Polaris11",       true  },
        // RDNA: wave32, rejected by is_wave64, and must not match this list either
        { "AMD Radeon RX 5500 XT",      false },
        { "AMD Radeon RX 5600 XT",      false },
        { "AMD Radeon RX 5700 XT",      false },
        { "AMD Radeon Pro 5300",        false },
        { "AMD Radeon Pro 5500M",       false },
        { "AMD Radeon Pro 5600M",       false },
        { "AMD Radeon Pro 5700",        false },
        { "AMD Radeon Pro 5700 XT",     false },
        // other wave64 families: Vega and the GCN 1-2 boards the tuned paths never ran on
        { "AMD Radeon RX Vega 56",      false },
        { "AMD FirePro W9100",          false },
        { "Apple M1",                   false },
    };

    int bad = 0;
    const int n = (int) (sizeof(cases)/sizeof(cases[0]));
    for (int i = 0; i < n; i++) {
        const bool got = is_polaris(cases[i].name);
        printf("  %-26s polaris=%d want=%d %s\n", cases[i].name, got, cases[i].want,
               got == cases[i].want ? "ok" : "MISMATCH");
        bad += got != cases[i].want;
    }
    const bool null_ok = !ggml_metal_name_has_model(NULL, "RX 550") &&
                         !ggml_metal_name_has_model("RX 550", NULL);
    printf("  %-26s null_ok=%d    want=1 %s\n", "<NULL name / model>", null_ok,
           null_ok ? "ok" : "MISMATCH");
    bad += !null_ok;
    printf("\n%d of %d name(s) differ\n", bad, n);
    return bad;
}
CASES
} > "$TMP/check.c"

if ! cc -O1 -o "$TMP/check" "$TMP/check.c"; then
    echo "cannot compile the extracted name heuristic" >&2
    exit 2
fi

echo "=== is_polaris by device name, extracted from $SRC"
"$TMP/check"
