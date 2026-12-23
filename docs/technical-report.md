# EquiLedger: Debt-Compensating Reviewer Assignment at Conference Scale — Modeling, Combinatorial Repair, and Multi-Objective Polishing

## Abstract

Large scientific conferences must assign tens of thousands of reviews across thousands of submissions while balancing topical expertise, conflict-of-interest safety, and workload fairness. When the reviewer pool combines external volunteers with submitting authors—where only a subset of authors are eligible to review—naive per-person load bounds or debt-weighted sampling fail to prevent two structural inequities: (i) multi-author papers can collectively contribute far more reviews than they consume due to integer rounding across co-authors, and (ii) single-author or prolific-author submissions can collide with individual workload caps. We present a Julia-based optimization and combinatorial local-search architecture designed for tracks exceeding $8{,}100$ papers and $14{,}500$ reviewers. Our formulation introduces a **two-account review-debt and service-credit model** that couples individual author obligations with paper-level service caps, solved via a hybrid pipeline: (1) a staged mixed-integer and quadratic programming (MILP/QP) backbone with warm-start checkpointing, (2) a **credit-aware alternating-path and coupled handoff repair** engine that resolves root-LP bottlenecks at scale, (3) a **multi-criteria $2$-swap polisher** enforcing lead-reviewer equity, co-reviewer clique diversity, and same-paper co-author separation (preserving post-assignment co-author load-shifting flexibility), and (4) an **audit-ready ledger and stability-first resume** mechanism for mid-process withdrawals and review reassignments. On a real conference dataset of $8{,}183$ papers and $14{,}504$ reviewers ($32{,}732$ required reviews), our credit-aware combinatorial repair and polisher reduce coverage shortfall from $4{,}436$ slots ($86.4\%$ MILP root-timeout incumbent) to $23$ slots ($99.93\%$ coverage) in under $70$ seconds while eliminating $100\%$ of lead-reviewer deficits, multi-paper co-reviewer overlaps, and same-paper conference co-author pairs.

---

## 1. Motivation and Operational Setting

### 1.1 The Conference Reviewing Dilemma
Peer review in large computer science and engineering conferences faces a persistent tragedy of the commons: every submitted paper demands $n$ qualified reviews (typically $n = 4$), yet the supply of qualified, unconflicted reviewers is finite and unevenly distributed across subfields. Technical Program Committee (TPC) chairs rely on two distinct populations in the reviewer pool $\mathcal{R} = \mathcal{R}_{\text{auth}} \cup \mathcal{R}_{\text{vol}}$:

1. **Reviewing Authors ($\mathcal{R}_{\text{auth}}$):** Authors of submitted papers who have been vetted into the reviewer pool (excluding junior students without sufficient reviewing experience, chairs, or individuals with approved exemptions).
2. **Volunteers ($\mathcal{R}_{\text{vol}}$):** Experienced community members who have not submitted papers to the track (or whose obligations are purely voluntary) and agree to review up to a target load (typically $n$ papers, and possibly fewer).

### 1.2 Why Naive Assignment and Sampling Fail
Standard conference matchers (such as basic transportation LPs that only bound individual reviewer loads $L_r \in [\underline{L}_r, \overline{L}_r]$) and heuristic debt-proportional sampling fail to address four practical realities of large-scale TPC operations:

1. **The Multi-Author Rounding Inflation Problem:** Suppose each paper $p \in \mathcal{P}$ incurs a total review cost of $n = 4$ reviews, divided equally among its $|\mathcal{A}_{\text{full}}(p)|$ total co-authors so that each co-author incurs a fractional debt of $n / |\mathcal{A}_{\text{full}}(p)|$. For a paper with $8$ eligible co-authors, each author owes $0.5$ reviews. Under integer assignments, if a solver rounds up a majority of those co-authors to $1$ review each, the paper's authors collectively contribute $6$ to $8$ reviews for a single $4$-review submission—penalizing collaborative papers.
2. **Filtered Co-Authors and Unpaid Paper Balances:** Many submissions include co-authors who are legitimately excluded from $\mathcal{R}_{\text{auth}}$ (e.g., first-time student authors). A fair system must neither inflate the personal debt of the remaining eligible co-authors on that paper (unless they voluntarily substitute within their personal bounds) nor lose track of the unpaid balance that must be absorbed by the broader pool.
3. **Post-Assignment Co-Author Load Shifting:** In practice, co-authors of a submission often request to shift reviewing load among themselves after initial assignments are released. However, co-teller/co-author substitution is only conflict-free and valid if the two co-authors were *not* already assigned to review the *same* destination paper.
4. **Scale and Coupled-Constraint Bottlenecks:** At conference scale ($|\mathcal{P}| > 8{,}100$, $|\mathcal{R}| > 14{,}500$, and $> 9 \times 10^6$ sparse affinity pairs), coupling binary assignment variables with continuous co-author service-credit routing breaks the pure bipartite total unimodularity of classical transportation LPs. Off-the-shelf simplex/barrier root relaxations on the resulting $12.9$-million-variable MILP can stall before closing the root gap, requiring specialized combinatorial augmentation that respects both bipartite matching and service-credit network flows.

---

## 2. Formal Problem Formulation and Constraints

### 2.1 Sets, Parameters, and Input Contract

- **Papers ($\mathcal{P}$):** Each paper $p \in \mathcal{P}$ requires $n \in \mathbb{Z}_{>0}$ reviews and has a full author count $m_p = |\mathcal{A}_{\text{full}}(p)| \ge 1$ (counting both pool and non-pool co-authors) and a subset of pool-eligible co-authors $\mathcal{A}(p) \subseteq \mathcal{R}_{\text{auth}}$. Conversely, for any author $r \in \mathcal{R}_{\text{auth}}$, let $\mathcal{P}_{\text{own}}(r) = \{p \in \mathcal{P} : r \in \mathcal{A}(p)\}$ denote the set of papers authored by $r$.
- **Personal Review Debt ($d_r$):** Every reviewing author $r \in \mathcal{R}_{\text{auth}}$ accumulates an exact fractional review debt equal to the sum of their shares across all papers they co-authored:
  $$d_r = \sum_{p \in \mathcal{P}_{\text{own}}(r)} \frac{n}{m_p}, \qquad \forall r \in \mathcal{R}_{\text{auth}},$$
  while volunteers have $d_r = 0$. Crucially, the denominator is the *full* author count $m_p$, so excluding a junior co-author from $\mathcal{R}_{\text{auth}}$ never inflates the personal debt of their senior co-authors.
- **Conflicts of Interest ($\mathcal{C}$) and Sparse Affinities ($A_{r,p}$):**
  - Forbidden pairs $(r, p) \in \mathcal{C}$—arising from self-authorship ($p \in \mathcal{P}_{\text{own}}(r)$), institutional/advisor conflicts, or explicit `-Inf` sentinels in the affinity matrix—are **hard-excluded** from the candidate graph. They are never passed as zero-weight edges to the solver, preventing coverage desperation from assigning a conflicted reviewer.
  - For each reviewer $r$, an external matcher provides top-$K$ affinity scores $A_{r,p} \in [0, 1]$ (with $K \approx 400$--$650$ per reviewer).
  - **Missing-Information (Unscored) Reviewers ($\mathcal{R}_{\text{unscored}}$):** A small subset of reviewers may lack profile text in the external scorer and have *zero* finite affinity entries. Rather than silently waiving their review debt, the system retains their obligations and permits fallback edges to non-conflicted, non-authored papers at a configurable neutral score $s_{\text{fallback}} \in [0, 1]$ (default $0.0$), provided upstream conflict exports include all forbidden pairs for unscored reviewers.

---

### 2.2 The Two-Account Debt and Service-Credit Model

To reconcile individual fairness with paper-level fairness, we maintain **two linked accounts**:

1. **The Personal Load Account ($L_r$):** For each reviewer $r \in \mathcal{R}$, let $x_{r,p} \in \{0, 1\}$ indicate whether reviewer $r$ is assigned to review paper $p \in \mathcal{E}(r)$, where $\mathcal{E}(r)$ is the set of conflict-free candidate papers for $r$. Taking into account any already-committed reviews $c_r^{\text{pledged}}$ (from an earlier round in a multi-round resume), the new assignment load is:
   $$L_r = \sum_{p \in \mathcal{E}(r)} x_{r,p}.$$
2. **The Paper Service-Credit Account ($z_{r,p}$):** Every unit of review work performed by an author $r \in \mathcal{R}_{\text{auth}}$ generates one unit of *service credit* that can be allocated continuously across the papers $p \in \mathcal{P}_{\text{own}}(r)$ authored by $r$ (plus an optional frozen-obligation sink $u_r \ge 0$ when resuming with withdrawn papers):
   $$\sum_{p \in \mathcal{P}_{\text{own}}(r)} z_{r,p} + u_r = L_r + c_r^{\text{pledged}}, \qquad z_{r,p} \ge 0.$$

The total service credited to paper $p$ is $C(p) = \sum_{r \in \mathcal{A}(p)} z_{r,p}$, leaving an unpaid paper balance $B(p) = n - C(p)$.

> **Conservation Identity.** Summing coverage $\sum_{r} x_{r,p} + c_p^{\text{carried}} + s_p = n$ over all papers $p \in \mathcal{P}$ and subtracting total author credit $\sum_{p} C(p) = \sum_{r \in \mathcal{R}_{\text{auth}}} (L_r + c_r^{\text{pledged}} - u_r)$ yields the exact conference-wide accounting identity verified on every solution:
> $$\sum_{p \in \mathcal{P}} B(p) = \sum_{r \in \mathcal{R}_{\text{vol}}} L_r + \sum_{p \in \mathcal{P}} c_p^{\text{carried}} + \sum_{p \in \mathcal{P}} s_p - \sum_{r \in \mathcal{R}_{\text{auth}}} c_r^{\text{pledged}} + \sum_{r \in \mathcal{R}_{\text{auth}}} u_r.$$
> In a fresh single-round run ($c^{\text{carried}} = c^{\text{pledged}} = u = 0$), the aggregate unpaid paper balance $\sum_{p} B(p)$ is compensated *exactly* by total volunteer reviews plus any uncovered shortfall $\sum_p s_p$.

---

### 2.3 Hard Constraints

1. **Soft-Guarded Paper Coverage:** Every paper $p \in \mathcal{P}$ requests $n$ total reviews (including valid carried reviews $c_p^{\text{carried}}$), with nonnegative slack $s_p \ge 0$ penalized at the highest lexicographic priority:
   $$\sum_{r : p \in \mathcal{E}(r)} x_{r,p} + c_p^{\text{carried}} + s_p = n, \qquad \forall p \in \mathcal{P}.$$
2. **Debt-Driven Reviewer Load Bands and Caps:**
   - Each reviewer has an upper capacity $\text{cap}_r$, given by an explicit override $\text{cap}_r^{\text{override}}$ if present, or else:
     $$\text{cap}_r = \begin{cases} \min\big(C_{\max},\, \lceil d_r \rceil + 1\big) & \text{if } r \in \mathcal{R}_{\text{auth}}, \\ \min\big(C_{\max},\, T_{\text{vol}},\, n\big) & \text{if } r \in \mathcal{R}_{\text{vol}}, \end{cases}$$
     where $C_{\max}$ is the global cap (`global_cap`) and $T_{\text{vol}}$ is the volunteer target (`volunteer_target`).
   - For reviewing authors, the normal integer load band restricts $L_r$ to bracket their remaining effective debt $d_r^{\text{eff}} = \max(0, d_r + d_r^{\text{frozen}} - c_r^{\text{pledged}})$:
     $$\underline{L}_r = \lfloor d_r^{\text{eff}} \rfloor, \qquad \overline{L}_r = \min\big(\text{cap}_r,\, \lceil d_r^{\text{eff}} \rceil\big).$$
   - **Cap-Wins Policy (`respect_cap_over_minimum`):** For prolific authors whose personal debt exceeds the conference cap ($\lfloor d_r^{\text{eff}} \rfloor > \text{cap}_r$), enabling `respect_cap_over_minimum = true` pins $\underline{L}_r = \overline{L}_r = \text{cap}_r$, keeping the instance feasible while recording the capped obligation in the audit report.
   - For volunteers, $0 \le L_r \le \max(0, \text{cap}_r - c_r^{\text{pledged}})$, ensuring volunteers are never forced to review when not needed.
