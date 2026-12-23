#!/usr/bin/env python3
"""
Head-to-head benchmark harness: OpenReview `openreview-matcher` (open-source
OR-Tools solvers: MinMax, FairFlow, Randomized) vs. EquiLedger (`EquiLedger.jl`)
on identical inputs and hardware.

Usage (do NOT run until ready):
  # Single OpenReview run:
  .venv-bench/bin/python scripts/benchmark_openreview.py run-openreview \
      --dataset /path/to/dataset \
      --solver MinMax --bounds default \
      --out output/bench_openreview/short_minmax_default

  # Full suite (Short + Long, OpenReview open-source solvers + local Julia rerun):
  .venv-bench/bin/python scripts/benchmark_openreview.py suite --track short
  .venv-bench/bin/python scripts/benchmark_openreview.py suite --track long
  .venv-bench/bin/python scripts/benchmark_openreview.py suite --track all

  # Summarize already-completed runs into a Markdown/JSON table:
  .venv-bench/bin/python scripts/benchmark_openreview.py summarize \
      --bench-dir output/bench_openreview
"""

from __future__ import annotations

import argparse
import csv
import json
import logging
import math
import os
import resource
import subprocess
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_LONG_DIR = Path(os.environ.get("EQUILEDGER_LONG_DATASET", ROOT / "data" / "long"))
DEFAULT_SHORT_DIR = Path(os.environ.get("EQUILEDGER_SHORT_DATASET", ROOT / "data" / "short"))
DEFAULT_BENCH_DIR = ROOT / "output" / "bench_openreview"


