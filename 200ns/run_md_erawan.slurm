#!/bin/bash
#SBATCH --job-name=MD4i22CEV5        # Job name shown in the Slurm queue
#SBATCH -p gpu-h100                  # gpu-h100 partition (fastest on Erawan: NVIDIA H100 80GB)
#SBATCH --nodes=1                    # Number of nodes
#SBATCH --ntasks=1                   # 1 main process with OpenMP threads
#SBATCH --cpus-per-task=16           # Sweet spot of 16 cores for 1 GPU without crossing sockets
#SBATCH --gres=gpu:1                 # Request 1 H100 GPU
#SBATCH --time=120:00:00             # The gpu-h100 maximum is 120 hours (5 days)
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

# GPU-resident mode with direct communication in H100 GPU memory
export GMX_ENABLE_DIRECT_GPU_COMM=1
export GMX_GPU_DD_COMMS=true
export GMX_GPU_PME_PP_COMMS=true
export GMX_FORCE_UPDATE_DEFAULT_GPU=true

# Check whether this GROMACS build supports the -ntmpi flag
NTMPI_FLAG=""
if gmx mdrun -h 2>&1 | grep -q -- "-ntmpi"; then
    NTMPI_FLAG="-ntmpi 1"
fi

# System name variable (edit to match the protein and ligand you use)
SYS="4i22_CEV5"
TOP="${SYS}_solv_GMX.top"
GRO="${SYS}_solv_GMX.gro"

# Check whether Energy Minimization (em.gro) has been run; if not, run it automatically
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
