"""
Run the AHT analysis and draw the charts.

    pip install -r requirements.txt
    python run_analysis.py

Runs sql/aht_analysis_duckdb.sql against data/AHT_data.csv with DuckDB
(no database server needed), saves the result tables to results/*.csv and
the charts to results/*.png.
"""

from pathlib import Path

import duckdb
import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import numpy as np

ROOT = Path(__file__).parent
RESULTS = ROOT / "results"
RESULTS.mkdir(exist_ok=True)

# Chart style: one accent colour, quiet greys, red only for "far below"
BLUE, RED, GREY, INK, SOFT = "#257de0", "#ec4647", "#b5b5b5", "#191919", "#666666"
plt.rcParams.update({
    "font.size": 11, "axes.edgecolor": "#cccccc", "axes.labelcolor": SOFT,
    "xtick.color": SOFT, "ytick.color": SOFT, "axes.spines.top": False,
    "axes.spines.right": False, "axes.titlesize": 14, "axes.titleweight": "bold",
    "axes.titlelocation": "left", "axes.titlepad": 14, "text.color": INK,
})


def run_sql(con):
    """Run every statement in the SQL file, in order."""
    sql = (ROOT / "sql" / "aht_analysis_duckdb.sql").read_text()
    for statement in sql.split(";"):
        if statement.strip() and "CREATE" in statement:
            con.execute(statement).fetchall()


def subtitle(ax, text):
    ax.text(0, 1.02, text, transform=ax.transAxes, color=SOFT, fontsize=10.5, va="bottom")


def chart_goals(skills):
    """Dumbbell: current goal vs actual AHT per skill."""
    fig, ax = plt.subplots(figsize=(9, 4.2))
    y = np.arange(len(skills))[::-1]
    for yi, (_, r) in zip(y, skills.iterrows()):
        ax.plot([r.CurrentGoal, r.ActualAHT], [yi, yi], color=GREY, lw=2, zorder=1)
    ax.scatter(skills.CurrentGoal, y, s=70, color="white", edgecolor=INK, lw=1.6, zorder=2, label="Current goal")
    ax.scatter(skills.ActualAHT, y, s=70, color=BLUE, zorder=3, label="Actual AHT")
    for yi, (_, r) in zip(y, skills.iterrows()):
        colour = RED if r.Attainment < 0.85 else INK
        ax.text(560, yi, f"{r.Attainment:.2f}", va="center", ha="right", color=colour, fontweight="bold")
    ax.text(560, y.max() + 0.75, "Attainment", ha="right", color=SOFT, fontsize=10)
    ax.set_yticks(y, [f"Skill {s}" for s in skills.SkillID])
    ax.set_xlim(270, 565)
    ax.set_ylim(-0.6, y.max() + 1.1)
    ax.set_xlabel("Average handling time (seconds)")
    ax.grid(axis="x", color="#eeeeee")
    ax.set_axisbelow(True)
    ax.legend(loc="upper left", frameon=False, ncol=1)
    ax.set_title("Every skill takes about 450 seconds, but the goals range from 300 to 500", pad=30)
    subtitle(ax, "So attainment depends on which skill an agent is given, not on how well they work")
    fig.tight_layout()
    fig.savefig(RESULTS / "1_goals_vs_actual.png", dpi=150)
    plt.close(fig)


