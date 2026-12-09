#!/bin/bash
set -e

# ==============================================================================
# สคริปต์อัตโนมัติที่ 1: เตรียมพารามิเตอร์ของ Ligand (AmberTools)
# วิธีรัน (รันจาก Login Node ได้เลย ไม่ต้องเปิด srun หรือโหลดโมดูล/Conda เอง):
#   bash 1_prep_ligand.sh
# ==============================================================================

# --- ตั้งค่าชื่อไฟล์และพารามิเตอร์ตรงนี้ ---
INPUT_PDB="6EZ.pdb"        # ไฟล์ .pdb ตั้งต้นของลิแกนด์สำหรับคำนวณประจุ
LIG_NAME="C1"              # ชื่อไฟล์ผลลัพธ์ของลิแกนด์ที่ต้องการ (.prep, .frcmod, .mol2)
NEW_PDB="NEWPDB.PDB"       # ไฟล์ .pdb ของลิแกนด์ที่ใช้โหลดเข้า tleap (สร้างโดย antechamber)
NET_CHARGE=0               # ประจุรวมเริ่มต้นของลิแกนด์ (-nc) (ระบบจะสลับเป็น 1 อัตโนมัติหากมีจำนวนอิเล็กตรอนเป็นเลขคี่)
CONDA_ENV="md_prep"        # ชื่อ Conda environment ที่มี AmberTools
# ----------------------------------------

# 1. หากยังไม่ได้อยู่บนโหนดคำนวณ (รันจาก Login Node โดยตรง) ให้ขอโหนดคำนวณผ่าน srun อัตโนมัติ
if [ -z "${SLURM_JOB_ID:-}" ] && command -v srun &> /dev/null; then
    echo "🖥️  กำลังขอโหนดคำนวณอัตโนมัติผ่าน srun (-p cpu, 4 CPUs) เพื่อรัน $(basename "$0")..."
    if [ -t 0 ]; then
        exec srun -p cpu --cpus-per-task=4 --time=01:30:00 --pty bash "$0" "$@"
    else
        exec srun -p cpu --cpus-per-task=4 --time=01:30:00 bash "$0" "$@"
    fi
fi

# 2. โหลดโมดูล anaconda3 และเปิดใช้งาน Conda environment (md_prep) อัตโนมัติ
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

echo "========================================================"
echo " [1/4] รัน antechamber สร้างไฟล์ ${LIG_NAME}.prep จาก ${INPUT_PDB} (nc=${NET_CHARGE})"
echo "========================================================"
AC_LOG=".antechamber_${LIG_NAME}.log"
if ! antechamber -fi pdb -fo prepi -i "${INPUT_PDB}" -o "${LIG_NAME}.prep" -c bcc -at gaff2 -nc ${NET_CHARGE} 2>&1 | tee "${AC_LOG}"; then
    if grep -qi "number of electrons is odd" "${AC_LOG}" 2>/dev/null && [ "${NET_CHARGE}" -eq 0 ]; then
        NET_CHARGE=1
        echo "⚠️  ตรวจพบจำนวนอิเล็กตรอนเป็นเลขคี่ใน ${INPUT_PDB} กำลังปรับ NET_CHARGE=${NET_CHARGE} อัตโนมัติ..."
        if ! antechamber -fi pdb -fo prepi -i "${INPUT_PDB}" -o "${LIG_NAME}.prep" -c bcc -at gaff2 -nc ${NET_CHARGE}; then
            echo "⚠️  กำลังรันใหม่ด้วยโหมด Single-Point AM1-BCC (maxcyc=0)..."
            antechamber -fi pdb -fo prepi -i "${INPUT_PDB}" -o "${LIG_NAME}.prep" -c bcc -at gaff2 -nc ${NET_CHARGE} \
                -dr no -ek "qm_theory='AM1', grms_tol=0.05, scfconv=1.d-6, ndiis_attempts=700, maxcyc=0"
        fi
    else
        echo "⚠️  การเกลี่ยโครงสร้างเริ่มต้นด้วยค่ามาตรฐานไม่ลู่เข้า กำลังรันใหม่ด้วยโหมด Single-Point AM1-BCC (maxcyc=0)..."
        antechamber -fi pdb -fo prepi -i "${INPUT_PDB}" -o "${LIG_NAME}.prep" -c bcc -at gaff2 -nc ${NET_CHARGE} \
            -dr no -ek "qm_theory='AM1', grms_tol=0.05, scfconv=1.d-6, ndiis_attempts=700, maxcyc=0"
    fi
fi
rm -f "${AC_LOG}"

echo "========================================================"
echo " [2/4] รัน parmchk2 สร้างไฟล์ ${LIG_NAME}.frcmod"
echo "========================================================"
parmchk2 -i "${LIG_NAME}.prep" -o "${LIG_NAME}.frcmod" -f prepi -s gaff2

echo "========================================================"
echo " [3/4] รัน tleap สร้างไฟล์ ${LIG_NAME}.prmtop และ ${LIG_NAME}.inpcrd"
echo "========================================================"
cat << EOF > tleap_lig.in
source leaprc.gaff2
loadamberprep ${LIG_NAME}.prep
loadamberparams ${LIG_NAME}.frcmod
mol = loadpdb ${NEW_PDB}
saveamberparm mol ${LIG_NAME}.prmtop ${LIG_NAME}.inpcrd
quit
EOF

tleap -f tleap_lig.in

echo "========================================================"
echo " [4/4] รัน antechamber สร้างไฟล์ ${LIG_NAME}.mol2 (สำหรับ MMPBSA)"
echo "========================================================"
# ดึงประจุ AM1-BCC ที่คำนวณเสร็จแล้วในไฟล์ .prep มาแปลงเป็น .mol2 โดยตรง (ไม่ต้องรัน sqm ซ้ำ)
antechamber -fi prepi -fo mol2 -i "${LIG_NAME}.prep" -o "${LIG_NAME}.mol2" -at gaff2

echo "========================================================"
echo " 🎉 เสร็จสิ้นการเตรียม Ligand (${LIG_NAME}) และคืนโหนดคำนวณอัตโนมัติ!"
echo " ไฟล์ที่ได้: ${LIG_NAME}.prep, ${LIG_NAME}.frcmod, ${LIG_NAME}.prmtop, ${LIG_NAME}.inpcrd, ${LIG_NAME}.mol2, ${NEW_PDB}"
echo " ขั้นตอนต่อไป: นำไฟล์โปรตีนที่ Clean แล้วมารวมกับ ${NEW_PDB} เป็นไฟล์ Complex (ลบตัวอักษรหลัง TER)"
echo " จากนั้นรันคำสั่ง: bash 2_solvate_and_em.sh (ได้เลยจาก Login Node)"
echo "========================================================"
