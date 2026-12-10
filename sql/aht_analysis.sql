/* =============================================================================
   AHT performance and dynamic targets: SQL Server (T-SQL)
   -----------------------------------------------------------------------------
   Steps
     0. Create the table and load data/AHT_data.csv
     1. Dynamic AHT goal per skill (median agent)
     2. Monthly attainment per agent
     3. Monthly limits: IQR outlier fences, mean, standard deviation, control limits
     4. New targets for next month, by performance band
     5. Final output: every daily row with the target that applies to it
     6. Validation: do agents in each band stay there the next month?

   Attainment = goal handling time / actual handling time
     1.00 = exactly on goal, above 1 = faster than goal, below 1 = slower.

   Needs SQL Server 2016 or later (DROP TABLE IF EXISTS).
   sql/aht_analysis_duckdb.sql holds the same logic for DuckDB, which runs
   without a database server.
   ============================================================================= */

-- 0. Create the table and load the data ---------------------------------------
IF DB_ID('AHT_Analysis') IS NULL
    CREATE DATABASE AHT_Analysis;
GO
USE AHT_Analysis;
GO

DROP TABLE IF EXISTS dbo.Fact_AHT;
CREATE TABLE dbo.Fact_AHT (
    MonthName              NVARCHAR(50),
    WeekName               NVARCHAR(50),
    [Date]                 DATE          NOT NULL,
    DateFrom               DATE          NOT NULL,
    DateTo                 DATE          NOT NULL,
    Employee               NVARCHAR(100) NOT NULL,
    SkillID                INT           NOT NULL,
    Calls                  INT           NOT NULL,
    TotalHandlingTime      DECIMAL(18,3) NOT NULL,
    AHT                    DECIMAL(18,3) NOT NULL,
    TotalHandlingTime_Goal DECIMAL(18,2) NOT NULL,
    AHTGOAL                DECIMAL(18,2) NOT NULL
);

-- Dates in the file are month/day/year
SET DATEFORMAT mdy;

-- Change this path to where the CSV is on your machine
BULK INSERT dbo.Fact_AHT
FROM 'C:\path\to\AHT_Analysis_SQL\data\AHT_data.csv'
WITH (
    FIRSTROW        = 2,
    FIELDTERMINATOR = ',',
    ROWTERMINATOR   = '0x0a',    -- the file uses Unix line endings (LF)
    CODEPAGE        = '65001',   -- UTF-8
    TABLOCK
);

ALTER TABLE dbo.Fact_AHT ADD ID_Key INT IDENTITY(1,1) NOT NULL;
ALTER TABLE dbo.Fact_AHT ADD CONSTRAINT PK_Fact_AHT PRIMARY KEY (ID_Key);
-- First day of the row's month, used for every monthly calculation
ALTER TABLE dbo.Fact_AHT ADD MonthStart AS DATEFROMPARTS(YEAR([Date]), MONTH([Date]), 1) PERSISTED;
GO


-- 1. Dynamic AHT goal per skill -------------------------------------------------
-- Each agent's AHT on each skill, then the median agent per skill.
-- The median is a realistic goal: half the agents already beat it, and a few
-- extreme agents can't pull it around the way they would an average.
WITH agent_skill AS (
    SELECT SkillID,
           Employee,
           SUM(TotalHandlingTime) / SUM(Calls) AS AHT
    FROM dbo.Fact_AHT
    GROUP BY SkillID, Employee
),
median_goal AS (
    SELECT DISTINCT
           SkillID,
           PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY AHT) OVER (PARTITION BY SkillID) AS MedianAgentAHT
    FROM agent_skill
),
skill_totals AS (
    SELECT SkillID,
           MAX(AHTGOAL)                                         AS CurrentGoal,
           SUM(TotalHandlingTime) / SUM(Calls)                  AS ActualAHT,
           SUM(TotalHandlingTime_Goal) / SUM(TotalHandlingTime) AS Attainment
    FROM dbo.Fact_AHT
    GROUP BY SkillID
)
SELECT t.SkillID,
       t.CurrentGoal,
       ROUND(t.ActualAHT, 1)      AS ActualAHT,
       ROUND(t.Attainment, 3)     AS Attainment,
       ROUND(m.MedianAgentAHT, 1) AS DynamicGoal
FROM skill_totals t
JOIN median_goal m ON m.SkillID = t.SkillID
ORDER BY t.SkillID;


-- 2. Monthly attainment per agent ----------------------------------------------
-- Totals, not averages of daily AHT, so a 30-call day counts more than a 2-call day.
DROP TABLE IF EXISTS #agent_month;
SELECT MonthStart,
       Employee,
       SUM(Calls)                                           AS Calls,
       SUM(TotalHandlingTime) / SUM(Calls)                  AS AHT,
       SUM(TotalHandlingTime_Goal) / SUM(TotalHandlingTime) AS Attainment
INTO #agent_month
FROM dbo.Fact_AHT
GROUP BY MonthStart, Employee;


