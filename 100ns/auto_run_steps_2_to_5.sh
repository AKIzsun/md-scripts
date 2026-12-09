#!/bin/bash
set -e

# ==============================================================================
# สคริปต์อัตโนมัติรวดเดียวจบ (All-in-One Pipeline: ขั้นตอนที่ 2 -> 3 -> 4 -> 5) [ชุดรัน 100 ns]
#
# สิ่งที่สคริปต์นี้ทำให้เองทั้งหมดโดยไม่ต้องเฝ้าหน้าจอ:
#   - ขั้นตอนที่ 2: รัน tleap เติมน้ำ/ไอออน -> แปลงเป็น GROMACS ด้วย ParmEd -> สร้าง index.ndx อัตโนมัติ
#                  ค้นหาหมายเลขกลุ่ม Ligand (เช่น 13 หรือ 15) และแก้ชื่อกลุ่ม tc-grps ใน .mdp ทั้ง 3 ไฟล์ให้อัตโนมัติ
#   - ขั้นตอนที่ 3: ส่งงานเข้าคิว GPU (รัน EM -> NVT -> NPT -> Production MD 100 ns)
#   - ขั้นตอนที่ 4: ทันทีที่ MD 100 ns เสร็จสมบูรณ์ ระบบ Slurm จะรัน 3_analyze_100ns.sh และ 5_prep_movie.sh ต่อทันที
#   - ขั้นตอนที่ 5: รันคำนวณพลังงานยึดจับ gmx_MMPBSA (พร้อมซ่อมบั๊ก np.float และ --rewrite-output อัตโนมัติ) จนจบ
#
# วิธีใช้งาน:
#   1. แก้ไขตัวแปร SYS และ LIG_NAME ด้านล่าง (หรือส่งผ่านคำสั่ง เช่น: bash auto_run_steps_2_to_5.sh 7TLL_C1 C1)
#   2. รันคำสั่งบน Login Node:
#      bash auto_run_steps_2_to_5.sh
# ==============================================================================

# --- [ตั้งค่าพารามิเตอร์หลักเพียงจุดเดียวตรงนี้] ---
SYS="${1:-7TLL_C1}"                  # ชื่อระบบ (ตรงกับไฟล์ ${SYS}.pdb ที่รวมโปรตีน+ลิแกนด์และลบข้อความหลัง TER แล้ว)
LIG_NAME="${2:-C1}"                  # ชื่อลิแกนด์ที่ได้จากขั้นตอนที่ 1 (เช่น C1, ref -> ตรงกับไฟล์ .prep, .frcmod, .mol2)

# ตั้งค่าพาร์ติชันสำหรับรัน MD 100 ns (ขั้นตอนที่ 2 EM + ขั้นตอนที่ 3 MD)
MD_PARTITION="gpu-h100"              # เลือก "gpu-h100" (แนะนำ เร็วสุด) หรือ "gpu"
MD_CPUS=16                           # จำนวน CPU สำหรับ MD (gpu-h100 ขอได้สูงสุด 64, ส่วน gpu ขอได้สูงสุด 4)
MD_TIME="120:00:00"                  # เวลาสูงสุด (gpu-h100 สูงสุด 120:00:00, ส่วน gpu สูงสุด 168:00:00)

# ตั้งค่าพาร์ติชันสำหรับรันวิเคราะห์ผล + ทำวิดีโอ + gmx_MMPBSA (ขั้นตอนที่ 4 และ 5)
CPU_PARTITION="cpu"                  # พาร์ติชัน cpu ของ CMU Erawan
MMPBSA_CPUS=16                       # จำนวน CPU cores สำหรับรัน gmx_MMPBSA แบบขนาน (สูงสุด 32 บนพาร์ติชัน cpu)
CPU_TIME="48:00:00"                  # เวลาสูงสุดสำหรับขั้นตอนที่ 4 + 5

# ชื่อ Conda Environment
PREP_CONDA_ENV="md_prep"             # Conda env สำหรับ tleap และ ParmEd
MMPBSA_CONDA_ENV="gmxMMPBSA"         # Conda env สำหรับ gmx_MMPBSA

