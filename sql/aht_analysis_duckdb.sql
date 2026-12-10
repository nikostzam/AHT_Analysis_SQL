-- =============================================================================
-- AHT dynamic targets: DuckDB version
-- -----------------------------------------------------------------------------
-- The same logic as sql/aht_analysis.sql (SQL Server), written for DuckDB so
-- it runs on the CSV with no database server:
--
--     pip install duckdb
--     duckdb < sql/aht_analysis_duckdb.sql        (run from the repository root)
--
-- or run `python run_analysis.py`, which also saves the results and charts.
--
-- Attainment = goal handling time / actual handling time
--   1.00 = exactly on goal, above 1 = faster than goal, below 1 = slower.
-- =============================================================================

-- 0. Load the data ------------------------------------------------------------
CREATE OR REPLACE TABLE fact_aht AS
SELECT *,
       CAST(date_trunc('month', "Date") AS DATE) AS MonthStart
FROM read_csv('data/AHT_data.csv', header = true, dateformat = '%m/%d/%Y');


-- 1. Dynamic AHT goal per skill -------------------------------------------------
-- Each agent's AHT on each skill, then the median agent per skill.
-- The median is a realistic goal: half the agents already beat it, and a few
-- extreme agents can't pull it around the way they would an average.
CREATE OR REPLACE TABLE skill_goals AS
WITH agent_skill AS (
    SELECT SkillID,
           Employee,
           SUM(TotalHandlingTime) / SUM(Calls) AS AHT
    FROM fact_aht
    GROUP BY SkillID, Employee
),
median_goal AS (
    SELECT SkillID,
           quantile_cont(AHT, 0.5) AS MedianAgentAHT
    FROM agent_skill
    GROUP BY SkillID
),
skill_totals AS (
    SELECT SkillID,
           MAX(AHTGOAL)                                         AS CurrentGoal,
           SUM(TotalHandlingTime) / SUM(Calls)                  AS ActualAHT,
           SUM(TotalHandlingTime_Goal) / SUM(TotalHandlingTime) AS Attainment
    FROM fact_aht
    GROUP BY SkillID
)
SELECT t.SkillID,
       t.CurrentGoal,
       ROUND(t.ActualAHT, 1)      AS ActualAHT,
       ROUND(t.Attainment, 3)     AS Attainment,
       ROUND(m.MedianAgentAHT, 1) AS DynamicGoal
FROM skill_totals t
JOIN median_goal m USING (SkillID)
ORDER BY t.SkillID;


-- 2. Monthly attainment per agent ----------------------------------------------
-- Totals, not averages of daily AHT, so a 30-call day counts more than a 2-call day.
CREATE OR REPLACE TABLE agent_month AS
SELECT MonthStart,
       Employee,
       SUM(Calls)                                        AS Calls,
       SUM(TotalHandlingTime) / SUM(Calls)               AS AHT,
       SUM(TotalHandlingTime_Goal) / SUM(Calls)          AS GoalAHT,
       SUM(TotalHandlingTime_Goal) / SUM(TotalHandlingTime) AS Attainment
FROM fact_aht
GROUP BY MonthStart, Employee;


-- 3. Monthly limits -------------------------------------------------------------
-- a) IQR fences: agents outside Q1 - 1.5*IQR .. Q3 + 1.5*IQR are outliers.
-- b) Mean and standard deviation of the remaining agents.
-- c) Control limits: mean +/- 2 standard deviations when the 6-sigma spread
--    (VSF) is 1.0 or more, otherwise mean +/- 1 standard deviation.
CREATE OR REPLACE TABLE month_stats AS
WITH fences AS (
    SELECT MonthStart,
           quantile_cont(Attainment, 0.25) AS Q1,
           quantile_cont(Attainment, 0.75) AS Q3
    FROM agent_month
    GROUP BY MonthStart
),
inliers AS (
    SELECT a.*
    FROM agent_month a
    JOIN fences f USING (MonthStart)
    WHERE a.Attainment BETWEEN f.Q1 - 1.5 * (f.Q3 - f.Q1)
                           AND f.Q3 + 1.5 * (f.Q3 - f.Q1)
),
moments AS (
    SELECT MonthStart,
           COUNT(*)                AS Agents,
           AVG(Attainment)         AS MeanATT,
           STDDEV_SAMP(Attainment) AS StdDevATT
    FROM inliers
    GROUP BY MonthStart
)
SELECT m.MonthStart,
       f.Q1,
       f.Q3,
       f.Q1 - 1.5 * (f.Q3 - f.Q1)                        AS LowerFence,
       f.Q3 + 1.5 * (f.Q3 - f.Q1)                        AS UpperFence,
       m.Agents                                          AS InlierAgents,
       m.MeanATT,
       m.StdDevATT,
       6 * m.StdDevATT                                   AS VSF,
       m.MeanATT - CASE WHEN 6 * m.StdDevATT >= 1 THEN 2 ELSE 1 END * m.StdDevATT AS LCL,
       m.MeanATT + CASE WHEN 6 * m.StdDevATT >= 1 THEN 2 ELSE 1 END * m.StdDevATT AS UCL