3. **Paper-Level Multiplicative Overpayment Guard ($\rho$):** To prevent a multi-author paper's co-authors from collectively performing a disproportionate number of reviews, the total service credit $C(p)$ routed to any paper $p \in \mathcal{P}$ is bounded by:
   $$0 \le \sum_{r \in \mathcal{A}(p)} z_{r,p} \le (1 + \rho)\, n, \qquad \forall p \in \mathcal{P},$$
   where $\rho \ge 0$ (e.g., $\rho \in \{0.0, 0.25, 0.5\}$) controls how much co-author rounding slack or voluntary co-author substitution a single paper can absorb.

---

### 2.4 Soft Objectives and Structural Quality Criteria

Within the feasible space defined by the hard constraints above, the assignment optimizes a hierarchy of structural and quality objectives:

1. **Maximum Coverage (Minimum Shortfall):** Minimize $\sum_{p \in \mathcal{P}} s_p$.
2. **Topical Affinity ($\sum A_{r,p} x_{r,p}$):** Maximize the total expertise score of assigned pairs, with a configurable relative quality-loss budget $\alpha_{\text{loss}} \in [0, 1]$ (`quality_loss`) permitted when trading off secondary fairness or diversity criteria.
3. **Upward-Biased Author Rounding Fairness ($\eta$):** For an author with fractional debt $d_r = k_r + f_r$ ($f_r \in [0, 1)$), we define a slightly upward-shifted target $t_r = d_r + \eta f_r (1 - f_r)$ (`eta` $\in [0, 1]$) and minimize squared deviation $\sum_{r \in \mathcal{R}_{\text{auth}}} (L_r - t_r)^2$, encouraging fractional remainders to round up modestly when capacity permits.
4. **Volunteer Load Balancing:** Minimize $\sum_{r \in \mathcal{R}_{\text{vol}}} L_r^2$ so volunteer work is spread evenly rather than concentrated on a subset of volunteers.
5. **Lead-Reviewer Coverage (`polish_lead_reviewer`):** Every paper $p$ should have at least one assigned reviewer with affinity score $\ge \tau_{\text{lead}}$ (`polish_lead_threshold`, default $0.75$), minimizing total lead deficit $\sum_{p \in \mathcal{P}} \max\big(0,\, \tau_{\text{lead}} - \max_{r \in R(p)} A_{r,p}\big)$.
6. **Same-Paper Conference Co-Author Avoidance (`repair_avoid_same_paper_coauthors`, `polish_avoid_same_paper_coauthors`):** Two reviewers $r_1, r_2 \in \mathcal{R}_{\text{auth}}$ who co-authored a submission $p_0 \in \mathcal{P}$ in the current conference should not be assigned together to review the same destination paper $p$. Separating conference co-authors across distinct papers ensures that if one co-author later asks to shift a review to their co-author, the receiving co-author is not already assigned to that paper.
7. **Co-Reviewer Clique Diversity (`polish_avoid_co_review_cliques`):** Minimize the number of reviewer pairs $(r_1, r_2)$ that co-review $\ge 2$ papers together, preventing accidental reviewing cliques and improving inter-paper calibration independence.
8. **Topical Track Alignment and Concentration (`repair_prefer_authored_tracks`, `polish_avoid_off_track_authors`, `polish_minimize_track_spread`):** When optional paper-to-track mappings are provided (`paper_tracks.csv` or the 3rd column of `papers.csv`), each paper $p$ belongs to a topical track $\text{track}(p) \in \mathcal{T}$, and each author-reviewer $r \in \mathcal{R}_{\text{auth}}$ has a submitted track set $\mathcal{T}_{\text{auth}}(r) = \{\text{track}(p) : r \in \mathcal{A}(p)\}$. As soft preferences: (a) author-reviewers should review within $\mathcal{T}_{\text{auth}}(r)$ whenever possible, and (b) every reviewer should be assigned across as few distinct topical tracks $|\mathcal{T}_{\text{assigned}}(r)|$ as possible.
9. **Worst-Off Paper Equity and Paper Credit Balancing:** Raise the minimum affinity score $\min_{r \in R(p)} A_{r,p}$ on each paper and, once assignments and loads are fixed, minimize the squared unpaid paper balance $\sum_{p \in \mathcal{P}} (n - C(p))^2$ via a continuous convex QP.

---

## 3. System Architecture and Algorithmic Components

To handle both small tracks (where exact MILP optimality is achievable in seconds) and flagship tracks with $> 8{,}000$ papers (where coupled credit constraints stall root simplex relaxations), our system is structured into seven modular components exposed through a unified CLI entry point (`./equiledger`).

```
┌────────────────────────────────────────────────────────────────────────────┐
│ 1. Intake, Preflight & Circulation Gate                                    │
│    (scripts/prepare_final_data.jl, src/Feasibility.jl, src/CoverageFlow.jl)│
│    • Auto-stage candidate-starved overrides & minimal global_cap           │
│    • Validates CSVs, -Inf conflict sentinels, author counts, and caps      │
│    • Checks aggregate supply/demand, inverted bands, candidate bottlenecks │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       ▼
┌────────────────────────────────────────────────────────────────────────────┐
│ 2. Staged Lexicographic MILP + Credit QP & Cold/Migrated Init              │
│    (src/EquiLedger.jl, src/Incumbents.jl, src/CoverageRepair.jl)   │
│    • In-place JuMP expression assembly (O(|E|) build in ~16–22s at scale)  │
│    • Stages: Coverage → [Departure/Stability] → Affinity → Fairness → Vol  │
│    • Atomic checkpoints + cold-start / cross-dataset checkpoint migrator   │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       ▼
┌────────────────────────────────────────────────────────────────────────────┐
│ 3. Credit-Aware Combinatorial Coverage Repair (CoverageRepair/CreditRepair)│
│    • Fast LP credit-witness recovery (0.4s)                                │
│    • Backward O(P+R) credit-reachability BFS + monotonic saturation cache  │
│    • Bottleneck-first, co-author- & track-aware alternating BFS paths      │
│    • Unified coupled credit-and-load handoff when direct roots stall       │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       ▼
┌────────────────────────────────────────────────────────────────────────────┐
│ 4. Fast Multi-Criteria 2-Swap Polisher & Global Credit QP Smoothing        │
│    (src/Polisher.jl, balance_credits)                                      │
│    • Candidate-indexed O(|P|·n·K) 2-swaps within (1 - quality_loss) floor  │
│    • Lexicographic: Lead → Co-Authors → Cliques → Tracks → Equity/Affinity │
│    • Post-polish convex QP smoothing of paper service credits C(p)         │
└──────────────────────────────────────┬─────────────────────────────────────┘
                                       ▼
┌────────────────────────────────────────────────────────────────────────────┐
│ 5. Bottleneck Diagnostics, Visual PDF Reports, CLI & Dynamic Ledger Resume │
│    (./equiledger, src/Reporting.jl, src/Resume.jl, monitor_run.jl)       │
│    • Actionable bottleneck_cut.csv, paper_quality.csv & track CSVs         │
│    • Independent solution verifier + CairoMakie PDF diagnostics            │
│    • Stability-first mid-process resume with persistent ledger.csv         │
└────────────────────────────────────────────────────────────────────────────┘
```

### 3.1 Component 1: Automated Intake, Necessary-Condition Preflight, and Circulation Gate (`scripts/prepare_final_data.jl`, `src/Feasibility.jl`, `src/CoverageFlow.jl`)
Before building a multi-million-variable optimization model, the intake and preflight layer executes four checks:
- **Automated Final-Data Intake (`./equiledger prepare`, `scripts/prepare_final_data.jl`):** Scans raw exports, detects data-constrained authors whose conflict-free candidate count $|\mathcal{E}(r)| < \lfloor d_r \rfloor$ (`candidate_capped`), writes a staged copy with automatic per-reviewer `cap_override = |E(r)|`, logs all overrides to `intake_exceptions.csv`, copies optional `paper_tracks.csv` mappings, and selects the minimal integer `global_cap >= 8` satisfying $\sum_{r} \overline{L}_r \ge n|\mathcal{P}|$ under `respect_cap_over_minimum = true`.
- **Aggregate capacity balance:** Verifies $\sum_{r} \underline{L}_r \le n|\mathcal{P}| \le \sum_{r} \overline{L}_r$.
- **Band consistency:** Detects any reviewer with $\underline{L}_r > \overline{L}_r$ (e.g., prolific authors when `respect_cap_over_minimum = false`) and reports exact counts of authors pinned to `global_cap`.
- **Reviewer and paper degree bottlenecks:** Flags any reviewer whose conflict-free candidate count $|\mathcal{E}(r)| < \underline{L}_r$ (`candidate_capped`) and any paper with fewer than $n$ eligible reviewers.
- **Exact circulation check (`solve_coverage_flow`):** For instances where per-paper credit caps $(1+\rho)n$ are integer, builds a compact directed circulation network (source $\to$ authored paper credit node $\to$ author $\to$ destination paper $\to$ sink) that tests full-coverage existence with far fewer rows than the full MILP.

### 3.2 Component 2: Staged Lexicographic MILP/QP Solver, Warm-Start Checkpointing, and Cold/Migrated Initialization (`src/EquiLedger.jl`, `src/Incumbents.jl`, `src/CoverageRepair.jl`)
Rather than combining coverage, affinity, and fairness with arbitrary penalty weights—which either sacrifice coverage when weights are mis-scaled or cause severe numerical ill-conditioning—the exact solver executes a **staged lexicographic pipeline** on a single live JuMP/HiGHS model:
1. **Stage 1 (Coverage):** Minimize $\sum_{p} s_p$, then lock total shortfall to its best achieved value.
2. **Stage 1b/1c (Optional Exception Departure / Resume Stability):** When proposing band exceptions (`propose_exceptions`), minimize total load departure outside normal bands; when resuming (`resume_pipeline`), maximize retained surviving assignments.
3. **Stage 2 (Affinity):** Maximize $\sum_{(r,p)} A_{r,p} x_{r,p} = A^*$, then lock affinity to $\ge (1 - \alpha_{\text{loss}}) A^* - \varepsilon$.
4. **Stage 3 (Author Fairness):** Minimize $\sum_{r \in \mathcal{R}_{\text{auth}}} (L_r - t_r)^2$ via exact piecewise-linear epigraph constraints on integer loads, then lock fairness.
5. **Stage 4 (Volunteer Load Balancing):** Minimize $\sum_{r \in \mathcal{R}_{\text{vol}}} L_r^2$ via integer epigraph cuts.
6. **Stage 5 (Continuous Paper Credit Balancing):** With integer assignments $x_{r,p}$ and loads $L_r$ fixed, `balance_credits` solves a standalone continuous convex QP minimizing $\sum_{p \in \mathcal{P}} (n - C(p))^2$ (or a fast zero-objective feasibility LP in $0.4\text{s}$ when recovering a credit witness for heuristic repair).

**Engineering for Scale and Fast Warm/Cold Initialization:**
- **In-Place Expression Assembly:** Profiling on $500$- and $8{,}100$-paper instances revealed that naive JuMP `+=` expression accumulation triggered quadratic `OrderedDict` copying during model construction ($1{,}925\text{s}$ at full scale). Replacing all objective and constraint assembly with in-place `add_to_expression!` reduced full-scale model construction ($12.94 \times 10^6$ binary variables) to **$13$--$22$ seconds**.
- **Atomic Warm-Start Checkpointing (`src/Incumbents.jl`):** Writes `warm_start.csv`, `credit_start.csv`, and `incumbent.toml` even when a stage hits its time limit, enabling immediate downstream combinatorial repair without re-solving the credit LP.
- **Cold-Start and Cross-Dataset Checkpoint Migration (`initialize_feasible_assignment`):** When a final export arrives with added/withdrawn papers or updated conflicts—or when starting from scratch (`--hint none`) without waiting for a multi-hour MILP run—`initialize_feasible_assignment` filters any prior `warm_start.csv` down to valid, unconflicted pairs on surviving papers and reviewers, satisfies all reviewer lower bounds $\underline{L}_r$ via credit-feasible augmenting paths, and constructs a verified initial `Solution` in seconds.