def load_dataset(dataset_dir: Path, n: int = 4, global_cap: int = 6, volunteer_target: int = 4):
    """Load papers, reviewers, authorships, conflicts, affinities, tracks, and optional existing loads."""
    papers: list[str] = []
    num_authors: dict[str, int] = {}
    with (dataset_dir / "papers.csv").open(newline="") as f:
        for row in csv.DictReader(f):
            pid = row["paper_id"].strip()
            papers.append(pid)
            num_authors[pid] = int(row["num_authors"])

    reviewers: list[str] = []
    rev_kind: dict[str, str] = {}
    cap_override: dict[str, int | None] = {}
    with (dataset_dir / "reviewers.csv").open(newline="") as f:
        for row in csv.DictReader(f):
            rid = row["reviewer_id"].strip()
            reviewers.append(rid)
            rev_kind[rid] = row["kind"].strip().lower()
            co = row.get("cap_override", "").strip()
            cap_override[rid] = int(co) if co else None

    paper_idx = {p: i for i, p in enumerate(papers)}
    rev_idx = {r: j for j, r in enumerate(reviewers)}
    rev_lower_to_canon = {r.lower(): r for r in reviewers}

    # Authorships
    paper_authors: dict[str, list[str]] = defaultdict(list)
    author_papers: dict[str, list[str]] = defaultdict(list)
    with (dataset_dir / "authorships.csv").open(newline="") as f:
        for row in csv.DictReader(f):
            rid = rev_lower_to_canon.get(row["reviewer_id"].strip().lower())
            pid = row["paper_id"].strip()
            if rid is not None and pid in paper_idx:
                paper_authors[pid].append(rid)
                author_papers[rid].append(pid)

    # Tracks
    paper_track: dict[str, str] = {}
    tracks_path = dataset_dir / "paper_tracks.csv"
    if tracks_path.exists():
        with tracks_path.open(newline="") as f:
            for row in csv.DictReader(f):
                pid = row["paper_id"].strip()
                if pid in paper_idx:
                    paper_track[pid] = row["track_id"].strip()

    # Optional existing_review_load.csv (Short track)
    existing_load: dict[str, int] = defaultdict(int)
    existing_debt: dict[str, float] = defaultdict(float)
    erl_path = dataset_dir / "existing_review_load.csv"
    if erl_path.exists():
        with erl_path.open(newline="") as f:
            reader = csv.DictReader(f)
            cols = reader.fieldnames or []
            id_col = "reviewer_id" if "reviewer_id" in cols else "profile_id"
            load_col = "existing_load" if "existing_load" in cols else "committed_load"
            for row in reader:
                rid = rev_lower_to_canon.get(row[id_col].strip().lower())
                if rid is None:
                    continue
                if load_col in row and row[load_col].strip():
                    existing_load[rid] = int(row[load_col])
                if "existing_debt" in row and row["existing_debt"].strip():
                    existing_debt[rid] = float(row["existing_debt"])

    # Compute exact fractional debt matching EquiLedger.jl
    debt: dict[str, float] = {}
    for r in reviewers:
        if rev_kind[r] == "author":
            d = sum(n / max(1, num_authors[p]) for p in author_papers[r])
            debt[r] = d + existing_debt[r]
        else:
            debt[r] = 0.0

    # Conflicts & affinities
    P, R = len(papers), len(reviewers)
    constraints = np.zeros((P, R), dtype=np.int8)
    with (dataset_dir / "conflicts.csv").open(newline="") as f:
        for row in csv.DictReader(f):
            rid = rev_lower_to_canon.get(row["reviewer_id"].strip().lower())
            pid = row["paper_id"].strip()
            if rid is not None and pid in paper_idx:
                constraints[paper_idx[pid], rev_idx[rid]] = -1

    # Always mark self-authorship as conflict
    for pid, rlist in paper_authors.items():
        pi = paper_idx[pid]
        for rid in rlist:
            constraints[pi, rev_idx[rid]] = -1

    scores = np.zeros((P, R), dtype=np.float64)
    n_affinity_edges = 0
    with (dataset_dir / "affinity.csv").open(newline="") as f:
        for row in csv.DictReader(f):
            rid = rev_lower_to_canon.get(row["reviewer_id"].strip().lower())
            pid = row["paper_id"].strip()
            if rid is None or pid not in paper_idx:
                continue
            val = float(row["score"])
            pi, rj = paper_idx[pid], rev_idx[rid]
            if math.isinf(val) and val < 0:
                constraints[pi, rj] = -1
            elif constraints[pi, rj] != -1:
                scores[pi, rj] = val
                n_affinity_edges += 1

    return {
        "papers": papers,
        "reviewers": reviewers,
        "paper_idx": paper_idx,
        "rev_idx": rev_idx,
        "num_authors": num_authors,
        "rev_kind": rev_kind,
        "cap_override": cap_override,
        "paper_authors": paper_authors,
        "author_papers": author_papers,
        "paper_track": paper_track,
        "existing_load": existing_load,
        "debt": debt,
        "constraints": constraints,
        "scores": scores,
        "n_affinity_edges": n_affinity_edges,
        "n": n,
        "global_cap": global_cap,
        "volunteer_target": volunteer_target,
    }


def build_bounds(data: dict[str, Any], bounds_mode: str, author_upper_margin: int = 0):
    """
    Two fair bound regimes for OpenReview solvers:
      - 'default': OpenReview standard uniform caps (min=0, max=global_cap for authors,
                   max=volunteer_target for volunteers, minus existing_load).
      - 'debt_bracket': Pre-computed [floor(rem_debt), ceil(rem_debt)+margin] for authors,
                        [0, volunteer_target - existing_load] for volunteers, capped at global_cap.
    """
    n = data["n"]
    gcap = data["global_cap"]
    vtarget = data["volunteer_target"]
    minimums: list[int] = []
    maximums: list[int] = []

    for r in data["reviewers"]:
        co = data["cap_override"][r]
        cap = min(gcap, co) if co is not None else gcap
        comm = data["existing_load"][r]
        rem_cap = max(0, cap - comm)
        if data["rev_kind"][r] == "volunteer":
            hi = max(0, min(cap, vtarget) - comm)
            minimums.append(0)
            maximums.append(hi)
        else:
            if bounds_mode == "default":
                minimums.append(0)
                maximums.append(rem_cap)
            elif bounds_mode == "debt_bracket":
                rem = max(0.0, data["debt"][r] - comm)
                lo = min(rem_cap, int(math.floor(rem + 1e-9)))
                hi = min(rem_cap, int(math.ceil(rem - 1e-9)) + author_upper_margin)
                hi = max(lo, hi)
                minimums.append(lo)
                maximums.append(hi)
            else:
                raise ValueError(f"Unknown bounds_mode: {bounds_mode}")

    demands = [n] * len(data["papers"])
    return minimums, maximums, demands


