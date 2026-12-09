#!/bin/bash
set -e

# ==============================================================================
# สคริปต์อัตโนมัติ: รัน gmx_MMPBSA ผ่าน srun (สำหรับผลรัน 100 ns)
# แสดงขั้นตอนย่อยที่กำลังทำ [1/6]-[6/6], เปอร์เซ็นต์เฉพาะส่วน, เปอร์เซ็นต์รวม (%)
# และเวลาที่เหลือ (ETA) สดบนหน้าจอ พร้อมออกจากโหนด (exit srun) อัตโนมัติเมื่อเสร็จ!
# ==============================================================================

# --- ตั้งค่าพารามิเตอร์ตรงนี้ ---
SYS="7TLL_C1"
PREFIX="${SYS}_100"                  # ชื่อไฟล์จาก Production MD 100 ns
LIG_MOL2="C1.mol2"                   # ไฟล์ .mol2 ของลิแกนด์ที่ได้จากขั้นตอนที่ 1
PRO_GROUP=1                          # หมายเลขกลุ่มของ Protein ใน index.ndx (ปกติคือ 1)
LIG_GROUP=13                         # หมายเลขกลุ่มของ Ligand ใน index.ndx (เช่น 13 หรือ 15)
CONDA_ENV="gmxMMPBSA"                # ชื่อ Conda environment ที่ติดตั้ง gmx_MMPBSA ไว้
OUT_DAT="FINAL_RESULTS_MMPBSA_90_100.dat"
OUT_CSV="FINAL_RESULTS_MMPBSA_90_100.csv"

SRUN_PART="cpu"                      # พาร์ติชันที่ใช้รัน srun
SRUN_CPUS=16                         # จำนวน CPU cores ที่ขอใช้รันขนาน (ปรับได้สูงสุด 32 บนพาร์ติชัน cpu)
SRUN_TIME="12:00:00"                 # เวลาสูงสุดที่ขอรันผ่าน srun
AUTO_EXIT_PTY="yes"                  # ออกจากหน้าต่าง srun --pty bash อัตโนมัติหลังรันเสร็จ (yes/no)
# ------------------------------------------------

if [ -z "$SLURM_JOB_ID" ] && [ "$1" != "--inside-srun" ]; then
    echo "================================================================================"
    echo " 🚀 กำลังขอโหนดคำนวณผ่าน srun (-p ${SRUN_PART}, ${SRUN_CPUS} CPUs, เวลา ${SRUN_TIME})..."
    echo "    (เมื่อคำนวณเสร็จ ระบบจะออกจาก srun กลับสู่ Login Node อัตโนมัติ)"
    echo "================================================================================"
    exec srun -p "${SRUN_PART}" --nodes=1 --ntasks="${SRUN_CPUS}" --cpus-per-task=1 --time="${SRUN_TIME}" bash "$0" --inside-srun
fi

NP=${SLURM_NTASKS:-${SLURM_CPUS_PER_TASK:-${SRUN_CPUS}}}

echo "================================================================================"
echo " ⚙️  เตรียมสภาพแวดล้อมสำหรับ gmx_MMPBSA บนโหนด $(hostname) (ใช้ ${NP} CPU cores)"
echo "================================================================================"
if command -v module &> /dev/null; then
    module purge
    module load gromacs_gpu || true
    module load anaconda3 || true
fi

if command -v conda &> /dev/null; then
    source $(conda info --base)/etc/profile.d/conda.sh
    conda activate "${CONDA_ENV}"
    export PATH="${CONDA_PREFIX}/bin:${PATH}"
    export LD_LIBRARY_PATH="${CONDA_PREFIX}/lib:${LD_LIBRARY_PATH}"
    unset OPAL_PREFIX OMPI_MCA_pml OMPI_MCA_btl
fi
export OMPI_MCA_opal_cuda_support=0
export UCX_LOG_LEVEL=fatal
export OMP_NUM_THREADS=1

