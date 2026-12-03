# Runbook: Investigate and Resolve High CPU on RDS for SQL Server (No OS Access)

Owner: DBA Team (author: Moses Efretuei) | Audience: SQL Server DBAs new to AWS | Last reviewed: Dec 2026

> **Why I chose this runbook (B):**
> - High CPU is the incident juniors will hit most often.
> - It's where the jump from on-prem to RDS hurts most: no RDP, no Task Manager, no PerfMon, no sysadmin.
> - Most of the fix is SQL Server skill they already have: DMVs, Query Store, plans, indexes and statistics. The runbook teaches the AWS layer around those skills.
> - Point-in-time restore (A) and parameter group reboots (C) are mostly console procedures. This one teaches judgment.

---

## 0. What's different on RDS (read once)

| On-prem habit | On RDS |
|---|---|
| RDP to the box, Task Manager, PerfMon | **No OS access.** Use **CloudWatch** (host metrics), **CloudWatch Database Insights** (top SQL, waits; this replaced the Performance Insights console on Jul 31, 2026) and **Enhanced Monitoring** (per-process OS view). |
| sysadmin | You get the **master user**: it has VIEW SERVER STATE, ALTER SERVER STATE, ALTER ANY CONNECTION and processadmin. That's enough for every DMV and KILL in this runbook. |
| sp_configure for MAXDOP / cost threshold | Changed in the **DB parameter group** (escalation only, see section 6) |
| Restart the service | Never as a first step. Reboot on RDS = outage or failover. Escalation only. |
| Is it the SQL process or something else? | On RDS, almost everything on the box is SQL Server. Enhanced Monitoring's process list confirms it. |

**Access you need before your first on-call:**
- Console sign-in through SSO with the `dba-oncall` role, region **us-east-1**.
- AWS CLI v2 configured: `aws sso login --profile prod-dba`.
- SSMS connection to the instance endpoint with your own SQL login (TLS on). Never use the master login for routine work.

Variables used below (replace with the real instance):

```bash
export AWS_PROFILE=prod-dba
export AWS_REGION=us-east-1
export DB=pro-scheduling-rds-01
```

---

## 1. Confirm it's real and how bad it is (first 5 minutes)

**Console**
1. Open the AWS Console, search **RDS**, then choose **Databases** and click the instance name.
2. Check the **Status** (should be `Available`) and the **Class** (for example db.r7i.4xlarge = 8 vCPUs).
3. Open the **Monitoring** tab. Look at **CPU utilization** for the last 3 hours, and also check:
   - **DB connections**: did they spike? That points to a retry storm.
   - **Write/Read IOPS** and **Write latency**: is it really CPU, or storage?
4. Open the **Logs & events** tab and check **Recent events**. A failover, a modification or a maintenance action changes everything that follows.

**CLI**

```bash
# Status, class, Multi-AZ, vCPU settings
aws rds describe-db-instances --db-instance-identifier "$DB" \
  --query 'DBInstances[0].{Status:DBInstanceStatus,Class:DBInstanceClass,MultiAZ:MultiAZ,CPU:ProcessorFeatures,ResourceId:DbiResourceId}'

# CPU, 1-minute average and max, last 3 hours
aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name CPUUtilization \
  --dimensions Name=DBInstanceIdentifier,Value="$DB" \
  --start-time "$(date -u -d '-3 hours' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
  --period 60 --statistics Average Maximum --output table

# Recent RDS events (failover, modification, maintenance), last 3 hours
aws rds describe-events --source-type db-instance --source-identifier "$DB" --duration 180
```

**Decide:** CPU above 90% for 15 minutes or more with user impact (app errors, timeouts) means you're in an incident. Post in `#dbre-alerts-production` (template in section 7) and keep going.

---

## 2. Find what is using the CPU (minutes 5 to 15)

**Console (Database Insights)**
1. Go to **CloudWatch**, then **Insights**, then **Database Insights**, and pick the instance.
2. In the **DB load** chart, slice by **Waits**.
   - Mostly **CPU** means real CPU work.
   - Mostly **SOS_SCHEDULER_YIELD** means CPU pressure.
   - **CXPACKET/CXCONSUMER** means heavy parallelism.
3. Switch the slice to **SQL**. The top 1 to 3 statements usually explain the whole spike. Copy their text.

**CLI (same data through the Performance Insights API, which still exists)**

```bash
RID=$(aws rds describe-db-instances --db-instance-identifier "$DB" --query 'DBInstances[0].DbiResourceId' --output text)
aws pi get-resource-metrics --service-type RDS --identifier "$RID" \
  --start-time "$(date -u -d '-1 hour' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" --period-in-seconds 60 \
  --metric-queries '[{"Metric":"db.load.avg","GroupBy":{"Group":"db.sql_tokenized","Limit":5}}]'
```

