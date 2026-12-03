# Task 1: Migration Plan, EC2-SQLPROD-01/02 to RDS for SQL Server (Multi-AZ)

Author: Moses Efretuei
Facts and limits checked against AWS and Microsoft documentation on Nov 30, 2026 (links at the end).

## 0. Assumptions and one thing I'd confirm first

- The README says the source is SQL Server 2016, but the header of `pre_migration_refactor.sql` says SQL Server 2019. My plan works for either. I would confirm the exact build (`SELECT @@VERSION`) before the first rehearsal.
- The target version is **SQL Server 2022**. Here is why:
  - RDS stopped allowing new SQL Server 2016 instances on Jan 15, 2026, and it ends 2016 support on Jul 14, 2026.
  - SQL Server 2025 on RDS does not support SSIS yet, and on 2025 SSRS is replaced by Power BI Report Server.
  - 2022 is the newest version where every feature we need is supported.
- All databases stay at their **current compatibility level** on day one. I raise the level to 160 later, after Query Store has a baseline. That separates the platform change from the optimizer change.
- The README says RDS does not support SQL Agent or SSIS. That is not quite right today:
  - RDS runs SQL Server Agent with T-SQL job steps.
  - SSIS and SSRS are available as RDS options, with real limits.
  - I still keep ETL and reporting off the OLTP instance (sections 4 and 5), but for workload and operational reasons, not because RDS can't run them.

## 1. Edition decision: stay on Enterprise for the migration, then revisit Standard with data

**Recommendation: RDS for SQL Server 2022 Enterprise Edition, License Included, Multi-AZ (Always On AG), on a 7th generation instance (db.r7i.4xlarge).**

| Feature | Enterprise | Standard | Does it matter here? |
|---|---|---|---|
| Multi-AZ on RDS | AG | AG (2019 CU and later, 2022) | No. RDS manages HA on both editions. |
| Online index create/rebuild, resumable rebuilds | Yes | No | **Yes.** Our deployment standard says no exclusive table locks on production tables. Without online rebuilds, index maintenance and many Flyway DDL changes take blocking locks. |
| Data compression | Yes | Yes (since 2016 SP1) | No difference |
| Table/index partitioning | Yes | Yes (since 2016 SP1) | No difference |
| Read replicas for reporting | Yes (EE only on RDS) | No | Possibly. It is the cleanest escape hatch if reporting load hurts OLTP. |
| Resource Governor | Yes | No | Nice to have, to stop reports from starving clinical writes |
| TDE on RDS | Yes | Yes (2019 and later) | No. KMS storage encryption covers data at rest on both. |
| Compute/memory cap | OS max | 24 cores, 128 GB buffer pool | Not today. A db.r7i.4xlarge has 8 cores and 128 GiB. |

Why I'm not downgrading during the migration:

1. **Change one variable at a time.** The source is Enterprise. A downgrade during cutover would mix two risks. If something breaks we wouldn't know whether RDS caused it or the edition did.
2. **Compression and partitioning are not reasons to keep Enterprise.** Standard has had both since 2016 SP1. The real Enterprise dependencies are online index operations and the option of a read replica.
3. **Cost does not force the downgrade.** With 7th generation instances, RDS bills the SQL license per active vCPU. Optimize CPU turns off hyperthreading, and on Multi-AZ the SQL license is charged for the active node only. Enterprise on db.r7i.4xlarge still saves about 40% against today's EC2 bill (Task 2). Standard would save about 51%. That makes Standard a separate business decision worth about $1,489 a month, not a migration requirement.

**Gate to revisit Standard (month 3 or 4):** we can drop Enterprise if all of the following are true:
- no online index operation is required in the maintenance window, checked against index maintenance history and Flyway scripts;
- reporting stays healthy without a read replica;
- nothing uses Resource Governor.

## 2. Migration strategy: native backup/restore through S3 plus log restores ("custom log shipping")

**Proposed targets for a clinical scheduling platform**

