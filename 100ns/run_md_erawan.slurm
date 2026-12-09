#!/bin/bash
#SBATCH --job-name=MD100_7TLL_C1     # ชื่องานที่แสดงในคิว Slurm
#SBATCH -p gpu-h100                  # ใช้พาร์ติชัน gpu-h100 (แรงสุดบน Erawan: NVIDIA H100 80GB)
#SBATCH --nodes=1                    # จำนวนโหนดที่ใช้
#SBATCH --ntasks=1                   # 1 Process หลักควบคู่กับ OpenMP threads
#SBATCH --cpus-per-task=16           # จุดสมดุลสูงสุด (Sweet Spot 16 cores) สำหรับ 1 GPU โดยไม่ข้าม Socket
#SBATCH --gres=gpu:1                 # ขอใช้งานการ์ดจอ H100 1 การ์ด
#SBATCH --time=72:00:00              # เวลาที่ขอรันสำหรับ 100 ns (สูงสุดของ gpu-h100 คือ 120:00:00)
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

# เปิดโหมด GPU-Resident เต็มรูปแบบ (ย้ายทั้ง Non-bonded, PME, Bonded และ Update/LINCS ไปรันบนการ์ดจอ H100)
export GMX_FORCE_UPDATE_DEFAULT_GPU=1
export GMX_GPU_DD_COMMS=true
export GMX_GPU_PME_PP_COMMS=true
export GMX_ENABLE_DIRECT_GPU_COMM=1

# กำหนดตัวแปรชื่อระบบ (แก้ไขชื่อตามโปรตีนและลิแกนด์ที่ใช้จริง)
SYS="7TLL_C1"
TOP="${SYS}_solv_GMX.top"
GRO="${SYS}_solv_GMX.gro"

# ตรวจสอบว่าได้รัน Energy Minimization (em.gro) ไปหรือยัง หากยังให้รันอัตโนมัติ
if [ ! -f em.gro ] || ! grep -q "Finished mdrun" em.log 2>/dev/null; then
    echo "=== 1. Energy Minimization (EM) ==="
    gmx grompp -f em_real.mdp -c ${GRO} -p ${TOP} -o em.tpr -maxwarn 2
    gmx mdrun -ntomp $SLURM_CPUS_PER_TASK -nb gpu -pin auto -v -deffnm em
fi

if [ ! -f nvt.gro ] || ! grep -q "Finished mdrun" nvt.log 2>/dev/null; then
    echo "=== 2. NVT Equilibration ==="
    gmx grompp -f nvt.mdp -c em.gro -r em.gro -p ${TOP} -n index.ndx -o nvt.tpr -maxwarn 2
    gmx mdrun -ntomp $SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm nvt
fi

if [ ! -f npt.gro ] || ! grep -q "Finished mdrun" npt.log 2>/dev/null; then
    echo "=== 3. NPT Equilibration ==="
    gmx grompp -f npt.mdp -c nvt.gro -r nvt.gro -t nvt.cpt -p ${TOP} -n index.ndx -o npt.tpr -maxwarn 2
    gmx mdrun -ntomp $SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm npt
fi

echo "=== 4. Production MD (100 ns - Full GPU Offload) ==="
if [ ! -f "${SYS}_100.tpr" ] || [ ! -f "${SYS}_100.cpt" ]; then
    gmx grompp -f md.mdp -c npt.gro -t npt.cpt -p ${TOP} -n index.ndx -o ${SYS}_100.tpr -maxwarn 2
fi

if [ -f "${SYS}_100.cpt" ]; then
    gmx mdrun -ntomp $SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -update gpu -pin auto -v -deffnm ${SYS}_100 -cpi ${SYS}_100.cpt -append || \
    gmx mdrun -ntomp $SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm ${SYS}_100 -cpi ${SYS}_100.cpt -append
else
    gmx mdrun -ntomp $SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -update gpu -pin auto -v -deffnm ${SYS}_100 || \
    gmx mdrun -ntomp $SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm ${SYS}_100
fi

echo "=== 100 ns Simulation Completed ==="