**T-SQL (SSMS, connected to the instance)**

```sql
-- What is running right now, heaviest CPU first
SELECT TOP (20)
    r.session_id,
    s.login_name,
    s.host_name,
    s.program_name,
    r.status,
    r.cpu_time,
    r.total_elapsed_time,
    r.wait_type,
    r.blocking_session_id,
    DB_NAME(r.database_id) AS database_name,
    SUBSTRING(t.text, (r.statement_start_offset / 2) + 1,
        ((CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE r.statement_end_offset END
          - r.statement_start_offset) / 2) + 1) AS running_statement
FROM sys.dm_exec_requests AS r
INNER JOIN sys.dm_exec_sessions AS s ON r.session_id = s.session_id
CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE s.is_user_process = 1
ORDER BY r.cpu_time DESC;

-- Heaviest CPU queries in the last hour, from Query Store (run in the affected database)
SELECT TOP (10)
    q.query_id,
    p.plan_id,
    SUM(rs.count_executions) AS executions,
    SUM(rs.avg_cpu_time * rs.count_executions) / 1000 AS total_cpu_ms,
    MAX(qt.query_sql_text) AS query_text
FROM sys.query_store_runtime_stats AS rs
INNER JOIN sys.query_store_runtime_stats_interval AS i ON rs.runtime_stats_interval_id = i.runtime_stats_interval_id
INNER JOIN sys.query_store_plan AS p ON rs.plan_id = p.plan_id
INNER JOIN sys.query_store_query AS q ON p.query_id = q.query_id
INNER JOIN sys.query_store_query_text AS qt ON q.query_text_id = qt.query_text_id
WHERE i.start_time >= DATEADD(HOUR, -1, SYSUTCDATETIME())
GROUP BY q.query_id, p.plan_id
ORDER BY total_cpu_ms DESC;
```

**Read the result. It's almost always one of these:**

| Pattern | What you see | Likely cause |
|---|---|---|
| A. One query, new plan | Query Store shows the same `query_id` with a new `plan_id` and much higher CPU | Plan regression (parameter sniffing, stats update, compatibility change) |
| B. One query, same plan, many more executions | Executions jumped | App change, retry loop, or batch job running at the wrong time |
| C. Many queries, all slower | Broad CPU load, high SOS_SCHEDULER_YIELD | Instance undersized, or a scan-heavy job (ETL, report) |
| D. Parallelism storm | CXPACKET/CXCONSUMER dominant, many workers per request | MAXDOP or cost threshold too loose for this workload |
| E. Blocking pile-up | Many requests with `blocking_session_id` set, CPU from spinning | One long transaction holding locks |

---

## 3. Fix (least risky first)

| Pattern | Action | Who |
|---|---|---|
| A | Force the last good plan from Query Store: `EXEC sys.sp_query_store_force_plan @query_id = <q>, @plan_id = <good_plan>;` Then open a ticket for a permanent fix (index, query rewrite). | On-call DBA |
| A (no good plan in QS) | `EXEC sys.sp_recompile N'dbo.<ProcName>';` if it's a procedure. If statistics are stale: `UPDATE STATISTICS dbo.<Table> WITH SAMPLE 25 PERCENT;` (outside peak if the table is large) | On-call DBA |
| B | Tell the app team the exact query, the execution count and the caller (`host_name`, `program_name`). Don't kill app sessions they're about to retry. | On-call DBA + app lead |
| C (job running) | Stop or postpone the job with its owner. For an SSIS package on the integration host, stop it in the SSIS catalog. | On-call DBA |
| E | Find the head blocker, confirm with its owner, then `KILL <session_id>;`. **Check first with `sys.dm_tran_active_transactions`:** killing a large writer triggers a rollback that can take as long as the work did. | On-call DBA, after a second opinion if the session has written for more than 10 minutes |
| C or D (sustained, no single cause) | **Escalate** (section 6): parameter group change or instance class change | Senior DBA + change approval |

**Never as a first move:** reboot, failover, clearing the whole plan cache (`DBCC FREEPROCCACHE` with no argument), or changing the instance class. Each of these destroys the evidence you need and causes its own outage.

---

## 4. What can go wrong (and how to recover)

