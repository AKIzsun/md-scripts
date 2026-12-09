#!/bin/bash
set -e

# ==============================================================================
# Automated script 3: fix PBC and run the full analysis for 200 ns (200,000 ps)
# Shows a live progress bar, percentage (%) and estimated time remaining (ETA)
# How to run (directly from the Login Node; no need to open srun or load modules yourself):
#   bash 3_analyze_200ns.sh
# ==============================================================================

# --- Set the system name and the ligand group number in index.ndx ---
SYS="4i22_CEV5"
PREFIX="${SYS}_200"       # Output file name from the 200 ns Production MD step
LIG_GROUP="13"            # Ligand group number in index.ndx (e.g. 13 or 15)
END_TIME="200000"         # End time of the analysis (200,000 ps = 200 ns)
LOG_ANALYZE="analyze_200ns.log"
STEP_LOG=".gmx_analyze_step.tmp"
# -------------------------------------------------------------

# 1. If not yet on a compute node (run directly from the Login Node), request one through srun automatically
if [ -z "${SLURM_JOB_ID:-}" ] && command -v srun &> /dev/null; then
    echo "🖥️  Requesting a compute node through srun (-p cpu, 4 CPUs) to run $(basename "$0")..."
    if [ -t 0 ]; then
        exec srun -p cpu --cpus-per-task=4 --time=01:30:00 --pty bash "$0" "$@"
    else
        exec srun -p cpu --cpus-per-task=4 --time=01:30:00 bash "$0" "$@"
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
echo "START_TS=${SCRIPT_START_TS}" > "${LOG_ANALYZE}"

# Function: draw the progress bar
draw_bar() {
    local PCT=$1
    local FILLED=$(awk "BEGIN {f=int(($PCT / 100) * 20); if(f>20) f=20; if(f<0) f=0; print f}")
    local EMPTY=$((20 - FILLED))
    local BAR=""
    for ((i=0; i<FILLED; i++)); do BAR="${BAR}#"; done
    for ((i=0; i<EMPTY; i++)); do BAR="${BAR}-"; done
    printf "[%s] %5.1f%%" "$BAR" "$PCT"
}

# Function: run a GROMACS command with live % and time remaining
run_gmx_with_live_progress() {
    local STEP_NUM="$1"
    local TOTAL_STEPS="$2"
    local STEP_NAME="$3"
    local INPUT_STR="$4"
    shift 4

    echo "CURRENT_STEP=${STEP_NUM}" >> "${LOG_ANALYZE}"
    echo "CURRENT_NAME=${STEP_NAME}" >> "${LOG_ANALYZE}"
    echo ""
    echo "--------------------------------------------------------------------------------"
    echo "▶️  Step [${STEP_NUM}/${TOTAL_STEPS}]: ${STEP_NAME}"
    echo "--------------------------------------------------------------------------------"

    rm -f "${STEP_LOG}"
    local STEP_START_TS=$(date +%s)

    # Run the GROMACS command in the background and write output to a temp file to read the frame time
    ( printf "%b\n" "${INPUT_STR}" | "$@" ) > "${STEP_LOG}" 2>&1 &
    local CMD_PID=$!

    while kill -0 "$CMD_PID" 2>/dev/null; do
        local LAST_T=""
        if [ -f "${STEP_LOG}" ]; then
            LAST_T=$(tr '\r' '\n' < "${STEP_LOG}" | grep -oE "(time|Time|frame) +[0-9.]+" | tail -n 1 | awk '{print $2}')
        fi

        local STEP_PCT="0.0"
        if [ -n "$LAST_T" ]; then
            STEP_PCT=$(awk "BEGIN {p=($LAST_T / $END_TIME)*100; if(p>99.9) p=99.9; if(p<0) p=0; printf \"%.1f\", p}")
        fi

        local TOTAL_PCT=$(awk "BEGIN {printf \"%.1f\", ((($STEP_NUM - 1) + ($STEP_PCT / 100.0)) / $TOTAL_STEPS) * 100}")
        local NOW_TS=$(date +%s)
        local STEP_ELAPSED=$((NOW_TS - STEP_START_TS))

        local ETA_STR="estimating time..."
        if [ "$STEP_ELAPSED" -gt 2 ] && [ "$(awk "BEGIN {print ($STEP_PCT > 1.0)}")" -eq 1 ]; then
            local REM_SEC=$(awk "BEGIN {print int(($STEP_ELAPSED / $STEP_PCT) * (100.0 - $STEP_PCT))}")
            local REM_MIN=$((REM_SEC / 60))
            local REM_S=$((REM_SEC % 60))
            ETA_STR=$(printf "~%02d:%02d min left" "$REM_MIN" "$REM_S")
        fi

        local BAR_STR=$(draw_bar "$STEP_PCT")
        printf "\r⏳ This step: %s | Overall: %5.1f%% | Frame: %8s/%s ps | ⏱️  %s   " \
            "$BAR_STR" "$TOTAL_PCT" "${LAST_T:-0}" "$END_TIME" "$ETA_STR"

        sleep 1
    done

    # Check whether the command succeeded
    if wait "$CMD_PID"; then
        cat "${STEP_LOG}" >> "${LOG_ANALYZE}"
        local NOW_TS=$(date +%s)
        local STEP_ELAPSED=$((NOW_TS - STEP_START_TS))
        local TOTAL_PCT=$(awk "BEGIN {printf \"%.1f\", ($STEP_NUM / $TOTAL_STEPS) * 100}")
        local BAR_DONE=$(draw_bar 100)
        printf "\r✅ This step: %s | Overall: %5.1f%% | Frame: %8s/%s ps | Done in %d s!          \n" \
            "$BAR_DONE" "$TOTAL_PCT" "$END_TIME" "$END_TIME" "$STEP_ELAPSED"
    else
        echo -e "\n❌ Error in step [${STEP_NUM}/${TOTAL_STEPS}]: ${STEP_NAME}"
        echo "--- GROMACS message details ---"
        cat "${STEP_LOG}"
        rm -f "${STEP_LOG}"
        exit 1
    fi
    rm -f "${STEP_LOG}"
}

