# EquiLedger.jl

**EquiLedger** is an open-source Julia optimization engine for **debt-compensating peer-review and Area Chair (AC) assignment at conference scale** (tested up to $8{,}183$ papers, $14{,}772$ reviewers, and $32{,}732$ required reviews on commodity hardware with zero commercial solver licenses).

For OpenReview data extraction, conflict-of-interest computation, DBLP reviewer qualification analysis, offline local affinity scoring, and assignment staging/deployment, see the companion Python toolkit **`equiledger-openreview`**.

---

## Why EquiLedger?

Standard conference matchers enforce only static per-reviewer `[min, max]` integer bounds. At conference scale, this causes two structural failures:

1. **Workload polarization:** Uniform caps pin a fraction of reviewers to the maximum load while leaving up to ~38% of the pool idle.
2. **Multi-author rounding inflation:** Without paper-level accounting, co-authors of large collaborative papers (e.g., 20–78 authors) can collectively be assigned dozens of reviews for a single 4-review submission.

**EquiLedger** solves this with a **two-account review-debt and service-credit model**:

- **Personal review debt:** Each submitting author in the pool accrues fractional debt $d_r = \sum_{p \in \mathcal{P}_{\text{own}}(r)} n / m_p$, where $m_p$ is the full co-author count of paper $p$ (including exempted/student co-authors). Author loads are tightly bracketed around $[\lfloor d_r \rfloor, \lceil d_r \rceil + m_{\text{auth}}]$ under a strict `global_cap`.
- **Paper-level service credit:** Every review performed by an author is continuously credited back to their authored papers ($z_{r,p} \ge 0$, $\sum_p z_{r,p} = L_r$), subject to a paper credit cap $C(p) \le (1 + \rho) n$. This guarantees exact conference-wide accounting conservation and protects large teams from rounding inflation.
- **Combinatorial scale + structural integrity:** A sparse hybrid solver (max-flow preflight → credit-aware alternating-path repair with coupled co-author credit handoffs → multi-criteria load-preserving $2$-swap polisher → convex QP credit smoothing via HiGHS) enforces:
  - **0** conflicts of interest,
  - **0** same-paper conference co-author pairs (preserving post-assignment co-author load-shifting),
  - **0** multi-paper co-reviewer clique overlaps,
  - **Lead-reviewer competence** (at least one high-affinity reviewer per paper),
  - **Topical track coherence** (in-track author preference and single-track reviewer concentration).
- **Full operational lifecycle:** Supports cross-track cumulative debt (`existing_review_load.csv`), zero-churn mid-cycle resume (`resume`), and hard-pinned Area Chair assignment & rebalancing (`ac`).

---

## Requirements

- **Julia $\ge 1.10$** (multi-threaded; invoked automatically via `./equiledger`)
- All dependencies (`JuMP`, `HiGHS`, `CSV`, `DataFrames`, `CairoMakie`, `TOML`) are open-source and pinned in `Project.toml` / `Manifest.toml`.

### Installation

```bash
git clone <repo-url> EquiLedger.jl
cd EquiLedger.jl
julia --project=. -e 'using Pkg; Pkg.instantiate()'
```

Verify the installation:

```bash
./equiledger test
```

---

## Quickstart

### 0. Run on the Bundled Synthetic Conference (`examples/synthetic_conference/`)

A ready-to-run synthetic dataset (`80` papers across `4` tracks, `160` reviewers including `101` authors, `59` volunteers, `2` unscored fallback reviewers, and one `16`-author team submission) is bundled in `examples/synthetic_conference/`:

```bash
./equiledger full examples/synthetic_conference /tmp/equiledger_demo --polish-seconds 5
```