| Target | Value | Why |
|---|---|---|
| Cutover downtime (planned) | 60 minutes or less | Fits a low-traffic Saturday night window with clinical sign-off |
| Cutover RPO | 0 (tail-log backup) | Not a single committed transaction is lost at cutover |
| Steady-state RPO, AZ failure | 0 | Multi-AZ uses synchronous commit |
| Steady-state RTO, AZ failure | 15 minutes or less end to end, including app reconnect | RDS automatic failover plus connection retry. We measure it in rehearsal and don't trust the brochure. |
| Steady-state RPO, region or logical corruption | 5 minutes | RDS backs up transaction logs every 5 minutes for point-in-time restore |
| Steady-state RTO, restore scenario | 4 hours | Point-in-time restore creates a new instance; time it in rehearsal for our DB size |

**Options compared**

| Option | Verdict | Reason |
|---|---|---|
| Native backup/restore via S3 + log restores (`rds_restore_database` / `rds_restore_log` with NORECOVERY, then `rds_finish_restore`) | **Chosen** | Byte-for-byte copy. It keeps every index, constraint, permission, plan guide and Query Store data. The team already knows backup/restore, which matters for two junior DBAs with no cloud background. The cutover delta is one small tail-log backup. |
| AWS DMS full load + CDC | Rejected as primary, kept as a fallback for any single database that can't be restored | DMS moves data, not the full schema. It needs secondary indexes, FKs, defaults and identity handled separately, has LOB caveats, and needs MS-CDC or replication enabled on the source. That means more moving parts and more validation work in a HIPAA system. |
| Log shipping (built-in feature) | Not available on RDS as a feature | RDS lists Database Log Shipping as unsupported. We get the same effect by restoring our own log backups with `rds_restore_log`. |

Important constraints I plan around:
- **Native log restores and NORECOVERY need a Single-AZ target during the restore phase.** AWS's own log-shipping migration guidance says you can only turn on Multi-AZ after cutover. So I restore into Single-AZ, cut over, then convert to Multi-AZ. The conversion seeds the standby with a full copy, which costs heavy I/O and network. I provision extra IOPS for that period (see cutover step 10 and Task 2).
- **There is no native log backup out of RDS.** Once production writes land on RDS, I can't ship logs back to EC2. That shapes the rollback plan.
- **No restore back to an older version.** A database restored on 2022 can't be restored on 2016 or 2019.
- Multi-AZ instances can only restore databases backed up in FULL recovery model. Up to 10 backup files run at once, with a 5 TB limit per file, so I stripe the full backup across several files.
- **Time zone.** RDS should be created with the same time zone as the EC2 hosts. AWS warns against restoring across time zones because of `GETDATE()` logic. Our nightly export uses `GETDATE()`.

## 3. Cutover plan

**Prep (T minus 3 weeks to T minus 1 day)**
1. Terraform builds the target with these settings:
   - `engine = "sqlserver-ee"` (2022), `license_model = "license-included"`, `instance_class = "db.r7i.4xlarge"`;
   - `storage_type = "gp3"` set explicitly, with `iops` and `storage_throughput`. If you leave `storage_type` out, the AWS provider defaults to gp2.
   - `storage_encrypted = true` with a customer managed KMS key, `rds.force_ssl = 1` in the parameter group, `deletion_protection = true`, `backup_retention_period = 35`, Database Insights/Performance Insights and Enhanced Monitoring on;
   - an option group with `SQLSERVER_BACKUP_RESTORE` and an IAM role scoped to one S3 bucket. That bucket uses SSE-KMS, has Block Public Access on, and has a bucket policy that denies non-TLS access;
   - the instance starts **Single-AZ** for the restore phase.
2. Pre-create logins with the **same SIDs** (sp_help_revlogin method), linked server definitions (if any survive), Database Mail profile, Agent jobs (T-SQL steps only) and server-level settings (MAXDOP, cost threshold) through the parameter group.
3. Compatibility scan. Look for xp_cmdshell, CLR (not supported on 2017 and later on RDS), cross-database ownership chaining, TRUSTWORTHY, FILESTREAM, server triggers, Service Broker endpoints and replication. Task 4 is one of the items from this scan.
4. **Two full rehearsals** on production-sized copies. Measure:
   - restore time, log apply time and finish-restore time;
   - the Multi-AZ conversion time;
   - app smoke tests and the time each step takes.
   The real cutover runbook uses these measured numbers, not estimates.