SITE_PKG="${CONDA_PREFIX}/lib/python3.10/site-packages/GMXMMPBSA"
if [ -d "${SITE_PKG}" ]; then
    sed -i 's/np\.float\b/np.float64/g' "${SITE_PKG}"/*.py 2>/dev/null || true
else
    find "${CONDA_PREFIX}" -path "*/GMXMMPBSA/*.py" -exec sed -i 's/np\.float\b/np.float64/g' {} + 2>/dev/null || true
fi

MPI_FLAG=$(python -c "
import inspect
from GMXMMPBSA import app, commandlineparser
src = inspect.getsource(app) + inspect.getsource(commandlineparser)
print('MPI' if ('\"MPI\"' in src or \"'MPI'\" in src) else '')
" 2>/dev/null || echo "MPI")

if [ -f "mmpbsa.in" ]; then
    START_F=$(grep -E "^\s*startframe" mmpbsa.in | awk -F'=' '{print $2}' | awk '{print $1}')
    END_F=$(grep -E "^\s*endframe" mmpbsa.in | awk -F'=' '{print $2}' | awk '{print $1}')
    INT_F=$(grep -E "^\s*interval" mmpbsa.in | awk -F'=' '{print $2}' | awk '{print $1}')
    TOTAL_FRAMES=$(awk "BEGIN {f=int(((${END_F:-50000} - ${START_F:-45000}) / ${INT_F:-5}) + 1); if(f<1) f=1000; print f}")
else
    TOTAL_FRAMES=1000
fi
TOTAL_STEPS_MMPBSA=$((TOTAL_FRAMES * 3))

draw_bar() {
    local PCT=$1
    local FILLED=$(awk "BEGIN {f=int(($PCT / 100) * 20); if(f>20) f=20; if(f<0) f=0; print f}")
    local EMPTY=$((20 - FILLED))
    local BAR=""
    for ((i=0; i<FILLED; i++)); do BAR="${BAR}#"; done
    for ((i=0; i<EMPTY; i++)); do BAR="${BAR}-"; done
    printf "[%s] %6.2f%%" "$BAR" "$PCT"
}

count_mdout_frames() {
    local PATTERN="$1"
    local FILES=$(ls $PATTERN 2>/dev/null)
    if [ -z "$FILES" ]; then
        echo 0
        return
    fi
    local C=$(grep -h "Processing frame" $FILES 2>/dev/null | wc -l | awk '{print $1}')
    if [ "${C:-0}" -eq 0 ]; then
        C=$(grep -h "minimization completed" $FILES 2>/dev/null | wc -l | awk '{print $1}')
    fi
    if [ "${C:-0}" -eq 0 ]; then
        C=$(grep -h "FINAL RESULTS" $FILES 2>/dev/null | wc -l | awk '{print $1}')
    fi
    echo "${C:-0}"
}

LOG_RUN="mmpbsa_srun.log"
rm -rf "${LOG_RUN}" _GMXMMPBSA_* \#* gmx_MMPBSA.log 2>/dev/null || true
START_TS=$(date +%s)

echo " 🚀 เริ่มคำนวณ gmx_MMPBSA (เป้าหมาย: ${TOTAL_FRAMES} เฟรม x 3 ส่วน = ${TOTAL_STEPS_MMPBSA} เฟรมย่อย)"
echo "--------------------------------------------------------------------------------"

"${CONDA_PREFIX}/bin/mpirun" -np "${NP}" "${CONDA_PREFIX}/bin/gmx_MMPBSA" ${MPI_FLAG} -O \
    -i mmpbsa.in \
    -cs "${PREFIX}.tpr" \
    -ci index.ndx \
    -cg "${PRO_GROUP}" "${LIG_GROUP}" \
    -ct "new_${PREFIX}.xtc" \
    -lm "${LIG_MOL2}" \
    -o "${OUT_DAT}" \
    -eo "${OUT_CSV}" \
    -nogui > "${LOG_RUN}" 2>&1 &
CMD_PID=$!

while kill -0 "$CMD_PID" 2>/dev/null; do
    DONE_COM=0; DONE_REC=0; DONE_LIG=0
    NUM_RANKS=$(ls _GMXMMPBSA_complex_pb.mdout.* 2>/dev/null | wc -l | awk '{print $1}')

    if [ "${NUM_RANKS:-0}" -gt 0 ]; then
        DONE_COM=$(count_mdout_frames "_GMXMMPBSA_complex_pb.mdout.*")
        DONE_REC=$(count_mdout_frames "_GMXMMPBSA_receptor_pb.mdout.*")
        DONE_LIG=$(count_mdout_frames "_GMXMMPBSA_ligand_pb.mdout.*")
        [ "$DONE_COM" -gt "$TOTAL_FRAMES" ] && DONE_COM=$TOTAL_FRAMES
        [ "$DONE_REC" -gt "$TOTAL_FRAMES" ] && DONE_REC=$TOTAL_FRAMES
        [ "$DONE_LIG" -gt "$TOTAL_FRAMES" ] && DONE_LIG=$TOTAL_FRAMES
    fi

    DONE_TOTAL=$((DONE_COM + DONE_REC + DONE_LIG))
    NOW_TS=$(date +%s)
    ELAPSED=$((NOW_TS - START_TS))
    ELAPSED_MIN=$((ELAPSED / 60))
    ELAPSED_SEC=$((ELAPSED % 60))

    STAGE_SHORT=""
    OVERALL_PCT="1.00"
    ETA_STR="ใช้เวลาไป ${ELAPSED_MIN}m${ELAPSED_SEC}s"

    if [ "${NUM_RANKS:-0}" -eq 0 ]; then
        if grep -qiE "Building AMBER topologies|parmchk2|tleap|parmed" "gmx_MMPBSA.log" "${LOG_RUN}" 2>/dev/null; then
            STAGE_SHORT="[2/6 สร้าง AMBER Topology]"
            OVERALL_PCT="6.00"
        elif grep -qiE "Preparing trajectories|Cleaning normal|trjconv" "gmx_MMPBSA.log" "${LOG_RUN}" 2>/dev/null; then
            STAGE_SHORT="[2/6 สกัดเฟรม Trajectory]"
            OVERALL_PCT="3.00"
        else
            STAGE_SHORT="[1/6 เริ่มต้นและเช็กไฟล์]"
            OVERALL_PCT="1.00"
        fi
    else
        if grep -qiE "Parsing results|Writing Final|Calculating Interaction Entropy" "gmx_MMPBSA.log" "${LOG_RUN}" 2>/dev/null || [ "$DONE_TOTAL" -ge "$TOTAL_STEPS_MMPBSA" ]; then
            STAGE_SHORT="[6/6 สรุปผลและคำนวณ Entropy]"
            OVERALL_PCT="99.00"
            ETA_STR="เหลือ ~1 นาที (รันไป ${ELAPSED_MIN}m)"
        elif [ -n "$(ls _GMXMMPBSA_ligand_pb.mdout.* 2>/dev/null)" ]; then
            LIG_PCT=$(awk "BEGIN {printf \"%.0f\", ($DONE_LIG / $TOTAL_FRAMES) * 100}")
            STAGE_SHORT="[5/6 คำนวณ Ligand ${LIG_PCT}%]"
            OVERALL_PCT=$(awk "BEGIN {printf \"%.2f\", 8.0 + (($DONE_TOTAL / $TOTAL_STEPS_MMPBSA) * 90.0)}")
        elif [ -n "$(ls _GMXMMPBSA_receptor_pb.mdout.* 2>/dev/null)" ]; then
            REC_PCT=$(awk "BEGIN {printf \"%.0f\", ($DONE_REC / $TOTAL_FRAMES) * 100}")
            STAGE_SHORT="[4/6 คำนวณ Receptor ${REC_PCT}%]"
            OVERALL_PCT=$(awk "BEGIN {printf \"%.2f\", 8.0 + (($DONE_TOTAL / $TOTAL_STEPS_MMPBSA) * 90.0)}")
        else
            COM_PCT=$(awk "BEGIN {printf \"%.0f\", ($DONE_COM / $TOTAL_FRAMES) * 100}")
            STAGE_SHORT="[3/6 คำนวณ Complex ${COM_PCT}%]"
            OVERALL_PCT=$(awk "BEGIN {printf \"%.2f\", 8.0 + (($DONE_TOTAL / $TOTAL_STEPS_MMPBSA) * 90.0)}")
        fi

        if [ "$DONE_TOTAL" -gt 0 ] && [ "$ELAPSED" -gt 5 ]; then
            REM_SEC=$(awk "BEGIN {print int(($ELAPSED / $DONE_TOTAL) * ($TOTAL_STEPS_MMPBSA - $DONE_TOTAL))}")
            REM_MIN=$(awk "BEGIN {printf \"%.1f\", $REM_SEC / 60}")
            REM_HR=$(awk "BEGIN {printf \"%.2f\", $REM_SEC / 3600}")
            ETA_STR="เหลือ ~${REM_MIN} นาที (${REM_HR} ชม.)"
        fi
    fi

    BAR_STR=$(draw_bar "$OVERALL_PCT")
    printf "\r⏳ %s | %-28s | C:%d/%d R:%d/%d L:%d/%d | ⏱️  %s   " \
        "$BAR_STR" "$STAGE_SHORT" "$DONE_COM" "$TOTAL_FRAMES" "$DONE_REC" "$TOTAL_FRAMES" "$DONE_LIG" "$TOTAL_FRAMES" "$ETA_STR"

    sleep 2
done

if wait "$CMD_PID"; then
    TOTAL_ELAPSED=$(( $(date +%s) - START_TS ))
    BAR_DONE=$(draw_bar 100)
    printf "\r✅ %s | [6/6 เสร็จสมบูรณ์ 100%%]       | C:%d/%d R:%d/%d L:%d/%d | ใช้เวลารวม %d นาที %d วินาที!     \n" \
        "$BAR_DONE" "$TOTAL_FRAMES" "$TOTAL_FRAMES" "$TOTAL_FRAMES" "$TOTAL_FRAMES" "$TOTAL_FRAMES" "$TOTAL_FRAMES" \
        "$((TOTAL_ELAPSED / 60))" "$((TOTAL_ELAPSED % 60))"
    echo "================================================================================"
    echo " 🎉 คำนวณ gmx_MMPBSA เสร็จสมบูรณ์! ผลลัพธ์บันทึกอยู่ที่: ${OUT_DAT} และ ${OUT_CSV}"
    echo " 🚪 กำลังออกจากโหนดคำนวณ (exit srun) อัตโนมัติ..."
    echo "================================================================================"

    if [ "$1" != "--inside-srun" ] && [ -n "$SLURM_JOB_ID" ] && [ "$AUTO_EXIT_PTY" == "yes" ]; then
        sleep 1
        kill -HUP "$PPID" 2>/dev/null || exit 0
    fi
    exit 0
else
    echo -e "\n❌ เกิดข้อผิดพลาดระหว่างรัน gmx_MMPBSA! รายละเอียดจาก ${LOG_RUN}:"
    tail -n 25 "${LOG_RUN}"
    exit 1
fi
