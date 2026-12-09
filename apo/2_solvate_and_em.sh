#!/bin/bash
set -e
set -o pipefail

# ==============================================================================
# สคริปต์อัตโนมัติที่ 2 (Apo Protein): Solvation (tleap) -> แปลงเป็น GROMACS (ParmEd) -> รัน EM -> สร้าง index.ndx
# สำหรับโปรตีนเปล่า (Apo Protein)
# วิธีรัน (รันจาก Login Node ได้เลย ไม่ต้องเปิด srun หรือโหลดโมดูล/Conda เอง):
#   bash 2_solvate_and_em.sh
# ==============================================================================

# --- ตั้งค่าชื่อไฟล์ตรงนี้ ---
SYS="4i22"                     # ชื่อระบบ Apo Protein (ตรงกับไฟล์ 4i22.pdb)
NTOMP=${SLURM_CPUS_PER_TASK:-4}  # จำนวน CPU threads สำหรับรัน EM (ค่าเริ่มต้น 4 cores)
CONDA_ENV="md_prep"            # ชื่อ Conda environment ที่มี AmberTools & ParmEd
USE_HMR=0                      # ตั้งเป็น 0 สำหรับ dt=0.002 มาตรฐาน หรือ 1 หากต้องการทำ HMR (3.024 Da) สำหรับ dt=0.004
# ---------------------------

# 1. หากยังไม่ได้อยู่บนโหนดคำนวณ (รันจาก Login Node โดยตรง) ให้ขอโหนดคำนวณผ่าน srun อัตโนมัติ
if [ -z "${SLURM_JOB_ID:-}" ] && command -v srun &> /dev/null; then
    echo "🖥️  กำลังขอโหนดคำนวณอัตโนมัติผ่าน srun (-p cpu, 4 CPUs) เพื่อรัน $(basename "$0")..."
    if [ -t 0 ]; then
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 --pty bash "$0" "$@"
    else
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 bash "$0" "$@"
    fi
fi

# 2. โหลดโมดูล anaconda3 และเปิดใช้งาน Conda environment (md_prep) อัตโนมัติสำหรับ tleap และ ParmEd
echo "🔄 กำลังเตรียมสภาพแวดล้อม (Module: anaconda3 | Conda Env: ${CONDA_ENV})..."
if command -v module &> /dev/null; then
    module purge
    module load anaconda3
fi
if command -v conda &> /dev/null; then
    source "$(conda info --base)/etc/profile.d/conda.sh"
    conda activate "${CONDA_ENV}"
else
    source activate "${CONDA_ENV}" 2>/dev/null || true
fi

# 3. ตรวจสอบไฟล์โปรตีนตั้งต้น (${SYS}.pdb)
if [ ! -s "${SYS}.pdb" ]; then
    echo "❌ ไม่พบไฟล์โปรตีน ${SYS}.pdb ในโฟลเดอร์นี้"
    exit 1
fi

echo "========================================================"
echo " [1/4] รัน tleap เพื่อเติมน้ำ (TIP3PBOX) และปรับสมดุลไอออน NA/CL อัตโนมัติ (Apo Protein)"
echo "========================================================"
rm -f "${SYS}_solv.prmtop" "${SYS}_solv.inpcrd" "${SYS}_solv.pdb" leap.log

cat << EOF > tleap_solv.in
source leaprc.protein.ff14SB
source leaprc.water.tip3p
loadamberparams frcmod.ionsjc_tip3p
mol = loadpdb ${SYS}.pdb
solvatebox mol TIP3PBOX 10.0
charge mol
addions2 mol NA 0
addions2 mol CL 0
savepdb mol ${SYS}_solv.pdb
saveamberparm mol ${SYS}_solv.prmtop ${SYS}_solv.inpcrd
quit
EOF

tleap -f tleap_solv.in

if [ ! -s "${SYS}_solv.prmtop" ] || [ ! -s "${SYS}_solv.inpcrd" ]; then
    echo "❌ tleap ไม่สามารถบันทึกไฟล์ ${SYS}_solv.prmtop ได้ กรุณาตรวจสอบข้อความ Error ด้านบน"
    exit 1
fi

echo "========================================================"
echo " [2/4] แปลงไฟล์ Amber (.prmtop/.inpcrd) เป็น GROMACS (.top/.gro) ด้วย ParmEd"
echo "========================================================"
python3 -c "
import parmed as pmd
from parmed.tools import HMassRepartition
amber = pmd.load_file('${SYS}_solv.prmtop', xyz='${SYS}_solv.inpcrd')
if ${USE_HMR} == 1:
    print('⚡ กำลังทำ Hydrogen Mass Repartitioning (HMR = 3.024 Da) สำหรับ dt = 0.004 ps...')
    HMassRepartition(amber, 3.024).execute()
amber.save('${SYS}_solv_GMX.top', overwrite=True)
amber.save('${SYS}_solv_GMX.gro', overwrite=True)
"

# ปิด Conda environment และสลับมาโหลดโมดูล GROMACS สำหรับรัน EM และ make_ndx
conda deactivate 2>/dev/null || true
if command -v module &> /dev/null; then
    module purge
    module load gromacs_gpu || true
fi

GMX_CMD="gmx"
if ! command -v gmx &> /dev/null && command -v gmx_mpi &> /dev/null; then
    GMX_CMD="gmx_mpi"
fi

echo "========================================================"
echo " [3/4] รัน Energy Minimization (EM) ด้วย ${NTOMP} CPU threads"
echo "========================================================"
${GMX_CMD} grompp -f em_real.mdp -c ${SYS}_solv_GMX.gro -p ${SYS}_solv_GMX.top -o em.tpr -maxwarn 2
${GMX_CMD} mdrun -ntomp ${NTOMP} -v -deffnm em

echo "========================================================"
echo " [4/4] สร้างไฟล์ index.ndx อัตโนมัติจาก em.gro (Apo Protein)"
echo "========================================================"
printf "q\n" | ${GMX_CMD} make_ndx -f em.gro -o index.ndx

echo "========================================================"
echo " 🎉 เสร็จสิ้นขั้นตอนเตรียมระบบ Apo Protein, Energy Minimization และคืนโหนดคำนวณอัตโนมัติ!"
echo " ไฟล์ nvt.mdp, npt.mdp, md.mdp ตั้งค่า tc-grps = Protein Non-Protein ไว้เรียบร้อยแล้ว"
echo " ขั้นตอนต่อไป: ส่งงานรัน 200 ns เข้าคิว Erawan ได้เลยด้วยคำสั่ง: sbatch run_md_erawan.slurm"
echo "========================================================"