5. Friday 18:00: striped full backup to S3 (`WITH CHECKSUM, COMPRESSION`), then restore with NORECOVERY. Start log backups every 5 minutes, copy them to S3 and apply them with `rds_restore_log`. Track the gap on a dashboard.

**Cutover night**

| Step | Action | Go/no-go check |
|---|---|---|
| 1 | Freeze Flyway/Octopus deploys. Disable SSIS and other Agent jobs on EC2-SQLPROD-03 that point at the source. | Change ticket approved, clinical ops notified |
| 2 | Apps to maintenance page. Kill remaining sessions on the source. | `sys.dm_exec_sessions` shows no app logins |
| 3 | Final tail-log backup `WITH NORECOVERY` on EC2-SQLPROD-01. The source is now read-only in restoring state, which protects against split-brain writes. | Backup completes with CHECKSUM |
| 4 | Restore the tail log, then `rds_finish_restore`. | `rds_task_status` shows SUCCESS, database ONLINE |
| 5 | `DBCC CHECKDB` on the busiest databases (or PHYSICAL_ONLY if rehearsal shows it won't fit). Row counts and checksums on 20 key tables vs the source. | Counts match exactly |
| 6 | Enable Query Store (if not already on), update statistics on the largest tables, confirm compatibility level unchanged. | |
| 7 | Point the DNS CNAME (low TTL set a week earlier) at the RDS endpoint. Update connection strings in Octopus variables. | `nslookup` from app subnets resolves to RDS |
| 8 | Smoke tests by the app team and one clinical super user on the 10 most used workflows. Run 3 of the 23 SSRS reports. | All pass |
| 9 | Open traffic. Watch CPU, write latency, disk queue depth, connection errors and app error rate for 30 minutes. | Within thresholds below |
| 10 | Convert to Multi-AZ. Raise IOPS for the seeding period first. | Instance returns to `available`, `rds_get_high_availability_option` shows `Multi-AZ (AlwaysOn)` |
| 11 | Re-enable SSIS jobs with connection managers pointed at the RDS endpoint. | First run succeeds |
| 12 | Step IOPS back down after 7 to 14 days of measured peaks (Task 2). | |

If rehearsal shows the Multi-AZ conversion finishes inside the window, I do step 10 before step 9. In that case traffic only opens on a fully protected instance. If not, I open on Single-AZ with 5-minute PITR and convert right away. The VP of Engineering signs off on that risk in advance.

**Rollback plan**

- **Before step 7 (DNS):** rollback is free. Restore the EC2 database WITH RECOVERY (it was left in restoring state at step 3), point the apps back, and re-enable jobs. Time needed: 15 minutes.
- **After traffic opens:** EC2 is behind by every write made on RDS, and RDS can't produce log backups to ship back. Rolling back means either:
  - accepting data loss for the post-cutover window (not acceptable for clinical data), or
  - a reverse sync. I pre-build an AWS DMS task, RDS to EC2, CDC only, tested in rehearsal. It is ready to start at step 9 if we decide we need a warm way back during the first 24 hours.
- **Hard rollback triggers (decided before the night, not during it):**
  - data validation mismatch at step 5;
  - app smoke test failure we can't fix in 30 minutes;
  - write latency over 20 ms sustained for 15 minutes after IOPS have already been raised;
  - any sign of data corruption.

## 4. SSIS: 14 packages

**Recommendation: Phase 1 is a dedicated, rebuilt EC2 "integration host" running SSIS (SQL Server 2022 Standard, License Included) and scheduled by its own SQL Agent. Phase 2 modernizes package by package where it pays off.**

| Option | Verdict |
|---|---|
| SSIS on the RDS instance (SSIS option) | Rejected for these packages. Only `D:\S3` is usable for files, and those files are deleted on Multi-AZ failover. The Script component isn't supported, and neither are file-system package deployment or connections to non-SQL Server/Oracle sources. SSISDB can't be backed up. It needs AD domain join and `clr enabled`. It also puts ETL CPU on the clinical OLTP box. |
| **Standalone EC2 SSIS host** | **Chosen for phase 1.** All 14 packages run unchanged except connection managers, which become SSIS environment variables pointing at the RDS listener endpoint. That is the lowest risk and the fastest path. |
| AWS Glue | Phase 2 candidate for simple extract/load packages. It is a rewrite (Spark/Python), and each package needs re-testing. |
| Step Functions + Fargate | Phase 2 candidate for orchestration plus containerized jobs, for example the nightly export in Task 4. |

How we run it:
- An Auto Scaling group of 1 with a launch template, so a dead host is replaced automatically.
- The SSISDB catalog is backed up nightly to S3.
- Secrets come from AWS Secrets Manager.
- Job outcomes go to Datadog.
- Package files go through an S3 landing bucket instead of local disk.

## 5. SSRS: 23 clinical operational reports

**Recommendation: SSRS 2022 on the same rebuilt EC2 integration/BI host (separate service account), with the ReportServer catalog databases local to that host. Reports read from RDS through a read-only login. If report load hurts OLTP, we add an RDS read replica (Enterprise only) and repoint the data sources.**

| Option | Verdict |
|---|---|
| SSRS on RDS (SSRS option) | Rejected. It needs AD for portal authentication, and you can't back up the report server databases or use Reporting Services Configuration Manager. Port 443 isn't allowed, there are no file-share subscriptions, and it can't coexist with read replicas. Above all, report rendering runs on the clinical database host. |
| **SSRS on EC2** | **Chosen.** All 23 RDL reports, subscriptions and security move as they are, by migrating the ReportServer catalog and encryption key. Clinical users keep the same URLs behind an internal ALB with TLS, so no retraining. |
| QuickSight | Rejected for phase 1. Rebuilding 23 paginated operational reports means re-validating each one with clinical staff during a platform migration. |
| Power BI Service | Rejected for phase 1. Paginated reports need capacity licensing and an on-premises data gateway, and PHI in a SaaS tenant needs a separate compliance review. |
| Hybrid (later) | Move the analytical reports to a BI tool over time, and keep the operational ones paginated. |

EC2-SQLPROD-03 also hosts a "reporting replica". Standard Edition can't run readable AG secondaries, so I'd confirm what that copy actually is (log shipping, snapshot, ETL copy). On day one, reports point at the RDS primary with a read-only login. I monitor report query cost in Query Store. The read replica is the planned next step, not a day-one cost.

## 6. Top 5 risks

| # | Risk | Likelihood / Impact | Mitigation |
|---|---|---|---|
| 1 | **Storage I/O under-provisioned after cutover.** That covers post-cutover catch-up writes, statistics updates, Multi-AZ seeding, and gp2 burst credits running out if Terraform left `storage_type` at its default. | Medium / High | Set `storage_type = "gp3"` explicitly. Size IOPS from measured EC2 peaks plus headroom, and raise them to 16,000 for cutover week. Datadog alerts on write latency, disk queue depth and `burst_balance` (should be no data on gp3). The rehearsal runs a replayed write load. |
| 2 | **Query plan regressions or higher CPU** on new hardware and version (CE changes, cold cache, stale stats) | Medium / High | Keep the compatibility level. Query Store is on before cutover, with forced plans for known critical queries. Update stats after restore. Run a load test in rehearsal. Have a fallback instance class ready to modify. |
| 3 | **Hidden RDS incompatibilities** (xp_cmdshell, CLR, linked servers, Agent CmdExec/PowerShell steps, Agent alerts/operators, cross-database dependencies, SA-owned objects) | High (we already found one in Task 4) / Medium | Run an automated scan plus a full Agent job inventory. Refactor before migration and deploy the changes on EC2 first, so they are proven before cutover. |
| 4 | **No clean rollback once writes land on RDS** (no log backups out of RDS, no restore to an older version) | Low / High | Hard go/no-go gates before DNS change. Keep the EC2 source in restoring state. Pre-build and test a reverse DMS CDC task. Keep EC2 hosts (stopped, snapshotted) for 14 days. |
| 5 | **Compliance gaps during the move** (PHI in S3 backups, TLS not enforced, audit trail gaps, junior DBAs with new tooling) | Medium / High | SSE-KMS on the bucket, deny non-TLS, 7-day lifecycle on migration backups, then delete them. `rds.force_ssl = 1`. The SQLSERVER_AUDIT option writes to S3 with CloudTrail on. Access goes through least-privilege IAM roles. Every cutover step is in a runbook the juniors run in rehearsal while I watch. |

Smaller risks I'm tracking: time zone mismatch, login SID mismatch (orphaned users), Database Mail and Agent job replication on Multi-AZ (jobs with SSIS steps or Database Mail don't replicate), and the RDS backup window overlapping the nightly ETL.

