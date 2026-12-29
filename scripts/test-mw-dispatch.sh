#!/bin/bash
# The wave64 prefill tile (`kernel_mul_mm_mw*`) only takes ops with at least 32 rows and 64
# columns, and every MUL_MAT case the operator suite used to generate for the types it serves
# had 16 rows, so the tile was never under test. The prefill-tile cases in the suite now straddle
# the gate: rows 31/32/64/65, columns 63/64/65, K of 128, 256, 384, 512 and 4096, plus a wider
# activation batch, a strided weight batch and a K view that starts one block in. Those three run
# inside the tile for most types rather than falling back, so they check the tile's own batch and
# alignment handling; the 31-row case, the 384-element K of PQ2_0/PTQ1_0 and the 2-byte-padded
# PTQ1_0 batch view are the fallbacks.
#
# This script runs those cases under six dispatch-switch configurations, one arm each. An arm
# passes only if the test binary exits 0, reports a summary line, and reports every one of its
# cases passing; on top of that every arm has to match the untouched run, so a case that stops
# being generated is caught as well. A run that prints nothing is a failure, not a match.
#
#   ./scripts/test-mw-dispatch.sh              # the four types the tile serves
#   ./scripts/test-mw-dispatch.sh pq2_0        # one type
#   ./scripts/test-mw-dispatch.sh pq2_0 CPU    # a backend other than MTL0
#
# This needs a backend that has a device: on a host where the backend reports none, every arm runs
# zero cases, which is reported as a failure and echoed back rather than passed quietly.
#
# Exit status is the number of arms that did not pass every case or did not match the untouched run.
set -uo pipefail
cd "$(dirname "$0")/.."

BIN="${TOSH_TESTS_BIN:-vendor/llama.cpp/build-static/bin/test-backend-ops}"
if [ ! -x "$BIN" ]; then
    echo "build the engine first: ./scripts/build-engines.sh" >&2
    exit 2
fi

TYPE="${1:-}"
BACKEND="${2:-MTL0}"
if [ -n "$TYPE" ]; then
    FILTER="type_a=$TYPE"
else
    FILTER='type_a=(pq2_0|ptq1_0|q4_K|q6_K)'
fi

export GGML_METAL_VRAM_RESERVE_MB="${GGML_METAL_VRAM_RESERVE_MB:-768}"
export GGML_METAL_DEVICE_INDEX="${GGML_METAL_DEVICE_INDEX:-0}"

TMP_OUT="$(mktemp)"
DIAG="$(mktemp)"
trap 'rm -f "$TMP_OUT" "$DIAG"' EXIT

echo "=== backend $BACKEND, filter $FILTER"

# "passed total rc" for one arm. No summary line reports a total of -1, so the caller can tell a
# run that printed nothing from a run that legitimately selected no cases; both are failures.
counts_of() {
    local env_arg="$1" out rc summary var
    local cmd=(
        env
        -u GGML_METAL_MM_MANUAL_DISABLE
        -u GGML_METAL_MM_DOUBLE_BUFFER_DISABLE
    )
    for var in $(compgen -e TOSH_MM_ || true); do
        cmd+=(-u "$var")
    done
    if [ -n "$env_arg" ]; then
        cmd+=("$env_arg")
    fi
    cmd+=("$BIN" test -b "$BACKEND" -o MUL_MAT -p "$FILTER")

    out="$("${cmd[@]}" 2>&1)"
    rc=$?
    printf '%s\n' "$out" | sed $'s/\033\\[[0-9;]*m//g' > "$TMP_OUT"
    summary="$(grep -E '[0-9]+/[0-9]+ tests passed' "$TMP_OUT" | tail -1 | grep -oE '[0-9]+/[0-9]+' || true)"
    if [ -z "$summary" ]; then
        printf '0 -1 %d\n' "$rc"
    else
        printf '%s %s %d\n' "${summary%/*}" "${summary#*/}" "$rc"
    fi
}

arms=(
    "untouched:"
    "MW off:TOSH_MM_MW_DISABLE=1"
    "MW rows off:TOSH_MM_MW_ROWS_DISABLE=1"
    "W64 off:TOSH_MM_W64_DISABLE=1"
    "float accumulator off:TOSH_MM_ACC_F32_DISABLE=1"
    "wide wave64 off:TOSH_MM_WIDE_W64_DISABLE=1"
)

base=""
bad=0
for arm in "${arms[@]}"; do
    label="${arm%%:*}"
    envs="${arm#*:}"
    read -r passed total rc <<< "$(counts_of "$envs")"
    if [ -z "$base" ]; then
        base="$passed/$total"
        cp "$TMP_OUT" "$DIAG"
        grep -F "probed SIMD-group width = " "$DIAG" | head -3 || true
        echo
    fi

    note=""
    if [ "$rc" -ne 0 ]; then
        note="exit $rc"
    elif [ "$total" -lt 0 ]; then
        note="no summary line"
    elif [ "$total" -eq 0 ]; then
        note="no cases ran"
    elif [ "$passed" -lt "$total" ]; then
        note="$((total - passed)) case(s) failed"
    elif [ "$passed/$total" != "$base" ]; then
        note="differs from $base"
    else
        note="ok"
    fi
    [ "$note" != "ok" ] && bad=$((bad + 1))
    printf '  %-24s %-12s %s\n' "$label" "$passed/$total" "$note"
done

base_total="${base#*/}"
if [ "$base_total" -le 0 ]; then
    echo
    if [ "$base_total" -lt 0 ]; then
        echo "the first arm printed this and no summary line:"
    else
        echo "the first arm ran 0 cases:"
    fi
    sed -n '1,6p' "$DIAG" | sed 's/^/    /'
    echo "    (a backend with no visible device runs no cases; run this where it has one)"
fi

echo
if [ "$bad" -eq 0 ]; then
    echo "all arms passed every case and match the untouched run: $base"
else
    echo "$bad of ${#arms[@]} arm(s) did not pass every case or did not match $base"
fi
exit "$bad"