# ช่วงเฟรมสำหรับคำนวณ MM-PBSA (สำหรับ 100 ns = 50,000 เฟรม: เฟรม 45000-50000 คือช่วง 90-100 ns)
MMPBSA_START_FRAME=45000
MMPBSA_END_FRAME=50000
MMPBSA_INTERVAL=5
# ------------------------------------------------------------------------------

if [ "${MD_PARTITION}" == "gpu" ] && [ "${MD_CPUS}" -gt 4 ]; then
    echo "ℹ️  พาร์ติชัน gpu จำกัดไม่เกิน 4 CPU cores/งาน -> ปรับ MD_CPUS=4 อัตโนมัติ"
    MD_CPUS=4
fi

PREFIX="${SYS}_100"
LIG_MOL2="${LIG_NAME}.mol2"
OUT_DAT="FINAL_RESULTS_MMPBSA_${SYS}_90_100.dat"
OUT_CSV="FINAL_RESULTS_MMPBSA_${SYS}_90_100.csv"

echo "================================================================================"
echo " 🚀 เริ่มต้นระบบอัตโนมัติ (Steps 2 -> 3 -> 4 -> 5) [100 ns] สำหรับระบบ: ${SYS} (Ligand: ${LIG_NAME})"
echo "================================================================================"

for REQ_FILE in "${SYS}.pdb" "${LIG_NAME}.prep" "${LIG_NAME}.frcmod" "${LIG_MOL2}" "em_real.mdp" "nvt.mdp" "npt.mdp" "md.mdp" "mmpbsa.in"; do
    if [ ! -f "${REQ_FILE}" ]; then
        echo "❌ ไม่พบไฟล์จำเป็น: ${REQ_FILE} ในโฟลเดอร์ปัจจุบัน ($(pwd))"
        echo "   กรุณาตรวจสอบว่าได้รันขั้นตอนที่ 1 (1_prep_ligand.sh) และเตรียมไฟล์ ${SYS}.pdb เรียบร้อยแล้ว"
        exit 1
    fi
done
echo " ✅ ตรวจสอบไฟล์ตั้งต้นครบถ้วน (${SYS}.pdb, ${LIG_NAME}.prep, ${LIG_NAME}.frcmod, ${LIG_MOL2})"

if [ ! -f "${SYS}_solv_GMX.gro" ] || [ ! -f "${SYS}_solv_GMX.top" ]; then
    echo ""
    echo "--------------------------------------------------------------------------------"
    echo " 📦 [ขั้นตอนที่ 2.1 - 2.2] กำลังรัน tleap (เติมน้ำ/ไอออน) และแปลงไฟล์เป็น GROMACS (ParmEd)..."
    echo "--------------------------------------------------------------------------------"
    if command -v module &> /dev/null; then
        module purge
        module load anaconda3
    fi
    source $(conda info --base)/etc/profile.d/conda.sh
    conda activate "${PREP_CONDA_ENV}"

    cat << EOF > tleap_solv.in
source leaprc.protein.ff14SB
source leaprc.water.tip3p
source leaprc.gaff2
loadamberprep ./${LIG_NAME}.prep
loadamberparams ./${LIG_NAME}.frcmod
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

    python3 -c "
import parmed as pmd
amber = pmd.load_file('${SYS}_solv.prmtop', xyz='${SYS}_solv.inpcrd')
amber.save('${SYS}_solv_GMX.top', overwrite=True)
amber.save('${SYS}_solv_GMX.gro', overwrite=True)
"
    conda deactivate
    echo " ✅ สร้างไฟล์ ${SYS}_solv_GMX.top และ ${SYS}_solv_GMX.gro เสร็จสมบูรณ์!"
else
    echo " ✅ พบไฟล์ ${SYS}_solv_GMX.top และ ${SYS}_solv_GMX.gro แล้ว (ข้ามขั้นตอน tleap/ParmEd)"
fi

echo ""
echo "--------------------------------------------------------------------------------"
echo " 🔍 [ขั้นตอนที่ 2.4 & 3.1] สร้าง index.ndx อัตโนมัติ และตั้งค่ากลุ่มอะตอมในไฟล์ .mdp..."
echo "--------------------------------------------------------------------------------"
if command -v module &> /dev/null; then
    module purge
    module load gromacs_gpu || true
fi

