#!/bin/bash
set -e

# ==============================================================================
# All-in-One Pipeline: steps 2 -> 3 -> 4 -> 5 [100 ns set]
#
# What this script does for you without supervision:
#   - Step 2: run tleap to add water/ions -> convert to GROMACS with ParmEd -> create index.ndx automatically
#                  find the ligand group number (e.g. 13 or 15) and fix tc-grps in all 3 .mdp files
#   - Step 3: submit to the GPU queue (EM -> NVT -> NPT -> 100 ns Production MD)
#   - Step 4: as soon as the 100 ns MD completes, Slurm runs 3_analyze_100ns.sh and 5_prep_movie.sh
#   - Step 5: run the gmx_MMPBSA binding energy calculation (with np.float fix and --rewrite-output) to the end
#
# Usage:
#   1. Edit the SYS and LIG_NAME variables below (or pass them in, e.g.: bash auto_run_steps_2_to_5.sh 7TLL_C1 C1)
#   2. Run on the Login Node:
#      bash auto_run_steps_2_to_5.sh
# ==============================================================================

# --- [Main parameters, set only here] ---
SYS="${1:-7TLL_C1}"                  # System name (matches ${SYS}.pdb: protein+ligand, with text after TER removed)
LIG_NAME="${2:-C1}"                  # Ligand name from step 1 (e.g. C1, ref -> matches the .prep, .frcmod, .mol2 files)

# Partition settings for the 100 ns MD (step 2 EM + step 3 MD)
MD_PARTITION="gpu-h100"              # Choose "gpu-h100" (recommended, fastest) or "gpu"
MD_CPUS=16                           # CPUs for MD (up to 64 on gpu-h100, up to 4 on gpu)
MD_TIME="120:00:00"                  # Maximum time (gpu-h100 up to 120:00:00, gpu up to 168:00:00)

# Partition settings for analysis + movie + gmx_MMPBSA (steps 4 and 5)
CPU_PARTITION="cpu"                  # CMU Erawan cpu partition
MMPBSA_CPUS=16                       # CPU cores for parallel gmx_MMPBSA (up to 32 on the cpu partition)
CPU_TIME="48:00:00"                  # Maximum time for steps 4 + 5

# Conda environment names
PREP_CONDA_ENV="md_prep"             # Conda env for tleap and ParmEd
MMPBSA_CONDA_ENV="gmxMMPBSA"         # Conda env for gmx_MMPBSA

# Frame range for MM-PBSA (100 ns = 50,000 frames: frames 45000-50000 cover 90-100 ns)
MMPBSA_START_FRAME=45000
MMPBSA_END_FRAME=50000
MMPBSA_INTERVAL=5
# ------------------------------------------------------------------------------

if [ "${MD_PARTITION}" == "gpu" ] && [ "${MD_CPUS}" -gt 4 ]; then
    echo "ℹ️  The gpu partition allows at most 4 CPU cores per job -> setting MD_CPUS=4 automatically"
    MD_CPUS=4
fi

PREFIX="${SYS}_100"
LIG_MOL2="${LIG_NAME}.mol2"
OUT_DAT="FINAL_RESULTS_MMPBSA_${SYS}_90_100.dat"
OUT_CSV="FINAL_RESULTS_MMPBSA_${SYS}_90_100.csv"

echo "================================================================================"
echo " 🚀 Starting the automated pipeline (Steps 2 -> 3 -> 4 -> 5) [100 ns] for system: ${SYS} (Ligand: ${LIG_NAME})"
echo "================================================================================"

for REQ_FILE in "${SYS}.pdb" "${LIG_NAME}.prep" "${LIG_NAME}.frcmod" "${LIG_MOL2}" "em_real.mdp" "nvt.mdp" "npt.mdp" "md.mdp" "mmpbsa.in"; do
    if [ ! -f "${REQ_FILE}" ]; then
        echo "❌ Required file not found: ${REQ_FILE} in the current folder ($(pwd))"
        echo "   Please check that step 1 (1_prep_ligand.sh) has been run and ${SYS}.pdb is ready"
        exit 1
    fi
