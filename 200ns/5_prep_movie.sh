#!/bin/bash
set -e

# ==============================================================================
# Automated script 5: prepare files for movie making (strip water + fix the protein in place + reduce file size)
# Shows a live progress bar, percentage (%) and estimated time remaining (ETA)
# How to run (directly from the Login Node; no need to open srun or load modules yourself):
#   bash 5_prep_movie.sh
# ==============================================================================

SYS="4i22_CEV5"
PREFIX="${SYS}_200"       # File name from the 200 ns Production MD
DT_MOVIE="200"            # Take a frame every 200 ps (0.2 ns) -> 200 ns gives 1,000 smooth frames in a small file
END_TIME="200000"         # 200,000 ps = 200 ns
LOG_MOVIE="prep_movie.log"
STEP_LOG=".gmx_movie_step.tmp"

# 1. If not yet on a compute node (run directly from the Login Node), request one through srun automatically
if [ -z "${SLURM_JOB_ID:-}" ] && command -v srun &> /dev/null; then
    echo "🖥️  Requesting a compute node through srun (-p cpu, 4 CPUs) to run $(basename "$0")..."
    if [ -t 0 ]; then
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 --pty bash "$0" "$@"
    else
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 bash "$0" "$@"
    fi
fi

# 2. Load the GROMACS module automatically
echo "🔄 Loading the gromacs_gpu module..."
if command -v module &> /dev/null; then
    module purge
    module load gromacs_gpu || true
fi

GMX_CMD="gmx"
if ! command -v gmx &> /dev/null && command -v gmx_mpi &> /dev/null; then
    GMX_CMD="gmx_mpi"
fi

SCRIPT_START_TS=$(date +%s)
echo "START_TS=${SCRIPT_START_TS}" > "${LOG_MOVIE}"

draw_bar() {
    local PCT=$1
    local FILLED=$(awk "BEGIN {f=int(($PCT / 100) * 20); if(f>20) f=20; if(f<0) f=0; print f}")
    local EMPTY=$((20 - FILLED))
    local BAR=""
    for ((i=0; i<FILLED; i++)); do BAR="${BAR}#"; done
    for ((i=0; i<EMPTY; i++)); do BAR="${BAR}-"; done
    printf "[%s] %5.1f%%" "$BAR" "$PCT"
}