def evaluate_assignment(
    assignments: list[tuple[str, str]],
    data: dict[str, Any],
    rho: float = 0.5,
    lead_threshold: float = 0.75,
) -> dict[str, Any]:
    """Compute identical quality, fairness, and structural metrics for any solver's assignments.csv."""
    papers = data["papers"]
    reviewers = data["reviewers"]
    paper_idx = data["paper_idx"]
    rev_idx = data["rev_idx"]
    scores = data["scores"]
    constraints = data["constraints"]
    paper_authors = data["paper_authors"]
    author_papers = data["author_papers"]
    paper_track = data["paper_track"]
    rev_kind = data["rev_kind"]
    debt = data["debt"]
    n = data["n"]

    paper_revs: dict[str, list[str]] = defaultdict(list)
    rev_papers: dict[str, list[str]] = defaultdict(list)
    coi_violations = 0
    aff_vals: list[float] = []
    zero_score_edges = 0

    for rid, pid in assignments:
        if pid not in paper_idx or rid not in rev_idx:
            continue
        pi, rj = paper_idx[pid], rev_idx[rid]
        if constraints[pi, rj] == -1:
            coi_violations += 1
        s = float(scores[pi, rj])
        aff_vals.append(s)
        if s == 0.0:
            zero_score_edges += 1
        paper_revs[pid].append(rid)
        rev_papers[rid].append(pid)

    # Coverage
    total_required = n * len(papers)
    total_assigned = len(assignments)
    shortfall = sum(max(0, n - len(paper_revs[p])) for p in papers)

    # Active pool & load stats
    loads = {r: len(rev_papers[r]) for r in reviewers}
    active_total = sum(1 for r in reviewers if loads[r] > 0)
    auth_revs = [r for r in reviewers if rev_kind[r] == "author"]
    vol_revs = [r for r in reviewers if rev_kind[r] == "volunteer"]
    active_auth = sum(1 for r in auth_revs if loads[r] > 0)
    active_vol = sum(1 for r in vol_revs if loads[r] > 0)
    max_load = max(loads.values()) if loads else 0

    # Author debt-band adherence (against [floor(d_r), ceil(d_r)] capped at global_cap)
    gcap = data["global_cap"]
    in_debt_band = 0
    abs_debt_errs = []
    for r in auth_revs:
        comm = data["existing_load"][r]
        tot_load = loads[r] + comm
        lo = min(gcap, int(math.floor(debt[r] + 1e-9)))
        hi = min(gcap, int(math.ceil(debt[r] - 1e-9)))
        if lo <= tot_load <= hi:
            in_debt_band += 1
        abs_debt_errs.append(abs(tot_load - min(float(gcap), debt[r])))

    # Same-paper conference co-author collisions
    coauthor_neighbors: dict[str, set[str]] = defaultdict(set)
    for pid, alist in paper_authors.items():
        for i in range(len(alist)):
            for j in range(i + 1, len(alist)):
                coauthor_neighbors[alist[i]].add(alist[j])
                coauthor_neighbors[alist[j]].add(alist[i])

    same_paper_coauthor_pairs = 0
    for pid, rlist in paper_revs.items():
        for i in range(len(rlist)):
            for j in range(i + 1, len(rlist)):
                if rlist[j] in coauthor_neighbors.get(rlist[i], ()):
                    same_paper_coauthor_pairs += 1

    # Co-reviewer clique overlaps (pairs of reviewers sharing >= 2 papers)
    pair_counts: Counter[tuple[str, str]] = Counter()
    for pid, rlist in paper_revs.items():
        sr = sorted(rlist)
        for i in range(len(sr)):
            for j in range(i + 1, len(sr)):
                pair_counts[(sr[i], sr[j])] += 1
    co_review_overlaps = sum(c - 1 for c in pair_counts.values() if c >= 2)

    # Lead-reviewer competence (max affinity on paper >= lead_threshold)
    lead_deficit = 0
    for pid in papers:
        rlist = paper_revs[pid]
        if not rlist:
            lead_deficit += 1
            continue
        pi = paper_idx[pid]
        best = max(float(scores[pi, rev_idx[r]]) for r in rlist)
        if best < lead_threshold:
            lead_deficit += 1

    # Track purity & single-track concentration
    auth_in_track = 0
    auth_total_revs = 0
    single_track_active = 0
    if paper_track:
        for r in reviewers:
            plist = rev_papers[r]
            if not plist:
                continue
            assigned_tracks = {paper_track[p] for p in plist if p in paper_track}
            if len(assigned_tracks) <= 1:
                single_track_active += 1
            if rev_kind[r] == "author":
                own_tracks = {paper_track[p] for p in author_papers[r] if p in paper_track}
                for p in plist:
                    auth_total_revs += 1
                    if paper_track.get(p) in own_tracks:
                        auth_in_track += 1

    # Paper credit cap check for sole-paper authors (lower bound on paper credit overpayment)
    # Exact check: sum of loads of sole-paper authors of paper p cannot exceed (1 + rho) * n
    credit_cap = (1.0 + rho) * n
    sole_paper_credit_violations = 0
    max_sole_paper_credit = 0.0
    for pid in papers:
        sole_load = sum(
            loads[r] + data["existing_load"][r]
            for r in paper_authors[pid]
            if len(author_papers[r]) == 1
        )
        if sole_load > max_sole_paper_credit:
            max_sole_paper_credit = float(sole_load)
        if sole_load > credit_cap + 1e-9:
            sole_paper_credit_violations += 1

    return {
        "total_required": total_required,
        "total_assigned": total_assigned,
        "shortfall": shortfall,
        "coi_violations": coi_violations,
        "total_affinity": round(sum(aff_vals), 4),
        "mean_affinity": round(sum(aff_vals) / len(aff_vals), 6) if aff_vals else 0.0,
        "zero_score_edges": zero_score_edges,
        "active_reviewers": active_total,
        "active_pct": round(100.0 * active_total / len(reviewers), 2) if reviewers else 0.0,
        "active_authors": active_auth,
        "active_volunteers": active_vol,
        "max_load": max_load,
        "author_in_debt_band_pct": round(100.0 * in_debt_band / len(auth_revs), 2) if auth_revs else 0.0,
        "author_mean_abs_debt_err": round(sum(abs_debt_errs) / len(abs_debt_errs), 4) if abs_debt_errs else 0.0,
        "same_paper_coauthor_pairs": same_paper_coauthor_pairs,
        "co_review_overlaps": co_review_overlaps,
        "lead_deficit": lead_deficit,
        "author_in_track_pct": round(100.0 * auth_in_track / auth_total_revs, 2) if auth_total_revs else 0.0,
        "single_track_active_pct": round(100.0 * single_track_active / active_total, 2) if active_total else 0.0,
        "sole_paper_credit_cap_violations": sole_paper_credit_violations,
        "max_sole_paper_credit": max_sole_paper_credit,
    }


