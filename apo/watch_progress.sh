#!/bin/bash
# ==============================================================================
# สคริปต์มอนิเตอร์ความคืบหน้าแบบเรียลไทม์ครบทุกสคริปต์ [Apo Protein 200 ns]:
# 1. สถานะคิว Slurm + จำนวนคิวก่อนหน้าและเวลารอคิว (เมื่อติดสถานะ PD)
# 2. สถานะการเตรียมโครงสร้าง (2_solvate_and_em.sh)
# 3. ความคืบหน้า GROMACS MD (EM, NVT, NPT, Production 200 ns) + ความเร็ว ns/day + %GPU + CPU cores & %CPU
# 4. ความคืบหน้า 3_analyze_200ns.sh และ 5_prep_movie.sh
# วิธีรัน: bash watch_progress.sh        (อัปเดตทุก 1 วินาที)
# หรือ:   bash watch_progress.sh 2      (กำหนดความถี่วินาทีเอง เช่น ทุก 2 วินาที)
# วิธีออก: กดปุ่ม Ctrl + C
# ==============================================================================

INTERVAL=${1:-1}

draw_bar() {
    local PCT=$1
    local FILLED=$(awk "BEGIN {f=int(($PCT / 100) * 26); if(f>26) f=26; if(f<0) f=0; print f}")
    local EMPTY=$((26 - FILLED))
    local BAR=""
    for ((i=0; i<FILLED; i++)); do BAR="${BAR}#"; done
    for ((i=0; i<EMPTY; i++)); do BAR="${BAR}-"; done
    printf "[%s] %6.2f%%" "$BAR" "$PCT"
}

