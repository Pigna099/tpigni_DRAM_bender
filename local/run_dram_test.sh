#!/usr/bin/env bash
set -euo pipefail

REPO="/home/tpigni/dram-rd-test_NEW"
DURATION_DEFAULT="${DURATION_MINUTES:-20}"
MODULE_ROWS=131072
SAMPLE_COUNT=128
HC="${HC:-50000}"
REPETITIONS="${REPETITIONS:-64}"
PATTERNS="${PATTERNS:-00}"
TAGGON="${TAGGON:-0}"
HAMMER_MODES="${HAMMER_MODES:-double}"
SCRIPT_ANSWERS=()

ensure_xdma_driver() {
    local driver_repo="$REPO/external/dram-bender/xdma"
    local driver_module="$driver_repo/xdma/drambender_xdma.ko"
    local kernel_release
    local module_vermagic

    if [[ -d /sys/class/xdma && -e /dev/xdma0_h2c_0 && -e /dev/xdma0_c2h_0 ]]; then
        return
    fi

    kernel_release="$(uname -r)"
    if [[ ! -d "/lib/modules/$kernel_release/build" ]]; then
        printf 'Cannot prepare XDMA: matching kernel headers are missing for %s\n' "$kernel_release" >&2
        exit 1
    fi

    module_vermagic=""
    if [[ -f "$driver_module" ]]; then
        module_vermagic="$(modinfo -F vermagic "$driver_module" 2>/dev/null || true)"
    fi
    if [[ "$module_vermagic" != "$kernel_release "* ]]; then
        printf 'Building XDMA driver for kernel %s\n' "$kernel_release"
        "$driver_repo/build_driver.sh" --clean
        "$driver_repo/build_driver.sh" -j 4
        module_vermagic="$(modinfo -F vermagic "$driver_module" 2>/dev/null || true)"
        if [[ "$module_vermagic" != "$kernel_release "* ]]; then
            printf 'XDMA driver vermagic is still incompatible: %s\n' "$module_vermagic" >&2
            exit 1
        fi
    fi

    printf 'XDMA is unavailable; restoring the FPGA image and loading its driver.\n'
    sudo /usr/bin/make -f "$REPO/local/Makefile" program-hardware
    sudo /usr/bin/make -f "$REPO/local/Makefile" load-driver

    if [[ ! -d /sys/class/xdma || ! -e /dev/xdma0_h2c_0 || ! -e /dev/xdma0_c2h_0 ]]; then
        printf 'XDMA setup did not create the expected device nodes.\n' >&2
        exit 1
    fi
}

ensure_xdma_driver

read -r -p "Run ID [automatic ADHOC]: " RUN_ID
SCRIPT_ANSWERS+=("$RUN_ID")

read -r -p "Temperature mode: [1] controlled, [2] vanilla (unchanged, liquid off) [1]: " TEMPERATURE_MODE
SCRIPT_ANSWERS+=("$TEMPERATURE_MODE")
TEMPERATURE_MODE="${TEMPERATURE_MODE:-1}"

if [[ "$TEMPERATURE_MODE" == 1 ]]; then
    read -r -p "Target DRAM temperature in C [ -20 ]: " TARGET
    SCRIPT_ANSWERS+=("$TARGET")
    TARGET="${TARGET:--20}"
    read -r -p "Liquid pump: [1] pulse automatically when needed, [2] continuous [1]: " PUMP_MODE
    SCRIPT_ANSWERS+=("$PUMP_MODE")
    PUMP_MODE="${PUMP_MODE:-1}"
    if [[ "$PUMP_MODE" != 1 && "$PUMP_MODE" != 2 ]]; then
        printf 'Invalid liquid pump mode: %s\n' "$PUMP_MODE" >&2
        exit 2
    fi
    if [[ "$PUMP_MODE" == 1 ]]; then
        PUMP_PULSING=true
    else
        PUMP_PULSING=false
    fi
elif [[ "$TEMPERATURE_MODE" == 2 ]]; then
    TARGET=""
    PUMP_PULSING=false
else
    printf 'Invalid temperature mode: %s\n' "$TEMPERATURE_MODE" >&2
    exit 2
fi

read -r -p "Experiment duration in minutes [${DURATION_DEFAULT}]: " DURATION_MINUTES
SCRIPT_ANSWERS+=("$DURATION_MINUTES")
DURATION_MINUTES="${DURATION_MINUTES:-$DURATION_DEFAULT}"

read -r -p "Experiment type: [1] BER, [2] HCFirst [1]: " EXPERIMENT_CHOICE
SCRIPT_ANSWERS+=("$EXPERIMENT_CHOICE")
EXPERIMENT_CHOICE="${EXPERIMENT_CHOICE:-1}"