def chart_limits(agent_month, stats):
    """Each agent's monthly attainment, with the mean and control limits."""
    months = stats.MonthStart.tolist()[:-1]          # leave out partial October
    fig, ax = plt.subplots(figsize=(10, 4.8))
    rng = np.random.default_rng(1)
    for i, m in enumerate(months):
        s = stats[stats.MonthStart == m].iloc[0]
        vals = agent_month[agent_month.MonthStart == m].Attainment.to_numpy()
        x = i + rng.uniform(-0.28, 0.28, len(vals))
        colours = np.where(vals <= s.LCL, RED, np.where(vals > 0.95, BLUE, GREY))
        ax.scatter(x, vals, s=14, color=colours, alpha=0.85, lw=0, zorder=2)
        ax.plot([i - 0.38, i + 0.38], [s.MeanATT] * 2, color=INK, lw=2, zorder=3)
        ax.plot([i - 0.38, i + 0.38], [s.LCL] * 2, color=RED, lw=1.2, ls=(0, (3, 2)), zorder=3)
    last = len(months) - 1
    ax.plot([-0.45, last + 0.4], [0.95, 0.95], color=BLUE, lw=1, ls=(0, (3, 2)), zorder=1)
    ax.text(last + 0.5, 0.95, "0.95: no new target", color=BLUE, va="center", fontsize=10)
    ax.text(last + 0.5, stats.MeanATT.iloc[last], "Monthly mean", color=INK, va="center", fontsize=10)
    ax.text(last + 0.5, stats.LCL.iloc[last], "Lower control limit", color=RED, va="center", fontsize=10)
    ax.set_xticks(range(len(months)), [m.strftime("%b") for m in months])
    ax.set_xlim(-0.6, last + 2.6)
    ax.set_ylabel("Agent's attainment that month")
    ax.grid(axis="y", color="#eeeeee")
    ax.set_axisbelow(True)
    ax.set_title("Each month, the method splits 100 agents into bands", pad=30)
    subtitle(ax, "One dot per agent per month, Jan–Sep 2024. Red = far below (biggest target cut), blue = on target")
    fig.tight_layout()
    fig.savefig(RESULTS / "2_monthly_bands.png", dpi=150)
    plt.close(fig)


def chart_follow_up(follow):
    """Slope chart: each band's attainment this month and next month."""
    fig, ax = plt.subplots(figsize=(8, 5))
    for _, r in follow.iterrows():
        colour = RED if r.Band == "Far below" else BLUE if r.Band == "On target" else GREY
        ax.plot([0, 1], [r.AttainmentThisMonth, r.AttainmentNextMonth], color=colour, lw=2.4, marker="o", ms=8)
        ax.text(-0.04, r.AttainmentThisMonth, f"{r.Band}  {r.AttainmentThisMonth:.2f}", ha="right", va="center")
        sign = "+" if r.Change >= 0 else "−"
        ax.text(1.04, r.AttainmentNextMonth + {"Far below": 0.015, "Below average": 0.005,
                                               "Above average": -0.005, "On target": -0.015}[r.Band],
                f"{r.AttainmentNextMonth:.2f} ({sign}{abs(r.Change):.2f})  {r.Band.lower()}", va="center", color=colour if colour != GREY else INK)
    ax.set_xticks([0, 1], ["Month flagged", "Next month"])
    ax.set_xlim(-0.75, 1.9)
    ax.set_yticks([])
    ax.spines["left"].set_visible(False)
    ax.set_title("Flagged agents drift back to average on their own", pad=30)
    subtitle(ax, "Average attainment by band, before any new target takes effect (Jan–Sep 2024)")
    fig.tight_layout()
    fig.savefig(RESULTS / "3_regression_to_mean.png", dpi=150)
    plt.close(fig)


def main():
    con = duckdb.connect()
    run_sql(con)

    skills = con.sql("SELECT * FROM skill_goals ORDER BY SkillID").df()
    stats = con.sql("SELECT * FROM month_stats ORDER BY MonthStart").df()
    agent_month = con.sql("SELECT * FROM agent_month").df()
    targets = con.sql("SELECT * FROM agent_targets ORDER BY BasedOnMonth, Reverse_PerformanceRank").df()
    follow = con.sql("SELECT * FROM band_follow_up").df()

    skills.to_csv(RESULTS / "skill_goals.csv", index=False)
    stats.round({c: 4 for c in stats.columns if c != "MonthStart"}).to_csv(RESULTS / "month_stats.csv", index=False)
    targets.round({c: 4 for c in ["AHT", "Attainment", "TargetReduction", "NewTargetAHT"]}).to_csv(RESULTS / "agent_targets.csv", index=False)
    follow.to_csv(RESULTS / "band_follow_up.csv", index=False)

    chart_goals(skills)
    chart_limits(agent_month, stats)
    chart_follow_up(follow)

    overall = con.sql("SELECT SUM(TotalHandlingTime_Goal) / SUM(TotalHandlingTime) FROM fact_aht").fetchall()[0][0]
    print(f"Overall attainment: {overall:.3f}\n")
    print("Skill goals:\n", skills.to_string(index=False), "\n")
    print("Band follow-up:\n", follow.to_string(index=False), "\n")
    print(f"Saved tables and charts to {RESULTS.relative_to(ROOT)}/")


if __name__ == "__main__":
    main()