done
echo " ✅ All input files found (${SYS}.pdb, ${LIG_NAME}.prep, ${LIG_NAME}.frcmod, ${LIG_MOL2})"

if [ ! -f "${SYS}_solv_GMX.gro" ] || [ ! -f "${SYS}_solv_GMX.top" ]; then
    echo ""
    echo "--------------------------------------------------------------------------------"
    echo " 📦 [Step 2.1 - 2.2] Running tleap (add water/ions) and converting to GROMACS (ParmEd)..."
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
    echo " ✅ Created ${SYS}_solv_GMX.top and ${SYS}_solv_GMX.gro!"
else
    echo " ✅ Found ${SYS}_solv_GMX.top and ${SYS}_solv_GMX.gro (skipping tleap/ParmEd)"
fi

echo ""
echo "--------------------------------------------------------------------------------"
echo " 🔍 [Step 2.4 & 3.1] Creating index.ndx and setting atom groups in the .mdp files..."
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

echo "    • Detected ligand residue name : ${LIG_RESNAME}"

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
    echo "    ⚠️ Group ${LIG_RESNAME} not found directly, using default group number ${LIG_GROUP}"
else
    echo "    • Ligand group number in index.ndx : group ${LIG_GROUP}"
fi

printf "1 | %s\nq\n" "${LIG_GROUP}" | ${GMX_CMD} make_ndx -f "${SYS}_solv_GMX.gro" -o index.ndx > .tmp_make_ndx_merge.log 2>&1
rm -f .tmp_default_index.ndx .tmp_make_ndx.log .tmp_make_ndx_merge.log

COMBINED_GROUP=$(grep "^\[.*\]" index.ndx | tail -n 1 | sed 's/\[//g; s/\]//g; s/^[[:space:]]*//; s/[[:space:]]*$//')
echo "    • Combined group created in index.ndx : ${COMBINED_GROUP}"

for MDP_FILE in nvt.mdp npt.mdp md.mdp; do
    sed -i.bak -E "s|^([[:space:]]*tc-grps[[:space:]]*=[[:space:]]*).*|\1${COMBINED_GROUP} Water_and_ions|" "${MDP_FILE}"
    rm -f "${MDP_FILE}.bak"
done
echo "    • Updated tc-grps = ${COMBINED_GROUP} Water_and_ions in nvt.mdp, npt.mdp, md.mdp"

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
    echo "=== [Step 2.3] Running Energy Minimization (EM) ==="
    gmx grompp -f em_real.mdp -c "\${GRO}" -p "\${TOP}" -o em.tpr -maxwarn 2
    gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pin auto -v -deffnm em
fi

printf "1 | ${LIG_GROUP}\nq\n" | gmx make_ndx -f em.gro -o index.ndx > /dev/null 2>&1 || true

if [ ! -f "nvt.gro" ] || ! grep -q "Finished mdrun" "nvt.log" 2>/dev/null; then
    echo "=== [Step 3.1] Running NVT Equilibration ==="
    gmx grompp -f nvt.mdp -c em.gro -r em.gro -p "\${TOP}" -n index.ndx -o nvt.tpr -maxwarn 2
    gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm nvt
fi

if [ ! -f "npt.gro" ] || ! grep -q "Finished mdrun" "npt.log" 2>/dev/null; then
    echo "=== [Step 3.2] Running NPT Equilibration ==="
    gmx grompp -f npt.mdp -c nvt.gro -r nvt.gro -t nvt.cpt -p "\${TOP}" -n index.ndx -o npt.tpr -maxwarn 2
    gmx mdrun -ntomp \$SLURM_CPUS_PER_TASK -nb gpu -pme gpu -bonded gpu -pin auto -v -deffnm npt
fi

if ! grep -q "Finished mdrun" "\${SYS}_100.log" 2>/dev/null; then
    echo "=== [Step 3.3] Running Production MD (100 ns - Full GPU Offload) ==="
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

