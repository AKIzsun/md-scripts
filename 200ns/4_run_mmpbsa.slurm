#!/bin/bash
#SBATCH --job-name=MM4i22CEV5        # Job name in the Slurm queue
#SBATCH -p cpu                       # Run on the CMU Erawan cpu partition
#SBATCH --nodes=1                    # Use 1 node
#SBATCH --ntasks=16                  # Request 16 CPU cores
#SBATCH --cpus-per-task=1            # 1 thread per MPI process
#SBATCH --time=48:00:00              # Maximum requested run time
#SBATCH --output=mmpbsa-%j.out       # Output log file
#SBATCH --error=mmpbsa-%j.err        # Warning/error log file

# Stop immediately if any command fails (prevents a false "complete" message)
set -e

# ==============================================================================
# Automated script 4: binding free energy with gmx_MMPBSA
# How to submit: sbatch 4_run_mmpbsa.slurm
# ==============================================================================

# --- Set file names and groups to match your system ---
# Note: when running in the refafitinib folder, change to SYS="4i22_ref" and update the LIG_MOL2 file name to match
SYS="4i22_CEV5"
PREFIX="${SYS}_200"                  # File name from the 200 ns Production MD
LIG_MOL2="CEV5.mol2"                  # Ligand .mol2 file from step 1
PRO_GROUP=1                          # Protein group number in index.ndx (normally 1)
LIG_GROUP=13                         # Ligand group number in index.ndx (e.g. 13 or 15)
CONDA_ENV="gmxMMPBSA"                # Conda environment where gmx_MMPBSA is installed
OUT_DAT="FINAL_RESULTS_MMPBSA_${SYS}_190_200.dat"
OUT_CSV="FINAL_RESULTS_MMPBSA_${SYS}_190_200.csv"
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

# Stop UCX/OpenMPI from looking for a GPU on the cpu partition (avoids UCX ERROR cuDeviceGetCount messages)
export OMPI_MCA_opal_cuda_support=0
export UCX_LOG_LEVEL=fatal

# Prevent GROMACS from spawning OpenMP threads on top of MPI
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

# Check whether the installed gmx_MMPBSA version (e.g. v1.5.0.3 < v1.5.7) needs the MPI flag
MPI_FLAG=$("${CONDA_PREFIX}/bin/python" -c "
import inspect
from GMXMMPBSA import app, commandlineparser
src = inspect.getsource(app) + inspect.getsource(commandlineparser)
print('MPI' if ('\"MPI\"' in src or \"'MPI'\" in src) else '')
" 2>/dev/null || echo "MPI")

echo "=== [3/4] Removing temporary files and # backup files from earlier runs (if any) ==="
rm -rf _GMXMMPBSA_* \#* gmx_MMPBSA.log

echo "=== [4/4] Starting parallel gmx_MMPBSA (${SLURM_NTASKS} CPUs, MPI_FLAG='${MPI_FLAG}') ==="
# Call mpirun and gmx_MMPBSA directly from the Conda environment
# If merging files fails after all frames are computed, rerun with --rewrite-output automatically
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

# If the .dat or .csv result files are still missing data, run --rewrite-output in serial automatically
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
