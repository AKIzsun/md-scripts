# Molecular Dynamics run scripts (GROMACS + AmberTools)

Scripts for running MD on the CMU Erawan cluster (Slurm).

| Folder | System | Production length |
|---|---|---|
| `200ns/` | protein + ligand | 200 ns |
| `100ns/` | protein + ligand | 100 ns |
| `apo/` | protein only (apo) | 200 ns |

## How to run

Copy the scripts from the folder you need into your working folder together with your starting
structure files (not included in this repository), then edit the file names and ligand name in the
settings section at the top of each script.

| Step | Command | Purpose |
|---|---|---|
| 1 | `bash 1_prep_ligand.sh` | Prepare ligand parameters (not in the apo set) |
| 2 | `bash 2_solvate_and_em.sh` | Add water and ions, convert to GROMACS, run EM, create the index |
| 3 | `sbatch run_md_erawan.slurm` | NVT, NPT, production MD |
| 4 | `bash 3_analyze_200ns.sh` or `bash 3_analyze_100ns.sh` | Fix PBC and analyze |
| 5 | `sbatch 4_run_mmpbsa.slurm` | Binding free energy with gmx_MMPBSA (not in the apo set) |
| 6 | `bash 5_prep_movie.sh` | Prepare files for movies |

Helper tools: `check_progress.sh` and `watch_progress.sh` show progress,
`check_cost.sh` shows job history and cost.

The `100ns/` set also has `auto_run_steps_2_to_5.sh` to chain the later steps in one command,
and `4_run_mmpbsa_srun.sh` to run MMPBSA through `srun`.

## Requirements

- GROMACS (`module load gromacs_gpu`)
- A Conda environment named `md_prep` with AmberTools and ParmEd
- A Conda environment named `gmxMMPBSA` with gmx_MMPBSA

The partition, core count and time limits in the `.slurm` files are set for CMU Erawan.
Change them if you use a different cluster.
