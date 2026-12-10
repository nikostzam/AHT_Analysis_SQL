# Call-center AHT: dynamic targets and what they really measure

**SQL project.** A SQL Server pipeline that sets fair Average Handling Time (AHT) goals per skill and gives each agent a personal target for next month, using IQR outlier removal and Six Sigma control limits. A final validation step then tests whether those targets point at real performance differences.

**Tools:** SQL Server (T-SQL) · DuckDB · window functions · `PERCENTILE_CONT` · CTEs · Python for charts

---

## Key findings

Sample dataset: 20,000 daily records for 100 agents across 5 skills, January to October 2024.

1. **The goals, not the agents, explain the gap.** Every skill takes about 450 seconds per call, but the goals range from 300 to 500 seconds. Attainment runs from 0.67 on skill 128 to 1.10 on skill 43, purely because of which goal applies. Overall attainment is 0.89.
2. **Median-based goals would fix it.** The dynamic goal (the median agent's AHT per skill) comes out at 449–453 seconds for every skill, which puts every skill at about 1.00 attainment.
3. **Monthly bands mostly measure luck.** Agents flagged "far below" average 0.80 attainment, then 0.90 the next month, before any new target takes effect. "On target" agents fall from 0.99 to 0.89. Only 13% of "far below" agents are still far below a month later, less than the 16% you'd expect by chance, and 82 of the 100 agents are flagged "far below" at least once.

![Goals vs actual AHT per skill](results/1_goals_vs_actual.png)

## Recommendation

1. **Reset the skill goals first.** Use the median agent's AHT per skill (step 1 of the pipeline). This removes the biggest source of unfair attainment differences at no cost.
2. **Don't set individual targets from a single month.** Month-to-month changes are dominated by random variation (regression to the mean), so a target system would take credit for improvements that happen anyway and penalise agents for bad luck.
3. **Only coach agents who are behind repeatedly**, for example below the control limit in 2 of the last 3 months, and re-run the validation step (step 6) after each change.

## How the method works

![Monthly bands](results/2_monthly_bands.png)

| Step | What it does | SQL techniques |
|---|---|---|
| 1. Dynamic goal per skill | Each agent's AHT per skill, then the median agent per skill | `PERCENTILE_CONT(0.5)` window function |
| 2. Monthly attainment | Goal time ÷ actual time per agent per month, from totals so busy days count more | `GROUP BY`, a computed `MonthStart` column |
| 3. Monthly limits | IQR fences remove outliers, then mean, standard deviation and control limits (±2σ if the 6σ spread ≥ 1, otherwise ±1σ) | `PERCENTILE_CONT(0.25/0.75)`, `STDEV`, CTEs |
| 4. Next month's targets | Bands: on target (> 0.95, no change), above average (−5% max), below average (−15% max), far below the lower control limit (−30% max) | `CASE`, `DENSE_RANK()`, `DATEADD` |
| 5. Final output | Every daily row with the target that applies that month | `LEFT JOIN` on agent and month |
| 6. Validation | Each band's attainment this month vs. next month | Self-join on agent and following month |

Attainment = goal handling time ÷ actual handling time. 1.00 is exactly on goal; above 1 is faster than goal.

![Regression to the mean](results/3_regression_to_mean.png)

## Repository

```
sql/aht_analysis.sql          SQL Server version: the full pipeline, steps 0–6
sql/aht_analysis_duckdb.sql   the same logic for DuckDB (runs with no database server)
run_analysis.py               runs the DuckDB version, saves results/ and the charts
data/AHT_data.csv             the sample dataset
results/                      output tables (CSV) and charts (PNG)
```

## Run it

**Quickest, no database needed:**

```bash
pip install -r requirements.txt
python run_analysis.py
```

**SQL Server:** open `sql/aht_analysis.sql` in SQL Server Management Studio or Azure Data Studio, change the file path in the `BULK INSERT` statement to where `data/AHT_data.csv` is, and run it. Needs SQL Server 2016 or later.

## Notes

- October 2024 has only 4 days of data. Its limits are noisy and it is left out of the validation step.
- The dataset is a sample; findings describe this sample, and the validation step is the part worth re-running on any real data.
- A companion project repeats the analysis in Python with pandas: [AHT-Analysis-with-Python-Pandas](https://github.com/nikostzam/AHT-Analysis-with-Python-Pandas).
