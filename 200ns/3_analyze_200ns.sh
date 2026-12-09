#!/bin/bash
set -e

# ==============================================================================
# สคริปต์อัตโนมัติที่ 3: จัดการ PBC และวิเคราะห์ผลทั้งหมดสำหรับ 200 ns (200,000 ps)
# แสดงแถบความคืบหน้า (Progress Bar), เปอร์เซ็นต์ (%) และเวลาที่เหลือ (ETA) สดบนหน้าจอทันที
# วิธีรัน (รันจาก Login Node ได้เลย ไม่ต้องเปิด srun หรือโหลดโมดูลเอง):
#   bash 3_analyze_200ns.sh
# ==============================================================================

# --- ตั้งค่าชื่อระบบและหมายเลขกลุ่มของ Ligand ใน index.ndx ---
SYS="4i22_CEV5"
PREFIX="${SYS}_200"       # ชื่อไฟล์ผลลัพธ์จากขั้นตอน Production MD 200 ns
LIG_GROUP="13"            # หมายเลขกลุ่มของ Ligand ในไฟล์ index.ndx (เช่น 13 หรือ 15)
END_TIME="200000"         # เวลาสิ้นสุดการวิเคราะห์ (200,000 ps = 200 ns)
LOG_ANALYZE="analyze_200ns.log"
STEP_LOG=".gmx_analyze_step.tmp"
# -------------------------------------------------------------

# 1. หากยังไม่ได้อยู่บนโหนดคำนวณ (รันจาก Login Node โดยตรง) ให้ขอโหนดคำนวณผ่าน srun อัตโนมัติ
if [ -z "${SLURM_JOB_ID:-}" ] && command -v srun &> /dev/null; then
    echo "🖥️  กำลังขอโหนดคำนวณอัตโนมัติผ่าน srun (-p cpu, 4 CPUs) เพื่อรัน $(basename "$0")..."
    if [ -t 0 ]; then
        exec srun -p cpu --cpus-per-task=4 --time=01:30:00 --pty bash "$0" "$@"
    else
        exec srun -p cpu --cpus-per-task=4 --time=01:30:00 bash "$0" "$@"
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
echo "START_TS=${SCRIPT_START_TS}" > "${LOG_ANALYZE}"

# ฟังก์ชันวาดแถบ Progress Bar
draw_bar() {
    local PCT=$1
    local FILLED=$(awk "BEGIN {f=int(($PCT / 100) * 20); if(f>20) f=20; if(f<0) f=0; print f}")
    local EMPTY=$((20 - FILLED))
    local BAR=""
    for ((i=0; i<FILLED; i++)); do BAR="${BAR}#"; done
    for ((i=0; i<EMPTY; i++)); do BAR="${BAR}-"; done
    printf "[%s] %5.1f%%" "$BAR" "$PCT"
}

# ฟังก์ชันรันคำสั่ง GROMACS พร้อมแสดง % และเวลาที่เหลือสดบนหน้าจอ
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
    echo "▶️  ขั้นตอนที่ [${STEP_NUM}/${TOTAL_STEPS}]: ${STEP_NAME}"
    echo "--------------------------------------------------------------------------------"

    rm -f "${STEP_LOG}"
    local STEP_START_TS=$(date +%s)

    # รันคำสั่ง GROMACS ใน Background และบันทึกเอาต์พุตลงไฟล์ชั่วคราวเพื่อดึงเวลาเฟรม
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

        local ETA_STR="กำลังคำนวณเวลา..."
        if [ "$STEP_ELAPSED" -gt 2 ] && [ "$(awk "BEGIN {print ($STEP_PCT > 1.0)}")" -eq 1 ]; then
            local REM_SEC=$(awk "BEGIN {print int(($STEP_ELAPSED / $STEP_PCT) * (100.0 - $STEP_PCT))}")
            local REM_MIN=$((REM_SEC / 60))
            local REM_S=$((REM_SEC % 60))
            ETA_STR=$(printf "เหลืออีก ~%02d:%02d นาที" "$REM_MIN" "$REM_S")
        fi

        local BAR_STR=$(draw_bar "$STEP_PCT")
        printf "\r⏳ ขั้นนี้: %s | รวมทั้งหมด: %5.1f%% | เฟรม: %8s/%s ps | ⏱️  %s   " \
            "$BAR_STR" "$TOTAL_PCT" "${LAST_T:-0}" "$END_TIME" "$ETA_STR"

        sleep 1
    done

    # ตรวจสอบว่าคำสั่งรันสำเร็จหรือไม่
    if wait "$CMD_PID"; then
        cat "${STEP_LOG}" >> "${LOG_ANALYZE}"
        local NOW_TS=$(date +%s)
        local STEP_ELAPSED=$((NOW_TS - STEP_START_TS))
        local TOTAL_PCT=$(awk "BEGIN {printf \"%.1f\", ($STEP_NUM / $TOTAL_STEPS) * 100}")
        local BAR_DONE=$(draw_bar 100)
        printf "\r✅ ขั้นนี้: %s | รวมทั้งหมด: %5.1f%% | เฟรม: %8s/%s ps | เสร็จใน %d วินาที!          \n" \
            "$BAR_DONE" "$TOTAL_PCT" "$END_TIME" "$END_TIME" "$STEP_ELAPSED"
    else
        echo -e "\n❌ เกิดข้อผิดพลาดในขั้นตอนที่ [${STEP_NUM}/${TOTAL_STEPS}]: ${STEP_NAME}"
        echo "--- รายละเอียดข้อความแจ้งเตือนจาก GROMACS ---"
        cat "${STEP_LOG}"
        rm -f "${STEP_LOG}"
        exit 1
    fi
    rm -f "${STEP_LOG}"
}