## 7. Architecture diagram (current state vs target state)

A current-state versus target-state view of this plan, for the live defense. A rendered copy is in `task1_architecture_diagram.png`.

```mermaid
%%{init: {
  "theme": "base",
  "themeVariables": {
    "fontFamily": "Arial, Helvetica, sans-serif",
    "fontSize": "14px",
    "primaryTextColor": "#1B2430",
    "primaryColor": "#EEF3F8",
    "primaryBorderColor": "#2C4A6E",
    "lineColor": "#4A5568",
    "clusterBkg": "#F7F9FC",
    "clusterBorder": "#2C4A6E"
  }
}}%%
block-beta
columns 3

block:CURRENT
  columns 1
  CH["CURRENT STATE"]
  P03["EC2-SQLPROD-03\nSSIS: 14 packages via SQL Agent\nSSRS: 23 clinical operational reports\nReporting replica\nStandard · r5.2xlarge · 800 GB GP2\navg CPU 60%"]
  P01["EC2-SQLPROD-01\nPrimary AG listener\nEnterprise · r5.4xlarge\n2 TB GP3 · avg CPU 45%"]
  P02["EC2-SQLPROD-02\nSecondary, sync replica\nEnterprise · r5.4xlarge\n2 TB GP3 · avg CPU 12%\n(sync AG from SQLPROD-01)"]
end

block:MIG
  columns 1
  MH["MIGRATION METHOD"]
  BKT["S3 bucket                    R5\nSSE-KMS, Block Public Access, deny non-TLS\n\nNative backup/restore + log restores\n(custom log shipping)\nrds_restore_database / rds_restore_log\nwith NORECOVERY, then rds_finish_restore\n\nFriday 18:00: striped full backup\nthen logs every 5 minutes\nCutover: one tail-log backup\n\nCutover RPO 0 (tail-log backup)\nPlanned downtime: 60 minutes or less\n\nSteady state, after Multi-AZ\nAZ failure: RPO 0, RTO 15 min or less\nRegion or logical corruption:\nRPO 5 min, RTO 4 hours"]
end

block:TARGET
  columns 1
  TH["TARGET STATE"]
  ED["Edition: stay on Enterprise for the move\nRDS SQL Server 2022 Enterprise\nLicense Included · Multi-AZ Always On AG\ndb.r7i.4xlarge · gp3\n\nOnline index ops are required by the\nno-exclusive-locks deployment standard\nKeeps the option of a read replica\nChange one variable at a time\nEE still saves about 40% vs today's EC2\nStandard, about 51% or $1,489/mo more,\nis a month 3 or 4 decision"]
  RDS["RDS for SQL Server 2022 Enterprise\nRestore phase: Single-AZ\nAfter cutover step 10: convert to Multi-AZ\n\nR1  R2  R3"]
  HOST["EC2 integration / BI host\nSQL Server 2022 Standard, License Included\nAuto Scaling group of 1\n\nSSIS: all 14 packages, own SQL Agent\nUnchanged except connection managers,\npointed at the RDS endpoint\nSSISDB backed up nightly to S3\n\nSSRS: all 23 reports, same host,\nseparate service account\nReportServer catalog local to this host\nRead-only login to RDS\nSame URLs behind an internal ALB with TLS\nIf report load hurts OLTP: add an EE\nread replica later, not a day-one cost"]
end

block:CUT["Cutover night — planned downtime 60 minutes or less, RPO 0"]:3
  columns 6
  C1["1. Freeze Flyway / Octopus\nDisable SSIS jobs on SQLPROD-03"]
  C2["2. Apps to maintenance page\nKill remaining sessions"]
  C3["3. Tail-log backup\nWITH NORECOVERY on SQLPROD-01"]
  C4["4. Restore the tail log\nrds_finish_restore"]
  C5["5. CHECKDB + row counts\nand checksums on 20 key tables"]
  C6["6. Query Store, update stats\nCompatibility level unchanged"]
  C7["7. DNS CNAME to RDS    R4\nUpdate Octopus strings\nLast easy rollback"]
  C8["8. Smoke tests: 10 workflows\nand 3 of the 23 SSRS reports"]
  C9["9. Open traffic\nWatch 30 minutes"]
  C10["10. Convert to Multi-AZ\nIOPS raised for seeding"]
  C11["11. Re-enable SSIS jobs\npointed at RDS"]
  C12["12. Lower IOPS after\n7 to 14 days"]
end

block:RB
  columns 1
  RBT["ROLLBACK\n\nBefore step 7 (DNS): free rollback.\nRestore EC2 WITH RECOVERY — it was left\nin restoring state at step 3. Point apps\nback and re-enable jobs. About 15 minutes.\n\nAfter traffic opens (step 9): RDS cannot\nship logs back, and a 2022 database cannot\nbe restored to 2016 or 2019. Use the\npre-built reverse DMS CDC task, RDS to EC2,\nkept ready for the first 24 hours.\n\nHard stop triggers, decided in advance:\n• validation mismatch at step 5\n• smoke test failure not fixed in 30 minutes\n• write latency over 20 ms for 15 minutes\n  after IOPS already raised\n• any sign of data corruption"]
end

block:VAL
  columns 1
  VALT["VALIDATION CHECKS\n\nStep 5: rds_task_status SUCCESS,\ndatabase ONLINE, CHECKDB,\ncounts match exactly on 20 tables\n\nStep 7: nslookup from app subnets\nresolves to RDS\n\nStep 8: 10 workflows and 3 reports pass\n\nStep 9: CPU, write latency, disk queue,\nconnection errors, app error rate\nwithin thresholds for 30 minutes\n\nStep 10: instance available,\nrds_get_high_availability_option\nshows Multi-AZ AlwaysOn\n\nStep 11: first SSIS run succeeds"]
end

block:LEG
  columns 1
  LEGT["RISK LEGEND\n\nR1  Storage I/O under-provisioned after\n    cutover — catch-up writes, stats,\n    Multi-AZ seeding, or gp2 burst credits\n    if Terraform left storage_type default.\n    Marker: RDS instance / gp3 storage\n\nR2  Query plan regressions or higher CPU\n    on new hardware and version.\n    Marker: RDS instance\n\nR3  Hidden RDS incompatibilities\n    (xp_cmdshell, CLR, linked servers,\n    Agent CmdExec / PowerShell steps).\n    Marker: RDS instance\n\nR4  No clean rollback once writes land\n    on RDS. Marker: step 7, the DNS gate\n\nR5  Compliance gaps during the move\n    (PHI in S3 backups, TLS, audit trail,\n    new tooling). Marker: S3 bucket"]
end
```