echo "=== Complete: step 2 (EM) and step 3 (Production MD 100 ns)! ==="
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
echo " 📊 [Step 4.1] Starting PBC correction and 100 ns structural analysis (3_analyze_100ns.sh)"
echo "================================================================================"
module purge
module load gromacs_gpu

if [ ! -f "analyze_100ns.log" ] || ! grep -q "STATUS=COMPLETED" "analyze_100ns.log" 2>/dev/null; then
    bash 3_analyze_100ns.sh
else
    echo " ✅ 3_analyze_100ns.sh already complete (skipping)"
fi

echo "================================================================================"
echo " 🎬 [Step 4.2] Preparing files for 3D movie rendering (5_prep_movie.sh)"
echo "================================================================================"
if [ ! -f "prep_movie.log" ] || ! grep -q "STATUS=COMPLETED" "prep_movie.log" 2>/dev/null; then
    bash 5_prep_movie.sh
else
    echo " ✅ 5_prep_movie.sh already complete (skipping)"
fi

echo "================================================================================"
echo " 🧬 [Step 5] Starting the gmx_MMPBSA binding energy calculation (${MMPBSA_CPUS} CPUs)"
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
    echo "⚠️ Error while summarizing files after the MPI run, running --rewrite-output automatically..."
fi

if [ ! -s "\${OUT_DAT}" ] || [ ! -s "\${OUT_CSV}" ]; then
    "\${CONDA_PREFIX}/bin/gmx_MMPBSA" -O --rewrite-output \\
        -o "\${OUT_DAT}" \\
        -eo "\${OUT_CSV}" \\
        -nogui
fi

echo "================================================================================"
echo " 🎉 All steps complete (Steps 2 -> 3 -> 4 -> 5)!"
ls -lh "\${OUT_DAT}" "\${OUT_CSV}"
echo "================================================================================"
EOF

echo ""
echo "--------------------------------------------------------------------------------"
echo " 🚀 Submitting chained jobs to the Slurm queue (Slurm Dependency Chain)..."
echo "--------------------------------------------------------------------------------"

if [ -f "${PREFIX}.log" ] && grep -q "Finished mdrun" "${PREFIX}.log" 2>/dev/null; then
    echo " ✅ The 100 ns Production MD (${PREFIX}.log) is already complete!"
    echo " -> Submitting only step 4 (analysis + movie) and step 5 (gmx_MMPBSA) to the ${CPU_PARTITION} partition..."
    POST_JOB_ID=$(sbatch --parsable auto_step4_5_post.slurm)
    echo ""
    echo "================================================================================"
    echo " 🎯 Job submitted successfully!"
    echo "   • Steps 4 & 5 (Analyze + Movie + MMPBSA) : Job ID ${POST_JOB_ID} (partition ${CPU_PARTITION})"
    echo ""
    echo " 📊 How to check status and progress in real time:"
    echo "   bash watch_progress.sh"
    echo "================================================================================"
else
    MD_JOB_ID=$(sbatch --parsable auto_step2_3_md.slurm)
    POST_JOB_ID=$(sbatch --parsable --dependency=afterok:${MD_JOB_ID} auto_step4_5_post.slurm)
    echo ""
    echo "================================================================================"
    echo " 🎯 Chained jobs (Steps 2 -> 3 -> 4 -> 5) submitted to the Slurm queue!"
    echo "   1) Job 1 [Step 2 EM + Step 3 MD 100 ns]           : Job ID ${MD_JOB_ID} (partition ${MD_PARTITION})"
    echo "   2) Job 2 [Step 4 Analyze/Movie + Step 5 MMPBSA]   : Job ID ${POST_JOB_ID} (partition ${CPU_PARTITION})"
    echo "      -> Linked with --dependency=afterok:${MD_JOB_ID}"
    echo "      -> As soon as job 1 (${MD_JOB_ID}) completes, job 2 (${POST_JOB_ID}) starts automatically, even if your computer is off!"
    echo ""
    echo " 📊 How to check status and progress of every step in real time:"
    echo "   bash watch_progress.sh"
    echo "================================================================================"
fi
