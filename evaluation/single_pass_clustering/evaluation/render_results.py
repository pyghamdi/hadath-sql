#!/usr/bin/env python3
"""Regenerate the results sections of ABLATION.md and STANDARD_SQL_COMPARISON.md from the
results_*.csv files.

The section between the RESULTS:BEGIN and RESULTS:END markers is replaced with one
table per (setting, threshold): clustering time in seconds for each method.
"""
import csv
import os

HERE = os.path.dirname(os.path.abspath(__file__))
BEGIN, END = "<!-- RESULTS:BEGIN -->", "<!-- RESULTS:END -->"


def fmt(v):
    if v in ("NA", "", None):
        return "–"
    if v == "TIMEOUT":
        return "> limit"
    if v == "ERROR":
        return "error"
    try:
        return f"{float(v):.2f}"
    except ValueError:
        return v


SETTINGS = [("synthetic_tweets", "Synthetic-Tweets"), ("synthetic_news", "Synthetic-News")]


def section(prefix, methods, title, note):
    out = []
    for setting, label in SETTINGS:
        path = os.path.join(HERE, f"{prefix}{setting}.csv")
        if not os.path.exists(path):
            continue
        with open(path) as f:
            rows = list(csv.DictReader(f))
        if not rows:
            continue
        if not out:
            out += [f"### {title}\n", note + "\n"]
        out.append(f"#### {label}\n")
        for th in sorted({r["threshold"] for r in rows}, key=float):
            sub = sorted((r for r in rows if r["threshold"] == th), key=lambda r: int(r["n"]))
            out.append(f"**Threshold {th}**\n")
            load = "load_start" in rows[0]
            out.append("| docs | clusters | TF-IDF | " + " | ".join(m for _, m in methods) + " | mismatches |"
                       + (" load (start / end) |" if load else ""))
            out.append("|---:|---:|---:|" + "---:|" * len(methods) + "---:|" + ("---:|" if load else ""))
            for r in sub:
                cells = [r["n"], r["clusters"], fmt(r["tfidf_s"])] + [fmt(r.get(k)) for k, _ in methods] + [r["mismatches"]]
                if load:
                    cells.append(f"{r['load_start']} / {r['load_end']}")
                out.append("| " + " | ".join(cells) + " |")
            out.append("")
    return out


ABLATION = [("driver_s", "HadathSQL"), ("noidx_s", "without indexes"), ("mean_s", "without summed centroids"),
         ("noprep_s", "without prepared statements"),
            ("noopt_s", "without all three")]
SMALL = [("driver_s", "HadathSQL (s)"), ("cte-standard_s", "Standard SQL CTE (s)"), ("plpython_s", "PL/Python UDF (s)"),
         ("driver_mb", "HadathSQL (MB)"), ("cte-standard_mb", "CTE (MB)"), ("plpython_mb", "PL/Python (MB)")]
LARGE = [("driver_s", "HadathSQL (s)"), ("plpython_s", "PL/Python UDF (s)"),
         ("driver_mb", "HadathSQL (MB)"), ("plpython_mb", "PL/Python (MB)")]


NOTE3 = "Median of up to 3 runs per point (single run when a run takes 60 s or more)."


def ablation_tables():
    out = section("results_ablation_", ABLATION, "Ablation of the HadathSQL driver",
                  "Settings in ablation.conf. The HadathSQL driver and its ablation variants "
                  "(each without one optimization). " + NOTE3)
    return out


def comparison_tables():
    mem = (" (s): clustering time; (MB): peak private memory (RssAnon) of the method's server process."
           " No run is stopped; a method whose run took one hour or more was not run at larger sizes. ")
    out = section("results_comparison_small_", SMALL, "Small sizes: HadathSQL driver, Standard SQL CTE, PL/Python UDF",
                  "Settings in comparison_small.conf." + mem + NOTE3)
    out += section("results_driver_vs_plpython_", LARGE, "Large sizes: HadathSQL driver against PL/Python UDF",
                   "Settings in driver_vs_plpython.conf." + mem + NOTE3)
    return out


FILES = {"ABLATION.md": ablation_tables, "STANDARD_SQL_COMPARISON.md": comparison_tables}


def main():
    for name, tables in FILES.items():
        path = os.path.join(HERE, name)
        with open(path) as f:
            text = f.read()
        out = tables()
        a, b = text.index(BEGIN) + len(BEGIN), text.index(END)
        text = text[:a] + "\n" + ("\n".join(out) if out else "_No results yet._") + "\n" + text[b:]
        with open(path, "w") as f:
            f.write(text)


if __name__ == "__main__":
    main()