## References
- RDS SQL Server versions and deprecation schedule: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Concepts.General.VersionSupport.html
- Multi-AZ for SQL Server (AG vs DBM by version): https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_SQLServerMultiAZ.html
- Multi-AZ limitations and notes: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_SQLServerMultiAZ.Recommendations.html
- Native backup/restore limits: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Procedural.Importing.html
- Log restore procedures: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Procedural.Importing.Native.Using.html
- AWS blog, custom log shipping to RDS (Multi-AZ after cutover): https://aws.amazon.com/blogs/database/automate-on-premises-or-amazon-ec2-sql-server-to-amazon-rds-for-sql-server-migration-using-custom-log-shipping/
- Unsupported features (log shipping, xp_cmdshell, CLR): https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.Concepts.General.FeatureNonSupport.html
- SQL Server Agent on RDS: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.SQLServer.CommonDBATasks.Agent.html
- SSIS on RDS: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.SQLServer.Options.SSIS.html
- SSRS on RDS limits: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SSRS.Limitations.html
- Read replicas (Enterprise only): https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/SQLServer.ReadReplicas.html
- TDE editions on RDS: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Appendix.SQLServer.Options.TDE.html
- SQL Server 2022 editions and features: https://learn.microsoft.com/en-us/sql/sql-server/editions-and-components-of-sql-server-2022
- Terraform aws_db_instance (storage_type default): https://registry.terraform.io/providers/hashicorp/aws/latest/docs/resources/db_instance
