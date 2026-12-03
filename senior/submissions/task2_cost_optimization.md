# Task 2: Cost Optimization, 30% Reduction on the Database Tier

Author: Moses Efretuei

**Pricing basis.** All prices are public AWS **us-east-1 On-Demand** list prices, pulled on **Nov 30, 2026** from the AWS Price List API:
- AmazonEC2 offer file, published Nov 24, 2026;
- AmazonRDS offer file, published Nov 27, 2026;
- AmazonRDSOCPULicenseFees offer file, published Nov 20, 2026.

Monthly figures use 730 hours. They exclude tax, data transfer, CloudWatch/Datadog, S3 and backup storage, since those are similar before and after. Negotiated discounts, MAP credits and Enterprise Agreements are not included.

## 1. Current monthly cost (EC2 + License Included SQL Server)

| Line item | Price used | Monthly |
|---|---|---|
| EC2-SQLPROD-01, r5.4xlarge, Windows + SQL Server Enterprise (LI) | $7.744/hr | $5,653.12 |
| EC2-SQLPROD-02, r5.4xlarge, Windows + SQL Server Enterprise (LI) | $7.744/hr | $5,653.12 |
| EC2-SQLPROD-03, r5.2xlarge, Windows + SQL Server Standard (LI) | $1.832/hr | $1,337.36 |
| EBS gp3, 2 x 2,048 GiB (baseline 3,000 IOPS / 125 MiB/s each assumed) | $0.08/GB-mo | $327.68 |
| EBS gp2, 800 GiB | $0.10/GB-mo | $80.00 |
| **Total** | | **$13,051.28** |

Two things stand out:
1. **We pay a full Enterprise license for EC2-SQLPROD-02**, a sync secondary at 12% CPU. License Included on EC2 has no free passive replica.
2. Each r5.4xlarge has 16 vCPUs, which is only 8 physical cores with hyperthreading, and **SQL Server is licensed on all 16.**

If the EBS volumes have IOPS or throughput provisioned above the gp3 baseline, the current cost is higher than shown and the savings are bigger. I'd confirm that from the volume settings.

## 2. Proposed RDS architecture

| Component | Choice | Why |
|---|---|---|
| Engine | RDS for SQL Server 2022 **Enterprise**, License Included | Edition reasoning in Task 1. The downgrade is a separate lever (section 3). |
| Instance | **db.r7i.4xlarge**: 128 GiB, 8 physical cores. Optimize CPU is on by default, so 8 vCPUs with hyperthreading off. | Same physical core count as today's r5.4xlarge, on a newer CPU generation. 7th gen instances are billed **unbundled**: compute plus SQL Server license per vCPU-hour plus Windows license per vCPU-hour. |
| HA | **Multi-AZ** (Always On AG, managed by RDS) | Replaces the self-managed 2-node AG. On unbundled instances, **SQL Server license is charged for the active node only**. Windows and compute are charged for both nodes. |
| Storage | gp3, 1,600 GiB, 12,000 IOPS, 500 MiB/s, autoscaling ceiling 2,400 GiB | Section 4 |
| ETL/reporting | EC2-SQLPROD-03 rebuilt as an r6i.2xlarge SSIS + SSRS host (Standard LI) with gp3 | Task 1, sections 4 and 5. Same price as r5.2xlarge, newer generation. |
| Commitments | **No Reserved Instances at go-live.** After 60 to 90 days of stable sizing, buy a 1-year **Database Savings Plan** on the compute portion only. | See below |

**RDS hourly math (db.r7i.4xlarge, Multi-AZ, Enterprise):**
- compute (both nodes): $4.000/hr
- SQL Server EE license: 8 vCPU x $0.375 = $3.000/hr (active node only)
- Windows license: 16 vCPU (8 per node x 2) x $0.046 = $0.736/hr
- **Total $7.736/hr, which is $5,647.28 a month**

**Why not 6th generation (bundled)?** db.r6i.4xlarge Enterprise Multi-AZ License Included lists at **$14.403/hr ($10,514 a month)**. A straight lift to RDS on r6i would save only **about 3%** in total. The instance generation is the single biggest cost decision in this plan.

**Reserved Instances vs Savings Plans:**
- The Nov 27, 2026 RDS price list has **no Reserved Instance offerings for db.r7i SQL Server**.
- RIs do exist for bundled r6i, but they're weak for license-heavy SKUs. A 3-year All Upfront RI on db.r6i.4xlarge EE Multi-AZ works out to $12.70/hr effective, only 12% off On-Demand, because the license portion is barely discounted.
- AWS states that Database Savings Plans (1-year, up to 35% off) apply to RDS for SQL Server **instance price only**. Windows and SQL licensing stay at On-Demand rates.
- The most a Savings Plan could save is 35% of the $2,920 compute line, which is $1,022 a month. I did not find the actual published Savings Plan rate for db.r7i SQL Server, so I leave this out of the savings total and treat it as upside to confirm in Cost Explorer.
- I would also not commit before we have 60 days of real CPU data. Committing to the wrong size is the most common way RI money gets wasted.