run_movie_step_live() {
    local STEP_NUM="$1"
    local TOTAL_STEPS="$2"
    local STEP_NAME="$3"
    local TARGET_PS="$4"
    local INPUT_STR="$5"
    shift 5

    echo "CURRENT_STEP=${STEP_NUM}" >> "${LOG_MOVIE}"
    echo "CURRENT_NAME=${STEP_NAME}" >> "${LOG_MOVIE}"
    echo ""
    echo "--------------------------------------------------------------------------------"
    echo "▶️  Step [${STEP_NUM}/${TOTAL_STEPS}]: ${STEP_NAME}"
    echo "--------------------------------------------------------------------------------"

    rm -f "${STEP_LOG}"
    local STEP_START_TS=$(date +%s)

    ( printf "%b\n" "${INPUT_STR}" | "$@" ) > "${STEP_LOG}" 2>&1 &
    local CMD_PID=$!

    while kill -0 "$CMD_PID" 2>/dev/null; do
        local LAST_T=""
        if [ -f "${STEP_LOG}" ]; then
            LAST_T=$(tr '\r' '\n' < "${STEP_LOG}" | grep -oE "(time|Time|frame) +[0-9.]+" | tail -n 1 | awk '{print $2}')
        fi

        local STEP_PCT="0.0"
        if [ "$TARGET_PS" -gt 0 ] && [ -n "$LAST_T" ]; then
            STEP_PCT=$(awk "BEGIN {p=($LAST_T / $TARGET_PS)*100; if(p>99.9) p=99.9; if(p<0) p=0; printf \"%.1f\", p}")
        elif [ "$TARGET_PS" -eq 0 ]; then
            STEP_PCT="50.0"
        fi

        local TOTAL_PCT=$(awk "BEGIN {printf \"%.1f\", ((($STEP_NUM - 1) + ($STEP_PCT / 100.0)) / $TOTAL_STEPS) * 100}")
        local NOW_TS=$(date +%s)
        local STEP_ELAPSED=$((NOW_TS - STEP_START_TS))

        local ETA_STR="processing..."
        if [ "$TARGET_PS" -gt 0 ] && [ "$STEP_ELAPSED" -gt 2 ] && [ "$(awk "BEGIN {print ($STEP_PCT > 1.0)}")" -eq 1 ]; then
            local REM_SEC=$(awk "BEGIN {print int(($STEP_ELAPSED / $STEP_PCT) * (100.0 - $STEP_PCT))}")
            local REM_MIN=$((REM_SEC / 60))
            local REM_S=$((REM_SEC % 60))
            ETA_STR=$(printf "~%02d:%02d min left" "$REM_MIN" "$REM_S")
        fi

        local BAR_STR=$(draw_bar "$STEP_PCT")
        printf "\r⏳ This step: %s | Overall: %5.1f%% | Frame: %8s/%s ps | ⏱️  %s   " \
            "$BAR_STR" "$TOTAL_PCT" "${LAST_T:-0}" "$TARGET_PS" "$ETA_STR"

        sleep 1
    done

    if wait "$CMD_PID"; then
        cat "${STEP_LOG}" >> "${LOG_MOVIE}"
        local NOW_TS=$(date +%s)
        local STEP_ELAPSED=$((NOW_TS - STEP_START_TS))
        local TOTAL_PCT=$(awk "BEGIN {printf \"%.1f\", ($STEP_NUM / $TOTAL_STEPS) * 100}")
        local BAR_DONE=$(draw_bar 100)
        printf "\r✅ This step: %s | Overall: %5.1f%% | Frame: %8s/%s ps | Done in %d s!          \n" \
            "$BAR_DONE" "$TOTAL_PCT" "$TARGET_PS" "$TARGET_PS" "$STEP_ELAPSED"
    else
        rm -f "${STEP_LOG}"
        return 1
    fi
    rm -f "${STEP_LOG}"
}

echo "================================================================================"
echo " 🎬 Starting file preparation for 3D movie rendering (3 steps)"
echo "================================================================================"

# Step 1: extract the first frame (non-Water group, so the atom count matches steps 2 and 3)
run_movie_step_live 1 3 "Create the water-free reference structure (movie_structure.pdb)" 0 "non-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -dump 0 -o movie_structure.pdb

# Step 2: create a small .xtc file (1,000 frames) with the protein fixed in place
run_movie_step_live 2 3 "Create the protein-fitted Trajectory (movie_traj_200ns.xtc)" "${END_TIME}" "4\nnon-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -fit rot+trans -dt ${DT_MOVIE} -o movie_traj_200ns.xtc

# Step 3: create a multi-model PDB file (400 frames)
run_movie_step_live 3 3 "Create the multi-model PDB (movie_all_frames.pdb)" "${END_TIME}" "4\nnon-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -fit rot+trans -dt 500 -o movie_all_frames.pdb

echo "STATUS=COMPLETED" >> "${LOG_MOVIE}"
TOTAL_ELAPSED=$(( $(date +%s) - SCRIPT_START_TS ))
echo ""
echo "================================================================================"
echo " 🎉 Movie files are ready (100%) and the compute node has been released! (total $((TOTAL_ELAPSED / 60)) min $((TOTAL_ELAPSED % 60)) s)"
echo " Download the following files to your computer:"
echo "   1) movie_structure.pdb + movie_traj_200ns.xtc (1,000 frames, small, recommended for ChimeraX / VMD / PyMOL)"
echo "   2) or movie_all_frames.pdb (400 frames in a single file, ready to view and render)"
echo "================================================================================"