FROM moments m
JOIN fences f USING (MonthStart);


-- 4. New targets for next month -------------------------------------------------
-- Every agent is placed in a band by this month's attainment. The further
-- behind, the bigger the required AHT reduction, but always capped so the
-- target stays reachable. Targets apply to the FOLLOWING month.
CREATE OR REPLACE TABLE agent_targets AS
WITH banded AS (
    SELECT a.*,
           s.MeanATT,
           s.LCL,
           CASE
               WHEN a.Attainment > 0.95       THEN 'On target'
               WHEN a.Attainment <= s.LCL     THEN 'Far below'
               WHEN a.Attainment <= s.MeanATT THEN 'Below average'
               ELSE                                'Above average'
           END AS Band,
           CASE
               WHEN a.Attainment > 0.95       THEN NULL
               WHEN a.Attainment <= s.LCL     THEN LEAST(0.30, s.MeanATT - a.Attainment)
               WHEN a.Attainment <= s.MeanATT THEN LEAST(0.15, (1 - s.MeanATT) / 2 + (s.MeanATT - a.Attainment))
               ELSE                                LEAST(0.05, 1 - a.Attainment)
           END AS TargetReduction
    FROM agent_month a
    JOIN month_stats s USING (MonthStart)
)
SELECT MonthStart                                         AS BasedOnMonth,
       CAST(MonthStart + INTERVAL 1 MONTH AS DATE)        AS AppliesToMonth,
       Employee,
       Calls,
       AHT,
       Attainment,
       Band,
       TargetReduction,
       (1 - TargetReduction) * AHT                        AS NewTargetAHT,
       DENSE_RANK() OVER (PARTITION BY MonthStart ORDER BY Attainment) AS Reverse_PerformanceRank
FROM banded;


-- 5. Final output: every daily row with the target that applies to it --------
-- One target per agent per month, so this join never duplicates rows.
CREATE OR REPLACE TABLE fact_aht_with_targets AS
SELECT f."Date",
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
FROM fact_aht f
LEFT JOIN agent_targets t
       ON t.Employee = f.Employee
      AND t.AppliesToMonth = f.MonthStart;


-- 6. Validation: do agents in each band stay there? -----------------------------
-- If the bands measured lasting skill, agents flagged "Far below" would still be
-- behind the next month. Compare each band's attainment this month and next.
-- October 2024 holds only 4 days of data, so it is left out of this check.
CREATE OR REPLACE TABLE band_follow_up AS
SELECT t.Band,
       COUNT(*)                                           AS AgentMonths,
       ROUND(AVG(t.Attainment), 3)                        AS AttainmentThisMonth,
       ROUND(AVG(n.Attainment), 3)                        AS AttainmentNextMonth,
       ROUND(AVG(n.Attainment) - AVG(t.Attainment), 3)    AS Change,
       ROUND(AVG(CASE WHEN n.Band = t.Band THEN 1.0 ELSE 0 END), 2) AS ShareSameBandNextMonth
FROM agent_targets t
JOIN agent_targets n
  ON n.Employee = t.Employee
 AND n.BasedOnMonth = t.AppliesToMonth
WHERE t.AppliesToMonth < DATE '2024-10-01'
GROUP BY t.Band
ORDER BY AttainmentThisMonth;


-- Show the summary tables
SELECT * FROM skill_goals;
SELECT strftime(MonthStart, '%Y-%m') AS Month, InlierAgents,
       ROUND(MeanATT, 3) AS MeanATT, ROUND(StdDevATT, 3) AS StdDevATT,
       ROUND(LCL, 3) AS LCL, ROUND(UCL, 3) AS UCL
FROM month_stats ORDER BY MonthStart;
SELECT * FROM band_follow_up;