def cmd_run_openreview(args: argparse.Namespace) -> int:
    from matcher.encoder import Encoder
    from matcher.solvers.fairflow import FairFlow
    from matcher.solvers.minmax_solver import MinMaxSolver
    from matcher.solvers.randomized_solver import RandomizedSolver

    logging.basicConfig(level=logging.WARNING)
    logger = logging.getLogger("bench_openreview")

    dataset_dir = Path(args.dataset).resolve()
    out_dir = Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    t0 = time.perf_counter()
    data = load_dataset(
        dataset_dir,
        n=args.n,
        global_cap=args.global_cap,
        volunteer_target=args.volunteer_target,
    )
    t_load = time.perf_counter() - t0

    minimums, maximums, demands = build_bounds(
        data, args.bounds, author_upper_margin=args.author_upper_margin
    )

    t1 = time.perf_counter()
    prob_limits: Any = args.prob_limit if args.solver == "Randomized" else []
    encoder = Encoder(
        reviewers=data["reviewers"],
        papers=data["papers"],
        constraints=data["constraints"],
        scores_by_type={"affinity": data["scores"]},
        weight_by_type={"affinity": 1.0},
        probability_limits=prob_limits,
        logger=logger,
    )
    t_encode = time.perf_counter() - t1

    t2 = time.perf_counter()
    status = "OK"
    error_msg = None
    assignments: list[tuple[str, str]] = []
    try:
        if args.solver == "MinMax":
            solver = MinMaxSolver(
                minimums,
                maximums,
                demands,
                encoder,
                allow_zero_score_assignments=args.allow_zero,
                logger=logger,
            )
            flow = solver.solve()
        elif args.solver == "FairFlow":
            solver = FairFlow(
                minimums,
                maximums,
                demands,
                encoder,
                allow_zero_score_assignments=args.allow_zero,
                logger=logger,
            )
            flow = solver.solve()
        elif args.solver == "Randomized":
            solver = RandomizedSolver(
                minimums,
                maximums,
                demands,
                encoder,
                allow_zero_score_assignments=args.allow_zero,
                logger=logger,
            )
            flow = solver.solve()
        else:
            raise ValueError(f"Unsupported open-source solver: {args.solver}")

        p_idx, r_idx = np.where(np.asarray(flow) > 0.5)
        assignments = [
            (data["reviewers"][int(j)], data["papers"][int(i)])
            for i, j in zip(p_idx, r_idx)
        ]
    except Exception as exc:
        status = f"ERROR: {type(exc).__name__}"
        error_msg = str(exc)
    t_solve = time.perf_counter() - t2

    # Save assignments.csv
    with (out_dir / "assignments.csv").open("w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["reviewer_id", "paper_id"])
        w.writerows(assignments)

    metrics = evaluate_assignment(assignments, data, rho=args.rho) if status == "OK" else {}
    peak_rss_mb = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024.0

    result = {
        "engine": f"openreview:{args.solver}",
        "solver": args.solver,
        "bounds": args.bounds,
        "dataset": str(dataset_dir),
        "n_papers": len(data["papers"]),
        "n_reviewers": len(data["reviewers"]),
        "n_affinity_edges": data["n_affinity_edges"],
        "status": status,
        "error": error_msg,
        "load_seconds": round(t_load, 3),
        "encode_seconds": round(t_encode, 3),
        "solve_seconds": round(t_solve, 3),
        "total_seconds": round(t_load + t_encode + t_solve, 3),
        "peak_rss_mb": round(peak_rss_mb, 1),
        "metrics": metrics,
    }
    (out_dir / "bench_result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))
    return 0 if status == "OK" else 1


def cmd_run_julia(args: argparse.Namespace) -> int:
    """Run local `./equiledger` with `/usr/bin/time -v` and evaluate on the same metrics."""
    dataset_dir = Path(args.dataset).resolve()
    out_dir = Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    cmd = [
        "/usr/bin/time",
        "-v",
        str(ROOT / "equiledger"),
        "assign",
        str(dataset_dir),
        str(out_dir),
        "--hint",
        "none",
        "--n",
        str(args.n),
        "--global-cap",
        str(args.global_cap),
        "--volunteer-target",
        str(args.volunteer_target),
        "--rho",
        str(args.rho),
        "--author-upper-margin",
        str(args.author_upper_margin),
        "--polish-seconds",
        str(args.polish_seconds),
    ]
    if args.threads:
        env = dict(os.environ, EQUILEDGER_THREADS=str(args.threads))
    else:
        env = dict(os.environ)

    t0 = time.perf_counter()
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True)
    wall = time.perf_counter() - t0
    (out_dir / "julia_stdout.log").write_text(proc.stdout)
    (out_dir / "julia_stderr.log").write_text(proc.stderr)

    peak_rss_mb = 0.0
    for line in proc.stderr.splitlines():
        if "Maximum resident set size (kbytes):" in line:
            peak_rss_mb = float(line.split(":")[-1].strip()) / 1024.0

    assignments: list[tuple[str, str]] = []
    assign_csv = out_dir / "assignments.csv"
    if assign_csv.exists():
        with assign_csv.open(newline="") as f:
            for row in csv.DictReader(f):
                assignments.append((row["reviewer_id"].strip(), row["paper_id"].strip()))

    data = load_dataset(
        dataset_dir,
        n=args.n,
        global_cap=args.global_cap,
        volunteer_target=args.volunteer_target,
    )
    metrics = evaluate_assignment(assignments, data, rho=args.rho) if proc.returncode == 0 else {}
    result = {
        "engine": "EquiLedger.jl",
        "solver": "EquiLedger.jl",
        "bounds": "two_account_debt",
        "dataset": str(dataset_dir),
        "n_papers": len(data["papers"]),
        "n_reviewers": len(data["reviewers"]),
        "n_affinity_edges": data["n_affinity_edges"],
        "status": "OK" if proc.returncode == 0 else f"EXIT_{proc.returncode}",
        "error": None if proc.returncode == 0 else proc.stderr[-500:],
        "total_seconds": round(wall, 3),
        "peak_rss_mb": round(peak_rss_mb, 1),
        "metrics": metrics,
    }
    (out_dir / "bench_result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))
    return proc.returncode


def build_suite_commands(track: str, bench_dir: Path, timeout_sec: int) -> list[tuple[str, list[str]]]:
    py = sys.executable
    script = str(Path(__file__).resolve())
    jobs: list[tuple[str, list[str]]] = []

    configs = []
    if track in ("short", "all"):
        configs.append(("short", DEFAULT_SHORT_DIR, 4, 6, 4, 1.0, 1))
    if track in ("long", "all"):
        configs.append(("long", DEFAULT_LONG_DIR, 4, 6, 4, 0.5, 0))

    for name, ddir, n, gcap, vtarget, rho, margin in configs:
        # 1. Local EquiLedger.jl
        jobs.append((
            f"{name}_julia",
            [
                py, script, "run-julia",
                "--dataset", str(ddir),
                "--out", str(bench_dir / f"{name}_julia"),
                "--n", str(n),
                "--global-cap", str(gcap),
                "--volunteer-target", str(vtarget),
                "--rho", str(rho),
                "--author-upper-margin", str(margin),
            ],
        ))
        # 2. OpenReview open-source solvers (default uniform cap + pre-computed debt bracket)
        for solver in ("MinMax", "FairFlow", "Randomized"):
            for bounds in ("default", "debt_bracket"):
                jobs.append((
                    f"{name}_or_{solver.lower()}_{bounds}",
                    [
                        py, script, "run-openreview",
                        "--dataset", str(ddir),
                        "--out", str(bench_dir / f"{name}_or_{solver.lower()}_{bounds}"),
                        "--solver", solver,
                        "--bounds", bounds,
                        "--n", str(n),
                        "--global-cap", str(gcap),
                        "--volunteer-target", str(vtarget),
                        "--rho", str(rho),
                        "--author-upper-margin", str(margin),
                        "--allow-zero",
                    ],
                ))
    return jobs


def cmd_suite(args: argparse.Namespace) -> int:
    bench_dir = Path(args.bench_dir).resolve()
    bench_dir.mkdir(parents=True, exist_ok=True)
    jobs = build_suite_commands(args.track, bench_dir, args.timeout)

    if args.dry_run:
        print(f"Dry run ({len(jobs)} jobs planned for track={args.track}):")
        for label, cmd in jobs:
            print(f"  [{label}] {' '.join(cmd)}")
        return 0

    for label, cmd in jobs:
        print(f"\n=== Running {label} (timeout={args.timeout}s) ===", flush=True)
        try:
            proc = subprocess.run(cmd, timeout=args.timeout)
            print(f"=== {label} exited with code {proc.returncode} ===", flush=True)
        except subprocess.TimeoutExpired:
            print(f"=== {label} TIMED OUT after {args.timeout}s ===", flush=True)
            out_dir = bench_dir / label
            out_dir.mkdir(parents=True, exist_ok=True)
            (out_dir / "bench_result.json").write_text(
                json.dumps({"engine": label, "status": f"TIMEOUT_{args.timeout}s"}, indent=2) + "\n"
            )
    return cmd_summarize(argparse.Namespace(bench_dir=str(bench_dir)))


def cmd_summarize(args: argparse.Namespace) -> int:
    bench_dir = Path(args.bench_dir).resolve()
    rows = []
    for p in sorted(bench_dir.glob("*/bench_result.json")):
        rows.append((p.parent.name, json.loads(p.read_text())))
    if not rows:
        print(f"No bench_result.json files found in {bench_dir}")
        return 0

    header = (
        "| Run | Status | Time (s) | Peak RSS (MB) | Shortfall | Mean Aff | "
        "Debt-Band % | CoAuth Pairs | Clique Overlaps | In-Track % | Single-Track % | Sole-Paper Cap Viol |"
    )
    sep = "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|"
    lines = [header, sep]
    for name, r in rows:
        m = r.get("metrics") or {}
        lines.append(
            f"| `{name}` | `{r.get('status')}` | {r.get('total_seconds', '-')} | "
            f"{r.get('peak_rss_mb', '-')} | {m.get('shortfall', '-')} | "
            f"{m.get('mean_affinity', '-')} | {m.get('author_in_debt_band_pct', '-')} | "
            f"{m.get('same_paper_coauthor_pairs', '-')} | {m.get('co_review_overlaps', '-')} | "
            f"{m.get('author_in_track_pct', '-')} | {m.get('single_track_active_pct', '-')} | "
            f"{m.get('sole_paper_credit_cap_violations', '-')} |"
        )
    table = "\n".join(lines) + "\n"
    (bench_dir / "summary.md").write_text(table)
    print(table)
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="Benchmark OpenReview open-source solvers vs EquiLedger.jl")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_or = sub.add_parser("run-openreview")
    p_or.add_argument("--dataset", required=True)
    p_or.add_argument("--out", required=True)
    p_or.add_argument("--solver", choices=["MinMax", "FairFlow", "Randomized"], required=True)
    p_or.add_argument("--bounds", choices=["default", "debt_bracket"], default="default")
    p_or.add_argument("--n", type=int, default=4)
    p_or.add_argument("--global-cap", type=int, default=6)
    p_or.add_argument("--volunteer-target", type=int, default=4)
    p_or.add_argument("--rho", type=float, default=0.5)
    p_or.add_argument("--author-upper-margin", type=int, default=0)
    p_or.add_argument("--prob-limit", type=float, default=0.9)
    p_or.add_argument("--allow-zero", action="store_true")
    p_or.set_defaults(func=cmd_run_openreview)

    p_jl = sub.add_parser("run-julia")
    p_jl.add_argument("--dataset", required=True)
    p_jl.add_argument("--out", required=True)
    p_jl.add_argument("--n", type=int, default=4)
    p_jl.add_argument("--global-cap", type=int, default=6)
    p_jl.add_argument("--volunteer-target", type=int, default=4)
    p_jl.add_argument("--rho", type=float, default=0.5)
    p_jl.add_argument("--author-upper-margin", type=int, default=0)
    p_jl.add_argument("--polish-seconds", type=int, default=60)
    p_jl.add_argument("--threads", type=str, default=None)
    p_jl.set_defaults(func=cmd_run_julia)

    p_suite = sub.add_parser("suite")
    p_suite.add_argument("--track", choices=["short", "long", "all"], default="all")
    p_suite.add_argument("--bench-dir", default=str(DEFAULT_BENCH_DIR))
    p_suite.add_argument("--timeout", type=int, default=1800)
    p_suite.add_argument("--dry-run", action="store_true")
    p_suite.set_defaults(func=cmd_suite)

    p_sum = sub.add_parser("summarize")
    p_sum.add_argument("--bench-dir", default=str(DEFAULT_BENCH_DIR))
    p_sum.set_defaults(func=cmd_summarize)

    args = ap.parse_args()
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