-- 3. Monthly limits -------------------------------------------------------------
-- a) IQR fences: agents outside Q1 - 1.5*IQR .. Q3 + 1.5*IQR are outliers.
-- b) Mean and standard deviation of the remaining agents.
-- c) Control limits: mean +/- 2 standard deviations when the 6-sigma spread
--    (VSF) is 1.0 or more, otherwise mean +/- 1 standard deviation.
DROP TABLE IF EXISTS #month_stats;
WITH quartiles AS (
    SELECT DISTINCT
           MonthStart,
           PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY Attainment) OVER (PARTITION BY MonthStart) AS Q1,
           PERCENTILE_CONT(0.75) WITHIN GROUP (ORDER BY Attainment) OVER (PARTITION BY MonthStart) AS Q3
    FROM #agent_month
),
fences AS (
    SELECT MonthStart, Q1, Q3,
           Q1 - 1.5 * (Q3 - Q1) AS LowerFence,
           Q3 + 1.5 * (Q3 - Q1) AS UpperFence
    FROM quartiles
),
moments AS (
    SELECT a.MonthStart,
           COUNT(*)            AS InlierAgents,
           AVG(a.Attainment)   AS MeanATT,
           STDEV(a.Attainment) AS StdDevATT
    FROM #agent_month a
    JOIN fences f ON f.MonthStart = a.MonthStart
    WHERE a.Attainment BETWEEN f.LowerFence AND f.UpperFence
    GROUP BY a.MonthStart
)
SELECT f.MonthStart,
       f.Q1, f.Q3, f.LowerFence, f.UpperFence,
       m.InlierAgents,
       m.MeanATT,
       m.StdDevATT,
       6 * m.StdDevATT AS VSF,
       m.MeanATT - CASE WHEN 6 * m.StdDevATT >= 1 THEN 2 ELSE 1 END * m.StdDevATT AS LCL,
       m.MeanATT + CASE WHEN 6 * m.StdDevATT >= 1 THEN 2 ELSE 1 END * m.StdDevATT AS UCL
INTO #month_stats
FROM moments m
JOIN fences f ON f.MonthStart = m.MonthStart;

SELECT * FROM #month_stats ORDER BY MonthStart;


-- 4. New targets for next month -------------------------------------------------
-- Every agent is placed in a band by this month's attainment. The further
-- behind, the bigger the required AHT reduction, but always capped so the
-- target stays reachable. Outliers are left out of the limits in step 3, but
-- still get a target here. Targets apply to the FOLLOWING month.
DROP TABLE IF EXISTS #agent_targets;
WITH banded AS (
    SELECT a.*,
           CASE
               WHEN a.Attainment > 0.95       THEN 'On target'
               WHEN a.Attainment <= s.LCL     THEN 'Far below'
               WHEN a.Attainment <= s.MeanATT THEN 'Below average'
               ELSE                                'Above average'
           END AS Band,
           CASE
               WHEN a.Attainment > 0.95 THEN NULL
               WHEN a.Attainment <= s.LCL THEN
                   CASE WHEN s.MeanATT - a.Attainment >= 0.30 THEN 0.30
                        ELSE s.MeanATT - a.Attainment END
               WHEN a.Attainment <= s.MeanATT THEN
                   CASE WHEN (1 - s.MeanATT) / 2 + (s.MeanATT - a.Attainment) >= 0.15 THEN 0.15
                        ELSE (1 - s.MeanATT) / 2 + (s.MeanATT - a.Attainment) END
               ELSE
                   CASE WHEN 1 - a.Attainment >= 0.05 THEN 0.05
                        ELSE 1 - a.Attainment END
           END AS TargetReduction
    FROM #agent_month a
    JOIN #month_stats s ON s.MonthStart = a.MonthStart
)
SELECT MonthStart                     AS BasedOnMonth,
       DATEADD(MONTH, 1, MonthStart)  AS AppliesToMonth,
       Employee,
       Calls,
       AHT,
       Attainment,
       Band,
       TargetReduction,
       (1 - TargetReduction) * AHT    AS NewTargetAHT,
       DENSE_RANK() OVER (PARTITION BY MonthStart ORDER BY Attainment) AS Reverse_PerformanceRank
INTO #agent_targets
FROM banded;


-- 5. Final output: every daily row with the target that applies to it --------
-- One target per agent per month, so this join never duplicates rows.
SELECT f.[Date],
       f.Employee,
       f.SkillID,
       f.Calls,
       f.TotalHandlingTime,
       f.AHT,
       f.TotalHandlingTime_Goal,
       f.AHTGOAL,
       t.Band,
       t.Reverse_PerformanceRank,
       t.NewTargetAHT,
       t.TargetReduction
FROM dbo.Fact_AHT f
LEFT JOIN #agent_targets t
       ON t.Employee = f.Employee
      AND t.AppliesToMonth = f.MonthStart
ORDER BY f.[Date], f.Employee;


-- 6. Validation: do agents in each band stay there? -----------------------------
-- If the bands measured lasting skill, agents flagged "Far below" would still be
-- behind the next month. Compare each band's attainment this month and next.
-- October 2024 holds only 4 days of data, so it is left out of this check.
SELECT t.Band,
       COUNT(*)                                                 AS AgentMonths,
       ROUND(AVG(t.Attainment), 3)                              AS AttainmentThisMonth,
       ROUND(AVG(n.Attainment), 3)                              AS AttainmentNextMonth,
       ROUND(AVG(n.Attainment) - AVG(t.Attainment), 3)          AS Change,
       ROUND(AVG(CASE WHEN n.Band = t.Band THEN 1.0 ELSE 0 END), 2) AS ShareSameBandNextMonth
FROM #agent_targets t
JOIN #agent_targets n
  ON n.Employee = t.Employee
 AND n.BasedOnMonth = t.AppliesToMonth
WHERE t.AppliesToMonth < '2024-10-01'
GROUP BY t.Band
ORDER BY AttainmentThisMonth;
