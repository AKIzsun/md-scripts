# สคริปต์รัน Molecular Dynamics (GROMACS + AmberTools)

สคริปต์สำหรับรัน MD บนคลัสเตอร์ CMU Erawan (Slurm)

| โฟลเดอร์ | ระบบ | ความยาว production |
|---|---|---|
| `200ns/` | โปรตีน + ligand | 200 ns |
| `100ns/` | โปรตีน + ligand | 100 ns |
| `apo/` | โปรตีนเปล่า (apo) | 200 ns |

## ลำดับการรัน

คัดลอกสคริปต์จากโฟลเดอร์ที่ต้องการไปไว้ในโฟลเดอร์งาน พร้อมไฟล์โครงสร้างตั้งต้น
(ไม่ได้รวมไว้ใน repo นี้) แล้วแก้ชื่อไฟล์และชื่อ ligand ที่ส่วนตั้งค่าตอนต้นของแต่ละสคริปต์

| ขั้น | คำสั่ง | หน้าที่ |
|---|---|---|
| 1 | `bash 1_prep_ligand.sh` | เตรียมพารามิเตอร์ ligand (ไม่มีในชุด apo) |
| 2 | `bash 2_solvate_and_em.sh` | เติมน้ำและไอออน แปลงเป็น GROMACS รัน EM สร้าง index |
| 3 | `sbatch run_md_erawan.slurm` | NVT, NPT, production MD |
| 4 | `bash 3_analyze_200ns.sh` หรือ `bash 3_analyze_100ns.sh` | จัดการ PBC และวิเคราะห์ผล |
| 5 | `sbatch 4_run_mmpbsa.slurm` | พลังงานยึดจับด้วย gmx_MMPBSA (ไม่มีในชุด apo) |
| 6 | `bash 5_prep_movie.sh` | เตรียมไฟล์ทำวิดีโอ |

เครื่องมือเสริม: `check_progress.sh` และ `watch_progress.sh` ดูความคืบหน้า,
`check_cost.sh` ดูประวัติงานและค่าใช้จ่าย

ชุด `100ns/` มี `auto_run_steps_2_to_5.sh` สำหรับรันขั้นต่อเนื่องในคำสั่งเดียว
และ `4_run_mmpbsa_srun.sh` สำหรับรัน MMPBSA ผ่าน `srun`

## สิ่งที่ต้องมี

- GROMACS (`module load gromacs_gpu`)
- Conda environment ชื่อ `md_prep` ที่มี AmberTools และ ParmEd
- gmx_MMPBSA

ค่า partition, จำนวนคอร์ และเวลาในไฟล์ `.slurm` ตั้งตาม CMU Erawan ถ้าใช้คลัสเตอร์อื่นต้องแก้