### 3.3 Component 3: Credit-Aware Combinatorial Coverage Repair (`src/CoverageRepair.jl`, `src/CreditRepair.jl`)
When the MILP coverage stage terminates at its time limit on an $8{,}183$-paper instance, its feasible incumbent still exhibits a large coverage shortfall ($4{,}436$ missing reviews), and volunteer-only augmenting paths can only close $358$ of those slots because volunteers quickly saturate their caps. Increasing an author's load $L_r \to L_r + 1$ is only legal if $L_r < \overline{L}_r$ **and** one additional unit of service credit can be routed through the co-author credit network without violating $\sum_{r \in \mathcal{A}(p)} z_{r,p} \le (1 + \rho)n$ on any paper.

Our combinatorial repair engine solves this coupled problem directly in four coordinated steps:

1. **Backward Credit-Reachability BFS (`credit_reachable`):** At the start of each augmenting-path search, a single $O(|\mathcal{P}| + |\mathcal{R}|)$ backward BFS starts from all papers with slack credit capacity ($C(p) < (1+\rho)n$) and all authors with frozen-credit slack, traversing residual co-author credit edges ($z_{r,p} > 0$) to mark every author $r \in \mathcal{R}_{\text{auth}}$ who can legally absorb $+1$ unit of service credit.
2. **Fast Maximal 1-Hop Pass & Bottleneck-First, Co-Author- & Track-Aware Alternating BFS (`repair_coverage`):** Before running multi-hop BFS, a fast 1-hop pass iterates over deficient papers in bottleneck-first order (lowest candidate degree $\deg_{\text{cand}}(p)$) and greedily assigns the highest-affinity directly available spare reviewer (preferring volunteers, avoiding same-paper conference co-authors, and preferring in-track assignments). Next, all remaining volunteers with $L_r < \overline{L}_r$ and credit-reachable authors with $L_r < \overline{L}_r$ seed a multi-source level-by-level alternating BFS over candidate edges $(r, p)$ (sorted by descending affinity) and existing assignments $(p, r')$. Within the shortest reachable hop level, target selection prioritizes:
   $$\text{key}(r, p) = \big(\mathbb{I}[\text{assigned}(p) \cap \text{CoAuthors}(r) \neq \emptyset],\; \mathbb{I}[\text{track}(p) \notin \mathcal{T}_{\text{auth}}(r)],\; \deg_{\text{cand}}(p)\big),$$
   preferring deficient papers without an already-assigned conference co-author of $r$, preferring deficient papers within an author-reviewer's own submitted topical track(s) $\mathcal{T}_{\text{auth}}(r)$ when track mappings are provided, and breaking ties in favor of the most constrained paper (lowest candidate degree $\deg_{\text{cand}}(p)$).
3. **Fractional/Integral Credit Augmentation (`augment_service_credit`):** When an augmenting path rooted at an author $r_{\text{root}}$ reaches a deficient paper, `augment_service_credit` pushes $1.0$ unit of credit from $r_{\text{root}}$ to slack authored papers (splitting across fractional slots such as $0.5 + 0.5$ when needed). A monotonic `credit_saturated` cache prevents re-probing roots whose credit component is full.
4. **Unified Coupled Credit-and-Load Handoff (`_coupled_credit_and_load_step!`):** If direct credit-reachable roots exhaust all paths while shortfall remains, the repair engine searches for a coupled 2-part move: a credit-blocked author $r_{\text{take}}$ ($L_{r_{\text{take}}} < \overline{L}_{r_{\text{take}}}$) shifts $1$ unit of paper credit to a co-author $r_{\text{drop}}$ ($L_{r_{\text{drop}}} > \underline{L}_{r_{\text{drop}}}$) via `shift_credit_to_coauthor`, while a vertex-disjoint alternating path from a spare root absorbs one of $r_{\text{drop}}$'s existing review assignments.

### 3.4 Component 4: Multi-Criteria $2$-Swap Polisher (`src/Polisher.jl`)
Once coverage repair terminates, `polish_assignments` refines assignment quality and structural diversity using $2$-swaps: given two papers $p_1, p_2$ with assigned reviewers $r_1 \in R(p_1), r_2 \in R(p_2)$ such that $r_1 \notin R(p_2)$, $r_2 \notin R(p_1)$, and both cross-edges $(r_1, p_2)$ and $(r_2, p_1)$ are conflict-free candidates, swapping $(r_1, p_1), (r_2, p_2) \leftrightarrow (r_1, p_2), (r_2, p_1)$ **leaves every reviewer's load $L_r$ and every paper's coverage $|R(p)|$ strictly unchanged**. Consequently:
- Every reviewer load band $[\underline{L}_r, \overline{L}_r]$ and cap remains satisfied.
- The service-credit witness $(z, u)$ remains $100\%$ valid without any LP re-solve.

Subject to the global affinity floor $\text{Aff}_{\text{new}} \ge (1 - \alpha_{\text{loss}})\,\text{Aff}_{\text{init}}$, a swap is accepted if it lexicographically improves:
1. **Lead-Reviewer Deficit (with Adaptive Per-Paper Target):** Strictly reduces $\sum_{p \in \{p_1,p_2\}} \max(0, \tau_{\text{lead}}(p) - \max_{r \in R(p)} A_{r,p})$, where $\tau_{\text{lead}}(p) = \min(\tau_{\text{lead}},\, 0.85 \max_{r} A_{r,p})$ adapts automatically to datasets with lower raw score scales so that papers whose highest achievable score in the pool is below $\tau_{\text{lead}}$ do not block downstream diversity and track-concentration swaps.
2. **Same-Paper Conference Co-Authors:** Holds lead deficit constant and strictly reduces the number of current-conference co-author pairs assigned to the same paper ($\Delta_{\text{coauthor}} < 0$).
3. **Co-Reviewer Clique Overlaps:** Holds lead deficit and same-paper co-author pairs constant ($\Delta_{\text{coauthor}} = 0$) and strictly reduces $\sum_{\{r_a, r_b\}} \max(0, \text{shared}(r_a, r_b) - 1)$ ($\Delta_{\text{overlap}} < 0$).
4. **Topical Track Alignment & Concentration (Optional when `paper_tracks.csv` is supplied):** Holds the first three criteria non-worse and (a) strictly reduces off-track assignments for author-reviewers ($\text{track}(p) \notin \mathcal{T}_{\text{auth}}(r)$, controlled by `polish_avoid_off_track_authors`), then (b) strictly reduces reviewer multi-track spread $\sum_r \max(0, |\mathcal{T}_{\text{assigned}}(r)| - 1)$ (controlled by `polish_minimize_track_spread`).
5. **Worst-Off Paper Equity & Total Affinity:** Holds all structural criteria non-worse and either raises $\min(s_{\min}(p_1), s_{\min}(p_2))$ without affinity loss or raises total affinity $\Delta_{\text{aff}} > 0$ without lowering $\min(s_{\min}(p_1), s_{\min}(p_2))$.

**Candidate-Adjacency Indexing for $O(|\mathcal{P}| \cdot n \cdot K)$ Scan Complexity:** Instead of scanning all $\binom{|\mathcal{P}|}{2} \approx 3.35 \times 10^7$ paper pairs per pass, `polish_assignments` pre-sorts each reviewer's eligible candidate list $\mathcal{E}(r_1)$ by descending affinity and iterates over $p_1 \in \mathcal{P}$, $r_1 \in R(p_1)$, and $p_2 \in \mathcal{E}(r_1)$. This skips non-candidate cross-edges automatically, visits highest-affinity swap targets first, and scales linearly in the sparse candidate degree $K \approx 400$.

**Post-Polish Global Credit Smoothing:** After `polish_assignments` finishes, the pipeline invokes `balance_credits(I, cfg, loads; feasibility_only=false)` to solve the standalone continuous convex QP over the fixed final loads $L_r$, globally minimizing $\sum_{p \in \mathcal{P}} (n - C(p))^2$ so that paper-level service credits are smoothed across co-authored papers rather than reflecting arbitrary augmenting-path order.

### 3.5 Component 5: Actionable Bottleneck Diagnostics and Full Audit Reporting (`write_bottleneck_cut`, `write_reports`, `src/Reporting.jl`)
When $100\%$ coverage is mathematically blocked by local capacity constraints, chairs need to know *which specific constraint* to relax. `write_bottleneck_cut` performs a backward reachability traversal in the alternating residual graph starting from all remaining deficient papers ($s_p > 0$) and exports `bottleneck_cut.csv`, classifying every reviewer in the cut into one of three actionable blockers:
- `reviewer_cap`: The reviewer reached their hard cap (`cap_override` or `global_cap`).
- `author_upper_band`: The author reached $\lceil d_r \rceil < \text{cap}_r$ (relaxable via `propose_exceptions`).
- `paper_credit_cap`: The author has personal load slack ($L_r < \overline{L}_r$), but every paper they co-authored has reached its $(1+\rho)n$ service-credit ceiling (relaxable by increasing $\rho$).

All solutions—including constraint-verified `HEURISTIC_FEASIBLE` solutions produced by the repair-and-polish pipeline—are independently checked by `verify_solution` (verifying coverage equations, conflict/self-review absence, load bands, credit conservation, paper credit caps, and the conference-wide accounting identity) before `write_reports` and `src/Reporting.jl` export the complete audit bundle:
- `assignments.csv`: Every assigned `(reviewer_id, paper_id, affinity_score, credit_allocated)` tuple.
- `reviewer_loads.csv`: Per-reviewer kind, personal debt $d_r$, load band $[\underline{L}_r, \overline{L}_r]$, cap, assigned load $L_r$, and residual $L_r - d_r$.
- `paper_service.csv` & `credit_attribution.csv`: Per-paper author counts, coverage, shortfall $s_p$, service credit $C(p)$, unpaid balance $B(p) = n - C(p)$, and exact `(reviewer_id, paper_id, credit)` attributions $z_{r,p}$.
- `paper_quality.csv`: Per-paper coverage, shortfall, minimum/maximum/mean affinity score, fallback reviewer count, lead-reviewer indicator ($\ge \tau_{\text{lead}}$), and same-paper co-author pair count.
- `reviewer_tracks.csv` & `track_summary.csv` *(when topical tracks are supplied)*: Per-reviewer authored vs. assigned track counts, track ID lists, in-track vs. off-track review counts, and per-track paper/review/author/reviewer summaries.
- `summary.txt` & `report.pdf`: Human-readable summary (including comparative statistics on how many tracks authors submit across vs. how many tracks reviewers are assigned across, and the percentage of author reviews within their submitted tracks) and a multi-panel CairoMakie PDF diagnostic report (`report.pdf`, including side-by-side histograms of author submission track spread vs. reviewer assigned track spread).
- `ledger.csv`: Initial persistent obligation and assignment state ready for subsequent `resume` rounds.

### 3.6 Component 6: Dynamic Multi-Round Resume and Persistent Ledger (`src/Resume.jl`)
Conferences are dynamic: papers are withdrawn after assignments go out, reviewers submit early reviews, or newly discovered conflicts invalidate an in-progress assignment. `resume_pipeline` (`./equiledger resume`) manages mid-process repair through a persistent `ledger.csv` with three design guarantees:
1. **Frozen Debt on Withdrawn Papers:** If an author's submission is withdrawn after review assignment begins, their original obligation is frozen in `ledger.csv` rather than retroactively erased, preventing strategic submit-and-withdraw gaming.
2. **Decoupled Service Credit vs. Paper Coverage:** A reviewer who completed a review on a subsequently withdrawn paper (or a review later invalidated by a chair-discovered conflict) **retains their personal service credit** ($c_r^{\text{pledged}}$ reduces their remaining effective debt $d_r^{\text{eff}}$), while the paper's active coverage count reflects only valid, unconflicted reviews on surviving papers.
3. **Stability-First Re-Optimization:** Surviving assignments from the previous round are passed as `stability_pairs` and maximized immediately after coverage before re-optimizing affinity, minimizing disruptive reassignments (`dropped_for_repair` in `changes.csv`).

### 3.7 Component 7: Unified CLI Entry Point and Process Telemetry (`./equiledger`, `scripts/cli.jl`, `scripts/monitor_run.jl`)
All workflows are exposed through the single `./equiledger` command-line interface (which automatically resolves Julia and activates the project environment with multi-threading `-t auto`):
- `./equiledger full <raw_dir> <out_dir> [options]`: Runs automated intake (`prepare`) followed by warm/cold initialization, combinatorial coverage repair, multi-criteria $2$-swap polishing, QP credit smoothing, verification, and full CSV/PDF reporting (`assign`).
- `./equiledger prepare <raw_dir> <staged_dir> [options]`: Stages raw exports, resolves candidate-starved reviewer caps, and writes `intake_exceptions.csv` and `intake_summary.toml`.
- `./equiledger assign <staged_dir> <out_dir> [options]`: Runs the assignment, repair, polishing, credit-smoothing, and reporting pipeline (`--hint <warm_start.csv|none>`).
- `./equiledger ablation <staged_dir> <out_dir> [options]`: Executes the 9-variant cumulative ablation study.
- `./equiledger resume <prev_dir> <new_dir> <prev_assign> <ledger> <out_dir>`: Runs ledger-backed multi-round resume.
- `./equiledger check <data_dir>` & `./equiledger test`: Runs preflight/circulation feasibility checks or the regression test suite.
For long-running remote executions, `scripts/monitor_run.jl` wraps any command in a dependency-free Julia `/proc` heartbeat monitor that records CPU core utilization, RSS memory, thread counts, and UTC `[STAGE]` transitions to `telemetry.jsonl`.

---

## 4. Empirical Results on Real Conference Data and Ablation Framework

### 4.1 Real-Data Benchmark Setup (Preliminary vs. Final Export)
We evaluated the system on two full conference snapshots:
1. **Preliminary Export (`assignment-20261030T111556Z`):** $|\mathcal{P}| = 8{,}183$ papers ($32{,}732$ required reviews at $n = 4$), $|\mathcal{R}| = 14{,}504$ reviewers ($11{,}665$ reviewing authors, $2{,}839$ volunteers, $472$ unscored reviewers), $9{,}048{,}543$ finite affinity rows, and $5{,}508{,}379$ conflict pairs (requiring `global_cap = 11` for aggregate capacity).
2. **Final Production Export (`assignment-20261031-final`):**
   - **Submissions & Topical Tracks:** $|\mathcal{P}| = 8{,}183$ papers ($32{,}732$ required reviews at $n = 4$) across $|\mathcal{T}| = 12$ topical tracks (`Econ`, `WebInfra`, `Search`, `Social`, `Graph`, `WebMining`, `Security`, `Eval`, `Semantics`, `Brave`, `UserModel`, `Responsible`; $100\%$ track coverage).
   - **Reviewer Pool:** $|\mathcal{R}| = 14{,}772$ reviewers ($11{,}695$ reviewing authors and $3{,}077$ volunteers; only $49$ unscored reviewers after canonical ID resolution).
   - **Sparse Graph:** $9{,}007{,}929$ finite affinity rows and $6{,}299{,}970$ explicit conflict pairs.
   - **Automated Intake Configuration (`./equiledger prepare`):** Selected the default minimal **`global_cap = 8`** ($\sum_r u_r = 33{,}630 \ge 32{,}732$), `respect_cap_over_minimum = true` ($57$ prolific authors pinned to cap $8$), `rho = 0.5`, `quality_loss = 0.0`, `polish_lead_threshold = 0.75`, and $3$ automated candidate-starved `cap_override` exceptions (`~Chuanliu_Liu1`: $1$, `~Qunsheng_Zhang1`: $1$, `~Enze_Pan1`: $18$).

---

### 4.2 Complete 12-Variant Ablation Study on Final Conference Data (`assignment-20261031-final`)
Every methodological mechanism in the repair and polishing pipeline is controlled by an explicit `Config` toggle and was evaluated end-to-end by `./equiledger ablation` (`--repair-seconds 120 --polish-seconds 60`) on the final conference export. All $12$ variants passed `verify_solution` with zero constraint errors:

| Variant | Description | Shortfall | Coverage (%) | Total Affinity | Mean Affinity | Lead Deficit | Co-Author Same-Paper Pairs | Co-Review Overlaps | Off-Track Author Reviews | Reviewer Extra Tracks | Repair (s) | Polish Swaps | Polish (s) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `0_checkpoint` | Initial starting assignment (migrated + lower-bound init) | $6{,}853$ | $79.06\%$ | $21{,}911.48$ | $0.8467$ | $0.12$ | $27$ | $18$ | $10{,}511$ | $8{,}039$ | $0.00$ | $0$ | $0.00$ |
| `1_repair_volunteer_only` | Repair: volunteer roots only | $3{,}821$ | $88.33\%$ | $24{,}410.50$ | $0.8443$ | $0.05$ | $27$ | $136$ | $10{,}510$ | $9{,}605$ | $9.16$ | $0$ | $0.00$ |
| `2_repair_author_roots` | + Credit-aware author roots & coupled handoff | **$0$** | **$100.00\%$** | $27{,}638.23$ | $0.8444$ | $0.00$ | $42$ | $72$ | $13{,}264$ | $11{,}500$ | $76.26$ | $0$ | $0.00$ |
| `3_repair_affinity_sorted` | + Affinity-sorted candidate edges | $0$ | $100.00\%$ | $27{,}638.23$ | $0.8444$ | $0.00$ | $42$ | $72$ | $13{,}264$ | $11{,}500$ | $77.36$ | $0$ | $0.00$ |
| `4_repair_bottleneck_first` | + Bottleneck-first target ordering | $0$ | $100.00\%$ | $27{,}644.65$ | $0.8446$ | $0.00$ | $39$ | $76$ | $13{,}298$ | $11{,}542$ | $77.37$ | $0$ | $0.00$ |
| `5_repair_coauthor_filter` | + Soft same-paper co-author target filter | $0$ | $100.00\%$ | $27{,}643.86$ | $0.8446$ | $0.00$ | **$27$** | $76$ | $13{,}293$ | $11{,}549$ | $77.58$ | $0$ | $0.00$ |
| `6_repair_full_with_tracks` | + Soft author-track preference (Full repair, no polish) | $0$ | $100.00\%$ | $27{,}639.09$ | $0.8444$ | $0.00$ | $27$ | $75$ | **$10{,}972$** | $11{,}439$ | $77.49$ | $0$ | $0.00$ |
| `7_polish_lead_only` | + Polish: lead-reviewer coverage only | $0$ | $100.00\%$ | $27{,}639.09$ | $0.8444$ | $0.00$ | $27$ | $75$ | $10{,}972$ | $11{,}439$ | $77.49$ | $0$ | $30.57$ |
| `8_polish_lead_and_coauthor` | + Polish: same-paper co-author separation | $0$ | $100.00\%$ | $27{,}639.24$ | $0.8444$ | $0.00$ | **$0$** | $74$ | $10{,}973$ | $11{,}440$ | $77.49$ | $27$ | $59.68$ |
| `9_polish_add_cliques` | + Polish: co-reviewer clique separation | $0$ | $100.00\%$ | $27{,}639.68$ | $0.8444$ | $0.00$ | $0$ | **$0$** | $10{,}976$ | $11{,}455$ | $77.49$ | $99$ | $58.88$ |
| `10_polish_add_tracks` | + Polish: topical track alignment & concentration | $0$ | $100.00\%$ | $27{,}848.69$ | $0.8508$ | $0.00$ | $0$ | $0$ | **$407$** | **$1{,}255$** | $77.49$ | $24{,}446$ | $60.01$ |
| `11_full_pipeline` | + Polish: worst-off paper equity & affinity (Full pipeline) | **$0$** | **$100.00\%$** | **$28{,}858.97$** | **$0.8817$** | **$0.00$** | **$0$** | **$0$** | **$376$** | **$992$** | **$77.49$** | **$126{,}490$** | **$60.00$** |

#### Key Findings from the Final Ablation Study:
1. **100.00% Coverage Unlocked by Credit-Aware Author Roots (`1_repair_volunteer_only` $\to$ `2_repair_author_roots`):**
   - Volunteer-only repair (`1_repair_volunteer_only`) adds $3{,}032$ paths in $9.16\text{s}$ and stalls at $88.33\%$ coverage ($3{,}821$ unfilled review slots).
   - Enabling credit-aware author roots (`2_repair_author_roots`) finds all **$6{,}853$ augmenting paths** in $76.26\text{s}$, eliminating every remaining shortfall slot (**$32{,}732 / 32{,}732 = 100.00\%$ coverage**) while keeping `global_cap = 8`.
2. **Repair-Time Soft Target Filters (`4` $\to$ `5` $\to$ `6`):**
   - Adding the same-paper co-author BFS filter (`5_repair_coauthor_filter`) prevents any new same-paper co-author pairings during the $6{,}853$ repair paths (holding pairs at $27$ instead of rising to $39$–$42$).
   - Adding the repair-time author-track preference (`6_repair_full_with_tracks`) immediately prevents $2{,}321$ off-track author assignments during coverage repair ($13{,}293 \to 10{,}972$) at zero cost to coverage or runtime.
3. **Surgical Elimination of Co-Author and Clique Overlaps (`8` & `9`):**
   - Stage B (`8_polish_lead_and_coauthor`) eliminates all $27$ same-paper conference co-author pairs in exactly $27$ swaps.
   - Stage C (`9_polish_add_cliques`) eliminates all remaining $74$ multi-paper co-reviewer overlaps in $72$ additional swaps ($99$ total swaps), leaving **zero co-author pairs on the same paper and zero reviewer pairs co-reviewing $\ge 2$ papers**.
4. **Massive Impact of Topical Track Alignment & Concentration (`9` $\to$ `10` $\to$ `11`):**
   - Enabling track alignment and concentration (`10_polish_add_tracks`, $24{,}446$ swaps) reduces off-track author-reviewer assignments by **$96.3\%$** ($10{,}976 \to 407$, further refined to **$369$–$376$** in the full pipeline, meaning **$98.2\%$ of all $20{,}827$ author-reviewer reviews are inside the author's submitted track(s)**).
   - Simultaneously, reviewer extra-track spread drops by **$91.3\%$** ($11{,}455 \to 979$–$992$): **$93.5\%$ of active reviewers ($13{,}579 / 14{,}522$) are assigned to papers in only a single track** (mean $1.07$ assigned tracks per reviewer, compared to $1.41$ submitted tracks per author).
5. **Substantial Affinity & Equity Gains (`10` $\to$ `11_full_pipeline`):**
   - Adding Stage E (`11_full_pipeline`, $126{,}490$ total swaps in $60\text{s}$) boosts total affinity from $27{,}639.09 \to 28{,}858.97$–$28{,}860.97$ (**$+1{,}221.88$ total affinity**, raising mean affinity per review from **$0.8444 \to 0.8817$**) while preserving $100\%$ coverage, $0$ lead deficit, $0$ same-paper co-author pairs, and $0$ co-review clique overlaps.

---

### 4.3 Per-Track Final Coverage and Alignment Breakdown (`track_summary.csv`)

| Track ID | Papers | Required Reviews | Assigned Reviews | Shortfall | Submitting Authors | Assigned Reviewers | In-Track Author Reviews | Off-Track Author Reviews | Author In-Track % |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `Search` | $1{,}963$ | $7{,}852$ | $7{,}852$ | $0$ | $3{,}770$ | $3{,}671$ | $5{,}232$ | $34$ | $99.4\%$ |
| `Security` | $1{,}106$ | $4{,}424$ | $4{,}424$ | $0$ | $2{,}115$ | $2{,}117$ | $3{,}037$ | $34$ | $98.9\%$ |
| `WebInfra` | $1{,}028$ | $4{,}112$ | $4{,}112$ | $0$ | $2{,}115$ | $1{,}942$ | $2{,}591$ | $34$ | $98.7\%$ |
| `WebMining` | $904$ | $3{,}616$ | $3{,}616$ | $0$ | $2{,}018$ | $1{,}757$ | $2{,}300$ | $25$ | $98.9\%$ |
| `Graph` | $726$ | $2{,}904$ | $2{,}904$ | $0$ | $1{,}400$ | $1{,}271$ | $2{,}015$ | $22$ | $98.9\%$ |
| `Eval` | $494$ | $1{,}976$ | $1{,}976$ | $0$ | $1{,}019$ | $927$ | $984$ | $17$ | $98.3\%$ |
| `Semantics` | $457$ | $1{,}828$ | $1{,}828$ | $0$ | $1{,}002$ | $855$ | $1{,}102$ | $16$ | $98.6\%$ |
| `Econ` | $435$ | $1{,}740$ | $1{,}740$ | $0$ | $671$ | $720$ | $961$ | $29$ | $97.1\%$ |
| `UserModel` | $422$ | $1{,}688$ | $1{,}688$ | $0$ | $1{,}025$ | $833$ | $909$ | $14$ | $98.5\%$ |
| `Social` | $334$ | $1{,}336$ | $1{,}336$ | $0$ | $692$ | $622$ | $764$ | $11$ | $98.6\%$ |
| `Responsible` | $244$ | $976$ | $976$ | $0$ | $498$ | $468$ | $481$ | $17$ | $96.6\%$ |
| `Brave` | $70$ | $280$ | $280$ | $0$ | $149$ | $164$ | $80$ | $25$ | $76.2\%$ |
| **Total / Overall** | **$8{,}183$** | **$32{,}732$** | **$32{,}732$** | **$0$** | — | — | **$20{,}456$** | **$278$** | **$98.7\%$** |

---

### 4.4 Cold-Start Ablation Study under Strict `global_cap = 6` (`output/assignment-20261031-final/ablation/ablation_summary.md`)

With the fast maximal 1-hop pass (`0b7919b`) and strict `global_cap = 6` ($\sum_r l_r = 11{,}125$, $\sum_r u_r = 33{,}361$, $110$ prolific authors pinned to $6$), even a cold-start initialization ($21{,}607$ initial shortfall slots) converges to **$100.00\%$ coverage in $4.32\text{s}$** of repair time:

| Variant | Description | Shortfall | Coverage (%) | Total Affinity | Mean Affinity | Lead Deficit | Co-Author Same-Paper Pairs | Co-Review Overlaps | Off-Track Author Reviews | Reviewer Extra Tracks | Repair (s) | Polish Swaps | Polish (s) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `0_checkpoint` | Initial starting assignment (unrepaired) | $21{,}607$ | $33.99\%$ | $10{,}192.80$ | $0.9162$ | $0.00$ | $693$ | $311$ | $5{,}773$ | $2{,}279$ | $0.00$ | $0$ | $0.00$ |
| `1_repair_volunteer_only` | Repair: volunteer roots only | $9{,}305$ | $71.57\%$ | $20{,}403.05$ | $0.8709$ | $25.58$ | $692$ | $1{,}385$ | $5{,}777$ | $7{,}976$ | $0.64$ | $0$ | $0.00$ |
| `2_repair_author_roots` | + Credit-aware author roots & coupled handoff | **$0$** | **$100.00\%$** | $28{,}236.43$ | $0.8627$ | $24.00$ | $738$ | $1{,}409$ | $12{,}283$ | $10{,}706$ | $3.62$ | $0$ | $0.00$ |
| `3_repair_affinity_sorted` | + Affinity-sorted candidate edges | $0$ | $100.00\%$ | $29{,}018.85$ | $0.8866$ | $21.75$ | $890$ | $974$ | $12{,}150$ | $9{,}439$ | $31.39$ | $0$ | $0.00$ |
| `4_repair_bottleneck_first` | + Bottleneck-first target ordering | $0$ | $100.00\%$ | $28{,}256.80$ | $0.8633$ | $0.75$ | $721$ | $1{,}142$ | $12{,}161$ | $10{,}538$ | $4.22$ | $0$ | $0.00$ |
| `5_repair_coauthor_filter` | + Soft same-paper co-author target filter | $0$ | $100.00\%$ | $28{,}256.71$ | $0.8633$ | $0.75$ | $694$ | $1{,}142$ | $12{,}166$ | $10{,}525$ | $4.31$ | $0$ | $0.00$ |
| `6_repair_full_with_tracks` | + Soft author-track preference (Full repair, no polish) | $0$ | $100.00\%$ | $28{,}252.56$ | $0.8631$ | $0.75$ | $693$ | $1{,}147$ | **$6{,}811$** | $10{,}400$ | $4.32$ | $0$ | $0.00$ |
| `7_polish_lead_only` | + Polish: lead-reviewer coverage only | $0$ | $100.00\%$ | $28{,}252.57$ | $0.8631$ | **$0.00$** | $693$ | $1{,}146$ | $6{,}811$ | $10{,}400$ | $4.32$ | $1$ | $60.00$ |
| `8_polish_lead_and_coauthor` | + Polish: same-paper co-author separation | $0$ | $100.00\%$ | $28{,}214.84$ | $0.8620$ | $0.00$ | **$0$** | $983$ | $6{,}995$ | $10{,}495$ | $4.32$ | $640$ | $59.72$ |
| `9_polish_add_cliques` | + Polish: co-reviewer clique separation | $0$ | $100.00\%$ | $28{,}206.60$ | $0.8617$ | $0.00$ | $0$ | **$0$** | $7{,}159$ | $10{,}653$ | $4.32$ | $1{,}616$ | $59.36$ |
| `10_polish_add_tracks` | + Polish: topical track alignment & concentration | $0$ | $100.00\%$ | $27{,}955.14$ | $0.8541$ | $0.00$ | $0$ | $0$ | **$301$** | **$1{,}348$** | $4.32$ | $20{,}365$ | $60.00$ |
| `11_full_pipeline` | + Polish: worst-off paper equity & affinity (Full pipeline) | **$0$** | **$100.00\%$** | **$28{,}856.88$** | **$0.8816$** | **$0.00$** | **$0$** | **$0$** | **$273$** | **$995$** | **$4.32$** | **$108{,}687$** | **$60.00$** |

---

### 4.5 Overview Comparison Across Policy Regimes and Final Exports (`global_cap = 8` vs. Strict `global_cap = 6`)

| Metric | Early Export (`20261030`, `global_cap = 11`) | Export `20261031-final` (`global_cap = 8`) | Export `20261031-final` (Strict `global_cap = 6`, Warm-Start) | Export `20261031-final` (Strict `global_cap = 6`, Cold-Start) | **Updated Export `20261103-final` (Strict `global_cap = 6`)** |
|---|---:|---:|---:|---:|---:|
| Papers / Required Reviews ($n = 4$) | $8{,}183$ / $32{,}732$ | $8{,}183$ / $32{,}732$ | $8{,}183$ / $32{,}732$ | $8{,}183$ / $32{,}732$ | **$8{,}171$ / $32{,}684$** |
| Reviewer Pool (Authors / Volunteers) | $14{,}504$ ($11{,}665$ / $2{,}839$) | $14{,}772$ ($11{,}695$ / $3{,}077$) | $14{,}772$ ($11{,}695$ / $3{,}077$) | $14{,}772$ ($11{,}695$ / $3{,}077$) | **$14{,}823$ ($11{,}687$ / $3{,}136$)** |
| Unscored Reviewers (Fallback) | $472$ | $49$ | $49$ | $49$ | **$49$** |
| Aggregate Load Band $[\sum l_r, \sum u_r]$ | $[11{,}402, 32{,}767]$ | $[11{,}320, 33{,}630]$ | $[11{,}125, 33{,}361]$ | $[11{,}125, 33{,}361]$ | **$[11{,}106, 33{,}570]$** |
| Authors Pinned to `global_cap` | $26$ | $57$ | $110$ | $110$ | **$110$** |
| Maximum Assigned Load ($\max_r L_r$) | $11$ | $18$ (`cap_override`) | **$6$ (strict)** | **$6$ (strict)** | **$6$ (strict)** |
| Assigned Reviews / Shortfall | $32{,}709$ / $23$ ($99.93\%$) | **$32{,}732$ / $0$ ($100.00\%$)** | **$32{,}732$ / $0$ ($100.00\%$)** | **$32{,}732$ / $0$ ($100.00\%$)** | **$32{,}684$ / $0$ ($100.00\%$)** |
| Active Reviewers ($\ge 1$ review) | — | $14{,}522 / 14{,}772$ ($98.3\%$) | $14{,}584 / 14{,}772$ ($98.7\%$) | $14{,}584 / 14{,}772$ ($98.7\%$) | **$14{,}261 / 14{,}823$ ($96.2\%$)** |
| Active Authors / Volunteers | — | $11{,}489$ ($98.2\%$) / $3{,}033$ ($98.6\%$) | $11{,}538$ ($98.7\%$) / $3{,}046$ ($99.0\%$) | $11{,}538$ ($98.7\%$) / $3{,}046$ ($99.0\%$) | **$11{,}128$ ($95.2\%$) / $3{,}133$ ($99.9\%$)** |
| Total Affinity / Mean Paper Score | $27{,}665.19$ / $0.8458$ | $28{,}860.97$ / $0.8817$ | **$28{,}893.88$ / $0.8827$** | $28{,}856.88$ / $0.8816$ | **$28{,}819.08$ / $0.8817$** |
| Paper Lead-Reviewer Deficit ($\tau_{\text{lead}} = 0.75$) | $0.00$ | $0.00$ | **$0.00$** | **$0.00$** | **$0.00$** |
| Same-Paper Conference Co-Author Pairs | $0$ | $0$ | **$0$** | **$0$** | **$0$** |
| Co-Reviewer Multi-Paper Overlaps | $0$ | $0$ | **$0$** | **$0$** | **$18$** ($60\text{s}$ cold-start polish) |
| Author In-Track Reviews (%) | — | $20{,}458 / 20{,}827$ ($98.2\%$) | **$20{,}456 / 20{,}734$ ($98.7\%$)** | $20{,}461 / 20{,}734$ ($98.7\%$) | **$19{,}888 / 20{,}163$ ($98.6\%$)** |
| Single-Track Active Reviewers (%) | — | $13{,}579 / 14{,}522$ ($93.5\%$) | **$13{,}838 / 14{,}584$ ($94.9\%$)** | $13{,}780 / 14{,}584$ ($94.5\%$) | **$13{,}313 / 14{,}261$ ($93.4\%$)** |
| Repair Wall Time / Polish Wall Time | $39.61\text{s}$ / $30.01\text{s}$ | $77.44\text{s}$ / $60.00\text{s}$ | **$2.16\text{s}$ / $60.00\text{s}$** | **$4.32\text{s}$ / $60.00\text{s}$** | **$3.89\text{s}$ / $60.00\text{s}$** |

---

## 5. Area Chair (AC) Assignment Extension (`src/AreaChairAssignment.jl`, `./equiledger ac`)

Assigning Area Chairs $\mathcal{A}$ to papers $\mathcal{P}$ ($n_{\text{ac}} = 1$ AC per paper by default) drops the two-account author review-debt and service-credit layer while elevating **topical track purity**, **inter-track similarity**, and **uniform workload balance**:

1. **Tight Load Band and $L_2$ Load Balance:**
   - With target load $L^* = n_{\text{ac}} |\mathcal{P}| / |\mathcal{A}|$ and half-width $\delta_{\text{ac}}$ (default $1$), every AC $a \in \mathcal{A}$ is restricted to:
     $$l_a = \max\!\left(0,\, \lfloor L^* \rfloor - \delta_{\text{ac}}\right), \qquad u_a = \min\!\left(\text{cap}_a,\, \lceil L^* \rceil + \delta_{\text{ac}}\right)$$
   - Within $[l_a, u_a]$, the solver minimizes the sum of squared load deviations $\sum_{a \in \mathcal{A}} (L_a - L^*)^2$.

2. **Affinity-Inferred Primary Track and Track-Track Similarity (`track_affinities.csv`):**
   - No pre-declared AC track is required: for any assigned paper set $S_a \subseteq \mathcal{P}$, the AC's primary track $t^*(a)$ is inferred as the majority track $t^*(a) = \arg\max_{t} |\{p \in S_a : \text{track}(p) = t\}|$ (breaking ties by total AC-paper affinity in track $t$).
   - When track paper counts are not exact multiples of $L^*$, a small number of boundary ACs must bridge two tracks. Given a symmetric track-similarity matrix $S \in [0, 1]^{|\mathcal{T}| \times |\mathcal{T}|}$ (`track_affinities.csv` with $S_{t,t} = 1$), the solver minimizes both:
     $$\text{ExtraTracks}(a) = \max\!\left(0,\, |\mathcal{T}(S_a)| - 1\right), \qquad \text{TrackDissim}(a) = \sum_{p \in S_a} \left(1 - S_{t^*(a),\, \text{track}(p)}\right)$$
   - Thus, single-track purity ($|\mathcal{T}(S_a)| = 1$) is maximized first, and any unavoidable cross-track overflow is routed exclusively between topically adjacent tracks (largest $S_{t_1, t_2}$).

3. **Hard COI + Soft Author Diversification:**
   - All conflicts (`-Inf` in `affinity.csv` or rows in `conflicts.csv`) and self-authored papers (`authorships.csv`) are strictly forbidden.
   - Using the full authorship graph (`paper_all_authors`), the solver also minimizes same-author paper pairs assigned to the same AC:
     $$\text{SharedAuthors}(a) = \sum_{\{p_1, p_2\} \subseteq S_a} \mathbb{I}\!\left[\text{Authors}(p_1) \cap \text{Authors}(p_2) \ne \emptyset\right]$$

4. **Algorithmic Pipeline and Deliverables (`write_ac_reports`):**
   - **Stage 1 (Track-Seeded Balanced Initialization):** Infers each AC's top home track from their top-$\lceil L^* \rceil$ candidate affinities and assigns bottleneck papers first within $[l_a, u_a]$.
   - **Stage 2 (Alternating-Path Coverage & Lower-Bound Repair):** Guarantees $100\%$ coverage and satisfies all lower bounds $L_a \ge l_a$.
   - **Stage 3 (Joint 1-Move Load/Track Consolidation & 2-Swap Polishing):** Alternates 1-paper transfers $a_1 \to a_2$ (which strictly reduce $\sum_a (L_a - L^*)^2$ when $L_{a_1} - L_{a_2} \ge 2$, or preserve the load distribution when $L_{a_1} - L_{a_2} = 1$ while improving track purity/similarity) with load-preserving 2-swaps $(a_1, p_1) \leftrightarrow (a_2, p_2)$ under the lexicographic order:
     $$\big(\Delta\text{ExtraTracks},\; \Delta\text{TrackDissim},\; \Delta\text{OffPrimaryPapers},\; \Delta\text{SharedAuthors},\; -\Delta\text{Affinity}\big)$$
   - **Outputs:** Writes `assignments.csv` (with `paper_track`, `ac_primary_track`, and `track_similarity`), `ac_loads.csv`, `paper_quality.csv`, `track_summary.csv`, `summary.txt`, and `report.pdf`.

### 5.1 Production Area Chair Assignment Results (`ac-assignment-20261102-final` and `ac-assignment-20261103-final`, `--delta 1.0`)

Running `./equiledger ac` on both the `2026-11-02` export ($8{,}183$ papers, $442$ Area Chairs, $L^* = 18.51$) and the updated `2026-11-03` export ($8{,}171$ papers after $12$ withdrawals, $446$ Area Chairs after $+4$ additions, $L^* = 8{,}171 / 446 = 18.32$, band $[17, 20]$) achieved **$100.0\%$ coverage, $100.0\%$ single-track purity, and $0$ same-author collisions**:

| Metric | `ac-assignment-20261102-final` (`--delta 1.0`) | **`ac-assignment-20261103-final` (`--delta 1.0`)** |
|---|---:|---:|
| Papers / Required AC Assignments ($n_{\text{ac}} = 1$) | $8{,}183$ / $8{,}183$ (**$100.00\%$**, shortfall $0$) | **$8{,}171$ / $8{,}171$ ($100.00\%$, shortfall $0$)** |
| Area Chairs (Active / Unassigned) | $442$ / $0$ (**$100.0\%$ active**) | **$446$ / $0$ ($100.0\%$ active)** |
| Load Range (band $[17, 20]$) | **$[17, 19]$** ($2 \times 17,\; 211 \times 18,\; 229 \times 19$) | **$[17, 19]$** (**$2 \times 17,\; 299 \times 18,\; 145 \times 19$**) |
| $L_2$ Load Variance $\sum_a (L_a - L^*)^2$ | $114.42$ | **$101.15$** |
| Single-Track ACs ($|\mathcal{T}(S_a)| = 1$) | **$442 / 442$ ($100.0\%$)** (`ac_extra_tracks = 0`) | **$446 / 446$ ($100.0\%$)** (`ac_extra_tracks = 0`) |
| Primary-Track Paper Assignments | **$8{,}183 / 8{,}183$ ($100.0\%$)** (`ac_off_primary_papers = 0`) | **$8{,}171 / 8{,}171$ ($100.0\%$)** (`ac_off_primary_papers = 0`) |
| Track-Track Dissimilarity Penalty | **$0.00$** | **$0.00$** |
| Same-Author Paper Pairs Assigned to Same AC | **$0$** | **$0$** |
| Total AC-Paper Affinity / Mean Score | $7{,}220.65$ / $0.8824$ (median $0.8852$, min $0.7227$, max $0.9789$) | **$7{,}210.94$ / $0.8825$** (median $0.8850$, min $0.7350$, max $0.9789$) |
| 1-Paper Transfers / 2-Paper Swaps Applied | $816$ transfers / $12{,}483$ swaps ($60.0\text{s}$ polish) | **$728$ transfers / $12{,}692$ swaps ($60.0\text{s}$ polish)** |

| Track (`2026-11-03` Export) | Papers | Assigned ACs | Load Distribution Across Track ACs | Primary-Track Papers | Cross-Track Overflow |
|:---|---:|---:|:---|---:|---:|
| `Search` | $1{,}963$ | $107$ | $70 \times 18,\; 37 \times 19$ | $1{,}963$ ($100\%$) | $0$ |
| `Security` | $1{,}105$ | $60$ | $35 \times 18,\; 25 \times 19$ | $1{,}105$ ($100\%$) | $0$ |
| `WebInfra` | $1{,}027$ | $56$ | $37 \times 18,\; 19 \times 19$ | $1{,}027$ ($100\%$) | $0$ |
| `WebMining` | $903$ | $49$ | $28 \times 18,\; 21 \times 19$ | $903$ ($100\%$) | $0$ |
| `Graph` | $725$ | $40$ | $35 \times 18,\; 5 \times 19$ | $725$ ($100\%$) | $0$ |
| `Eval` | $493$ | $27$ | $20 \times 18,\; 7 \times 19$ | $493$ ($100\%$) | $0$ |
| `Semantics` | $456$ | $25$ | $19 \times 18,\; 6 \times 19$ | $456$ ($100\%$) | $0$ |
| `Econ` | $433$ | $24$ | $23 \times 18,\; 1 \times 19$ | $433$ ($100\%$) | $0$ |
| `UserModel` | $422$ | $23$ | $15 \times 18,\; 8 \times 19$ | $422$ ($100\%$) | $0$ |
| `Social` | $332$ | $18$ | $10 \times 18,\; 8 \times 19$ | $332$ ($100\%$) | $0$ |
| `Responsible` | $242$ | $13$ | $5 \times 18,\; 8 \times 19$ | $242$ ($100\%$) | $0$ |
| `Brave` | $70$ | $4$ | $2 \times 17,\; 2 \times 18$ | $70$ ($100\%$) | $0$ |
| **Total** | **$8{,}171$** | **$446$** | **$2 \times 17,\; 299 \times 18,\; 145 \times 19$** | **$8{,}171$ ($100\%$)** | **$0$** |

### 5.2 Mid-Cycle Area Chair Load-Spreading (`ac-assignment-20261112-final`) and Cross-Track Short Paper Reviewer Assignment (`short-assignment-20261120-final`)

Two additional production deployments validated the system's cross-round and cross-track capabilities:

1. **Mid-Cycle Area Chair Load-Spreading (`output/20261112/ac_out_20261112/`, `--hint current_assignments.csv`):**
   - After $+51$ newly accepted Area Chairs joined mid-cycle ($446 \to 497$ ACs across $8{,}157$ active Long papers, lowering target load from $18.32 \to 16.45$), we enforced a strict **non-increasing workload cap** relative to live OpenReview assignments ($u_a \le L_a^{\text{prev}}$ for all $446$ returning ACs, including two custom low-load ACs at $7$ and $11$ papers) while maximizing kept assignments.
   - The solver achieved **$100.00\%$ coverage ($8{,}157 / 8{,}157$)** with **$0$ workload-increase violations** (`{7: 1, 11: 1, 16: 276, 17: 219}`), retained **$7{,}263 / 8{,}139$ ($89.2\%$) existing assignments**, preserved **$99.6\%$ single-track purity ($495 / 497$ ACs)** and **$0$ same-author collisions**, and achieved mean AC affinity **$0.8812$**.

2. **Cross-Track Short Paper Reviewer Assignment (`output/20261120/short_n4_vt4_m1_rho05_polished/`, `short-assignment-20261120-final`):**
   - For the Short Paper track ($781$ submissions across $12$ tracks, $3{,}124$ required reviews at $n = 4$, $1{,}491$ reviewers: $1{,}336$ authors + $1{,}55$ volunteers), `existing_review_load.csv` imported each reviewer's live Long-track review count $L_r^{\text{long}}$ and fractional Long-track debt $d_r^{\text{long}}$.
   - Computing each dual-track author's remaining band from their **cumulative obligation** $d_r^{\text{tot}} = d_r^{\text{long}} + d_r^{\text{short}}$ minus $L_r^{\text{long}}$ eliminated cross-track double-rounding while enforcing the strict cumulative cap $L_r^{\text{long}} + L_r^{\text{short}} \le 6$ and `volunteer_target = 4` (`author_upper_margin = 1`, $\rho = 0.5$).
   - Because raw Short-track affinity scores have a lower scale (median $0.2112$, median per-paper maximum $0.5689$), an adaptive per-paper lead target $\min(\tau_{\text{lead}},\, 0.85 \max_r s_{r,p})$ was introduced in `src/Polisher.jl`, unlocking $15{,}171$ load-preserving 2-swaps and achieving:
     - **$100.00\%$ coverage ($3{,}124 / 3{,}124$, shortfall $0.0$)** across all $781$ Short papers.
     - **$93.1\%$ active pool utilization ($1{,}388 / 1{,}491$)** across Long + Short combined, with every volunteer at $\le 4$ cumulative reviews and **$78.0\%$ of author-reviewers assigned $\le 2$ Short reviews**.
     - **$0$ same-paper conference co-author pairs**, a **$90.5\%$ reduction in co-reviewer overlaps** ($559 \to 53$), **$93.0\%$ in-track author reviews ($2{,}295 / 2{,}469$)**, and **$87.0\%$ single-track Short reviewers ($1{,}076 / 1{,}237$, mean $1.14$ assigned tracks vs. $1.20$ authored tracks)**.
     - Mean assigned affinity **$0.4009$** (~93rd percentile of all $1.12\text{M}$ raw Short scores), with **$91.9\%$ of papers ($718 / 781$)** receiving a lead reviewer within $85\%$ of their best available reviewer in the pool.
   - **Zero-Churn Post-Deployment Incremental Repair (`output/20261120/short_update_min_churn/`, `short-assignment-20261120-update`):** When $7$ ineligible volunteers holding $20$ review slots across $20$ distinct Short papers were removed after initial deployment ($1{,}491 \to 1{,}484$ reviewers, $3{,}104$ surviving assignments), running incremental repair (`--hint warm_start.csv --polish-seconds 0`) with bottleneck-ordered highest-affinity 1-hop replacement (`src/CoverageRepair.jl`) retained **$3{,}104 / 3{,}104$ ($100.00\%$) surviving assignments with zero churn** and filled the exact $20$ vacated slots with $20$ high-affinity, in-track, co-author-free replacements (mean replacement affinity **$0.3985$**, overall mean **$0.4005$**, **$0$ same-paper co-author pairs**, **$1$ co-reviewer overlap**, **$94.2\%$ papers with a lead reviewer**, and **$93.0\%$ in-track author reviews**).

3. **Short Paper Track Area Chair Assignment (`output/20261123/short_ac_delta1/`, `short-ac-assignment-20261123-final`):**
   - For the $781$ Short papers across $12$ tracks and $77$ confirmed Area Chairs ($59{,}023$ finite affinities, $1{,}578$ conflicts, $0$ unscored; target load $L^* = 781 / 77 = 10.14$ papers/AC, band $[9, 12]$ at `--delta 1.0`), adding a track-coverage candidate-shortfall penalty during proportional track-quota matching ensured that small single-AC tracks (such as `Brave` with $10$ papers) were matched to an AC with full unconflicted coverage of the track.
   - The solver converged in $< 1\text{s}$ to **$100.00\%$ coverage ($781 / 781$, shortfall $0.0$)**, **$100.0\%$ active ACs ($77 / 77$)**, **$100.0\%$ single-track purity ($77 / 77$ ACs assigned to a single track, $781 / 781$ primary-track papers, $0.0$ track dissimilarity)**, a tightly concentrated load distribution **$6 \times 9,\; 57 \times 10,\; 11 \times 11,\; 3 \times 12$** ($L_2$ variance $27.43$), mean affinity **$0.3964$**, and only $3$ same-author paper pairs (all mathematically unavoidable by pigeonhole within single-track purity: $5$ `Econ` papers by one author across $4$ `Econ` ACs, and $2$ `Brave` papers sharing authors on the single `Brave` AC).

---

## 6. Related Work and Comparative Analysis

Modern conference peer review faces three intertwined challenges at scale ($> 8{,}000$ submissions): (i) **reviewing sustainability and reciprocal author obligations**, (ii) **fairness, diversity, and structural assignment quality**, and (iii) **computational tractability and anti-collusion robustness**. Here we situate our architecture within the algorithmic peer-review literature and provide a direct comparison against recent large-scale deployments and policies—most notably the **NeurIPS 2024 Paper-Reviewer Assignment Experiment** (Xu et al., 2023, 2024), the **ACL Rolling Review (ARR) 2026 Sustainable Reviewing Policy** (ARR, 2026a,b), and recent theoretical analyses of credential-gated reciprocal review (Xing & Brian, 2026; Shah, 2026; Cui et al., 2026).

### 6.1 Classical Matching, Max-Min Fairness, and Multi-Constraint MILPs

1. **Maximum-Similarity Transportation LPs (TPMS & Default OpenReview):**
   Following Taylor (2008), Tang et al. (2010), and the Toronto Paper Matching System (TPMS; Charlin & Zemel, 2013), the standard assignment formulation deployed in OpenReview solves a linear program maximizing $\sum_{p,r} S_{p,r} x_{p,r}$ subject to paper coverage $\sum_r x_{p,r} = \ell_p$ and a uniform upper bound $\sum_p x_{p,r} \le u_r$. When only paper demands and individual reviewer upper bounds are present, the constraint matrix is totally unimodular (TU), guaranteeing integral extreme points. However, this classical LP ignores **per-author fractional review debt**, **multi-author paper over-taxation**, **co-reviewer clique overlaps**, **same-paper conference co-author collisions**, and **reviewer/AC topical track concentration**.
2. **Paper-Side Max-Min Fairness (PeerReview4All):**
   Stelmakh, Shah, & Singh (2019, 2021) observed that maximizing sum-of-similarities can leave niche papers with poorly qualified reviewers and proposed *PeerReview4All* (PR4A), which solves an iterative sequence of max-flow problems to lexicographically maximize the minimum reviewer competence assigned to the most disadvantaged paper. Kobren et al. (2019) introduced local fairness bounds (requiring every paper to receive at least one reviewer above a high threshold and bounding its average score). Our system incorporates both principles directly into the $2$-swap polisher (`src/Polisher.jl`) via **lead-reviewer deficit elimination** ($\max_{r \in S_p} A_{r,p} \ge \tau_{\text{lead}} = 0.75$, achieving $0.00$ deficit across all $8{,}183$ papers) and **lexicographic worst-off paper minimum-affinity improvement**, without requiring dozens of expensive global LP re-solves.
3. **Structural Constraints via MILP (Leyton-Brown et al., 2024):**
   In their study of the AAAI 2021 assignment process, Leyton-Brown et al. (2024) added explicit binary MILP constraints for seniority coverage, geographic diversity, co-author avoidance, and $2$-cycle prevention. However, as documented by Cui et al. (2026) and confirmed in our own full-scale MILP experiments (§4.1), adding non-TU coupling constraints at $N > 8{,}000$ papers creates a $10^7$-variable MILP whose root relaxation stalls or exhausts memory. Our combinatorial alternating-path repair (`src/CoverageRepair.jl`) and candidate-indexed $2$-swap polisher (`src/Polisher.jl`) enforce these structural properties directly on the discrete graph in seconds.

---

### 6.2 Comparison with the NeurIPS 2024 Assignment Experiment (Perturbed Maximization)

For NeurIPS 2024, Xu et al. (2024) replaced the deterministic OpenReview LP with **Perturbed Maximization (PM)** (Xu et al., 2023), building on Probate Linear Randomized Assignment (PLRA; Jecmen et al., 2020). PM solves a continuous concave quadratic program over marginal probabilities $x_{p,r} \in [0, Q]$:
$$\max_{\mathbf{x} \in [0, Q]^{|\mathcal{P}| \times |\mathcal{R}|}} \sum_{p,r} \left(x_{p,r} - \alpha x_{p,r}^2\right) S_{p,r} \quad \text{s.t.} \quad \sum_r x_{p,r} = \ell_p, \quad \sum_p x_{p,r} \le u_r, \quad \sum_{p,r} x_{p,r}\,\mathbb{I}[S_{p,r} \ge \tau] \ge \sum_{p,r} x^*_{p,r}\,\mathbb{I}[S_{p,r} \ge \tau]$$
for quality-preservation thresholds $\tau \in \{0.1, 0.5, 1.0\}$ (with deployed parameters $Q = 0.9$, $\alpha = 0.1$, and uniform cap $u_r = 6$), followed by Birkhoff–von Neumann (BvN) dependent rounding (Budish et al., 2009) to sample an integral assignment. Very recently, Cui, Dai, Xu, & Fang (2026) proposed **RAMP** (*Robust Assignment via Marginal Perturbation*, arXiv:2601.14402), replacing the quadratic term with a piecewise-linear LP approximation and attribute-aware BvN sampling to reach ~20-minute runtimes at $20{,}000 \times 20{,}000$ scale.

Comparing our deployed system against the NeurIPS 2024 PM report highlights several important modeling and operational differences:

1. **Workload Distribution: Uniform Cap Saturation vs. Exact Fractional Debt Accounting:**
   - **NeurIPS 2024:** Every reviewer was given only a uniform upper bound $u_r = 6$ and *no* submission-proportional obligation or lower bound. As the NeurIPS 2024 report explicitly notes, although the mean load was $4.42$ papers, *"as the assignment algorithm aims for high-quality assignments, the majority of reviewers were assigned to 6 papers, the limit we set for reviewers,"* while another tail of reviewers (especially those with missing bids or no OpenReview history) received $0$ or $1$ paper. The authors concluded: *"To ensure an even more balanced reviewer load, additional constraints on the minimum number of papers per reviewer could be added in the future."*
   - **Our System:** Rather than treating a $1$-paper co-author, an $8$-paper prolific author, and an external volunteer identically under $0 \le L_r \le 6$, we compute each author's exact fractional obligation $d_r = \sum_{p \in \mathcal{P}_{\text{own}}(r)} n / m_p$, enforce individual integer brackets $L_r \in [\lfloor d_r \rfloor, \min(\text{cap}_r, \lceil d_r \rceil)]$, and couple them with a continuous service-credit flow $z_{r,p}$ bounded by $C(p) \le (1+\rho)n$. As shown in §4.5, **98.7% of our entire $14{,}772$-reviewer pool is active**, only $290$ prolific authors ($2.5\%$) touch the strict cap of $6$, and $9{,}387$ authors ($80.3\%$) review only $1$ or $2$ papers matching their fractional debt.
2. **Handling Unscored / Missing-Profile Reviewers:**
   - **NeurIPS 2024:** Unscored reviewers without bids were largely left unassigned ($L_r = 0$), shifting their workload onto scored reviewers and pushing subject areas like *Bandits* to saturate at $6$ papers per reviewer.
   - **Our System:** Unscored reviewers ($49$ in the final export) retain their exact debt bounds $[\underline{L}_r, \overline{L}_r]$ via conflict-checked fallback edges, while candidate-starved edge cases ($3$ reviewers out of $14{,}772$) are automatically identified and logged by `prepare_final_data.jl` prior to solving.
3. **Explicit Multi-Paper Co-Author and Co-Reviewer Structural Guarantees:**
   - **NeurIPS 2024:** PM spreads marginal probability across top candidates to reduce collusion predictability, but does not enforce that two co-authors from the current conference never review the same paper (needed for post-assignment co-author load shifting) or that two reviewers never co-review multiple papers together. (RAMP [Cui et al., 2026] addresses co-author separation and $2$-cycles via soft penalties + randomized rounding, reducing violations by ~95% but not to zero.)
   - **Our System:** Enforces **exact zero** same-paper conference co-author pairs ($693 \to 0$) and **exact zero** multi-paper co-reviewer clique overlaps ($1{,}147 \to 0$) across all $8{,}183$ papers, while also concentrating **94.9% of active reviewers into a single topical track** and keeping **98.7% of author reviews in-track**.
4. **Computational Footprint and Solver Independence:**
   - **NeurIPS 2024:** Required **4 hours per parameter setting on a 112-core server with 350 GB of peak RAM** using the commercial **Gurobi** barrier solver (and could not run on OpenReview's infrastructure).
   - **Our System:** Runs end-to-end (cold-start or warm-start initialization, 100% coverage repair, 60s multi-objective polishing, convex QP credit smoothing, and PDF reporting) in **65–140 seconds using < 4 GB of RAM** with open-source Julia + HiGHS.
   - *Complementary Trade-off (Anti-Collusion Randomness):* Where NeurIPS 2024 PM and RAMP excel is **explicit marginal bound $x_{p,r} \le Q$ randomization** against premeditated bidding-collusion rings. Because our pipeline is deterministic by default, adding an optional $Q$-bounded randomized tie-breaking or seeded candidate-perturbation layer prior to combinatorial repair is a natural, lightweight complement when adversarial bidding is a concern.

---

### 6.3 Comparison with the ACL Rolling Review (ARR) 2026 Sustainable Reviewing Policy

In response to a surge from $10{,}518$ submissions (January 2026) to $17{,}087$ submissions (May 2026; with $38\%$ of submissions coming from authors without an established publication record), ACL Rolling Review announced an emergency reciprocal load increase in June 2026 (`may26-cycle-letter`) followed by the **ACL Sustainable Reviewing Policy** in September 2026 (`sustainable-reviewing-2026`, effective October 2026), alongside similar credential-gated reciprocal policies at ICLR 2026/2027 (analyzed formally by Song et al., 2025 and Xing & Brian, 2026):

1. **Single Designated Contributor Nomination vs. Distributed Fractional Co-Author Debt:**
   - **ACL ARR 2026 & ICLR 2026:** Every submission must nominate **one specific qualified "designated service contributor"** (who must register within 48 hours, can cover at most $2$ submissions for a maximum load of $10$ reviews, and carries personal desk-rejection liability for all papers they support or co-author if they fail to find an emergency replacement). Submissions without a qualified contributor enter a capacity lottery for desk rejection.
   - **Structural Flaws Identified in Recent Mechanism-Design Literature:** In *"Governance Outruns Analysis: Incidence and Manipulability of Credential-Gated Reciprocal Review"* (arXiv:2608.01476), Xing & Brian (2026) prove three structural pathologies of step-scheduled, credential-gated nomination rules on a $19{,}814$-paper submission graph:
     1. *Non-Monotone Incidence and Severe Bunching (Proposition 1):* Under step schedules or single-nominee rules, incidence spans a $10\times$ range ($4.45\times$ to $0.45\times$ of review demand generated), leaving $81.4\%$ of authors owing zero reviews while concentrating the entire burden on the nominated minority.
     2. *Author-List Padding Incentives (Proposition 2, Gate Impossibility):* When a credentialed co-author confers submission permission (raising a team's cap from lottery/ungated to $20$ papers), no per-author submission quota (such as Shah's [2026] harmonic quota) can eliminate the incentive to pad author lists with a senior credential-holder.
     3. *Correlated Portfolio Sanction Risk (Proposition 3):* Tying a per-author review obligation to per-paper desk rejection across all papers supported by that contributor maximizes sanction variance ($k^2 p(1-p)$ vs. $kp(1-p)$).
   - **How Our Two-Account Debt & Service-Credit Model Solves These Issues:**
     - **Monotone, Notch-Free Incidence (Matches Xing & Brian's R-1/R-2 Reform):** Every paper incurs $n$ units of debt divided across *all* $m_p$ co-authors ($d_r = \sum_{p \in \mathcal{P}_{\text{own}}(r)} n / m_p$). Eligibility confers **reviewing obligation rather than submission permission**, eliminating the feasibility jump that drives author-list padding. Every additional submission strictly and smoothly increases its eligible authors' debt by $n / m_p$.
     - **Optimizer-Selected Co-Author Flexibility Instead of Ex-Ante Nomination:** Rather than forcing co-authors to guess at submission time which single co-author will have high topical affinity with the rest of the conference pool (and loading that single nominee with $5$ to $10$ reviews while all other co-authors do $0$), our optimizer evaluates **all eligible co-authors simultaneously against the global affinity matrix**. On a multi-author paper, the co-authors with the strongest expertise matches to other submissions are naturally rounded up to $\lceil d_r \rceil$, while Paper $p$'s service-credit cap $C(p) \le (1+\rho)n$ guarantees that the author team as a whole never overpays (e.g., on the $78$-author Paper `3528`, exactly $6$ of the $31$ sole-paper in-pool authors review $1$ paper each, and $25$ review $0$).
     - **Seamless Absorption of Unqualified Co-Authors Without a Desk-Rejection Lottery:** When a paper has junior or non-pool co-authors, its unpaid balance $B(p) = n - C(p)$ is automatically tracked by the conservation identity $\sum_p B(p) = \sum_{r \in \mathcal{R}_{\text{vol}}} L_r + \sum_p s_p$ and absorbed by the volunteer pool and the rounding margin $\rho$, rather than subjecting the paper to a random desk-rejection lottery.
     - **Built-In Post-Assignment Co-Author Substitution:** Whereas ARR places the burden on a single designated contributor to manually recruit an emergency replacement under threat of desk rejection, our system (i) already includes all qualified co-authors in the pool with pre-computed affinities and conflicts, (ii) explicitly prevents two co-authors from being assigned to the same destination paper (`coauthor_same_paper_pairs = 0`) so any co-author can legally take over a colleague's assigned paper, and (iii) provides a formal `ledger.csv` + `./equiledger resume` workflow that freezes withdrawn-paper debts and minimizes reassignment churn.

---

### 6.4 Summary Comparison Table Across Systems

| Dimension | Classical LP (TPMS / Default OpenReview) | NeurIPS 2024 Experiment (PM; Xu et al., 2024) | RAMP (Cui et al., 2026) | ACL ARR 2026 Sustainable Reviewing Policy | **Our System (`EquiLedger.jl`)** |
|:---|:---|:---|:---|:---|:---|
| **Primary Optimization Paradigm** | Deterministic transportation LP | Concave QP + Birkhoff–von Neumann rounding | Piecewise-linear LP + attribute-aware BvN sampling | Governance rule (1 nominated contributor/paper) + standard matcher | **Two-account debt/credit model + combinatorial augmenting-path repair + $2$-swap polisher + convex QP** |
| **Author Obligation Model** | None (uniform upper bound $u_r$) | None (uniform cap $u_r = 6$; majority saturated at $6$) | None (uniform upper bound $u_r$) | Step/nominee: 1 designated contributor per paper ($\le 2$ papers, up to $10$ reviews) | **Exact fractional debt $d_r = \sum_{p} n/m_p$ across all authors, integer band $[\lfloor d_r \rfloor, \lceil d_r \rceil]$, strict cap $6$** |
| **Multi-Author Paper Overpayment Protection** | None | None | None | Single nominee takes full load; co-authors owe $0$ | **Continuous service-credit routing $z_{r,p}$ with paper cap $C(p) \le (1+\rho)n$** |
| **Unqualified / Non-Pool Co-Authors** | Ignored | Ignored | Ignored | Must recruit external endorser or enter desk-rejection lottery | **Personal debt uses full $m_p$; unpaid balance $B(p) = n - C(p)$ absorbed by volunteer pool** |
| **Unscored / Missing-Profile Reviewers** | Left at $0$ load | Left at $0$–$1$ load | Left at low load | Excluded or manual check | **Retain debt bounds via conflict-checked fallback edges; intake auto-caps starved cases** |
| **Paper-Side Worst-Off / Lead Equity** | None (sum of scores only) | Global threshold counts $\tau \in \{0.1, 0.5, 1.0\}$ | None (sum of scores + entropy) | None | **Per-paper lead reviewer $\ge 0.75$ ($0.00$ deficit) + lexicographic worst-off paper min-score** |
| **Same-Paper Conference Co-Authors** | Allowed | Allowed | Soft penalty + sampling (~95% reduction) | Allowed | **Hard-prioritized $2$-swap elimination ($0$ pairs across $8{,}183$ papers; preserves co-author swap ability)** |
| **Co-Reviewer Clique Overlaps ($\ge 2$ shared papers)** | Unbounded | Reduced implicitly by marginal cap $Q$ | Reduced implicitly by $Q$ | Unbounded | **Exact elimination ($0$ overlapping reviewer pairs across $8{,}183$ papers)** |
| **Topical Track Alignment & Concentration** | Separate per-track runs or ignored | Subject-area analysis only (e.g. *Bandits* overload) | Geographic/institutional diversity per paper | Separate tracks | **Joint global solve: $98.7\%$ in-track author reviews, $94.9\%$ single-track reviewers, $100\%$ single-track ACs** |
| **Area Chair (AC) Assignment** | Separate basic LP | Not covered | Not covered | Manual / basic LP | **Dedicated `./equiledger ac` with inferred primary track, track-similarity matrix, $[17, 19]$ load band, $0$ shared-author pairs** |
| **Mid-Process Withdrawals & Repair** | Ad-hoc manual re-solve | Not covered | Not covered | Contributor must find replacement or face desk-reject | **Persistent `ledger.csv` + stability-first `./equiledger resume` with frozen debt & credit conservation** |
| **Compute & Solver Stack at $>8{,}000$ Papers** | Minutes (LP) | ~4 hours / setting, 112 cores, 350 GB RAM (Gurobi) | < 20 min at $20\text{k} \times 20\text{k}$ (Gurobi LP) | N/A | **~65–140 seconds, < 4 GB RAM, open-source Julia + HiGHS** |

---

## 7. References

1. **ACL Rolling Review (2026a).** *An explanatory letter on the ARR May 2026 cycle.* June 20, 2026. `https://aclrollingreview.org/may26-cycle-letter`
2. **ACL Rolling Review (2026b).** *ACL sustainable reviewing policy.* September 11, 2026. `https://aclrollingreview.org/sustainable-reviewing-2026`
3. **Budish, E., Che, Y.-K., Kojima, F., & Milgrom, P. (2013).** Designing random allocation mechanisms: Theory and applications. *American Economic Review*, 103(2), 585–623.
4. **Charlin, L., & Zemel, R. S. (2013).** The Toronto Paper Matching System: An automated paper-reviewer assignment system. *ICML Workshop on Peer Reviewing and Publishing Models*.
5. **Cui, M., Dai, C., Xu, Y. E., & Fang, F. (2026).** A Unified Framework for Scalable and Robust Paper Assignment (RAMP). *arXiv preprint arXiv:2601.14402v2*.
6. **Jecmen, S., Zhang, H., Liu, R., Shah, N. B., Conitzer, V., & Fang, F. (2020).** Mitigating manipulation in peer review via randomized reviewer assignments (PLRA). *Advances in Neural Information Processing Systems (NeurIPS)*, 33, 12533–12545.
7. **Kobren, A., Saha, B., & McCallum, A. (2019).** Paper matching with local fairness constraints. *Proceedings of the 25th ACM SIGKDD International Conference on Knowledge Discovery & Data Mining*, 1247–1257.
8. **Leyton-Brown, K., Mausam, Nandwani, Y., Zarkoob, H., Cameron, C., Newman, N., & Raghu, D. (2024).** Matching papers and reviewers at large conferences. *Artificial Intelligence*, 331, 104119.
9. **Shah, N. B. (2022).** Challenges, experiments, and computational solutions in peer review. *Communications of the ACM*, 65(6), 76–87.
10. **Shah, N. B. (2026).** How many submissions may an author make? A harmonic quota for submissions under coauthorship. *arXiv preprint arXiv:2606.10293*.
11. **Song, Z., Yue, S., & Zhang, J. (2025).** Which coauthor should I nominate in my 99 ICLR submissions? A mathematical analysis of the ICLR 2026 reciprocal reviewer nomination policy. *arXiv preprint arXiv:2512.17950*.
12. **Stelmakh, I., Shah, N. B., & Singh, A. (2021).** PeerReview4All: Fair and accurate reviewer assignment in peer review. *Journal of Machine Learning Research*, 22(163), 1–66.
13. **Xu, Y. E., Jecmen, S., Song, Z., & Fang, F. (2023).** A one-size-fits-all approach to improving randomness in paper assignment (Perturbed Maximization). *Advances in Neural Information Processing Systems (NeurIPS)*, 36.
14. **Xu, Y. E., Fang, F., Tomczak, J., Zhang, C., Xue, Z. S., Paquet, U., & Belgrave, D. (2024).** NeurIPS 2024 experiment on improving the paper-reviewer assignment. *NeurIPS Blog* (Dec 12, 2024) & *CMU CSD PhD Blog* (June 5, 2025). `https://blog.neurips.cc/2024/12/12/neurips-2024-experiment-on-improving-the-paper-reviewer-assignment/`
15. **Xing, J., & Brian, C. (2026).** Governance outruns analysis: Incidence and manipulability of credential-gated reciprocal review. *arXiv preprint arXiv:2608.01476*.