read -r -p "Number of iterations [${REPETITIONS}]: " REPETITIONS_INPUT
SCRIPT_ANSWERS+=("$REPETITIONS_INPUT")
REPETITIONS="${REPETITIONS_INPUT:-$REPETITIONS}"

read -r -p "Pattern: [1] A1V1, [2] A0V0, [3] A0V1, [4] A1V0, [5] default, [6] A55V55, [7] AAVAA, [8] AAV55, [9] A55VAA [5]: " PATTERN_CHOICE
SCRIPT_ANSWERS+=("$PATTERN_CHOICE")
PATTERN_CHOICE="${PATTERN_CHOICE:-5}"

if [[ "$TEMPERATURE_MODE" == 1 ]] && ! [[ "$TARGET" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
    printf 'Invalid temperature: %s\n' "$TARGET" >&2
    exit 2
fi

if ! [[ "$DURATION_MINUTES" =~ ^[0-9]+([.][0-9]+)?$ ]] || [[ "$DURATION_MINUTES" == 0* && "$DURATION_MINUTES" != 0.* ]]; then
    printf 'Invalid duration: %s\n' "$DURATION_MINUTES" >&2
    exit 2
fi

if [[ "$EXPERIMENT_CHOICE" != 1 && "$EXPERIMENT_CHOICE" != 2 ]]; then
    printf 'Invalid experiment choice: %s\n' "$EXPERIMENT_CHOICE" >&2
    exit 2
fi

if ! [[ "$REPETITIONS" =~ ^[1-9][0-9]*$ ]]; then
    printf 'Invalid number of iterations: %s\n' "$REPETITIONS" >&2
    exit 2
fi

if ! [[ "$PATTERN_CHOICE" =~ ^[1-9]$ ]]; then
    printf 'Invalid pattern choice: %s\n' "$PATTERN_CHOICE" >&2
    exit 2
fi

source "$REPO/.venv/bin/activate"
CONFIG=""
if [[ "$TEMPERATURE_MODE" == 1 ]]; then
    CONFIG="$(mktemp "${TMPDIR:-/tmp}/dram-temperature.XXXXXX.json")"
    cleanup() {
        rm -f "$CONFIG"
    }
    trap cleanup EXIT

    python3 - "$CONFIG" "$TARGET" "$PUMP_PULSING" <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
target = float(sys.argv[2])
pump_pulsing = sys.argv[3] == "true"
path.write_text(json.dumps({
    "dram_target": target,
    "liquid_target": -50.0,
    "poll_seconds": 1.0,
    "safety_margin_dram": 5.0,
    "safety_margin_liquid": 15.0,
    "safety_delay_seconds": 500.0,
    "safe_target": 50.0,
    "pump_pulsing": pump_pulsing,
}, indent=2) + "\n")
PY
fi

cd "$REPO"
COMMAND=(
    --bank 1
    --row-count "$MODULE_ROWS"
    --sample-count "$SAMPLE_COUNT"
    --patterns "$PATTERNS"
    --hammer-modes "$HAMMER_MODES"
    --repetitions "$REPETITIONS"
)
if [[ "$PATTERN_CHOICE" == 1 ]]; then
    COMMAND+=(--patterns ff --aggressor-pattern ff)
elif [[ "$PATTERN_CHOICE" == 2 ]]; then
    COMMAND+=(--patterns 00 --aggressor-pattern 00)
elif [[ "$PATTERN_CHOICE" == 3 ]]; then
    COMMAND+=(--patterns ff --aggressor-pattern 00)
elif [[ "$PATTERN_CHOICE" == 4 ]]; then
    COMMAND+=(--patterns 00 --aggressor-pattern ff)
elif [[ "$PATTERN_CHOICE" == 6 ]]; then
    COMMAND+=(--patterns 55 --aggressor-pattern 55)
elif [[ "$PATTERN_CHOICE" == 7 ]]; then
    COMMAND+=(--patterns aa --aggressor-pattern aa)
elif [[ "$PATTERN_CHOICE" == 8 ]]; then
    COMMAND+=(--patterns 55 --aggressor-pattern aa)
elif [[ "$PATTERN_CHOICE" == 9 ]]; then
    COMMAND+=(--patterns aa --aggressor-pattern 55)
fi
if [[ "$EXPERIMENT_CHOICE" == 1 ]]; then
    BER_HC_ARGS=()
    read -r -p "HC mode: [1] fixed, [2] sweep from x to y by z [1]: " HC_MODE
    SCRIPT_ANSWERS+=("$HC_MODE")
    HC_MODE="${HC_MODE:-1}"
    if [[ "$HC_MODE" != 1 && "$HC_MODE" != 2 ]]; then
        printf 'Invalid HC mode: %s\n' "$HC_MODE" >&2
        exit 2
    fi

    if [[ "$HC_MODE" == 1 ]]; then
        read -r -p "HC per aggressor [${HC}]: " HC_INPUT
        SCRIPT_ANSWERS+=("$HC_INPUT")
        HC="${HC_INPUT:-$HC}"
        if ! [[ "$HC" =~ ^[0-9]+$ ]]; then
            printf 'Invalid HC: %s\n' "$HC" >&2
            exit 2
        fi
        BER_HC_ARGS=(--hc "$HC")
    else
        read -r -p "Sweep start HC [${HC}]: " HC_START
        SCRIPT_ANSWERS+=("$HC_START")
        read -r -p "Sweep end HC: " HC_END
        SCRIPT_ANSWERS+=("$HC_END")
        read -r -p "Sweep step [10000]: " HC_STEP
        SCRIPT_ANSWERS+=("$HC_STEP")
        HC_START="${HC_START:-$HC}"
        HC_STEP="${HC_STEP:-10000}"
        if ! [[ "$HC_START" =~ ^[0-9]+$ && "$HC_END" =~ ^[0-9]+$ && "$HC_STEP" =~ ^[1-9][0-9]*$ ]]; then
            printf 'Invalid HC sweep: start and end must be nonnegative integers, step must be positive\n' >&2
            exit 2
        fi
        if (( HC_START > HC_END )); then
            printf 'Invalid HC sweep: start must not exceed end\n' >&2
            exit 2
        fi
        BER_HC_ARGS=(--hc-start "$HC_START" --hc-end "$HC_END" --hc-step "$HC_STEP")
    fi
fi

# Last prompt, so the answers to every earlier prompt keep their positions.
read -r -p "Row-open time: [1] default (tAggON steps ${TAGGON}), [2] about 100 ns like the paper (steps 3 = 97.5 ns), [3] custom steps [1]: " ROW_OPEN_CHOICE
SCRIPT_ANSWERS+=("$ROW_OPEN_CHOICE")
ROW_OPEN_CHOICE="${ROW_OPEN_CHOICE:-1}"
if [[ "$ROW_OPEN_CHOICE" == 1 ]]; then
    :
elif [[ "$ROW_OPEN_CHOICE" == 2 ]]; then
    TAGGON=3
elif [[ "$ROW_OPEN_CHOICE" == 3 ]]; then
    read -r -p "Custom tAggON legacy steps (0 and 1 = 37.5 ns, each step above 1 adds 30 ns): " CUSTOM_STEPS
    SCRIPT_ANSWERS+=("$CUSTOM_STEPS")
    if ! [[ "$CUSTOM_STEPS" =~ ^[0-9]+$ ]] || (( ${#CUSTOM_STEPS} > 9 )) || (( 10#$CUSTOM_STEPS > 858993460 )); then
        printf 'Invalid tAggON steps: %s\n' "$CUSTOM_STEPS" >&2
        exit 2
    fi
    TAGGON="$((10#$CUSTOM_STEPS))"
else
    printf 'Invalid row-open time choice: %s\n' "$ROW_OPEN_CHOICE" >&2
    exit 2
fi
if ! [[ "$TAGGON" =~ ^[0-9]+$ ]]; then
    printf 'Invalid TAGGON: %s\n' "$TAGGON" >&2
    exit 2
fi

AUTOMATION_ARGS=(
    --duration-minutes "$DURATION_MINUTES"
)
if [[ "$TEMPERATURE_MODE" == 1 ]]; then
    AUTOMATION_ARGS+=(--temperature-config "$CONFIG")
else
    AUTOMATION_ARGS+=(--vanilla)
fi
if [[ -n "$RUN_ID" ]]; then
    AUTOMATION_ARGS+=(--run-id "$RUN_ID")
fi
for answer in "${SCRIPT_ANSWERS[@]}"; do
    AUTOMATION_ARGS+=(--script-answer "$answer")
done

if [[ "$EXPERIMENT_CHOICE" == 1 ]]; then
    exec .venv/bin/python automate_experiment.py \
        "${AUTOMATION_ARGS[@]}" \
        -- ber "${COMMAND[@]}" --taggon "$TAGGON" "${BER_HC_ARGS[@]}"
else
    exec .venv/bin/python automate_experiment.py \
        "${AUTOMATION_ARGS[@]}" \
        -- hcfirst "${COMMAND[@]}" --taggon "$TAGGON"
fi
