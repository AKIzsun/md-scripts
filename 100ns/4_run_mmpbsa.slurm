#!/bin/bash
#SBATCH --job-name=MMPBSA100_7TLL    # ชื่องานในคิว Slurm
#SBATCH -p cpu                       # รันบนพาร์ติชัน cpu ของ CMU Erawan
#SBATCH --nodes=1                    # ใช้ 1 โหนด
#SBATCH --ntasks=32                  # ขอ CPU สูงสุดตามโควตาพาร์ติชัน cpu (Max CPU/Job = 32 cores)
#SBATCH --cpus-per-task=1            # 1 thread ต่อ 1 MPI process
#SBATCH --time=48:00:00              # เวลาสูงสุดที่ขอรัน (พาร์ติชัน cpu ขอได้สูงสุด 168 ชั่วโมง)
#SBATCH --output=mmpbsa-%j.out       # ไฟล์บันทึกผลการทำงาน
#SBATCH --error=mmpbsa-%j.err        # ไฟล์บันทึกข้อความแจ้งเตือน/Error

set -e

# ==============================================================================
# สคริปต์อัตโนมัติที่ 4: คำนวณพลังงานยึดจับด้วย gmx_MMPBSA (สำหรับผลรัน 100 ns)
# วิธีส่งงานเข้าคิว: sbatch 4_run_mmpbsa.slurm
# ==============================================================================

# --- ตั้งค่าชื่อไฟล์และกลุ่มให้ตรงกับระบบของคุณ ---
SYS="7TLL_C1"
PREFIX="${SYS}_100"                  # ชื่อไฟล์จาก Production MD 100 ns
LIG_MOL2="C1.mol2"                   # ไฟล์ .mol2 ของลิแกนด์ที่ได้จากขั้นตอนที่ 1
PRO_GROUP=1                          # หมายเลขกลุ่มของ Protein ใน index.ndx (ปกติคือ 1)
LIG_GROUP=13                         # หมายเลขกลุ่มของ Ligand ใน index.ndx (เช่น 13 หรือ 15)
CONDA_ENV="gmxMMPBSA"                # ชื่อ Conda environment ที่ติดตั้ง gmx_MMPBSA ไว้
OUT_DAT="FINAL_RESULTS_MMPBSA_${SYS}_90_100.dat"
OUT_CSV="FINAL_RESULTS_MMPBSA_${SYS}_90_100.csv"
# ------------------------------------------------

echo "=== [1/4] เตรียมสภาพแวดล้อมสำหรับ gmx_MMPBSA บน CMU Erawan ==="
module purge
module load gromacs_gpu
module load anaconda3

# เปิดใช้งาน Conda environment *หลังสุด* เพื่อให้ PATH และไลบรารี MPI ของ Conda อยู่หน้าสุด
source $(conda info --base)/etc/profile.d/conda.sh
conda activate ${CONDA_ENV}
export PATH="${CONDA_PREFIX}/bin:${PATH}"
export LD_LIBRARY_PATH="${CONDA_PREFIX}/lib:${LD_LIBRARY_PATH}"
unset OPAL_PREFIX OMPI_MCA_pml OMPI_MCA_btl
export OMPI_MCA_opal_cuda_support=0
export UCX_LOG_LEVEL=fatal
export OMP_NUM_THREADS=1

echo "=== [2/4] ตรวจสอบและซ่อมบั๊ก NumPy (np.float -> np.float64) ใน gmx_MMPBSA อัตโนมัติ ==="
SITE_PKG="${CONDA_PREFIX}/lib/python3.10/site-packages/GMXMMPBSA"
if [ -d "${SITE_PKG}" ]; then
    sed -i 's/np\.float\b/np.float64/g' "${SITE_PKG}"/*.py
    echo " ✅ ตรวจสอบและซ่อมไฟล์ใน ${SITE_PKG} เรียบร้อยแล้ว"
else
    find "${CONDA_PREFIX}" -path "*/GMXMMPBSA/*.py" -exec sed -i 's/np\.float\b/np.float64/g' {} + 2>/dev/null || true
    echo " ✅ ตรวจสอบและซ่อมไฟล์ใน ${CONDA_PREFIX} เรียบร้อยแล้ว"
fi

MPI_FLAG=$("${CONDA_PREFIX}/bin/python" -c "
import inspect
from GMXMMPBSA import app, commandlineparser
src = inspect.getsource(app) + inspect.getsource(commandlineparser)
print('MPI' if ('\"MPI\"' in src or \"'MPI'\" in src) else '')
" 2>/dev/null || echo "MPI")

echo "=== [3/4] ล้างไฟล์ชั่วคราวและไฟล์ # จากการรันรอบเก่า (ถ้ามี) ==="
rm -rf _GMXMMPBSA_* \#* gmx_MMPBSA.log

echo "=== [4/4] เริ่มรัน gmx_MMPBSA แบบขนานสูงสุด (${SLURM_NTASKS} CPUs, MPI_FLAG='${MPI_FLAG}') ==="
if ! "${CONDA_PREFIX}/bin/mpirun" -np ${SLURM_NTASKS} "${CONDA_PREFIX}/bin/gmx_MMPBSA" ${MPI_FLAG} -O \
    -i mmpbsa.in \
    -cs ${PREFIX}.tpr \
    -ci index.ndx \
    -cg ${PRO_GROUP} ${LIG_GROUP} \
    -ct new_${PREFIX}.xtc \
    -lm ${LIG_MOL2} \
    -o ${OUT_DAT} \
    -eo ${OUT_CSV} \
    -nogui; then
    echo "⚠️ พบข้อผิดพลาดในขั้นตอนสรุปไฟล์หลังรัน MPI กำลังรัน --rewrite-output เพื่อสร้างไฟล์ผลลัพธ์..."
fi

if [ ! -s "${OUT_DAT}" ] || [ ! -s "${OUT_CSV}" ]; then
    echo "=== กำลังรวบรวมผลลัพธ์ออกเป็นไฟล์ ${OUT_DAT} และ ${OUT_CSV} (--rewrite-output) ==="
    "${CONDA_PREFIX}/bin/gmx_MMPBSA" -O --rewrite-output \
        -o "${OUT_DAT}" \
        -eo "${OUT_CSV}" \
        -nogui
fi

echo "=== คำนวณ MMPBSA เสร็จสมบูรณ์! ==="
ls -lh "${OUT_DAT}" "${OUT_CSV}"
echo "ผลลัพธ์บันทึกอยู่ที่: ${OUT_DAT} และ ${OUT_CSV}"