echo "================================================================================"
echo " 🚀 เริ่มการวิเคราะห์ผล MD Simulation 200 ns (ทั้งหมด 7 ขั้นตอน)"
echo "================================================================================"

run_gmx_with_live_progress 1 7 "แก้ปัญหา PBC และจัดโปรตีนให้อยู่กึ่งกลางกล่อง (Center Trajectory)" "1\n0" \
    ${GMX_CMD} trjconv -f ${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -pbc nojump -center -ur compact -o new_${PREFIX}.xtc

run_gmx_with_live_progress 2 7 "คำนวณค่า RMSD (Backbone)" "4\n4" \
    ${GMX_CMD} rms -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -o rmsd_${PREFIX}.xvg -b 0 -e ${END_TIME}

run_gmx_with_live_progress 3 7 "คำนวณค่า RMSF (Protein)" "1" \
    ${GMX_CMD} rmsf -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -o rmsf_${PREFIX}.xvg -oq rmsf_${PREFIX}.pdb -res -b 0 -e ${END_TIME}

run_gmx_with_live_progress 4 7 "ดึงโครงสร้าง Snapshot ทุก 1 ns (non-Water)" "non-Water" \
    ${GMX_CMD} trjconv -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -o ${PREFIX}.pdb -pbc mol -sep -ur compact -b 0 -e ${END_TIME} -dt 1000

run_gmx_with_live_progress 5 7 "คำนวณ Radius of Gyration (Protein)" "1" \
    ${GMX_CMD} gyrate -s ${PREFIX}.tpr -f new_${PREFIX}.xtc -o Gyrate.xvg

run_gmx_with_live_progress 6 7 "วิเคราะห์พันธะไฮโดรเจนระหว่าง Protein (1) และ Ligand (${LIG_GROUP})" "1\n${LIG_GROUP}" \
    ${GMX_CMD} hbond -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -n index.ndx -num hbnum_Pro.xvg

run_gmx_with_live_progress 7 7 "จัดกลุ่มโครงสร้าง Clustering (Backbone & Protein)" "4\n1" \
    ${GMX_CMD} cluster -f new_${PREFIX}.xtc -s ${PREFIX}.tpr -method gromos -cl cluster.pdb -g cluster.log -cutoff 0.15 -b 0 -e ${END_TIME} -dt 2000

echo "STATUS=COMPLETED" >> "${LOG_ANALYZE}"
TOTAL_ELAPSED=$(( $(date +%s) - SCRIPT_START_TS ))
echo ""
echo "================================================================================"
echo " 🎉 การวิเคราะห์ผล 200 ns ทั้ง 7 ขั้นตอนเสร็จสมบูรณ์ 100% และคืนโหนดคำนวณอัตโนมัติ! (ใช้เวลารวม $((TOTAL_ELAPSED / 60)) นาที $((TOTAL_ELAPSED % 60)) วินาที)"
echo "================================================================================"