| Failure | Recovery |
|---|---|
| Forced plan makes another parameter value slower | `EXEC sys.sp_query_store_unforce_plan @query_id = <q>, @plan_id = <p>;` and pick a different plan, or leave it unforced and escalate |
| `KILL` on a big transaction starts a long rollback, CPU stays high | Don't kill it again or reboot (the rollback has to finish anyway). Track progress with `KILL <id> WITH STATUSONLY;` and tell the bridge the ETA. |
| `UPDATE STATISTICS` on a huge table adds load during the incident | Cancel it (it holds no long locks), then run it with a smaller sample after peak |
| Database Insights shows nothing | It may not be enabled on the instance. Use the DMVs in section 2. Then open a ticket to enable it in Terraform (`performance_insights_enabled`, `database_insights_mode`). |
| CloudWatch lags behind what users see | CloudWatch data can trail by a few minutes. Trust the DMVs for "right now". |
| Someone rebooted or failed over anyway | Check `describe-events`. After failover, the cache is cold, so CPU runs high for 10 to 30 minutes as plans recompile. Don't chase that as a new problem unless it doesn't settle. |
| You lose SSMS access (login fails during the incident) | Use the break-glass process: get the master user secret from Secrets Manager under the documented break-glass approval, and log the access in the incident channel |

---

## 5. Validate it worked

Check in this order:
1. **The top statement is gone or cheaper.** Rerun the first DMV query. The offending session or plan is no longer at the top.
2. **CPU trend.** The CloudWatch CPU 1-minute average drops below 70% and stays there for 15 minutes:
   ```bash
   aws cloudwatch get-metric-statistics --namespace AWS/RDS --metric-name CPUUtilization \
     --dimensions Name=DBInstanceIdentifier,Value="$DB" \
     --start-time "$(date -u -d '-20 minutes' +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
     --period 60 --statistics Average --output table
   ```
3. **Waits normal.** In Database Insights, DB load drops below the vCPU line (8 on db.r7i.4xlarge), and SOS_SCHEDULER_YIELD is no longer dominant.
4. **User side.** The app team confirms timeouts and errors have stopped, and the Datadog CPU monitor is back to OK.
5. **Record.** Write the query_id, plan_id, the action taken and the times into the incident ticket. If you forced a plan, open the follow-up ticket for a permanent fix within 1 business day.

---

## 6. When to escalate (decision tree)

```text
CPU >= 90% for 15+ min?
├── No  → Watch. Note it in the channel. Done.
└── Yes → User impact (errors/timeouts) or Multi-AZ sync lag alert?
          ├── Yes → Page senior DBA NOW, keep investigating in parallel.
          └── No  → Continue below.
                    │
                    Found a single query/session cause within 15 min?
                    ├── Yes → Apply section 3 fix.
                    │         └── CPU < 70% within 15 min after the fix?
                    │               ├── Yes → Validate (section 5). Done.
                    │               └── No  → Escalate to senior DBA.
                    └── No  → Escalate to senior DBA.

Always escalate immediately (do not try alone) if:
  • The fix would be a reboot, failover, parameter group change, or instance class change
  • You want to KILL a session that has been writing for > 10 minutes
  • Storage metrics are also bad (write latency > 20 ms, IOPS at provisioned limit): this may be I/O, not CPU
  • Any data loss, corruption (error 823/824/825 in the error log), or security concern
  • 30 minutes in with no clear cause

Senior DBA options (with change approval):
  • Parameter group: max degree of parallelism / cost threshold for parallelism (dynamic, no reboot)
  • Instance class change: aws rds modify-db-instance --db-instance-identifier "$DB" \
      --db-instance-class db.r7i.8xlarge --apply-immediately
    (Multi-AZ: RDS changes the standby first, then fails over. Expect a short outage of about a failover.
     Check the license cost first: vCPUs drive cost.)
```

Error log check without OS access:

```bash
aws rds describe-db-log-files --db-instance-identifier "$DB"
aws rds download-db-log-file-portion --db-instance-identifier "$DB" --log-file-name log/ERROR --output text | tail -100
```

---

## 7. Communication template (Slack `#dbre-alerts-production`)

```text
:large_orange_circle: INVESTIGATING | High CPU on <instance> since <HH:MM UTC> (<value>%).
Impact: <none seen / app timeouts on X>.
Current lead: <query/job/pattern>. Next update in 15 min. Owner: <name>.
```

On resolution:

```text
:large_green_circle: RESOLVED | CPU back to <value>% at <HH:MM UTC>.
Cause: <one line>. Fix: <one line>. Follow-up ticket: <link>.
```

## References
- Monitoring with Database Insights: https://docs.aws.amazon.com/AmazonCloudWatch/latest/monitoring/Database-Insights.html
- RDS metrics in CloudWatch: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-metrics.html
- Master user privileges on RDS SQL Server: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.MasterAccounts.html
- Multi-AZ behavior during modifications and reboots: https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_SQLServerMultiAZ.Recommendations.html
- Query Store plan forcing: https://learn.microsoft.com/en-us/sql/relational-databases/system-stored-procedures/sp-query-store-force-plan-transact-sql