Interactive terminals display a live multi-stage progress view (similar to Julia's `Pkg`). Pass `--no-progress` (or set `EQUILEDGER_NO_PROGRESS=1`) for headless/CI logs.

### 1. End-to-End Reviewer Assignment (`full`)

Stages a raw export directory (validates conflicts, patches candidate-capped reviewers, determines the minimum feasible `global_cap`), runs coverage repair + $2$-swap polishing + QP credit smoothing, independently verifies all constraints, and writes CSV reports plus `report.pdf`:

```bash
./equiledger full /path/to/raw_export /path/to/output \
    --n 4 --global-cap 6 --rho 0.5 --polish-seconds 60
```

### 2. Step-by-Step Workflow (`prepare` → `assign`)

```bash
./equiledger prepare /path/to/raw_export /path/to/staged --n 4 --rho 0.5
./equiledger assign  /path/to/staged     /path/to/output \
    --global-cap 6 --polish-seconds 60
```

For a secondary track (e.g., Short Papers with prior Long-track loads in `existing_review_load.csv`, decoupled volunteer target, and wider author margin):

```bash
./equiledger assign /path/to/short_staged /path/to/short_out \
    --n 4 --volunteer-target 4 --author-upper-margin 1 \
    --rho 1.0 --global-cap 6 --polish-seconds 60
```

### 3. Area Chair Assignment & Rebalancing (`ac`)

Assigns Area Chairs with balanced loads, strict single-track purity (when feasible), track-similarity fallback, and optional hard-pinned existing assignments (`pinned_assignments.csv`):

```bash
./equiledger ac /path/to/ac_data /path/to/ac_out --n 1 --polish-seconds 30
```

### 4. Mid-Cycle Incremental Resume (`resume`)

Repairs an active assignment after paper withdrawals, reviewer dropouts, or late conflicts while minimizing churn against the prior round's `assignments.csv` and `ledger.csv`:

```bash
./equiledger resume /path/to/updated_data /path/to/prev_out /path/to/new_out
```

### 5. Preflight Feasibility Check (`check`)

```bash
./equiledger check /path/to/data_dir --verify-flow
```

---

## CLI Reference

```text
Usage:
  ./equiledger <subcommand> [arguments] [options]

Subcommands:
  full     RAW_DIR OUT_DIR              Stage raw data, run assignment + repair + polish, and write all reports
  ac       DATA_DIR OUT_DIR             Assign Area Chairs (balanced loads, single-track purity, track similarity)
  prepare  RAW_DIR STAGED_DIR           Validate raw export, patch candidate-capped authors, and compute minimal global_cap
  assign   STAGED_DIR OUT_DIR           Run initialization/migration + coverage repair + 2-swap polisher + QP credit smoothing
  ablation STAGED_DIR OUT_DIR           Run cumulative ablation study and export CSV/Markdown/TOML tables
  resume   NEW_DIR PREV_OUT_DIR OUT_DIR Incrementally repair assignments from a previous round's output directory
  check    DATA_DIR [OUT_DIR]           Run preflight necessary-condition battery (and optional circulation flow check)
  test                                  Run the regression and methodology test suite

Key Options:
  --n INT                  Required reviews/ACs per paper (default: 4 for reviewers, 1 for `ac`)
  --global-cap INT         Strict hard ceiling on total load per reviewer
  --volunteer-target INT   Maximum combined reviews per volunteer (default: 4)
  --author-upper-margin N  Extra reviews allowed above ceil(debt) per author (default: 0)
  --rho FLOAT              Paper credit overpayment guard fraction (default: 0.5)
  --repair-seconds SEC     Time budget for coverage repair (default: 180.0)
  --polish-seconds SEC     Time budget for 2-swap polishing (default: 30.0)
  --hint PATH              Warm-start hint CSV path, or "none" for cold-start (default: "none")
  --pinned PATH            Hard-pinned AC assignment CSV, "auto", or "none" (default: "auto")
  --config PATH            Explicit config.toml path
  --no-progress            Disable interactive progress display (or set EQUILEDGER_NO_PROGRESS=1)
```

Set `EQUILEDGER_THREADS` to override Julia's thread count (defaults to `auto`).

---

## Input & Output Files

Full schemas are documented in [`DATA_FORMAT.md`](DATA_FORMAT.md).

**Inputs (CSV directory):**
- `papers.csv` (`paper_id,num_authors[,track]`)
- `reviewers.csv` (`reviewer_id,kind,cap_override[,track]`)
- `authorships.csv` (`reviewer_id,paper_id`)
- `affinity.csv` (`reviewer_id,paper_id,score` — sparse top-$K$; `-Inf` marks conflicts)
- `conflicts.csv` (`reviewer_id,paper_id`, optional if encoded in `affinity.csv`)
- `existing_review_load.csv` (optional, for cross-track cumulative debt)
- `pinned_assignments.csv` (optional, for `ac` rebalancing)

**Outputs (`OUT_DIR`):**
- `assignments.csv` — final `(reviewer_id, paper_id, score)` pairs
- `reviewer_loads.csv` — per-reviewer debt, bounds, assigned load, and status
- `paper_credits.csv` — per-paper credit total, cap, and shortfall
- `credit_flows.csv` — continuous $z_{r,p}$ accounting ledger
- `ledger.csv` — machine-readable state for `resume`
- `summary.txt` & `report.pdf` — full diagnostic summary and visual audit report

---

## Repository Structure

```text
EquiLedger.jl/
├── equiledger                   # Unified executable CLI wrapper
├── Project.toml / Manifest.toml # Julia package and pinned dependencies
├── LICENSE                      # MIT License
├── DATA_FORMAT.md               # Input/output CSV schemas and config.toml reference
├── DESIGN.md                    # Architecture and formulation overview
├── src/
│   ├── EquiLedger.jl            # Core data structures, MILP/QP stages, verifier, I/O
│   ├── ProgressUI.jl            # Pkg-style multi-stage terminal progress UI
│   ├── CoverageRepair.jl        # Credit-aware augmenting-path coverage repair
│   ├── CreditRepair.jl          # Continuous service-credit flow solver
│   ├── Polisher.jl              # Multi-criteria load-preserving 2-swap polisher
│   ├── AreaChairAssignment.jl   # Area Chair assignment & hard-pinned rebalancing
│   ├── CoverageFlow.jl          # Exact bipartite max-flow capacity check
│   ├── Feasibility.jl           # Preflight necessary-condition validator
│   ├── Incumbents.jl            # Warm-start / cold-start initialization
│   ├── Resume.jl                # Mid-cycle incremental resume & stability repair
│   └── Reporting.jl             # CairoMakie multi-panel PDF audit report
├── scripts/
│   ├── cli.jl                   # CLI dispatcher
│   ├── prepare_final_data.jl    # Automated intake & staging
│   ├── run_repair.jl            # Production repair + polish driver
│   ├── run_ablation.jl          # Cumulative ablation runner
│   ├── monitor_run.jl           # Background run telemetry monitor
│   └── benchmark_openreview.py  # Head-to-head benchmark vs. openreview-matcher
├── test/                        # Regression, methodology, AC, and repair tests
└── docs/
    ├── paper-draft.md           # Full manuscript & live field study
    ├── technical-report.md      # Detailed mathematical & engineering report
    └── long-review-outcome-analysis.md
```

---

## License

MIT License — see [`LICENSE`](LICENSE).