GMX_CMD="gmx"
if ! command -v gmx &> /dev/null && command -v gmx_mpi &> /dev/null; then
    GMX_CMD="gmx_mpi"
fi

LIG_RESNAME=$(awk '
    /^\[ molecules \]/ { in_mol=1; next }
    /^\[/ { in_mol=0 }
    in_mol && $1 !~ /^;/ && NF >= 2 {
        if ($1 !~ /^(Protein|SOL|WAT|HOH|NA|CL|Na\+|Cl-|K|MG|CA|ZN)/) {
            print $1; exit
        }
    }
' "${SYS}_solv_GMX.top")

if [ -z "${LIG_RESNAME}" ]; then
    LIG_RESNAME=$(awk '/^@<TRIPOS>ATOM/{flag=1; next} /^@<TRIPOS>/{flag=0} flag && NF>=8 {print $8; exit}' "${LIG_MOL2}")
fi

echo "    • ชื่อ Residue ของลิแกนด์ที่ตรวจพบ : ${LIG_RESNAME}"

echo "q" | ${GMX_CMD} make_ndx -f "${SYS}_solv_GMX.gro" -o .tmp_default_index.ndx > .tmp_make_ndx.log 2>&1

LIG_GROUP=$(awk -v lig="${LIG_RESNAME}" '
    /^\[/ {
        gsub(/\[|\]/, "", $0)
        gsub(/^[ \t]+|[ \t]+$/, "", $0)
        if (tolower($0) == tolower(lig)) {
            print idx
            exit
        }
        idx++
    }
' .tmp_default_index.ndx)

if [ -z "${LIG_GROUP}" ]; then
    LIG_GROUP=13
    echo "    ⚠️ ไม่พบชื่อกลุ่ม ${LIG_RESNAME} โดยตรง ใช้กลุ่มมาตรฐานหมายเลข ${LIG_GROUP}"
else
    echo "    • หมายเลขกลุ่มของ Ligand ใน index.ndx : กลุ่มที่ ${LIG_GROUP}"
fi

printf "1 | %s\nq\n" "${LIG_GROUP}" | ${GMX_CMD} make_ndx -f "${SYS}_solv_GMX.gro" -o index.ndx > .tmp_make_ndx_merge.log 2>&1
rm -f .tmp_default_index.ndx .tmp_make_ndx.log .tmp_make_ndx_merge.log

COMBINED_GROUP=$(grep "^\[.*\]" index.ndx | tail -n 1 | sed 's/\[//g; s/\]//g; s/^[[:space:]]*//; s/[[:space:]]*$//')
echo "    • สร้างกลุ่มรวมใน index.ndx สำเร็จ   : ${COMBINED_GROUP}"

for MDP_FILE in nvt.mdp npt.mdp md.mdp; do
    sed -i.bak -E "s|^([[:space:]]*tc-grps[[:space:]]*=[[:space:]]*).*|\1${COMBINED_GROUP} Water_and_ions|" "${MDP_FILE}"
    rm -f "${MDP_FILE}.bak"
done
echo "    • อัปเดต tc-grps = ${COMBINED_GROUP} Water_and_ions ใน nvt.mdp, npt.mdp, md.mdp เรียบร้อยแล้ว"

if [ -f "3_analyze_100ns.sh" ]; then
    sed -i.bak -E "s|^SYS=.*|SYS=\"${SYS}\"|" 3_analyze_100ns.sh
    sed -i.bak -E "s|^LIG_GROUP=.*|LIG_GROUP=\"${LIG_GROUP}\"|" 3_analyze_100ns.sh
    rm -f 3_analyze_100ns.sh.bak
fi
if [ -f "5_prep_movie.sh" ]; then
    sed -i.bak -E "s|^SYS=.*|SYS=\"${SYS}\"|" 5_prep_movie.sh
    rm -f 5_prep_movie.sh.bak
fi
if [ -f "4_run_mmpbsa.slurm" ]; then
    sed -i.bak -E "s|^SYS=.*|SYS=\"${SYS}\"|" 4_run_mmpbsa.slurm
    sed -i.bak -E "s|^LIG_MOL2=.*|LIG_MOL2=\"${LIG_MOL2}\"|" 4_run_mmpbsa.slurm
    sed -i.bak -E "s|^LIG_GROUP=.*|LIG_GROUP=${LIG_GROUP}|" 4_run_mmpbsa.slurm
    rm -f 4_run_mmpbsa.slurm.bak
fi
if [ -f "mmpbsa.in" ]; then
    sed -i.bak -E "s|^([[:space:]]*sys_name[[:space:]]*=[[:space:]]*).*|\1\"${SYS}\"|" mmpbsa.in
    sed -i.bak -E "s|^([[:space:]]*startframe[[:space:]]*=[[:space:]]*).*|\1${MMPBSA_START_FRAME}|" mmpbsa.in
    sed -i.bak -E "s|^([[:space:]]*endframe[[:space:]]*=[[:space:]]*).*|\1${MMPBSA_END_FRAME}|" mmpbsa.in
    sed -i.bak -E "s|^([[:space:]]*interval[[:space:]]*=[[:space:]]*).*|\1${MMPBSA_INTERVAL}|" mmpbsa.in
    rm -f mmpbsa.in.bak
fi

cat << EOF > auto_step2_3_md.slurm
#!/bin/bash
#SBATCH --job-name=MD_${SYS}
#SBATCH -p ${MD_PARTITION}
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=${MD_CPUS}
#SBATCH --gres=gpu:1
#SBATCH --time=${MD_TIME}
#SBATCH --output=slurm-%j.out
#SBATCH --error=slurm-%j.err

set -e

module purge
module load gromacs_gpu

export GMX_FORCE_UPDATE_DEFAULT_GPU=1
export GMX_GPU_DD_COMMS=true
export GMX_GPU_PME_PP_COMMS=true
export GMX_ENABLE_DIRECT_GPU_COMM=1

SYS="${SYS}"
TOP="\${SYS}_solv_GMX.top"
GRO="\${SYS}_solv_GMX.gro"

if [ ! -f "em.gro" ] || ! grep -q "Finished mdrun" "em.log" 2>/dev/null; then
    echo "=== [Step 2.3] กำลังรัน Energy Minimization (EM) ==="
    gmx grompp -f em_real.mdp -c "\${GRO}" -p "\${TOP}" -o em.tpr -maxwarn 2
    gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pin auto -v -deffnm em
fi

printf "1 | ${LIG_GROUP}\nq\n" | gmx make_ndx -f em.gro -o index.ndx > /dev/null 2>&1 || true

if [ ! -f "nvt.gro" ] || ! grep -q "Finished mdrun" "nvt.log" 2>/dev/null; then
    echo "=== [Step 3.1] กำลังรัน NVT Equilibration ==="
    gmx grompp -f nvt.mdp -c em.gro -r em.gro -p "\${TOP}" -n index.ndx -o nvt.tpr -maxwarn 2
    gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm nvt
fi

if [ ! -f "npt.gro" ] || ! grep -q "Finished mdrun" "npt.log" 2>/dev/null; then
    echo "=== [Step 3.2] กำลังรัน NPT Equilibration ==="
    gmx grompp -f npt.mdp -c nvt.gro -r nvt.gro -t nvt.cpt -p "\${TOP}" -n index.ndx -o npt.tpr -maxwarn 2
    gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm npt
fi

if ! grep -q "Finished mdrun" "\${SYS}_100.log" 2>/dev/null; then
    echo "=== [Step 3.3] กำลังรัน Production MD (100 ns - Full GPU Offload) ==="
    if [ ! -f "\${SYS}_100.tpr" ] || [ ! -f "\${SYS}_100.cpt" ]; then
        gmx grompp -f md.mdp -c npt.gro -t npt.cpt -p "\${TOP}" -n index.ndx -o "\${SYS}_100.tpr" -maxwarn 2
    fi
    if [ -f "\${SYS}_100.cpt" ]; then
        gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -update gpu -pin auto -v -deffnm "\${SYS}_100" -cpi "\${SYS}_100.cpt" -append || \\
        gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm "\${SYS}_100" -cpi "\${SYS}_100.cpt" -append
    else
        gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -update gpu -pin auto -v -deffnm "\${SYS}_100" || \\
        gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm "\${SYS}_100"
    fi
fi

echo "=== เสร็จสมบูรณ์: ขั้นตอนที่ 2 (EM) และ ขั้นตอนที่ 3 (Production MD 100 ns)! ==="
EOF

cat << EOF > auto_step4_5_post.slurm
#!/bin/bash
#SBATCH --job-name=POST_${SYS}
#SBATCH -p ${CPU_PARTITION}
#SBATCH --nodes=1
#SBATCH --ntasks=${MMPBSA_CPUS}
#SBATCH --cpus-per-task=1
#SBATCH --time=${CPU_TIME}
#SBATCH --output=mmpbsa-%j.out
#SBATCH --error=mmpbsa-%j.err

set -e

SYS="${SYS}"
PREFIX="${PREFIX}"
LIG_MOL2="${LIG_MOL2}"
PRO_GROUP=1
LIG_GROUP=${LIG_GROUP}
CONDA_ENV="${MMPBSA_CONDA_ENV}"
OUT_DAT="${OUT_DAT}"
OUT_CSV="${OUT_CSV}"

echo "================================================================================"
echo " 📊 [ขั้นตอนที่ 4.1] เริ่มการจัดการ PBC และวิเคราะห์ผลโครงสร้าง 100 ns (3_analyze_100ns.sh)"
echo "================================================================================"
module purge
module load gromacs_gpu

if [ ! -f "analyze_100ns.log" ] || ! grep -q "STATUS=COMPLETED" "analyze_100ns.log" 2>/dev/null; then
    bash 3_analyze_100ns.sh
else
    echo " ✅ 3_analyze_100ns.sh เสร็จสมบูรณ์อยู่แล้ว (ข้ามขั้นตอนนี้)"
fi

echo "================================================================================"
echo " 🎬 [ขั้นตอนที่ 4.2] เริ่มเตรียมไฟล์สำหรับเรนเดอร์วิดีโอ 3 มิติ (5_prep_movie.sh)"
echo "================================================================================"
if [ ! -f "prep_movie.log" ] || ! grep -q "STATUS=COMPLETED" "prep_movie.log" 2>/dev/null; then
    bash 5_prep_movie.sh
else
    echo " ✅ 5_prep_movie.sh เสร็จสมบูรณ์อยู่แล้ว (ข้ามขั้นตอนนี้)"
fi

echo "================================================================================"
echo " 🧬 [ขั้นตอนที่ 5] เริ่มการคำนวณพลังงานยึดจับด้วย gmx_MMPBSA (${MMPBSA_CPUS} CPUs)"
echo "================================================================================"
module load anaconda3

source \$(conda info --base)/etc/profile.d/conda.sh
conda activate "\${CONDA_ENV}"
export PATH="\${CONDA_PREFIX}/bin:\${PATH}"
export LD_LIBRARY_PATH="\${CONDA_PREFIX}/lib:\${LD_LIBRARY_PATH}"
unset OPAL_PREFIX OMPI_MCA_pml OMPI_MCA_btl
export OMPI_MCA_opal_cuda_support=0
export UCX_LOG_LEVEL=fatal
export OMP_NUM_THREADS=1

SITE_PKG="\${CONDA_PREFIX}/lib/python3.10/site-packages/GMXMMPBSA"
if [ -d "\${SITE_PKG}" ]; then
    sed -i 's/np\.float\b/np.float64/g' "\${SITE_PKG}"/*.py 2>/dev/null || true
else
    find "\${CONDA_PREFIX}" -path "*/GMXMMPBSA/*.py" -exec sed -i 's/np\.float\b/np.float64/g' {} + 2>/dev/null || true
fi

MPI_FLAG=\$("\${CONDA_PREFIX}/bin/python" -c "
import inspect
from GMXMMPBSA import app, commandlineparser
src = inspect.getsource(app) + inspect.getsource(commandlineparser)
print('MPI' if ('\"MPI\"' in src or \"'MPI'\" in src) else '')
" 2>/dev/null || echo "MPI")

rm -rf _GMXMMPBSA_* \#* gmx_MMPBSA.log

if ! "\${CONDA_PREFIX}/bin/mpirun" -np \${SLURM_NTASKS} "\${CONDA_PREFIX}/bin/gmx_MMPBSA" \${MPI_FLAG} -O \\
    -i mmpbsa.in \\
    -cs "\${PREFIX}.tpr" \\
    -ci index.ndx \\
    -cg "\${PRO_GROUP}" "\${LIG_GROUP}" \\
    -ct "new_\${PREFIX}.xtc" \\
    -lm "\${LIG_MOL2}" \\
    -o "\${OUT_DAT}" \\
    -eo "\${OUT_CSV}" \\
    -nogui; then
    echo "⚠️ พบข้อผิดพลาดในขั้นตอนสรุปไฟล์หลังรัน MPI กำลังรัน --rewrite-output อัตโนมัติ..."
fi

if [ ! -s "\${OUT_DAT}" ] || [ ! -s "\${OUT_CSV}" ]; then
    "\${CONDA_PREFIX}/bin/gmx_MMPBSA" -O --rewrite-output \\
        -o "\${OUT_DAT}" \\
        -eo "\${OUT_CSV}" \\
        -nogui
fi

echo "================================================================================"
echo " 🎉 เสร็จสมบูรณ์ครบทุกขั้นตอน (Steps 2 -> 3 -> 4 -> 5)!"
ls -lh "\${OUT_DAT}" "\${OUT_CSV}"
echo "================================================================================"
EOF

echo ""
echo "--------------------------------------------------------------------------------"
echo " 🚀 กำลังส่งงานเข้าคิว Slurm แบบต่อเนื่องอัตโนมัติ (Slurm Dependency Chain)..."
echo "--------------------------------------------------------------------------------"

if [ -f "${PREFIX}.log" ] && grep -q "Finished mdrun" "${PREFIX}.log" 2>/dev/null; then
    echo " ✅ ตรวจพบว่า Production MD 100 ns (${PREFIX}.log) รันเสร็จสมบูรณ์แล้ว!"
    echo " -> ส่งเฉพาะงานขั้นตอนที่ 4 (วิเคราะห์ผล + ทำวิดีโอ) และขั้นตอนที่ 5 (gmx_MMPBSA) เข้าคิวพาร์ติชัน ${CPU_PARTITION} ทันที..."
    POST_JOB_ID=$(sbatch --parsable auto_step4_5_post.slurm)
    echo ""
    echo "================================================================================"
    echo " 🎯 ส่งงานเข้าคิวสำเร็จเรียบร้อย!"
    echo "   • ขั้นตอนที่ 4 & 5 (Analyze + Movie + MMPBSA) : Job ID ${POST_JOB_ID} (พาร์ติชัน ${CPU_PARTITION})"
    echo ""
    echo " 📊 วิธีเช็กสถานะและความคืบหน้าแบบเรียลไทม์:"
    echo "   bash watch_progress.sh"
    echo "================================================================================"
else
    MD_JOB_ID=$(sbatch --parsable auto_step2_3_md.slurm)
    POST_JOB_ID=$(sbatch --parsable --dependency=afterok:${MD_JOB_ID} auto_step4_5_post.slurm)
    echo ""
    echo "================================================================================"
    echo " 🎯 ส่งงานต่อเนื่องอัตโนมัติ (Steps 2 -> 3 -> 4 -> 5) เข้าคิว Slurm สำเร็จ!"
    echo "   1) งานที่ 1 [Step 2 EM + Step 3 MD 100 ns]       : Job ID ${MD_JOB_ID} (พาร์ติชัน ${MD_PARTITION})"
    echo "   2) งานที่ 2 [Step 4 Analyze/Movie + Step 5 MMPBSA]: Job ID ${POST_JOB_ID} (พาร์ติชัน ${CPU_PARTITION})"
    echo "      -> ผูกเงื่อนไข --dependency=afterok:${MD_JOB_ID} ไว้แล้ว"
    echo "      -> ทันทีที่งานที่ 1 (${MD_JOB_ID}) รันเสร็จสมบูรณ์ งานที่ 2 (${POST_JOB_ID}) จะเริ่มรันต่อเองอัตโนมัติทันทีแม้คุณจะปิดคอมพิวเตอร์ไปแล้ว!"
    echo ""
    echo " 📊 วิธีเช็กสถานะและความคืบหน้าแบบเรียลไทม์ทุกขั้นตอน:"
    echo "   bash watch_progress.sh"
    echo "================================================================================"
fi
