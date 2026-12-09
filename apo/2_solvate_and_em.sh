#!/bin/bash
set -e
set -o pipefail

# ==============================================================================
# Automated script 2 (Apo Protein): Solvation (tleap) -> convert to GROMACS (ParmEd) -> run EM -> create index.ndx
# For the apo protein (no ligand)
# How to run (directly from the Login Node; no need to open srun or load modules/Conda yourself):
#   bash 2_solvate_and_em.sh
# ==============================================================================

# --- Set file names here ---
SYS="4i22"                     # Apo protein system name (matches 4i22.pdb)
NTOMP=${SLURM_CPUS_PER_TASK:-4}  # Number of CPU threads for EM (default 4 cores)
CONDA_ENV="md_prep"            # Conda environment that provides AmberTools & ParmEd
USE_HMR=0                      # Set 0 for standard dt=0.002, or 1 to apply HMR (3.024 Da) for dt=0.004
# ---------------------------

# 1. If not yet on a compute node (run directly from the Login Node), request one through srun automatically
if [ -z "${SLURM_JOB_ID:-}" ] && command -v srun &> /dev/null; then
    echo "🖥️  Requesting a compute node through srun (-p cpu, 4 CPUs) to run $(basename "$0")..."
    if [ -t 0 ]; then
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 --pty bash "$0" "$@"
    else
        exec srun -p cpu --cpus-per-task=4 --time=01:00:00 bash "$0" "$@"
    fi
fi

# 2. Load the anaconda3 module and activate the Conda environment (md_prep) for tleap and ParmEd
echo "🔄 Setting up the environment (Module: anaconda3 | Conda Env: ${CONDA_ENV})..."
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

# 3. Check the input protein file (${SYS}.pdb)
if [ ! -s "${SYS}.pdb" ]; then
    echo "❌ Protein file ${SYS}.pdb not found in this folder"
    exit 1
fi

echo "========================================================"
echo " [1/4] Running tleap to add water (TIP3PBOX) and balance NA/CL ions automatically (Apo Protein)"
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
    echo "❌ tleap could not save ${SYS}_solv.prmtop. Please check the error messages above"
    exit 1
fi

echo "========================================================"
echo " [2/4] Converting Amber files (.prmtop/.inpcrd) to GROMACS (.top/.gro) with ParmEd"
echo "========================================================"
python3 -c "
import parmed as pmd
from parmed.tools import HMassRepartition
amber = pmd.load_file('${SYS}_solv.prmtop', xyz='${SYS}_solv.inpcrd')
if ${USE_HMR} == 1:
    print('⚡ Applying Hydrogen Mass Repartitioning (HMR = 3.024 Da) for dt = 0.004 ps...')
    HMassRepartition(amber, 3.024).execute()
amber.save('${SYS}_solv_GMX.top', overwrite=True)
amber.save('${SYS}_solv_GMX.gro', overwrite=True)
"

# Deactivate the Conda environment and load the GROMACS module for EM and make_ndx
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
echo " [3/4] Running Energy Minimization (EM) with ${NTOMP} CPU threads"
echo "========================================================"
${GMX_CMD} grompp -f em_real.mdp -c ${SYS}_solv_GMX.gro -p ${SYS}_solv_GMX.top -o em.tpr -maxwarn 2
${GMX_CMD} mdrun -ntomp ${NTOMP} -v -deffnm em

echo "========================================================"
echo " [4/4] Creating index.ndx automatically from em.gro (Apo Protein)"
echo "========================================================"
printf "q\n" | ${GMX_CMD} make_ndx -f em.gro -o index.ndx

echo "========================================================"
echo " 🎉 Apo protein system preparation and Energy Minimization finished, compute node released!"
echo " nvt.mdp, npt.mdp, md.mdp already have tc-grps = Protein Non-Protein set"
echo " Next step: submit the 200 ns run to the Erawan queue with: sbatch run_md_erawan.slurm"
echo "========================================================"