## 3. Edition downgrade analysis (Enterprise to Standard on RDS)

**What it's worth:** the SQL license line drops from $0.375 to $0.12 per vCPU-hour. That takes $2,190 down to $700.80, saving **$1,489.20 a month** (extra savings of about 11 points, from 40% to 51%).

**Features lost when moving to Standard**, from Microsoft's SQL Server 2022 edition matrix plus RDS-specific limits:

| Feature lost | Matters for this workload? |
|---|---|
| Online index create/rebuild, resumable index rebuild, resumable ADD CONSTRAINT, online schema change | **Yes, the big one.** Our standard says no exclusive locks on production tables during deployments. Offline rebuilds take Sch-M locks that block clinical reads and writes for the whole rebuild. |
| RDS read replicas (Enterprise only on RDS) | **Possibly.** It is my escape hatch for SSRS load and for any read-intent traffic that hits EC2-SQLPROD-02 today. |
| Resource Governor | Medium. Useful to cap reporting and ETL sessions. |
| Automatic tuning (force last good plan), batch mode adaptive joins, aggregate pushdown, star join optimization, advanced scanning, global batch aggregation | Low to medium. It matters if analytics-style queries run on the OLTP database. Batch mode is limited to DOP 2 on Standard. |
| Parallel query processing on partitioned tables, parallel index maintenance | Medium. Partitioning still *works* on Standard, but maintenance on large tables gets slower. |
| Automatic indexed view matching (Standard needs the NOEXPAND hint) | Check. Any query relying on an indexed view without NOEXPAND gets slower. |
| Compute and memory caps: 24 cores, 128 GB buffer pool, 32 GB memory-optimized data per database | Not today. 8 cores and 128 GiB fit, but it blocks a future scale-up from using more memory. |
| Online page/file restore, mirrored backups, hot-add CPU/memory | No. RDS manages restores and hardware. |

**Things people assume you lose, but you don't:**
- **Data compression and table partitioning** are in Standard (since 2016 SP1).
- **TDE** is in Standard on RDS for 2019 and later.
- CDC, SQL Server Audit, Always Encrypted and row-level security are also in Standard.

**Impact on the existing Always On AG.** The self-managed AG goes away in both cases, because RDS Multi-AZ runs its own AG (Standard 2022 included). The one real change is that **the RDS standby is never readable**, whatever the edition. If any app uses `ApplicationIntent=ReadOnly` against EC2-SQLPROD-02 today, those reads land on the primary after migration. If that hurts, the fix is a read replica, and that requires Enterprise.

**Verdict:** I don't need the downgrade to hit 30%. I keep it as a ready option, gated on three checks:
- the index maintenance and Flyway history show no online operations needed;
- reporting is fine on the primary;
- no read-intent routing is needed.
It is also my answer if 8 cores turn out to be too few. In that case db.r7i.8xlarge with 10 cores on Standard still saves 26.6%. On Enterprise it would save only 12.4%.

## 4. Storage right-sizing

**Today:** 2,048 GiB gp3 at 58% used, so **1,188 GiB used and 860 GiB idle** on each of two volumes.

**Sizing the allocation:**
- RDS storage can grow but **can never shrink**, so I start lean and let autoscaling grow it.
- Allocated: **1,600 GiB.** That is 74% used on day one, with 412 GiB of headroom for growth, tempdb, index rebuild space and log growth.
- `max_allocated_storage = 2400` turns on storage autoscaling. RDS adds space when free space drops below 10%.
- Before go-live I check the real file sizes (`sys.master_files`), not volume usage. A native restore recreates the files at their original sizes, including empty space inside them.

**Sizing IOPS and throughput.** On RDS for SQL Server, gp3 gives a 3,000 IOPS / 125 MiB/s baseline at any size, and you can provision extra IOPS and throughput independently.

| Input | Value | Source |
|---|---|---|
| Measured peak (cutover-like write surge) | 12,400 write + 3,200 read = 15,600 IOPS | Incident scenario telemetry, same workload |
| Steady-state p99 | **Must be measured**: 30 days of EBS `VolumeReadOps` + `VolumeWriteOps` per minute, p99 | Not given in the brief |
| Steady-state provisioning rule | p99 x 1.3 headroom, rounded up | My standard |
| Steady-state starting point | **12,000 IOPS** (starting estimate until measured) | |
| Throughput | 12,000 IOPS x 32 KiB average I/O = 375 MiB/s, so provision **500 MiB/s** | SQL Server mixes 8 KiB page I/O, 64 KiB extents and read-ahead up to 512 KiB, so 32 KiB is a conservative blended size. I'd confirm it from measured bytes/ops. |
| Cutover and Multi-AZ seeding period | **16,000 IOPS / 1,000 MiB/s** for 7 to 14 days, then step down | Covers catch-up writes, statistics, CHECKDB and standby seeding (see the incident) |
| Instance ceiling check | db.r7i.4xlarge EBS: 20,000 IOPS / 625 MB/s baseline, 40,000 / 1,250 MB/s burst | EC2 instance specs. 16,000 IOPS fits under the baseline. |
| gp3 rules | Throughput:IOPS at most 0.25; IOPS:GiB between 0.5 and 500 | 500/12,000 = 0.04 and 12,000/1,600 = 7.5, both valid |

