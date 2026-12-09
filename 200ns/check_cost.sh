#!/bin/bash
# ==============================================================================
# สคริปต์ตรวจสอบประวัติการรันงาน วันเวลาเริ่ม-จบ การใช้ทรัพยากร และคำนวณค่าใช้จ่ายบน CMU Erawan
# วิธีใช้งาน:
#   bash check_cost.sh                        # แสดงเฉพาะงานที่ COMPLETED ตั้งแต่วันที่ 2026-10-25
#   bash check_cost.sh 2026-10-25 ALL         # แสดงทุกสถานะ (COMPLETED, RUNNING, CANCELLED, FAILED)
#   bash check_cost.sh 2026-11-01 COMPLETED   # กำหนดวันเริ่มต้นเอง
# ==============================================================================

START_DATE="${1:-2026-10-25}"
FILTER_MODE="${2:-COMPLETED}"

echo "==========================================================================================================================================="
echo " 📊 รายงานการใช้ทรัพยากร วันเวลารันงาน และค่าใช้จ่ายเครดิต CMU Erawan (ตั้งแต่วันที่ ${START_DATE} | โหมด: ${FILTER_MODE})"
echo "    เรทคำนวณ: GPU = 5.00 บาท/ชม. | CPU = 0.25 บาท/คอร์/ชม."
echo "==========================================================================================================================================="

sacct -X -S "${START_DATE}" -n -P --format="JobID,JobName,Partition,AllocCPUS,AllocTRES,Start,End,Elapsed,State" | awk -F'|' -v mode="${FILTER_MODE}" '
BEGIN {
    printf "%-8s %-16s %-9s %-19s %-19s %4s %4s %-10s %-11s %10s\n", "JobID", "JobName", "Partition", "Start Time", "End Time", "CPUs", "GPUs", "Elapsed", "State", "Cost (THB)"
    printf "-------------------------------------------------------------------------------------------------------------------------------------------\n"
    total_completed = 0; total_running = 0; total_other = 0; count = 0
}
{
    jobid = substr($1, 1, 8)
    jobname = substr($2, 1, 16)
    part = substr($3, 1, 9)

    state = $9
    sub(/ by .*$/, "", state)
    sub(/\+$/, "", state)
    state = substr(state, 1, 11)

    if (mode == "COMPLETED" && state != "COMPLETED") next

    start_dt = $6
    end_dt = $7
    gsub(/T/, " ", start_dt)
    gsub(/T/, " ", end_dt)
    if (start_dt == "" || start_dt == "Unknown" || start_dt == "None") start_dt = "-"
    if (state == "RUNNING" || end_dt == "Unknown") end_dt = "RUNNING..."
    else if (end_dt == "" || end_dt == "None") end_dt = "-"

    split($8, d, "-")
    if (length(d) > 1) { days = d[1]; t = d[2] } else { days = 0; t = d[1] }
    split(t, hms, ":")
    hrs = (days * 24) + hms[1] + (hms[2] / 60.0) + (hms[3] / 3600.0)

    gpus = 0
    if (match($5, /gres\/gpu=[0-9]+/)) {
        g_str = substr($5, RSTART, RLENGTH)
        split(g_str, g_arr, "=")
        gpus = g_arr[2] + 0
    } else if ($3 ~ /gpu/ && $4 > 0) {
        gpus = 1
    }

    cpus = $4 + 0
    cost = hrs * ((cpus * 0.25) + (gpus * 5.0))

    if (state == "COMPLETED") total_completed += cost
    else if (state == "RUNNING") total_running += cost
    else total_other += cost
    count++

    printf "%-8s %-16s %-9s %-19s %-19s %4d %4d %-10s %-11s %9.2f บาท\n", jobid, jobname, part, start_dt, end_dt, cpus, gpus, $8, state, cost
}
END {
    printf "-------------------------------------------------------------------------------------------------------------------------------------------\n"
    if (mode == "COMPLETED") {
        printf " 💰 รวมค่าใช้จ่ายงานที่ COMPLETED ทั้งหมด (%d งาน): %.2f บาท\n", count, total_completed
    } else {
        printf " ✅ รวมงานที่ COMPLETED         : %9.2f บาท\n", total_completed
        printf " ⏳ รวมงานที่กำลัง RUNNING       : %9.2f บาท (สะสมถึงปัจจุบัน)\n", total_running
        printf " ⚠️  รวมงานที่ถูกยกเลิก/ล้มเหลว     : %9.2f บาท\n", total_other
        printf " 💰 รวมค่าใช้จ่ายสุทธิทั้งหมด (%4d งาน): %9.2f บาท\n", count, (total_completed + total_running + total_other)
    }
    printf "===========================================================================================================================================\n"
}'