slurm_time_to_sec() {
    local T="$1"
    local DAYS=0 HRS=0 MINS=0 SECS=0
    if [[ "$T" == *-* ]]; then
        DAYS=${T%%-*}
        T=${T#*-}
    fi
    IFS=':' read -r P1 P2 P3 <<< "$T"
    if [ -n "$P3" ]; then
        HRS=$((10#$P1)); MINS=$((10#$P2)); SECS=$((10#$P3))
    elif [ -n "$P2" ]; then
        MINS=$((10#$P1)); SECS=$((10#$P2))
    else
        SECS=$((10#$P1))
    fi
    echo $((DAYS*86400 + HRS*3600 + MINS*60 + SECS))
}

_run_hw_probe() {
    cat << 'EOF'
TARGET_DIR="$1"
CORES="${2:-1}"
GMX_PID=""
for p in $(pgrep -u "$USER" gmx 2>/dev/null); do
    if [ "$(readlink /proc/$p/cwd 2>/dev/null)" = "$TARGET_DIR" ]; then
        GMX_PID=$p
        break
    fi
done
[ -z "$GMX_PID" ] && GMX_PID=$(pgrep -u "$USER" gmx 2>/dev/null | head -n 1)

CPU_VAL=""
if [ -n "$GMX_PID" ] && [ -r "/proc/$GMX_PID/stat" ]; then
    CLK=$(getconf CLK_TCK 2>/dev/null || echo 100)
    T1=$(awk '{split($0,a,")"); split(a[2],b," "); print b[12]+b[13]}' "/proc/$GMX_PID/stat" 2>/dev/null)
    N1=$(date +%s%N 2>/dev/null)
    sleep 0.2
    T2=$(awk '{split($0,a,")"); split(a[2],b," "); print b[12]+b[13]}' "/proc/$GMX_PID/stat" 2>/dev/null)
    N2=$(date +%s%N 2>/dev/null)
    if [ -n "$T1" ] && [ -n "$T2" ] && [ -n "$N1" ] && [ -n "$N2" ] && [ "$N2" -gt "$N1" ]; then
        CPU_VAL=$(awk "BEGIN {
            dt = ($N2 - $N1) / 1e9;
            raw_pct = (($T2 - $T1) / $CLK) / dt * 100.0;
            norm_pct = (raw_pct / $CORES);
            if (norm_pct > 100.0) norm_pct = 100.0;
            if (norm_pct < 0.0) norm_pct = 0.0;
            printf \"%.1f\", norm_pct;
        }")
    fi
fi
if [ -z "$CPU_VAL" ] && [ -n "$GMX_PID" ]; then
    RAW_PS=$(ps -p "$GMX_PID" -o %cpu= 2>/dev/null | awk '{print $1}')
    if [ -n "$RAW_PS" ]; then
        CPU_VAL=$(awk "BEGIN {p = $RAW_PS / $CORES; if (p > 100.0) p = 100.0; printf \"%.1f\", p}")
    fi
fi

GPU_VAL=""
if command -v nvidia-smi >/dev/null 2>&1; then
    if [ -n "$GMX_PID" ]; then
        UUID=$(nvidia-smi --query-compute-apps=pid,gpu_uuid --format=csv,noheader,nounits 2>/dev/null | awk -F', *' -v pid="$GMX_PID" '$1 == pid {print $2; exit}')
        if [ -n "$UUID" ]; then
            GPU_VAL=$(nvidia-smi --query-gpu=uuid,utilization.gpu --format=csv,noheader,nounits 2>/dev/null | awk -F', *' -v u="$UUID" '$1 == u {print $2; exit}')
        fi
    fi
    if [ -z "$GPU_VAL" ]; then
        GPU_VAL=$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null | awk '$1 > 0 {print $1; exit}')
    fi
    if [ -z "$GPU_VAL" ]; then
        GPU_VAL=$(nvidia-smi --query-gpu=utilization.gpu --format=csv,noheader,nounits 2>/dev/null | head -n 1 | awk '{print $1}')
    fi
fi
echo "${GPU_VAL}|${CPU_VAL}"
EOF
}

get_md_hw_usage() {
    local LOG_FILE="$1"
    local ERR_F="$2"
    local CURR_DIR
    CURR_DIR=$(pwd -P 2>/dev/null || pwd)

    local GPU_PCT=""
    local CPU_CORES=""
    local CPU_PCT=""

    # 1. ดึงจำนวนคอร์จากไฟล์ Log ของ GROMACS หรือจากสคริปต์ .slurm
    if [ -n "$LOG_FILE" ] && [ -f "$LOG_FILE" ]; then
        CPU_CORES=$(grep -E "Using [0-9]+ OpenMP threads" "$LOG_FILE" 2>/dev/null | tail -n 1 | awk '{print $2}')
    fi
    if [ -z "$CPU_CORES" ] && [ -f "run_md_erawan.slurm" ]; then
        CPU_CORES=$(grep -E "^#SBATCH --cpus-per-task=" run_md_erawan.slurm 2>/dev/null | head -n 1 | sed -E 's/.*--cpus-per-task=([0-9]+).*/\1/')
    fi

    # กรณีงานรันเสร็จสมบูรณ์แล้ว
    if [ -n "$LOG_FILE" ] && [ -f "$LOG_FILE" ] && grep -q "Finished mdrun" "$LOG_FILE" 2>/dev/null; then
        echo "(GPU: 0% [เสร็จแล้ว] | CPU: ${CPU_CORES:-N/A} Cores ใช้งาน 0%)"
        return
    fi

    # 2. หากมีไฟล์ .hw_stats.tmp ที่อัปเดตสดไม่เกิน 15 วินาที
    if [ -f ".hw_stats.tmp" ]; then
        local STAT_TS
        STAT_TS=$(stat -c %Y ".hw_stats.tmp" 2>/dev/null || stat -f %m ".hw_stats.tmp" 2>/dev/null || echo 0)
        local NOW_TS
        NOW_TS=$(date +%s)
        if [ $((NOW_TS - STAT_TS)) -le 15 ]; then
            IFS='|' read -r GPU_PCT FILE_CORES CPU_PCT < ".hw_stats.tmp"
            [ -n "$FILE_CORES" ] && CPU_CORES="$FILE_CORES"
        fi
    fi

    # 3. ตรวจสอบ Job ID, จำนวนคอร์ และชื่อโหนด (เช่น compute4) จาก squeue
    local JID=""
    local SQUEUE_CORES=""
    local NODE_LIST=""
    if command -v squeue &> /dev/null; then
        if [ -n "$ERR_F" ]; then
            JID=$(echo "$ERR_F" | sed -nE 's/.*slurm-([0-9]+)\.err/\1/p')
        fi
        local SQ_INFO=""
        if [ -n "$JID" ]; then
            SQ_INFO=$(timeout 2 squeue -j "$JID" -t R -h -o "%i|%C|%N" 2>/dev/null | head -n 1)
        fi
        if [ -z "$SQ_INFO" ]; then
            SQ_INFO=$(timeout 2 squeue -u "$USER" -t R -h -o "%i|%C|%N|%Z" 2>/dev/null | awk -F'|' -v d="$CURR_DIR" '$4 == d {print $1"|"$2"|"$3; exit}')
        fi
        if [ -z "$SQ_INFO" ]; then
            SQ_INFO=$(timeout 2 squeue -u "$USER" -t R -h -o "%i|%C|%N|%P" 2>/dev/null | awk -F'|' '$4 ~ /gpu/ {print $1"|"$2"|"$3; exit}')
        fi
        if [ -n "$SQ_INFO" ]; then
            IFS='|' read -r JID SQUEUE_CORES NODE_LIST <<< "$SQ_INFO"
            [ -n "$SQUEUE_CORES" ] && CPU_CORES="$SQUEUE_CORES"
        fi
    fi

    # 4. ดึง %GPU และ %CPU สดจากโหนดที่รันงานอยู่ (เช่น compute4)
    if [ -z "$GPU_PCT" ] || [ -z "$CPU_PCT" ]; then
        local CUR_HOST
        CUR_HOST=$(hostname -s 2>/dev/null || hostname)
        local HW_OUT=""
        if [ -n "$NODE_LIST" ] && [[ "$NODE_LIST" != *","* ]] && [[ "$NODE_LIST" != *"["* ]]; then
            if [ "$CUR_HOST" = "$NODE_LIST" ]; then
                HW_OUT=$(_run_hw_probe | bash -s -- "$CURR_DIR" "${CPU_CORES:-1}" 2>/dev/null)
            else
                HW_OUT=$(_run_hw_probe | timeout 3 ssh -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no "$NODE_LIST" "bash -s -- '$CURR_DIR' '${CPU_CORES:-1}'" 2>/dev/null)
                if [ -z "$HW_OUT" ] && [ -n "$JID" ]; then
                    HW_OUT=$(_run_hw_probe | timeout 3 srun --jobid="$JID" --overlap bash -s -- "$CURR_DIR" "${CPU_CORES:-1}" 2>/dev/null)
                fi
            fi
        elif command -v nvidia-smi &> /dev/null; then
            HW_OUT=$(_run_hw_probe | bash -s -- "$CURR_DIR" "${CPU_CORES:-1}" 2>/dev/null)
        fi

        if [ -n "$HW_OUT" ]; then
            IFS='|' read -r GPU_PCT CPU_PCT <<< "$HW_OUT"
        fi
    fi

    echo "(GPU: ${GPU_PCT:-N/A}% | CPU: ${CPU_CORES:-N/A} Cores ใช้งาน ${CPU_PCT:-N/A}%)"
}

check_gmx_live() {
    local STAGE_NAME="$1"
    local LOG="$2"
    local TARGET_STEPS="$3"
    local DT_PS="$4"

    if [ -f "$LOG" ]; then
        if grep -q "Finished mdrun" "$LOG" 2>/dev/null; then
            printf " ✅ %-24s : " "$STAGE_NAME"
            draw_bar 100
            echo " (เสร็จสมบูรณ์)"
        else
            LAST_LINE=$(grep -A 1 "Step           Time" "$LOG" 2>/dev/null | tail -n 1)
            CUR_STEP=$(echo "$LAST_LINE" | awk '{print $1}')
            CUR_TIME=$(echo "$LAST_LINE" | awk '{print $2}')
            if [[ "$CUR_STEP" =~ ^[0-9]+$ ]]; then
                PCT=$(awk "BEGIN {printf \"%.2f\", ($CUR_STEP / $TARGET_STEPS) * 100}")
                printf " ⏳ %-24s : " "$STAGE_NAME"
                draw_bar "$PCT"
                if [ "$DT_PS" != "0" ]; then
                    CUR_NS=$(awk "BEGIN {printf \"%.2f\", $CUR_TIME / 1000}")
                    TOT_NS=$(awk "BEGIN {printf \"%.2f\", ($TARGET_STEPS * $DT_PS) / 1000}")
                    echo " (${CUR_NS}/${TOT_NS} ns | Step: ${CUR_STEP})"
                else
                    echo " (Step: ${CUR_STEP}/${TARGET_STEPS})"
                fi
            else
                echo " ⏳ ${STAGE_NAME} : กำลังเริ่มต้นเตรียมระบบ..."
            fi
        fi
    else
        echo " ⚪ ${STAGE_NAME} : รอคิวรัน..."
    fi
}

trap 'echo -e "\nออกจากโหมดติดตามผลแบบเรียลไทม์เรียบร้อยแล้วครับ (งานที่รันอยู่เบื้องหลังยังคงทำงานตามปกติ)"; exit 0' SIGINT SIGTERM

echo "⏳ กำลังโหลดข้อมูลสถานะการรัน Apo Protein MD..."

while true; do
    OUTPUT=$(
        echo "================================================================================"
        echo " 🔴 LIVE APO PROTEIN MD (200 ns) & ANALYSIS MONITOR — เวลา: $(date '+%Y-%m-%d %H:%M:%S')"
        echo "    (อัปเดตอัตโนมัติทุกๆ ${INTERVAL} วินาที | กดปุ่ม Ctrl + C เพื่อออกจากหน้าจอนี้)"
        echo "================================================================================"

        echo ""
        echo "[1] สถานะคิวงาน Slurm และการวิเคราะห์เวลารอคิว (CMU HPC Erawan):"
        if command -v squeue &> /dev/null; then
            timeout 4 squeue -u "$USER" -o "%.10i %.10P %.26j %.15u %.2t %.10M %.6D %R" 2>/dev/null || echo " (กำลังเชื่อมต่อฐานข้อมูล Slurm...)"
            PD_JOBS=$(timeout 4 squeue -u "$USER" -t PD -h -o "%i|%P|%j|%r|%S" 2>/dev/null)
            if [ -n "$PD_JOBS" ]; then
                echo " 🔍 ข้อมูลคิวที่กำลังรอ (Pending Queue Info):"
                while IFS='|' read -r JID PART JNAME REASON START_EST; do
                    [ -z "$JID" ] && continue
                    AHEAD=0
                    while read -r Q_JID; do
                        if [ "$Q_JID" == "$JID" ]; then
                            break
                        fi
                        AHEAD=$((AHEAD + 1))
                    done < <(timeout 4 squeue -p "$PART" -t PD --sort=-Q,i -h -o "%i" 2>/dev/null)

                    RUNNING_IN_PART=$(timeout 4 squeue -p "$PART" -t R -h 2>/dev/null | wc -l | awk '{print $1}')
                    echo "    • งาน ${JNAME} (ID: ${JID} | พาร์ติชัน: ${PART} | สาเหตุ: ${REASON})"
                    echo "      -> คิวที่รอก่อนหน้าคุณในพาร์ติชัน ${PART}: ${AHEAD} คิว (กำลังรันอยู่ ${RUNNING_IN_PART} งาน)"

                    if [ -n "$START_EST" ] && [ "$START_EST" != "N/A" ] && [ "$START_EST" != "Unknown" ]; then
                        START_EPOCH=$(date -d "$START_EST" +%s 2>/dev/null || echo 0)
                        NOW_EPOCH=$(date +%s)
                        if [ "$START_EPOCH" -gt "$NOW_EPOCH" ]; then
                            WAIT_SEC=$((START_EPOCH - NOW_EPOCH))
                            WAIT_H=$((WAIT_SEC / 3600))
                            WAIT_M=$(((WAIT_SEC % 3600) / 60))
                            echo "      -> เวลาคาดว่าจะได้เริ่มรัน: ${START_EST} (อีกประมาณ ${WAIT_H} ชม. ${WAIT_M} นาที)"
                        else
                            echo "      -> เวลาคาดว่าจะได้เริ่มรัน: กำลังจะเริ่มรันในไม่ช้า (${START_EST})"
                        fi
                    else
                        MIN_LEFT_SEC=999999999
                        MIN_LEFT_STR=""
                        while read -r TLEFT; do
                            [ -z "$TLEFT" ] || [ "$TLEFT" == "INVALID" ] || [ "$TLEFT" == "UNLIMITED" ] && continue
                            S=$(slurm_time_to_sec "$TLEFT")
                            if [ "$S" -gt 0 ] && [ "$S" -lt "$MIN_LEFT_SEC" ]; then
                                MIN_LEFT_SEC=$S
                                MIN_LEFT_STR=$TLEFT
                            fi
                        done < <(timeout 4 squeue -p "$PART" -t R -h -o "%L" 2>/dev/null)

                        if [ -n "$MIN_LEFT_STR" ]; then
                            WAIT_H=$((MIN_LEFT_SEC / 3600))
                            WAIT_M=$(((MIN_LEFT_SEC % 3600) / 60))
                            echo "      -> ประมาณการเวลารอ: งานที่รันอยู่ในพาร์ติชัน ${PART} จะว่างเร็วสุดในอีกไม่เกิน ${MIN_LEFT_STR} (อีกประมาณ ${WAIT_H} ชม. ${WAIT_M} นาที)"
                        else
                            echo "      -> ประมาณการเวลารอ: กำลังรอจัดสรรทรัพยากรจากระบบ Slurm"
                        fi
                    fi
                done <<< "$PD_JOBS"
            fi
        else
            echo " (ไม่ได้รันบนโหนดที่มีคำสั่ง squeue)"
        fi

        echo ""
        echo "[2] สถานะการเตรียมโครงสร้าง (2_solvate_and_em.sh — Apo Protein):"

        GMX_GRO=$(ls -t *_solv_GMX.gro 2>/dev/null | head -n 1)
        if [ -f "index.ndx" ] && [ -f "em.gro" ]; then
            echo " ✅ 2_solvate_and_em.sh      : เสร็จสมบูรณ์ (สร้าง ${GMX_GRO:-GMX.gro}, em.gro และ index.ndx แล้ว)"
        elif [ -n "$GMX_GRO" ]; then
            echo " ⏳ 2_solvate_and_em.sh      : แปลงไฟล์แล้ว กำลังรัน EM หรือสร้าง index.ndx"
        elif [ -f "leap.log" ]; then
            echo " ⏳ 2_solvate_and_em.sh      : กำลังรัน tleap เติมน้ำและไอออน..."
        else
            echo " ⚪ 2_solvate_and_em.sh      : ยังไม่เริ่มรัน"
        fi

        echo ""
        echo "[3] ความคืบหน้าการรัน GROMACS (run_md_erawan.slurm: EM -> NVT -> NPT -> 200 ns):"
        check_gmx_live "Energy Minimization" "em.log" 50000 0
        check_gmx_live "NVT Equilibration" "nvt.log" 50000 0.002
        check_gmx_live "NPT Equilibration" "npt.log" 50000 0.002

        PROD_LOG=$(ls -t *_200.log 2>/dev/null | head -n 1)
        if [ -n "$PROD_LOG" ]; then
            check_gmx_live "Production MD (200 ns)" "$PROD_LOG" 100000000 0.002
        else
            echo " ⚪ Production MD (200 ns)   : รอคิวรัน..."
        fi

        ERR_FILE=$(ls -t slurm-*.err 2>/dev/null | head -n 1)
        if [ -n "$PROD_LOG" ] || [ -n "$ERR_FILE" ]; then
            NS_DAY=""
            if [ -n "$PROD_LOG" ] && [ -f "$PROD_LOG" ]; then
                NS_DAY=$(awk '/^Performance:/ {print $2}' "$PROD_LOG" 2>/dev/null | tail -n 1)
            fi

            RAW_ETA=""
            if [ -n "$ERR_FILE" ] && [ -f "$ERR_FILE" ]; then
                RAW_ETA=$(tr '\r' '\n' < "$ERR_FILE" 2>/dev/null | grep -E "step|will finish|remaining" | tail -n 1 | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
            fi

            REM_SEC=0
            STEP_ERR=0
            FORMATTED_ETA=""
            if [ -n "$RAW_ETA" ]; then
                STEP_ERR=$(echo "$RAW_ETA" | sed -nE 's/.*step[[:space:]]+([0-9]+).*/\1/p')
                if [[ "$RAW_ETA" == *"will finish"* ]]; then
                    RAW_DATE=$(echo "$RAW_ETA" | sed -nE 's/.*will finish[[:space:]]+([A-Za-z]{3}[[:space:]]+[A-Za-z]{3}[[:space:]]+[0-9]+[[:space:]]+[0-9:]+[[:space:]]+[0-9]{4}).*/\1/p')
                    if [ -n "$RAW_DATE" ]; then
                        FIN_EPOCH=$(LC_ALL=C date -d "$RAW_DATE" +%s 2>/dev/null || LC_ALL=C date -j -f "%a %b %e %H:%M:%S %Y" "$RAW_DATE" +%s 2>/dev/null || echo 0)
                        NOW_EPOCH=$(date +%s)
                        if [ "${FIN_EPOCH:-0}" -gt "$NOW_EPOCH" ]; then
                            REM_SEC=$((FIN_EPOCH - NOW_EPOCH))
                        fi
                    fi
                    FORMATTED_ETA=$(echo "$RAW_ETA" | awk '
                    BEGIN {
                        days["Sun"]="Sunday"; days["Mon"]="Monday"; days["Tue"]="Tuesday";
                        days["Wed"]="Wednesday"; days["Thu"]="Thursday"; days["Fri"]="Friday"; days["Sat"]="Saturday";
                        mons["Jan"]="January"; mons["Feb"]="February"; mons["Mar"]="March";
                        mons["Apr"]="April"; mons["May"]="May"; mons["Jun"]="June";
                        mons["Jul"]="July"; mons["Aug"]="August"; mons["Sep"]="September";
                        mons["Oct"]="October"; mons["Nov"]="November"; mons["Dec"]="December";
                    }
                    {
                        for (i=1; i<=NF; i++) {
                            if ($i == "finish" && (i+2) <= NF) {
                                if ($(i+1) in days) $(i+1) = days[$(i+1)];
                                if ($(i+2) in mons) $(i+2) = mons[$(i+2)];
                            }
                        }
                        print $0
                    }')
                    REM_H=$(( ${REM_SEC:-0} / 3600 ))
                    REM_M=$(( (${REM_SEC:-0} % 3600) / 60 ))
                    FORMATTED_ETA="${FORMATTED_ETA} (อีกประมาณ ${REM_H} ชม. ${REM_M} นาที)"
                elif [[ "$RAW_ETA" == *"remaining wall clock time"* ]]; then
                    REM_SEC=$(echo "$RAW_ETA" | sed -nE 's/.*remaining wall clock time:[[:space:]]*([0-9]+)[[:space:]]*s.*/\1/p')
                    REM_H=$(( ${REM_SEC:-0} / 3600 ))
                    REM_M=$(( (${REM_SEC:-0} % 3600) / 60 ))
                    FORMATTED_ETA="${RAW_ETA} (อีกประมาณ ${REM_H} ชม. ${REM_M} นาที)"
                else
                    FORMATTED_ETA="$RAW_ETA"
                fi
            fi

            if [ -z "$NS_DAY" ] && [ "${REM_SEC:-0}" -gt 0 ] && [ "${STEP_ERR:-0}" -gt 0 ] && [ "${STEP_ERR:-0}" -lt 100000000 ]; then
                NS_DAY=$(awk "BEGIN {
                    rem_ns = ((100000000 - $STEP_ERR) * 0.002) / 1000.0;
                    rem_days = $REM_SEC / 86400.0;
                    if (rem_days > 0) printf \"%.2f\", rem_ns / rem_days;
                }")
            fi

            if [ -z "$NS_DAY" ] && [ -n "$PROD_LOG" ] && [ -f "$PROD_LOG" ]; then
                FIRST_STEP=$(grep -A 1 "Step           Time" "$PROD_LOG" 2>/dev/null | head -n 2 | tail -n 1 | awk '{print $1}')
                LAST_STEP=$(grep -A 1 "Step           Time" "$PROD_LOG" 2>/dev/null | tail -n 1 | awk '{print $1}')
                START_STR=$(grep "Started mdrun on rank" "$PROD_LOG" 2>/dev/null | tail -n 1 | sed -E 's/^Started mdrun on rank [0-9]+ //')
                START_EPOCH=0
                [ -n "$START_STR" ] && START_EPOCH=$(LC_ALL=C date -d "$START_STR" +%s 2>/dev/null || echo 0)
                NOW_EPOCH=$(date +%s)
                if [[ "$LAST_STEP" =~ ^[0-9]+$ ]] && [ "${START_EPOCH:-0}" -gt 0 ] && [ "$NOW_EPOCH" -gt "$START_EPOCH" ]; then
                    DONE_S=$((LAST_STEP - ${FIRST_STEP:-0}))
                    [ "$DONE_S" -le 0 ] && DONE_S=$LAST_STEP
                    ELAPSED_S=$((NOW_EPOCH - START_EPOCH))
                    NS_DAY=$(awk "BEGIN {
                        done_ns = ($DONE_S * 0.002) / 1000.0;
                        el_days = $ELAPSED_S / 86400.0;
                        if (el_days > 0) printf \"%.2f\", done_ns / el_days;
                    }")
                fi
            fi

            if [ -n "$NS_DAY" ]; then
                HW_INFO=$(get_md_hw_usage "$PROD_LOG" "$ERR_FILE")
                echo " 🚀 ความเร็วการรัน (Speed)   : ${NS_DAY} ns/day ${HW_INFO}"
            fi
            [ -n "$FORMATTED_ETA" ] && echo " ⏱️  Real-time ETA (GROMACS) : ${FORMATTED_ETA}"
        fi

        echo ""
        echo "[4] ความคืบหน้าการวิเคราะห์ผล (3_analyze_200ns.sh) และทำวิดีโอ (5_prep_movie.sh):"
        if [ -f "analyze_200ns.log" ]; then
            if grep -q "STATUS=COMPLETED" "analyze_200ns.log" 2>/dev/null; then
                printf " ✅ %-24s : " "3_analyze_200ns.sh"
                draw_bar 100
                echo " (ครบ 7/7 ขั้นตอน)"
            else
                CUR_S=$(grep "^CURRENT_STEP=" "analyze_200ns.log" | tail -n 1 | cut -d'=' -f2)
                CUR_N=$(grep "^CURRENT_NAME=" "analyze_200ns.log" | tail -n 1 | cut -d'=' -f2)
                START_TS=$(grep "^START_TS=" "analyze_200ns.log" | head -n 1 | cut -d'=' -f2)
                if [ -f ".gmx_analyze_step.tmp" ]; then
                    LAST_T=$(tr '\r' '\n' < ".gmx_analyze_step.tmp" | grep -oE "(time|Time|frame) +[0-9.]+" | tail -n 1 | awk '{print $2}')
                else
                    LAST_T=$(tr '\r' '\n' < "analyze_200ns.log" | grep -oE "(time|Time|frame) +[0-9.]+" | tail -n 1 | awk '{print $2}')
                fi
                STEP_PCT=0
                if [ -n "$LAST_T" ]; then
                    STEP_PCT=$(awk "BEGIN {p=($LAST_T / 200000)*100; if(p>100) p=100; printf \"%.1f\", p}")
                fi
                TOTAL_PCT=$(awk "BEGIN {printf \"%.2f\", ((${CUR_S:-1} - 1 + ($STEP_PCT / 100)) / 7) * 100}")
                printf " ⏳ %-24s : " "3_analyze_200ns [${CUR_S:-1}/7]"
                draw_bar "$TOTAL_PCT"
                echo " (ขั้นนี้ ${STEP_PCT}% | ${LAST_T:-0}/200000 ps)"
                echo "    -> กำลังทำ: ${CUR_N}"
                if [ -n "$START_TS" ]; then
                    NOW_TS=$(date +%s)
                    ELAPSED=$((NOW_TS - START_TS))
                    if [ "$ELAPSED" -gt 5 ] && [ "$(awk "BEGIN {print ($TOTAL_PCT > 1)}")" -eq 1 ]; then
                        REM_SEC=$(awk "BEGIN {print int(($ELAPSED / $TOTAL_PCT) * (100 - $TOTAL_PCT))}")
                        REM_MIN=$(awk "BEGIN {printf \"%.1f\", $REM_SEC / 60}")
                        echo "    ⏱️  เวลาที่คาดว่าจะเหลือ: ประมาณ ${REM_MIN} นาที (${REM_SEC} วินาที)"
                    fi
                fi
            fi
        else
            echo " ⚪ 3_analyze_200ns.sh       : ยังไม่เริ่มรัน"
        fi

        if [ -f "prep_movie.log" ]; then
            if grep -q "STATUS=COMPLETED" "prep_movie.log" 2>/dev/null; then
                printf " ✅ %-24s : " "5_prep_movie.sh"
                draw_bar 100
                echo " (ครบ 3/3 ขั้นตอน)"
            else
                CUR_S=$(grep "^CURRENT_STEP=" "prep_movie.log" | tail -n 1 | cut -d'=' -f2)
                CUR_N=$(grep "^CURRENT_NAME=" "prep_movie.log" | tail -n 1 | cut -d'=' -f2)
                START_TS=$(grep "^START_TS=" "prep_movie.log" | head -n 1 | cut -d'=' -f2)
                if [ -f ".gmx_movie_step.tmp" ]; then
                    LAST_T=$(tr '\r' '\n' < ".gmx_movie_step.tmp" | grep -oE "(time|Time|frame) +[0-9.]+" | tail -n 1 | awk '{print $2}')
                else
                    LAST_T=$(tr '\r' '\n' < "prep_movie.log" | grep -oE "(time|Time|frame) +[0-9.]+" | tail -n 1 | awk '{print $2}')
                fi
                STEP_PCT=0
                if [ -n "$LAST_T" ]; then
                    STEP_PCT=$(awk "BEGIN {p=($LAST_T / 200000)*100; if(p>100) p=100; printf \"%.1f\", p}")
                fi
                TOTAL_PCT=$(awk "BEGIN {printf \"%.2f\", ((${CUR_S:-1} - 1 + ($STEP_PCT / 100)) / 3) * 100}")
                printf " ⏳ %-24s : " "5_prep_movie [${CUR_S:-1}/3]"
                draw_bar "$TOTAL_PCT"
                echo " (ขั้นนี้ ${STEP_PCT}% | ${LAST_T:-0}/200000 ps)"
                echo "    -> กำลังทำ: ${CUR_N}"
                if [ -n "$START_TS" ]; then
                    NOW_TS=$(date +%s)
                    ELAPSED=$((NOW_TS - START_TS))
                    if [ "$ELAPSED" -gt 5 ] && [ "$(awk "BEGIN {print ($TOTAL_PCT > 1)}")" -eq 1 ]; then
                        REM_SEC=$(awk "BEGIN {print int(($ELAPSED / $TOTAL_PCT) * (100 - $TOTAL_PCT))}")
                        REM_MIN=$(awk "BEGIN {printf \"%.1f\", $REM_SEC / 60}")
                        echo "    ⏱️  เวลาที่คาดว่าจะเหลือ: ประมาณ ${REM_MIN} นาที (${REM_SEC} วินาที)"
                    fi
                fi
            fi
        else
            echo " ⚪ 5_prep_movie.sh          : ยังไม่เริ่มรัน"
        fi

        echo "================================================================================"
    )

    clear
    echo "$OUTPUT"
    sleep "$INTERVAL"
done