**Other storage moves:**
- Convert EC2-SQLPROD-03's 800 GiB gp2 to gp3. Elastic Volumes does this online, and it is 20% cheaper per GiB.
- Set `storage_type = "gp3"` explicitly in Terraform, because the provider defaults to gp2.
- Keep migration backups in S3 only 7 days (lifecycle rule).
- RDS automated backup storage is free up to the size of provisioned storage. Above that it's $0.095/GB-mo, so I set the 35-day retention knowing it may go over and watch the line item.

Cutover-month extra cost, at 16,000 IOPS / 1,000 MiB/s instead of 12,000 / 500:
- IOPS: (16,000 - 12,000) x $0.04 = $160
- throughput: (1,000 - 500) x $0.16 = $80
- **total $240 extra for that month only.**

## 5. Before/after comparison (steady state, month 6)

| Line item | Before | After (Enterprise, recommended) | After (Standard option) |
|---|---|---|---|
| SQL primary + secondary compute & licensing | $11,306.24 (2 x EC2 EE LI) | $5,647.28 (RDS r7i.4xlarge EE Multi-AZ) | $4,158.08 (same, SE license $700.80) |
| Primary/secondary storage | $327.68 (2 x 2,048 GiB gp3) | $368.00 (1,600 GiB gp3 Multi-AZ at $0.23) | $368.00 |
| Extra IOPS (12,000 - 3,000 baseline) | included in baseline | $360.00 (9,000 x $0.04 Multi-AZ) | $360.00 |
| Extra throughput (500 - 125 MiB/s) | included in baseline | $60.00 (375 x $0.16 Multi-AZ) | $60.00 |
| ETL/reporting host compute & license | $1,337.36 (r5.2xlarge SE LI) | $1,337.36 (r6i.2xlarge SE LI) | $1,337.36 |
| ETL/reporting storage | $80.00 (800 GiB gp2) | $64.00 (800 GiB gp3) | $64.00 |
| **Monthly total** | **$13,051.28** | **$7,836.64** | **$6,347.44** |
| **Savings** | | **$5,214.64 / month (40.0%)** | **$6,703.84 / month (51.4%)** |
| Annualized savings | | $62,575.68 | $80,446.08 |

**Further upside I'm not counting:**
- Downsize the ETL/reporting host to r6i.xlarge ($668.68 a month) once the "reporting replica" role is confirmed gone. That moves Enterprise savings to 45.1%.
- A Database Savings Plan on the RDS compute line: up to $1,022 a month at the advertised maximum. The actual rate is unverified.

**What could break this number, and what I'd do:**
- If 8 non-hyperthreaded cores can't carry a workload that runs at 45% on 16 hyperthreaded vCPUs, the next step up (db.r7i.8xlarge with 10 cores) drops Enterprise savings to 12.4%. That's when the Standard downgrade becomes the lever (26.6% at 10 cores, and more after tuning). I'd prove the 8-core sizing in the rehearsal load test before committing to anything.
- The SQL and Windows license fees on unbundled instances are not eligible for AWS discounts. Our savings come from licensing fewer vCPUs, not from discount programs.

## References
- AWS Price List API offer files (EC2, RDS, RDS license fees): https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/index.json
- RDS for SQL Server pricing (unbundled, Optimize CPU, Savings Plans): https://aws.amazon.com/rds/sqlserver/pricing/
- Optimize CPU launch (active-node licensing on Multi-AZ): https://aws.amazon.com/about-aws/whats-new/2025/12/amazon-rds-sql-server-optimized-cpu-lower-prices/
- Optimize CPU supported classes: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Concepts.General.OptimizeCPU.Support.html
- Database Savings Plans (SQL Server licensing excluded): https://aws.amazon.com/savingsplans/database-pricing/
- RDS gp3 baseline and ratios for SQL Server: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/CHAP_Storage.html
- EC2 EBS limits per instance (r5, r6i, r7i): https://docs.aws.amazon.com/ec2/latest/instancetypes/mo.html
- SQL Server 2022 edition feature matrix: https://learn.microsoft.com/en-us/sql/sql-server/editions-and-components-of-sql-server-2022
- RDS read replicas (Enterprise only): https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.ReadReplicas.html
