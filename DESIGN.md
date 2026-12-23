# EquiLedger (`EquiLedger.jl`) — Architecture & Formulation

## Scope and status

Conference-scale reviewer and Area Chair (AC) assignment in Julia (`JuMP` + `HiGHS` + `CairoMakie`), tested up to `8,183` papers, `14,772` reviewers, `32,732` reviews, and `534` ACs across multi-track conference lifecycles.

Implemented across `src/`:
- `src/EquiLedger.jl`: conflict-safe sparse candidate indexing, two-account debt/credit formulation, staged MILP/QP solver, independent verifier, CSV reporting, and advisory exception proposals.
- `src/ProgressUI.jl`: interactive Pkg-style multi-stage CLI progress bars and spinners with automatic TTY detection and `--no-progress` headless mode.
- `src/CoverageFlow.jl` & `src/Feasibility.jl`: preflight necessary-condition battery and exact bipartite max-flow capacity check.
- `src/CoverageRepair.jl` & `src/CreditRepair.jl`: fast 1-hop + credit-aware alternating-path coverage repair with coupled co-author credit handoffs.
- `src/Polisher.jl`: multi-criteria load-preserving $2$-swap polisher (lead-reviewer floor, zero same-paper co-author pairs, zero co-reviewer clique overlaps, topical track alignment/concentration, max-min paper quality, total affinity).
- `src/AreaChairAssignment.jl`: balanced AC assignment and hard-pinned mid-cycle rebalancing with track purity and track-similarity fallback.
- `src/Resume.jl` & `src/Reporting.jl`: stability-first mid-cycle incremental resume and CairoMakie multi-panel PDF audit reporting.

## Accounts and constraints

Each paper owes `n` units of service, regardless of how many authors can review.
Each reviewing author owes `d[r] = sum(n / full_author_count[p])` across their
submissions. Excluded co-authors still count in the denominator.

Variables:
- `x[r,p]` is binary and exists only for eligible review pairs.
- `L[r] = sum_p x[r,p]` is actual reviewer load.
- `s[p] >= 0` is incoming review shortfall: `sum_r x[r,p] + s[p] = n`.
- `z[r,p] >= 0` is continuous service credit, only on authorship pairs.

Normal author loads are `floor(d[r])..ceil(d[r]) + author_upper_margin`, intersected with the hard
upper cap (`min(global_cap, ceil(d[r]) + max(1, author_upper_margin))`, minus `existing_load`).
Volunteers have loads `0..max(0, min(volunteer_target, cap) - existing_load)`; `volunteer_target` defaults
to 4 and is decoupled from `n` so volunteer capacity can stay at 4–6 even when paper coverage is $n=3$.
Explicit `cap_override` values are strictly bounded above by `global_cap`.
When `respect_cap_over_minimum = true`, authors whose debt exceeds their cap are pinned to their cap;
otherwise contradictory bounds or coupled bottlenecks can make a normal solve infeasible.
Soft incoming coverage does **not** guarantee feasibility.

Every author's actual service is credited once:
`sum_p z[r,p] = L[r]`. Paper credit is `C[p] = sum_r z[r,p]` with
`0 <= C[p] <= (1+rho)*n`. Original paper balance is `B[p] = n-C[p]`.
Negative balances mean overpayment and remain visible.

Accounting identity: `sum(B) = volunteer_load + sum(s)`. Author excess must
not be added again: all author service already appears in the credit sum.

## Input contract

CSV headers:
- `papers.csv`: `paper_id,num_authors` or `paper_id,num_authors,track_id`
- `paper_tracks.csv`: `paper_id,track_id` (optional mapping from each paper to its topical track; overrides inline `track_id` if both are present)
- `reviewers.csv`: `reviewer_id,kind,cap_override` (kind: author or volunteer)
- `authorships.csv`: `reviewer_id,paper_id` (includes non-pool authors)
- `affinity.csv`: `reviewer_id,paper_id,score`
- `conflicts.csv`: `reviewer_id,paper_id` (optional supplemental conflicts)
- `existing_review_load.csv`: `profile_id,existing_load[,existing_debt]` (optional cross-track prior load and prior fractional debt to prevent double-rounding across tracks)

Finite affinity values must be in [0,1]. A finite zero is valid quality.
`-Inf` marks a forbidden pair, not an objective coefficient. It is retained
in conflict provenance and excluded from every candidate list, including fallback.
NaN, positive infinity, and other out-of-range scores are rejected.

A reviewer with no finite entries is unscored, even if they have `-Inf` entries.
Unscored reviewers receive fallback candidates to all nonconflicted, nonauthored
papers with a common finite fallback_score. Scored reviewers do not receive
fallback candidates for absent pairs. Unknown quality is not known zero quality;
reports identify fallback assignments separately.

Upstream must retain **all conflicts for fallback reviewers**, including pairs
outside top-k results. The user confirms this contract; the importer cannot
independently recover omitted conflicts. Full authorship validation and robust
CSV quoting remain hardening work; the present parser accepts simple comma-separated
fields, not quoted IDs containing commas.

## Staged optimization

