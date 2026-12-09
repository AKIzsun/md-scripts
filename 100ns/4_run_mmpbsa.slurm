#!/bin/bash
#SBATCH --job-name=MMPBSA100_7TLL    # Job name in the Slurm queue
#SBATCH -p cpu                       # Run on the CMU Erawan cpu partition
#SBATCH --nodes=1                    # Use 1 node
#SBATCH --ntasks=32                  # Request the cpu partition quota maximum (Max CPU/Job = 32 cores)
#SBATCH --cpus-per-task=1            # 1 thread per MPI process
#SBATCH --time=48:00:00              # Maximum requested run time (the cpu partition allows up to 168 hours)
#SBATCH --output=mmpbsa-%j.out       # Output log file
#SBATCH --error=mmpbsa-%j.err        # Warning/error log file

set -e

# ==============================================================================
# Automated script 4: binding free energy with gmx_MMPBSA (for the 100 ns run)
# How to submit: sbatch 4_run_mmpbsa.slurm
# ==============================================================================

# --- Set file names and groups to match your system ---
SYS="7TLL_C1"
PREFIX="${SYS}_100"                  # File name from the 100 ns Production MD
LIG_MOL2="C1.mol2"                   # Ligand .mol2 file from step 1
PRO_GROUP=1                          # Protein group number in index.ndx (normally 1)
LIG_GROUP=13                         # Ligand group number in index.ndx (e.g. 13 or 15)
CONDA_ENV="gmxMMPBSA"                # Conda environment where gmx_MMPBSA is installed
OUT_DAT="FINAL_RESULTS_MMPBSA_${SYS}_90_100.dat"
OUT_CSV="FINAL_RESULTS_MMPBSA_${SYS}_90_100.csv"
# ------------------------------------------------

echo "=== [1/4] Setting up the gmx_MMPBSA environment on CMU Erawan ==="
module purge
module load gromacs_gpu
module load anaconda3

# Activate the Conda environment *last* so that Conda PATH and MPI libraries take priority
source $(conda info --base)/etc/profile.d/conda.sh
conda activate ${CONDA_ENV}
export PATH="${CONDA_PREFIX}/bin:${PATH}"
export LD_LIBRARY_PATH="${CONDA_PREFIX}/lib:${LD_LIBRARY_PATH}"
unset OPAL_PREFIX OMPI_MCA_pml OMPI_MCA_btl
export OMPI_MCA_opal_cuda_support=0
export UCX_LOG_LEVEL=fatal
export OMP_NUM_THREADS=1

echo "=== [2/4] Checking and patching the NumPy bug (np.float -> np.float64) in gmx_MMPBSA ==="
SITE_PKG="${CONDA_PREFIX}/lib/python3.10/site-packages/GMXMMPBSA"
if [ -d "${SITE_PKG}" ]; then
    sed -i 's/np\.float\b/np.float64/g' "${SITE_PKG}"/*.py
    echo " ✅ Checked and patched files in ${SITE_PKG}"
else
    find "${CONDA_PREFIX}" -path "*/GMXMMPBSA/*.py" -exec sed -i 's/np\.float\b/np.float64/g' {} + 2>/dev/null || true
    echo " ✅ Checked and patched files in ${CONDA_PREFIX}"
fi

MPI_FLAG=$("${CONDA_PREFIX}/bin/python" -c "
import inspect
from GMXMMPBSA import app, commandlineparser
src = inspect.getsource(app) + inspect.getsource(commandlineparser)
print('MPI' if ('\"MPI\"' in src or \"'MPI'\" in src) else '')
" 2>/dev/null || echo "MPI")

echo "=== [3/4] Removing temporary files and # backup files from earlier runs (if any) ==="
rm -rf _GMXMMPBSA_* \#* gmx_MMPBSA.log

echo "=== [4/4] Starting gmx_MMPBSA at maximum parallelism (${SLURM_NTASKS} CPUs, MPI_FLAG='${MPI_FLAG}') ==="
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
    echo "⚠️ Error while summarizing files after the MPI run, running --rewrite-output to generate the result files..."
fi

if [ ! -s "${OUT_DAT}" ] || [ ! -s "${OUT_CSV}" ]; then
    echo "=== Collecting results into ${OUT_DAT} and ${OUT_CSV} (--rewrite-output) ==="
    "${CONDA_PREFIX}/bin/gmx_MMPBSA" -O --rewrite-output \
        -o "${OUT_DAT}" \
        -eo "${OUT_CSV}" \
        -nogui
fi

echo "=== MMPBSA calculation complete! ==="
ls -lh "${OUT_DAT}" "${OUT_CSV}"
echo "Results saved to: ${OUT_DAT} and ${OUT_CSV}"
