#!/bin/bash
#SBATCH --job-name=MD100_7TLL_C1     # Job name shown in the Slurm queue
#SBATCH -p gpu-h100                  # gpu-h100 partition (fastest on Erawan: NVIDIA H100 80GB)
#SBATCH --nodes=1                    # Number of nodes
#SBATCH --ntasks=1                   # 1 main process with OpenMP threads
#SBATCH --cpus-per-task=16           # Sweet spot of 16 cores for 1 GPU without crossing sockets
#SBATCH --gres=gpu:1                 # Request 1 H100 GPU
#SBATCH --time=72:00:00              # Requested time for 100 ns (gpu-h100 maximum is 120:00:00)
#SBATCH --output=slurm-%j.out        # Standard output log
#SBATCH --error=slurm-%j.err         # Warning/error log

set -e

# ------------------------------------------------------------------------------
# Note: if the gpu-h100 partition is full and you want to switch to the regular gpu partition (A100),
# change the 3 lines above to the gpu partition maximums as follows:
# #SBATCH -p gpu
# #SBATCH --cpus-per-task=4          # The gpu partition allows at most 4 CPU cores per job!
# #SBATCH --time=168:00:00           # The gpu partition maximum is 168 hours (7 days)
# ------------------------------------------------------------------------------

# Load the GPU build of GROMACS on CMU Erawan
module purge
module load gromacs_gpu

# Full GPU-resident mode (Non-bonded, PME, Bonded and Update/LINCS all run on the H100)
export GMX_FORCE_UPDATE_DEFAULT_GPU=1
export GMX_GPU_DD_COMMS=true
export GMX_GPU_PME_PP_COMMS=true
export GMX_ENABLE_DIRECT_GPU_COMM=1

# System name variable (edit to match the protein and ligand you use)
SYS="7TLL_C1"
TOP="${SYS}_solv_GMX.top"
GRO="${SYS}_solv_GMX.gro"

# Check whether Energy Minimization (em.gro) has been run; if not, run it automatically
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