Only a proved OPTIMAL stage can supply a later-stage lock:
1. Minimize total incoming shortfall. Lock its integer optimum, not the arbitrary
   per-paper shortfall pattern of the first solution.
2. Maximize affinity at that coverage. Store the baseline.
3. Require affinity >= `(1-quality_loss)*baseline - objective_tolerance`.
   Minimize summed squared author errors against `t=d+eta*f*(1-f)`, where
   `f=d-floor(d)`. For normal floor/ceiling loads, a linear chord gives the exact
   quadratic costs at both permitted integers.
4. Lock author fairness within objective_tolerance. Minimize summed squared
   volunteer loads, using an exact linear epigraph for integer loads.
5. Fix actual loads and assignments. In a **separate continuous convex QP**,
   allocate credits to minimize `sum((n-C[p])^2)`. This cannot alter reviewer
   selection; paper credit caps are also enforced during assignment selection.

Legacy weighted-objective configuration fields are retained for compatibility but
no longer determine assignment priorities. Solution.objective refers to the last
assignment objective; named metrics distinguish affinity, author fairness,
volunteer squared loads, and paper balances. Time limits or credit-stage failures
must not be described as a proved optimum.

When `repair_coverage` runs (either after a time-limited MILP checkpoint or on a
cold/migrated hint via `initialize_feasible_assignment`), it first executes a
bottleneck-ordered 1-hop pass selecting the highest-affinity eligible spare
reviewer per deficient paper (preferring volunteers, avoiding same-paper
conference co-authors, and preferring in-track assignments), followed by
multi-hop alternating BFS with credit-reachable author roots and coupled
credit-and-load handoffs. `polish_assignments` then applies load-preserving
2-swaps subject to `new_aff >= (1 - quality_loss) * initial_aff`, lexicographically
reducing adaptive per-paper lead-reviewer deficit (`min(polish_lead_threshold, 0.85 * max_avail[p])`),
same-paper conference co-author pairs, co-reviewer clique overlaps, off-track
author assignments, and reviewer multi-track spread before raising worst-off
paper equity and total affinity.

The assignment model is a MILP. Fractional credit caps and the aggregate affinity
floor preclude a blanket flow-integrality guarantee. Specialized flow strategies
remain a research option with explicitly checked semantic equivalence.

## Advisory exception proposals

Explore author bounds `max(0,floor(d)-1)..min(cap,ceil(d)+1)` only in a separate
proposal. Maximize coverage in that band, then minimize total load departure from
normal bounds, then apply quality/fairness priorities. Every actual departure
requires chair approval. If that band is infeasible, report failure rather than
relaxing further. Candidate-count diagnostics alone do not establish joint
feasibility. Original debts and normal bounds remain visible in proposals.
`propose_exceptions(I, cfg)` returns a proposal only for a repair of proved normal
infeasibility or a coverage improvement. Unknown/time-limited normal status is not
classified as infeasible. Volunteers keep normal bounds. The returned proposal
contains its solution, actual departures, explored bounds, and requires_approval.
It does not mutate I or apply the proposal automatically. Wider-band squared
fairness uses an exact integer epigraph, not the normal two-point chord.

## Experiments — not yet run

Compare quality_loss in {0, 0.005, 0.01, 0.02}, eta in {0, 0.25, 0.5}, and
rho in {0, 0.25, 0.5}. These are experiments, not selected production settings.
Compare each quality budget against the baseline for its own constraint regime.
Report coverage, weak matches, unknown matches, original-debt error, volunteer
loads, paper balances, exceptions, runtime, and memory. Aggregate affinity
protection can hide poor matches for individual papers; inspect paper-level
minimum/average known affinity before choosing quality safeguards.

## Verification and reports

Run `julia --project=. --startup-file=no test/runtests.jl` from the repository root.
This is an application environment; Pkg.test() requires package metadata that is
not currently provided.

Reports: `assignments.csv`, `reviewer_loads.csv`, `paper_service.csv`, `paper_quality.csv`,
`summary.txt`, `credit_attribution.csv`, `ledger.csv`, `report.pdf`, and (when topical
track mappings are present) `reviewer_tracks.csv` and `track_summary.csv`.
The headless CairoMakie PDF shows coverage, author/volunteer loads, original
individual debt errors, debt-versus-load density, paper balances, known affinity,
per-paper minimum known affinity, and (when tracks are present) side-by-side
histograms of author submission track spread vs. reviewer assigned track spread.
Unknown assignments are counted separately. Failed/unverified runs receive
diagnostic pages rather than misleading charts. Advisory PDF exports must be
labeled CHAIR APPROVAL REQUIRED. Verification checks conflict/self exclusions,
coverage, load bounds, credit conservation, paper caps, and aggregate accounting.

Area Chair (AC) assignment (`src/AreaChairAssignment.jl`, `./equiledger ac`) is also implemented, supporting tight $L_2$-balanced load bands, inferred single-track purity + track-similarity optimization, warm-started rebalancing with non-increasing load caps (`--hint`), and hard-pinned actively-engaged assignments (`--pinned` / `pinned_assignments.csv`).

Out of scope: interactive substitutions/dropouts beyond ledger resume and warm-start rebalancing, production randomness.