echo "================================================================================"
echo " 🚀 Starting the 200 ns MD simulation analysis (7 steps)"
echo "================================================================================"

run_gmx_with_live_progress 1 7 "Fix PBC and center the protein in the box (Center Trajectory)" "1\n0" \
    ${GMX_CMD} trjconv -f ${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -pbc nojump -center -ur compact -o new_${PREFIX}.xtc

run_gmx_with_live_progress 2 7 "Calculate RMSD (Backbone)" "4\n4" \
    ${GMX_CMD} rms -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -o rmsd_${PREFIX}.xvg -b 0 -e ${END_TIME}

run_gmx_with_live_progress 3 7 "Calculate RMSF (Protein)" "1" \
    ${GMX_CMD} rmsf -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -o rmsf_${PREFIX}.xvg -oq rmsf_${PREFIX}.pdb -res -b 0 -e ${END_TIME}

run_gmx_with_live_progress 4 7 "Extract a snapshot structure every 1 ns (non-Water)" "non-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -o ${PREFIX}.pdb -pbc mol -sep -ur compact -b 0 -e ${END_TIME} -dt 1000

run_gmx_with_live_progress 5 7 "Calculate Radius of Gyration (Protein)" "1" \
    ${GMX_CMD} gyrate -s ${PREFIX}.tpr -f new_${PREFIX}.xtc -o Gyrate.xvg

run_gmx_with_live_progress 6 7 "Analyze hydrogen bonds between Protein (1) and Ligand (${LIG_GROUP})" "1\n${LIG_GROUP}" \
    ${GMX_CMD} hbond -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -num hbnum_Pro.xvg

run_gmx_with_live_progress 7 7 "Cluster structures (Backbone & Protein)" "4\n1" \
    ${GMX_CMD} cluster -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -method gromos -cl cluster.pdb -g cluster.log -cutoff 0.15 -b 0 -e ${END_TIME} -dt 2000

echo "STATUS=COMPLETED" >> "${LOG_ANALYZE}"
TOTAL_ELAPSED=$(( $(date +%s) - SCRIPT_START_TS ))
echo ""
echo "================================================================================"
echo " 🎉 All 7 analysis steps for 200 ns are complete and the compute node has been released! (total $((TOTAL_ELAPSED / 60)) min $((TOTAL_ELAPSED % 60)) s)"
echo "================================================================================"
