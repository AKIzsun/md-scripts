#!/bin/bash
#SBATCH --job-name=MD4i22CEV5        # ชื่องานที่แสดงในคิว Slurm
#SBATCH -p gpu-h100                  # ใช้พาร์ติชัน gpu-h100 (แรงสุดบน Erawan: NVIDIA H100 80GB)
#SBATCH --nodes=1                    # จำนวนโหนดที่ใช้
#SBATCH --ntasks=1                   # 1 Process หลักควบคู่กับ OpenMP threads
#SBATCH --cpus-per-task=16           # จุดสมดุลสูงสุด (Sweet Spot 16 cores) สำหรับ 1 GPU โดยไม่ข้าม Socket
#SBATCH --gres=gpu:1                 # ขอใช้งานการ์ดจอ H100 1 การ์ด
#SBATCH --time=120:00:00             # เวลาสูงสุดของ gpu-h100 คือ 120 ชั่วโมง (5 วัน)
#SBATCH --output=slurm-%j.out        # ไฟล์บันทึกผลลัพธ์มาตรฐาน
#SBATCH --error=slurm-%j.err         # ไฟล์บันทึกข้อความแจ้งเตือน/ข้อผิดพลาด

set -e

# ------------------------------------------------------------------------------
# หมายเหตุ: หากพาร์ติชัน gpu-h100 คิวเต็ม และต้องการสลับไปใช้พาร์ติชัน gpu ปกติ (A100)
# ให้แก้ 3 บรรทัดข้างบนเป็นค่าสูงสุดของพาร์ติชัน gpu ดังนี้:
# #SBATCH -p gpu
# #SBATCH --cpus-per-task=4          # พาร์ติชัน gpu จำกัด Max CPU/Job = 4 cores เท่านั้น!
# #SBATCH --time=168:00:00           # เวลาสูงสุดของพาร์ติชัน gpu คือ 168 ชั่วโมง (7 วัน)
# ------------------------------------------------------------------------------

# โหลดโมดูล GROMACS สำหรับ GPU บนระบบ CMU Erawan
module purge
module load gromacs_gpu

# เปิดโหมด GPU-Resident และการสื่อสารข้อมูลบนหน่วยความจำ GPU H100 โดยตรง
export GMX_ENABLE_DIRECT_GPU_COMM=1
export GMX_GPU_DD_COMMS=true
export GMX_GPU_PME_PP_COMMS=true
export GMX_FORCE_UPDATE_DEFAULT_GPU=true

# ตรวจสอบว่าบิลด์ GROMACS รองรับแฟล็ก -ntmpi หรือไม่
NTMPI_FLAG=""
if gmx mdrun -h 2>&1 | grep -q -- "-ntmpi"; then
    NTMPI_FLAG="-ntmpi 1"
fi

# กำหนดตัวแปรชื่อระบบ (แก้ไขชื่อตามโปรตีนและลิแกนด์ที่ใช้จริง)
SYS="4i22_CEV5"
TOP="${SYS}_solv_GMX.top"
GRO="${SYS}_solv_GMX.gro"

# ตรวจสอบว่าได้รัน Energy Minimization (em.gro) ไปหรือยัง หากยังให้รันอัตโนมัติ
if [ ! -f em.gro ] || ! grep -q "Finished mdrun" em.log 2>/dev/null; then
    echo "=== 1. Energy Minimization (EM) ==="
    gmx grompp -f em_real.mdp -c ${GRO} -p ${TOP} -o em.tpr -maxwarn 2
    gmx mdrun ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -nb gpu -pin on -v -deffnm em
fi

if [ ! -f nvt.gro ] || ! grep -q "Finished mdrun" nvt.log 2>/dev/null; then
    echo "=== 2. NVT Equilibration ==="
    gmx grompp -f nvt.mdp -c em.gro -r em.gro -p ${TOP} -n index.ndx -o nvt.tpr -maxwarn 2
    gmx mdrun ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -nb gpu -pme gpu -bonded gpu -update gpu -nstlist 200 -pin on -v -deffnm nvt || \
    gmx mdrun ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -nb gpu -pme gpu -bonded gpu -pin on -v -deffnm nvt
fi

if [ ! -f npt.gro ] || ! grep -q "Finished mdrun" npt.log 2>/dev/null; then
    echo "=== 3. NPT Equilibration ==="
    gmx grompp -f npt.mdp -c nvt.gro -r nvt.gro -t nvt.cpt -p ${TOP} -n index.ndx -o npt.tpr -maxwarn 2
    gmx mdrun ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -nb gpu -pme gpu -bonded gpu -update gpu -nstlist 200 -pin on -v -deffnm npt || \
    gmx mdrun ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -nb gpu -pme gpu -bonded gpu -pin on -v -deffnm npt
fi

echo "=== 4. Production MD (200 ns - Full H100 GPU Offload, nstlist=200) ==="
if [ ! -f "${SYS}_200.tpr" ] || [ ! -f "${SYS}_200.cpt" ]; then
    gmx grompp -f md.mdp -c npt.gro -t npt.cpt -p ${TOP} -n index.ndx -o ${SYS}_200.tpr -maxwarn 2
fi

if [ -f "${SYS}_200.cpt" ]; then
    gmx mdrun -deffnm ${SYS}_200 -nb gpu -pme gpu -bonded gpu -update gpu -nstlist 200 ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -pin on -v -cpi ${SYS}_200.cpt -append || \
    gmx mdrun -deffnm ${SYS}_200 -nb gpu -pme gpu -bonded gpu -nstlist 200 ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -pin on -v -cpi ${SYS}_200.cpt -append
else
    gmx mdrun -deffnm ${SYS}_200 -nb gpu -pme gpu -bonded gpu -update gpu -nstlist 200 ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -pin on -v || \
    gmx mdrun -deffnm ${SYS}_200 -nb gpu -pme gpu -bonded gpu -nstlist 200 ${NTMPI_FLAG} -ntomp ${SLURM_CPUS_PER_TASK} -pin on -v
fi

echo "=== 200 ns Simulation Completed ==="
