#!/bin/bash
set -e

# ==============================================================================
# สคริปต์อัตโนมัติที่ 5: เตรียมไฟล์สำหรับทำวิดีโอ (ตัดน้ำออก + ล็อกโปรตีนให้นิ่ง + ลดขนาดไฟล์)
# แสดงแถบความคืบหน้า (Progress Bar), เปอร์เซ็นต์ (%) และเวลาที่เหลือ (ETA) สดบนหน้าจอทันที
# วิธีรัน (รันจาก Login Node ได้เลย ไม่ต้องเปิด srun หรือโหลดโมดูลเอง):
#   bash 5_prep_movie.sh
# ==============================================================================

SYS="4i22_CEV5"
PREFIX="${SYS}_200"       # ชื่อไฟล์จาก Production MD 200 ns
DT_MOVIE="200"            # ดึงเฟรมทุกๆ 200 ps (0.2 ns) -> 200 ns จะได้ 1,000 เฟรมที่ลื่นและไฟล์เล็ก
END_TIME="200000"         # 200,000 ps = 200 ns
LOG_MOVIE="prep_movie.log"
STEP_LOG=".gmx_movie_step.tmp"

# 1. หากยังไม่ได้อยู่บนโหนดคำนวณ (รันจาก Login Node โดยตรง) ให้ขอโหนดคำนวณผ่าน srun อัตโนมัติ
if [ -z "${SLURM_JOB_ID:-}" ] && command -v srun &> /dev/null; then
    echo "🖥️  กำลังขอโหนดคำนวณอัตโนมัติผ่าน srun (-p cpu, 4 CPUs) เพื่อรัน $(basename "$0")..."
    if [ -t 0 ]; then
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 --pty bash "$0" "$@"
    else
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 bash "$0" "$@"
    fi
fi

# 2. โหลดโมดูล GROMACS อัตโนมัติ
echo "🔄 กำลังโหลดโมดูล gromacs_gpu อัตโนมัติ..."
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
    echo "▶️  ขั้นตอนที่ [${STEP_NUM}/${TOTAL_STEPS}]: ${STEP_NAME}"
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

        local ETA_STR="กำลังประมวลผล..."
        if [ "$TARGET_PS" -gt 0 ] && [ "$STEP_ELAPSED" -gt 2 ] && [ "$(awk "BEGIN {print ($STEP_PCT > 1.0)}")" -eq 1 ]; then
            local REM_SEC=$(awk "BEGIN {print int(($STEP_ELAPSED / $STEP_PCT) * (100.0 - $STEP_PCT))}")
            local REM_MIN=$((REM_SEC / 60))
            local REM_S=$((REM_SEC % 60))
            ETA_STR=$(printf "เหลืออีก ~%02d:%02d นาที" "$REM_MIN" "$REM_S")
        fi

        local BAR_STR=$(draw_bar "$STEP_PCT")
        printf "\r⏳ ขั้นนี้: %s | รวมทั้งหมด: %5.1f%% | เฟรม: %8s/%s ps | ⏱️  %s   " \
            "$BAR_STR" "$TOTAL_PCT" "${LAST_T:-0}" "$TARGET_PS" "$ETA_STR"

        sleep 1
    done

    if wait "$CMD_PID"; then
        cat "${STEP_LOG}" >> "${LOG_MOVIE}"
        local NOW_TS=$(date +%s)
        local STEP_ELAPSED=$((NOW_TS - STEP_START_TS))
        local TOTAL_PCT=$(awk "BEGIN {printf \"%.1f\", ($STEP_NUM / $TOTAL_STEPS) * 100}")
        local BAR_DONE=$(draw_bar 100)
        printf "\r✅ ขั้นนี้: %s | รวมทั้งหมด: %5.1f%% | เฟรม: %8s/%s ps | เสร็จใน %d วินาที!          \n" \
            "$BAR_DONE" "$TOTAL_PCT" "$TARGET_PS" "$TARGET_PS" "$STEP_ELAPSED"
    else
        rm -f "${STEP_LOG}"
        return 1
    fi
    rm -f "${STEP_LOG}"
}

echo "================================================================================"
echo " 🎬 เริ่มการเตรียมไฟล์สำหรับเรนเดอร์วิดีโอ 3 มิติ (ทั้งหมด 3 ขั้นตอน)"
echo "================================================================================"

# ขั้นตอนที่ 1: ดึงเฟรมเริ่มต้น (ใช้กลุ่ม non-Water เพื่อให้จำนวนอะตอมตรงกับขั้นตอนที่ 2 และ 3)
run_movie_step_live 1 3 "สร้างไฟล์โครงสร้างอ้างอิงที่ตัดน้ำออก (movie_structure.pdb)" 0 "non-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -dump 0 -o movie_structure.pdb

# ขั้นตอนที่ 2: สร้างไฟล์ .xtc ขนาดเล็ก (1,000 เฟรม) ที่ล็อกโปรตีนให้อยู่กับที่
run_movie_step_live 2 3 "สร้างไฟล์ Trajectory ล็อกโปรตีน (movie_traj_200ns.xtc)" "${END_TIME}" "4\nnon-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -fit rot+trans -dt ${DT_MOVIE} -o movie_traj_200ns.xtc

# ขั้นตอนที่ 3: สร้างไฟล์ Multi-model PDB (400 เฟรม)
run_movie_step_live 3 3 "สร้างไฟล์ Multi-model PDB (movie_all_frames.pdb)" "${END_TIME}" "4\nnon-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -fit rot+trans -dt 500 -o movie_all_frames.pdb

echo "STATUS=COMPLETED" >> "${LOG_MOVIE}"
TOTAL_ELAPSED=$(( $(date +%s) - SCRIPT_START_TS ))
echo ""
echo "================================================================================"
echo " 🎉 เตรียมไฟล์สำหรับทำวิดีโอเสร็จสมบูรณ์ 100% และคืนโหนดคำนวณอัตโนมัติ! (ใช้เวลารวม $((TOTAL_ELAPSED / 60)) นาที $((TOTAL_ELAPSED % 60)) วินาที)"
echo " ดาวน์โหลดไฟล์ต่อไปนี้ลงมาที่เครื่องคอมพิวเตอร์ของคุณ:"
echo "   1) movie_structure.pdb + movie_traj_200ns.xtc (1,000 เฟรม ขนาดเล็ก แนะนำสำหรับ ChimeraX / VMD / PyMOL)"
echo "   2) หรือ movie_all_frames.pdb (400 เฟรม รวมในไฟล์เดียว เปิดดูและเรนเดอร์วิดีโอได้ทันที)"
echo "================================================================================"
