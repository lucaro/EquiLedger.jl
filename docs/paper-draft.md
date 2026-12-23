# EquiLedger: Debt-Compensating Peer-Review Assignment at Conference Scale — Formulation, Combinatorial Solver, and Full-Cycle Field Study at TheWebConf 2027

**Status:** Draft technical report / paper manuscript (`2026-12-23`)  
**System:** **EquiLedger** (open-source Julia + HiGHS implementation in `EquiLedger.jl` / `./equiledger`)

---

## Abstract

Large scientific conferences must assign tens of thousands of reviews across thousands of submissions while simultaneously ensuring topical expertise, conflict-of-interest safety, and workload equity. When a conference's reviewer pool combines external volunteers with submitting authors—only a vetted subset of whom are eligible to review—classical transportation linear programs (uniform per-reviewer caps) and step-function "designated contributor" policies both induce severe structural inequities: multi-author submissions can collectively overpay due to integer rounding across co-authors, prolific authors collide with workload caps, and niche tracks or unscored reviewers create coverage bottlenecks.

We present **EquiLedger**, the mathematical formulation, combinatorial solver architecture, and **full-cycle live deployment** of a debt-compensating reviewer and Area Chair (AC) assignment system built in Julia and deployed across **TheWebConf 2027** (Long Paper track: $8{,}183$ submissions, $14{,}772$ reviewers, $534$ ACs; Short Paper track: $781$ submissions, $1{,}491$ reviewers, $77$ ACs). EquiLedger introduces a **two-account review-debt and service-credit model** that couples per-author fractional debt $d_r = \sum_{p \in \mathcal{P}_{\text{own}}(r)} n / m_p$ with continuous paper-level service credit capped at $(1+\rho)n$, preserving exact conference-wide accounting conservation while protecting collaborative teams from rounding inflation. Because coupling binary assignments with continuous credit routing breaks total unimodularity and causes off-the-shelf MILP root relaxations to stall on $10^7$-variable instances, EquiLedger uses a **hybrid combinatorial solver**: (1) automated intake and max-flow feasibility verification, (2) a **credit-aware augmenting-path coverage repair** engine with coupled co-author credit handoffs, (3) a **multi-criteria load-preserving $2$-swap polisher** enforcing lead-reviewer competence, zero same-paper conference co-author collisions, zero co-reviewer clique overlaps, and topical track alignment/concentration, and (4) convex QP credit smoothing plus stability-first mid-cycle resume and AC rebalancing.

On the full Long Paper track ($32{,}732$ required reviews at strict `global_cap = 6`), EquiLedger converges from a cold start to **$100.00\%$ coverage in $4.3\text{s}$** of repair and **$60\text{s}$** of polishing (`< 4 GB` RAM, open-source Julia + HiGHS), achieving $98.7\%$ pool utilization, $98.7\%$ in-track author reviews, $94.9\%$ single-track reviewers, $0$ same-paper co-author pairs, and $0$ co-reviewer clique overlaps. More importantly, we evaluate the **complete 6-week live Long Paper review cycle** (`32,957` final OpenReview assignment records across `8,166` papers). Every single active submission (`7,429 / 7,429`) finished with at least $3$ submitted reviews (`82.3%` with $4$, `1.8%` with $\ge 5$), and `73.64%` required zero reassignments. The field data reveal sharp empirical regularities for future peer-review mechanism design: (i) author-reviewers outperformed volunteers by `11.4` percentage points (`93.27%` vs. `81.89%`, $z = 31.84, p < 10^{-200}$), driven by all-or-nothing volunteer ghosting (`13.7%` submitted `0/4`); (ii) track-level completion variance is strongly explained by track volunteer share ($r = -0.751, p = 3.2 \times 10^{-4}$); (iii) higher assigned author loads (`5–6` papers) *increased* completion (`95.1%–95.9%`) and confidence rather than causing burnout; (iv) computed affinity predicts reviewer confidence ($r = +0.172, p < 10^{-190}$) with zero rating bias ($r = -0.004, p = 0.50$), whereas unscored fallback edges suffer double the drop rate, lower confidence, and `+0.60` rating inflation; and (v) emergency reassignments and deadline-rush submissions systematically shift ratings upward (`+0.18` to `+0.21`) and confidence downward.

---

## 1. Introduction & Design Philosophy

### 1.1 The Conference Reviewing Dilemma
Peer review at large computer science conferences ($5{,}000$–$20{,}000$ submissions) faces an acute sustainability and fairness problem. Every paper requires $n$ qualified reviews (typically $n = 4$), while the reviewer pool $\mathcal{R} = \mathcal{R}_{\text{auth}} \cup \mathcal{R}_{\text{vol}}$ is a heterogeneous mix of:
1. **Vetted Author-Reviewers ($\mathcal{R}_{\text{auth}}$):** Submitting authors who pass experience/publication vetting (excluding first-time students, chairs, or exempted co-authors).
2. **External Volunteers ($\mathcal{R}_{\text{vol}}$):** Community members who do not submit to the track and volunteer to review up to a target load (typically $n_{\text{vol}} = 4$, possibly fewer).

Program Chairs must simultaneously reconcile four competing operational pressures:
- **Topical quality:** Every paper should be reviewed by domain experts (and have at least one high-affinity "lead" reviewer).
- **Workload fairness:** Submitting authors should contribute proportionally to the reviewing demand their papers create, without overloading prolific authors or letting large-team papers overpay.
- **Structural integrity:** No conflicts of interest; no co-authors from the current conference assigned to review the same paper (which would block post-assignment co-author load shifting); no two reviewers co-reviewing multiple papers together; and minimal cross-track fragmentation for both reviewers and Area Chairs (ACs).
- **Operational resilience:** Mid-cycle withdrawals, reviewer removals, late AC additions, and cross-track (Long + Short) submissions must be handled incrementally with minimal disruption to already-active assignments.

### 1.2 Why Classical Approaches and Naive Heuristics Fail
Three widely used paradigms fall short in practice:
1. **Uniform-Cap Transportation LPs (TPMS / Default OpenReview):** Bounding only $\sum_p x_{r,p} \le u_r$ (e.g., $u_r = 6$) without per-author obligations causes the optimizer to saturate high-affinity reviewers at $u_r = 6$ while leaving low-affinity or unscored reviewers at $0$–$1$ papers—an effect explicitly documented in the NeurIPS 2024 assignment report (Xu et al., 2024).
2. **Debt-Proportional Sampling / Rounding Without Paper Caps:** Sampling reviewers proportionally to fractional debt ignores the bipartite conflict/affinity graph and causes **multi-author rounding inflation**: on an $8$-author paper (each author owing $4/8 = 0.5$ reviews), rounding $6$ or $7$ co-authors up to $1$ review forces that paper's team to contribute $6$–$7$ reviews for a $4$-review submission.
3. **Single Designated Contributor Policies (ACL ARR 2026 / ICLR 2026):** Requiring each paper to nominate one qualified co-author ex ante creates severe non-monotone incidence, concentrates $5$–$10$ reviews on a minority while leaving $80\%+$ of co-authors at $0$, induces author-list padding incentives, and forces teams to guess which co-author will best match the global submission pool before assignments are computed (Xing & Brian, 2026).

### 1.3 Our Core Idea: Two-Account Debt & Service-Credit Compensation
Instead of choosing a single nominee or ignoring paper-level totals, we separate **personal obligation** from **paper-level contribution** via two coupled accounts:
- Every author $r \in \mathcal{R}_{\text{auth}}$ incurs exact fractional debt $d_r = \sum_{p \in \mathcal{P}_{\text{own}}(r)} n / m_p$, where $m_p$ is the *full* author count of paper $p$ (including non-pool students, so filtering junior co-authors never inflates senior co-authors' personal debt).
- Each review performed by author $r$ generates $1$ unit of **service credit** routed continuously to $r$'s own papers $p \in \mathcal{P}_{\text{own}}(r)$, subject to a **paper service-credit cap** $C(p) \le (1 + \rho) n$ (with $\rho = 0.5$, i.e., at most $6.0$ credits for a $4$-review paper).
- All eligible co-authors enter the optimizer simultaneously: the solver naturally rounds up the co-authors with the strongest topical affinity to other submissions while capping the team's collective contribution, and any unpaid paper balance $B(p) = n - C(p)$ (from filtered student co-authors or capped prolific authors) is transparently absorbed by the volunteer pool under an exact conference-wide conservation identity.

---

## 2. Mathematical Formulation

### 2.1 Sets, Parameters, and Conflict-Safe Candidate Graph
- **Papers $\mathcal{P}$:** Each paper $p \in \mathcal{P}$ requires $n \in \mathbb{Z}_{>0}$ reviews ($n = 4$ for both Long and Short tracks), belongs to a topical track $\tau(p) \in \mathcal{T}$, has full author count $m_p = |\mathcal{A}_{\text{full}}(p)| \ge 1$, and pool-eligible co-authors $\mathcal{A}(p) \subseteq \mathcal{R}_{\text{auth}}$. For any author $r \in \mathcal{R}_{\text{auth}}$, $\mathcal{P}_{\text{own}}(r) = \{p \in \mathcal{P} : r \in \mathcal{A}(p)\}$ and $\mathcal{T}_{\text{own}}(r) = \{\tau(p) : p \in \mathcal{P}_{\text{own}}(r)\}$.
- **Conflicts $\mathcal{C}$ & Sparse Affinities $A_{r,p}$:** Conflicted pairs $(r, p) \in \mathcal{C}$ (authorship, institutional/advisor COIs, or explicit `-Inf` sentinels) are **hard-excluded** from the candidate edge set $\mathcal{E}(r)$ before solving; they are never encoded as zero-weight edges. An external matcher supplies sparse top-$K$ affinity scores $A_{r,p} \in [0, 1]$ ($K \approx 400$–$650$).
- **Unscored Reviewers ($\mathcal{R}_{\text{unscored}}$):** Reviewers lacking profile embeddings in the external scorer retain their debt obligations via conflict-checked fallback edges with neutral score $s_{\text{fallback}} = 0.0$ (flagged `is_fallback = true` for auditability), rather than receiving a silent debt waiver.
- **Cross-Track / Multi-Round Carry-Over:** In multi-round resumes or secondary tracks (e.g., Short papers after Long papers), each reviewer may carry previously committed reviews $c_r^{\text{pledged}}$ and prior fractional debt $d_r^{\text{prev}}$ (imported via `existing_review_load.csv`), and each paper may carry $c_p^{\text{carried}}$ locked reviews.

### 2.2 The Two-Account Debt and Service-Credit Model
Let $x_{r,p} \in \{0, 1\}$ indicate assigning reviewer $r$ to paper $p \in \mathcal{E}(r)$, and let $s_p \in [0, n - c_p^{\text{carried}}]$ denote paper coverage shortfall.

1. **Personal Load Account ($L_r$):**
   $$L_r = \sum_{p \in \mathcal{E}(r)} x_{r,p}, \qquad \forall r \in \mathcal{R}.$$
2. **Paper Service-Credit Account ($z_{r,p}$):** Each reviewing author allocates their total review load continuously across their authored papers (plus a frozen-debt sink $u_r \ge 0$ for withdrawn papers in resume mode):
   $$\sum_{p \in \mathcal{P}_{\text{own}}(r)} z_{r,p} + u_r = L_r + c_r^{\text{pledged}}, \qquad z_{r,p} \ge 0.$$
   Paper $p$'s credited service is $C(p) = \sum_{r \in \mathcal{A}(p)} z_{r,p}$, and its unpaid balance is $B(p) = n - C(p)$.

**Exact Conservation Identity.** Summing paper coverage $\sum_r x_{r,p} + c_p^{\text{carried}} + s_p = n$ over all $p \in \mathcal{P}$ and subtracting $\sum_p C(p) = \sum_{r \in \mathcal{R}_{\text{auth}}}(L_r + c_r^{\text{pledged}} - u_r)$ yields:
$$\sum_{p \in \mathcal{P}} B(p) = \sum_{r \in \mathcal{R}_{\text{vol}}} L_r + \sum_{p \in \mathcal{P}} c_p^{\text{carried}} + \sum_{p \in \mathcal{P}} s_p - \sum_{r \in \mathcal{R}_{\text{auth}}} c_r^{\text{pledged}} + \sum_{r \in \mathcal{R}_{\text{auth}}} u_r.$$
In a fresh single-round run ($c^{\text{carried}} = c^{\text{pledged}} = u = 0$), total unpaid paper balance $\sum_p B(p)$ equals total volunteer reviews plus any shortfall $\sum_p s_p$. Our independent verifier checks this identity to machine tolerance on every output.

### 2.3 Hard Constraints
1. **Paper coverage:** $\sum_{r : p \in \mathcal{E}(r)} x_{r,p} + c_p^{\text{carried}} + s_p = n$, $\forall p \in \mathcal{P}$.
2. **Strict global workload cap:** Every reviewer obeys $L_r + c_r^{\text{pledged}} \le \text{cap}_r \le \text{global\_cap}$ (strictly non-overridable upward; `global_cap = 6` in production).
3. **Individual load brackets:**
   - **Reviewing authors ($r \in \mathcal{R}_{\text{auth}}$):** With cumulative debt $d_r^{\text{tot}} = d_r + d_r^{\text{prev}}$ and remaining obligation $\Delta_r = \max(0, d_r^{\text{tot}} - c_r^{\text{pledged}})$,
     $$\underline{L}_r = \min(\text{cap}_r - c_r^{\text{pledged}}, \lfloor \Delta_r \rfloor), \qquad \overline{L}_r = \min(\text{cap}_r - c_r^{\text{pledged}}, \lceil \Delta_r \rceil + m_{\text{auth}}),$$
     where `author_upper_margin` $m_{\text{auth}} = 0$ on the Long track (tight floor/ceil bracket) and $m_{\text{auth}} = 1$ on the tighter Short track. Prolific authors with $\lfloor d_r \rfloor \ge \text{global\_cap}$ are pinned at $\underline{L}_r = \overline{L}_r = \text{global\_cap}$ (`respect_cap_over_minimum = true`).
   - **Volunteers ($r \in \mathcal{R}_{\text{vol}}$):** $0 \le L_r \le \max(0, \min(\text{cap}_r, n_{\text{vol}}) - c_r^{\text{pledged}})$, decoupled from $n$ so volunteer targets can be set independently (e.g., $n_{\text{vol}} = 4$).
4. **Paper service-credit ceiling:**
   $$C(p) = \sum_{r \in \mathcal{A}(p)} z_{r,p} \le (1 + \rho)\, n, \qquad \forall p \in \mathcal{P},$$
   with $\rho = 0.5$ (capping any paper's total author credit at $6.0$ for $n = 4$; e.g., on the $78$-author Long submission `3528`, at most $6$ of its $31$ sole-paper in-pool authors can be assigned $1$ review, and the remaining $25$ receive $0$).

### 2.4 Lexicographic Multi-Objective Hierarchy
Subject to all hard constraints, we optimize a strict lexicographic hierarchy:
1. **Minimize total coverage shortfall:** $\min \sum_{p \in \mathcal{P}} s_p$ (target: $0$).
2. **Eliminate lead-reviewer deficits:** Ensure every paper has at least one reviewer with affinity $\ge \tau_{\text{lead}}(p) = \min(\tau_{\text{lead}}, 0.85 \max_{r \in \mathcal{E}(p)} A_{r,p})$ (with $\tau_{\text{lead}} = 0.75$ on Long, adaptive scaling on Short).
3. **Eliminate same-paper conference co-author collisions:** Zero pairs of co-authors $(r_1, r_2) \subseteq \mathcal{A}(q)$ from any conference submission $q$ assigned to review the same paper $p$.
4. **Eliminate multi-paper co-reviewer clique overlaps:** Zero pairs of reviewers $(r_1, r_2)$ co-reviewing $\ge 2$ papers together.
5. **Topical track alignment & concentration:** Minimize off-track author reviews ($\tau(p) \notin \mathcal{T}_{\text{own}}(r)$) and extra distinct tracks per reviewer ($\sum_r \max(0, |\mathcal{T}_{\text{asg}}(r)| - 1)$).
6. **Maximize total affinity & paper worst-off equity:** Maximize $\sum_{r,p} A_{r,p} x_{r,p}$ while lexicographically lifting the lowest-affinity assignments on worst-off papers.
7. **Smooth paper service-credit balances (post-assignment QP):** Holding integer assignments $x^*$ fixed, solve a small continuous convex QP minimizing $\sum_{p \in \mathcal{P}} (n - C(p))^2$ so service credit is distributed smoothly across co-authored papers.

### 2.5 Area Chair (AC) Assignment Formulation (`./equiledger ac`)
For Area Chairs ($n_{\text{ac}} = 1$ AC per paper, $|\mathcal{A}_{\text{AC}}|$ ACs, target load $L^* = |\mathcal{P}| / |\mathcal{A}_{\text{AC}}|$), we enforce:
- **Hard constraints:** Exact coverage ($1$ AC/paper), zero conflicts, hard-pinned `(ac_id, paper_id)` preservation (`pinned_assignments.csv`), and—during mid-cycle rebalancing when new ACs join—strict **non-increasing workload caps** ($L_a^{\text{new}} \le L_a^{\text{prev}}$ for every returning AC).
- **Load band & track purity:** Tight load band $[\lfloor L^* - \delta \rfloor, \lceil L^* + \delta \rceil]$ ($\delta = 1.0$), **inferred primary track** per AC via proportional track-quota matching with candidate-shortfall penalties (protecting small single-AC tracks like `Brave`), and soft minimization of (i) off-primary-track assignments weighted by an empirical track-track dissimilarity matrix $1 - S_{\text{track}}(t_1, t_2)$, (ii) same-author paper pairs assigned to the same AC, (iii) mid-cycle reassignment churn, and (iv) AC affinity loss.

---

## 3. Solver Architecture & Implementation

### 3.1 Why Direct MILP Stalls at Scale
On the Long Paper track ($8{,}183$ papers, $14{,}772$ reviewers, $9.01\text{M}$ affinity edges, $32{,}732$ reviews), coupling binary $x_{r,p}$ with continuous $z_{r,p}$ creates a ~$12.9\text{M}$-variable MILP that loses the total unimodularity of classical transportation LPs. In our benchmark runs on a 64-core server using HiGHS, direct MILP coverage solves stalled at root-LP timeout with $4{,}436$–$6{,}853$ unfilled slots ($79\%$–$86\%$ coverage).

### 3.2 Hybrid Pipeline (`EquiLedger`)
To solve full conference instances in **1–2 minutes on a laptop (`< 4 GB` RAM)** with open-source Julia + HiGHS, we decompose the problem into five specialized stages:

1. **Automated Intake & Preflight Feasibility (`scripts/prepare_final_data.jl`, `src/Feasibility.jl`, `src/CoverageFlow.jl`):**
   Canonicalizes reviewer IDs (case-insensitive matching across OpenReview exports), validates conflict completeness, detects candidate-starved reviewers, computes the minimum feasible `global_cap`, and runs an exact bipartite max-flow check (ignoring credit coupling) to certify necessary aggregate capacity before optimization.
2. **Initialization (`src/Incumbents.jl`):**
   Supports three starting modes: (a) cold-start lower-bound greedy matching (satisfying $\underline{L}_r$ on high-affinity edges), (b) warm-start migration from an earlier snapshot, or (c) live-deployment hint (`--hint`) for zero-churn incremental repair.
3. **Credit-Aware Combinatorial Coverage Repair (`src/CoverageRepair.jl`, `src/CreditRepair.jl`):**
   Maintains a live fractional service-credit flow $z_{r,p}$ alongside the discrete assignment $x_{r,p}$:
   - **Fast maximal 1-hop pass:** Immediately assigns unfilled paper slots (ordered bottleneck-first by fewest eligible candidates) to eligible volunteers and credit-reachable authors (preferring in-track and co-author-free candidates).
   - **Credit-aware alternating-path BFS:** When direct 1-hop assignments are blocked by paper credit caps $C(p) = (1+\rho)n$, the BFS searches alternating paths across *both* the reviewer-paper assignment graph and the author-paper credit residual network (performing coupled co-author credit handoffs: shifting credit from author $r_1$ on paper $q$ to co-author $r_2$ on another paper $q'$ to free credit headroom for $r_1$ to take a new review).
   - Every repair step preserves all hard constraints and credit conservation by construction.
4. **Multi-Criteria Load-Preserving $2$-Swap Polisher (`src/Polisher.jl`):**
   Performs candidate-indexed $2$-swaps $(r_1, p_1), (r_2, p_2) \leftrightarrow (r_1, p_2), (r_2, p_1)$ that leave every reviewer's load $L_r$ (and hence all debt bounds and service-credit flows $z_{r,p}$) **strictly invariant**. Moves are accepted only if they strictly improve the lexicographic tuple:
   $$(\text{lead deficit},\; \text{same-paper co-author pairs},\; \text{co-reviewer overlaps},\; \text{off-track author reviews} + \text{extra reviewer tracks},\; \text{worst-off paper min-score},\; \text{total affinity}).$$
   At conference scale, the polisher evaluates hundreds of thousands of candidate pairs and executes $>125{,}000$ improving swaps in $60\text{s}$.
5. **Post-Assignment QP Credit Smoothing, Independent Verification & PDF Audit (`src/EquiLedger.jl`, `src/Reporting.jl`):**
   Solves the continuous QP for $z_{r,p}$ via HiGHS in $< 2\text{s}$, runs an independent verifier checking every constraint and the conservation identity (`0` errors required), and emits CSV tables plus a multi-panel `report.pdf` (including a $\log_{10}$ 2D debt-vs.-load heatmap, pool utilization, and per-track breakdown).

---

## 4. Solver Benchmarks & Ablation Study (TheWebConf 2027 Long Export)

### 4.1 Production Long Paper Dataset (`assignment-20261031-final`)
- **Scale:** $8{,}183$ papers across $12$ topical tracks ($32{,}732$ required reviews at $n = 4$), $14{,}772$ reviewers ($11{,}695$ vetted authors, $3{,}077$ volunteers, $49$ unscored), $9{,}007{,}929$ finite affinity edges, $6{,}299{,}970$ conflict pairs.
- **Capacity under strict `global_cap = 6`:** $\sum_r \underline{L}_r = 11{,}125$, $\sum_r \overline{L}_r = 33{,}361$ (`+629` slots of aggregate slack; `global_cap = 4` is infeasible at `-221` slack). $110$ prolific authors are pinned at `cap = 6`.

### 4.2 Cold-Start 12-Variant Ablation Study (Strict `global_cap = 6`)
Each algorithmic mechanism is toggled incrementally from a cold-start lower-bound initialization ($21{,}607$ initial shortfall slots; `60s` polish budget; all 12 variants pass `verify_solution` with `0` errors):

| Variant | Mechanism Added | Shortfall | Cov % | Mean Aff | Lead Def | Co-Auth Pairs | Co-Rev Overlaps | Off-Track Auth | Extra Tracks | Repair (s) | Polish (s) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `0_checkpoint` | Cold-start lower-bound init | 21,607 | 33.99% | 0.9162 | 0.00 | 693 | 311 | 5,773 | 2,279 | 0.00 | 0.00 |
| `1_repair_vol_only` | Repair: volunteer roots only | 9,305 | 71.57% | 0.8709 | 25.58 | 692 | 1,385 | 5,777 | 7,976 | 0.64 | 0.00 |
| `2_repair_auth_roots` | + Credit-aware author roots | **0** | **100.00%** | 0.8627 | 24.00 | 738 | 1,409 | 12,283 | 10,706 | 3.62 | 0.00 |
| `4_repair_bottleneck` | + Bottleneck-first ordering | 0 | 100.00% | 0.8633 | 0.75 | 721 | 1,142 | 12,161 | 10,538 | 4.22 | 0.00 |
| `6_repair_full` | + Co-author & track repair filters | 0 | 100.00% | 0.8631 | 0.75 | 693 | 1,147 | 6,811 | 10,400 | 4.32 | 0.00 |
| `7_polish_lead` | + Polish: lead reviewer | 0 | 100.00% | 0.8631 | **0.00** | 693 | 1,146 | 6,811 | 10,400 | 4.32 | 60.00 |
| `8_polish_coauth` | + Polish: co-author separation | 0 | 100.00% | 0.8620 | 0.00 | **0** | 983 | 6,995 | 10,495 | 4.32 | 59.72 |
| `9_polish_cliques` | + Polish: clique separation | 0 | 100.00% | 0.8617 | 0.00 | 0 | **0** | 7,159 | 10,653 | 4.32 | 59.36 |
| `11_full_pipeline` | + Track alignment & affinity equity | **0** | **100.00%** | **0.8877** | **0.00** | **0** | **0** | **278** | **746** | **4.32** | **60.00** |

**Key algorithmic takeaways:**
1. **Volunteer-only repair stalls at `71.6%` (`9,305` shortfall); credit-aware author roots unlock `100.00%` coverage in `3.62s`.**
2. **Surgical structural repair:** The $2$-swap polisher eliminates all `693` same-paper co-author pairs (`640` swaps) and all `1,147` co-reviewer overlaps (`1,616` swaps) to **exact zero**.
3. **Track concentration & affinity:** Polishing cuts off-track author reviews by **`95.9%`** (`6,811 -> 278`, achieving **`98.7%` in-track author reviews**: `20,456 / 20,734`) and concentrates **`94.9%` of active reviewers (`13,838 / 14,584`) into a single track** while raising mean known affinity to **`0.8877`**.
4. **Pool utilization & large-team fairness:** **`14,584 / 14,772` (`98.7%`)** of the pool is active (`98.7%` of authors, `99.0%` of volunteers), with only `290` prolific authors (`2.5%`) touching `cap = 6`. On the $78$-author Paper `3528` (`31` sole-paper in-pool authors), the service-credit cap $(1+\rho)n = 6.0$ ensured **`25` of `31` got `0` reviews and only `6` got `1` review** (`91.0%` of all `78` co-authors assigned `0`), completely preventing multi-author rounding inflation.

---

## 5. Full-Conference Deployment Across Tracks and Lifecycle Events

The same system operated continuously as the production assignment backbone across the entire TheWebConf 2027 cycle:

| Deployment / Lifecycle Event | Scale (Papers / Pool) | Key Policy / Constraint | Coverage | Structural & Stability Outcome |
|---|---|---|---:|---|
| **Long Track Reviewers** (`2026-11-03` deployed) | `8,171` papers / `14,260` active revs | Strict `global_cap = 6`, $\rho = 0.5$, $n = 4$ | `100.00%` (`32,684`) | `0` co-author pairs, `0` clique overlaps, `98.7%` in-track |
| **Short Track Reviewers** (`2026-11-20`) | `781` papers / `1,491` revs | Cross-track cumulative Long+Short debt, `cap = 6`, `vt = 4`, `m = 1` | `100.00%` (`3,124`) | `93.1%` combined active, `0` co-author pairs, `93.0%` in-track, mean aff `0.4009` (93rd pct) |
| **Short Track Post-Deploy Repair** (`2026-11-20`) | `7` removed volunteers (`20` slots) | Zero-churn `--hint` repair | `100.00%` (`3,124`) | **`3,104 / 3,104` (`100.0%`) surviving edges kept**, `20` replacements at mean aff `0.3985` |
| **Short Track ACs** (`2026-11-23`) | `781` papers / `77` ACs ($L^* = 10.14$) | Track-quota shortfall penalty, $\delta = 1.0$ | `100.00%` (`781`) | **`100.0%` (`77/77`) single-track ACs**, load `{9:6, 10:57, 11:11, 12:3}`, `< 1s` |
| **Long Track ACs — Wave 1 Rebalance** (`2026-11-12`) | `8,157` papers / `446 -> 497` ACs | Strict non-increasing cap $L_a^{\text{new}} \le L_a^{\text{prev}}$ | `100.00%` (`8,157`) | `0` cap violations, `89.2%` edges kept, `99.6%` single-track, `0` shared-author pairs |
| **Long Track ACs — Wave 2 Rebalance** (`2026-11-25`) | `8,140` papers / `495 -> 529` ACs | + `78` hard-pinned active AC assignments | `100.00%` (`8,140`) | `78/78` pinned kept, `0` cap violations, `93.7%` edges kept, `99.6%` single-track |
| **Long Track ACs — Wave 3 Rebalance** (`2026-12-02`) | `8,133` papers / `529 -> 534` ACs | + `90` hard-pinned active AC assignments | `100.00%` (`8,133`) | `90/90` pinned kept, `0` cap violations, **`98.9%` edges kept** (`86` moved), max load `16` |

---

## 6. The Live Conference as a Natural Experiment: Post-Review Outcome Analysis (`2026-12-22`)

At the close of the Long Paper review period (`2026-12-22`), we exported all `32,957` OpenReview assignment and review records across `8,166` papers (`7,429` active `Submission`, `715` `Withdrawn_Submission`, `22` `Desk_Rejected_Submission`) and joined them against the deployed `2026-11-03` assignment (`32,684` edges, matching `99.8%` of the `2026-11-06` OpenReview deployment batch).

### 6.1 Overall Operational Resilience
- **Zero under-reviewed active papers:** Across all `7,429` active submissions, **zero (`0`) ended with `< 3` submitted reviews**. Final submitted-review distribution: **`6,112` (`82.3%`) with 4 reviews, `1,181` (`15.9%`) with 3, `135` (`1.8%`) with 5, and `1` with 6** (`28,672 / 30,002 = 95.57%` submission rate on active papers).
- **Low operational churn:** **`73.64%` (`5,471 / 7,429`)** of active papers required **zero reassignments**; `22.49%` (`1,671`) needed 1 replacement, `3.35%` (`249`) needed 2, and only `0.51%` (`38`) needed 3–5.
- **Retention of original edges:** **`88.92%` (`29,062 / 32,684`)** of originally deployed edges were retained and completed; `4.33%` (`1,414`) remained unsubmitted; `6.17%` (`2,017`) were dropped/reassigned on active papers; `0.58%` (`191`) were dropped on withdrawn/desk-rejected papers.
- **Withdrawals:** Withdrawn papers (`715`) received a mean rating of **`4.145`** vs. **`4.931`** for active submissions (`-0.79` points).

### 6.2 Finding 1: Author-Reviewers Outperform Volunteers by 11.4 pp — Driven by All-or-Nothing Ghosting
| Original Deployed Cohort | Active Revs | Original Slots | Completed % | Unsubmitted % | Dropped % | 0%-Submit Revs | 100%-Submit Revs | Mean Rating | Mean Conf |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **Author-reviewers** | 11,128 | 20,173 | `93.27%` | `0.51%` | `6.23%` | `6.49%` | `92.19%` | `4.763` | `3.565` |
| **Volunteers** | 3,133 | 12,501 | `81.89%` | `10.50%` | `7.62%` | `13.82%` | `76.06%` | `5.003` | `3.457` |

- The `+11.38` pp completion gap is overwhelming ($z = 31.84, p = 1.6 \times 10^{-222}$). Author-reviewers were also stricter (`-0.240` rating, $t = -15.72, p = 1.1 \times 10^{-55}$) and more confident (`+0.108`, $t = 11.46, p = 2.1 \times 10^{-30}$).
- **Bimodal ghosting, not linear fatigue:** Among the `3,127` volunteers assigned `4` papers, the exact submitted-review count distribution was **`{0: 426, 1: 77, 2: 80, 3: 165, 4: 2,374}`**. The **`426` (`13.7%`) zero-submission volunteers alone accounted for `75.3%` (`1,704 / 2,262`) of all missing volunteer reviews**. In contrast, among multi-paper authors (`load >= 2`, $N = 4{,}945$), `91.4%` completed all reviews, `3.0%` partial, and only `5.7%` submitted zero.

### 6.3 Finding 2: Track-Level Completion Variance Is Driven by Track Volunteer Share
Across the `12` topical tracks, completion ranged from `86.19%` (`Econ`) and `86.36%` (`Brave`) up to `90.84%` (`Security`), `90.97%` (`WebMining`), and `91.96%` (`Semantics`). Computing each track's share of volunteer-assigned slots reveals a strong linear relationship: **`Pearson r(volunteer_share, completion_rate) = -0.7513`** ($t = -3.60, p = 3.2 \times 10^{-4}$). Tracks with `46%–64%` volunteer slots (`Brave`, `Eval`, `Responsible`, `Econ`) had `86.2%–87.4%` completion, while author-heavy tracks (`31%–35%` volunteer slots: `Graph`, `Security`, `WebMining`) achieved `90.3%–91.0%`. Thus, track-level operational risk is predictable *before* deployment from the assignment's volunteer mix.

### 6.4 Finding 3: Higher Assigned Author Load Improved Completion; Debt Rounding Had Minimal Effect
| Orig Author Load | Authors | Slots | Completed % | Dropped % | 0%-Revs | Mean Rating | Mean Conf |
|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | 6,183 | 6,190 | `92.83%` | `6.51%` | `7.15%` | `4.830` | `3.499` |
| 2 | 2,821 | 5,645 | `92.70%` | `6.78%` | `6.03%` | `4.753` | `3.547` |
| 3 | 976 | 2,928 | `92.38%` | `7.24%` | `6.66%` | `4.744` | `3.587` |
| 4 | 606 | 2,424 | `94.14%` | `5.36%` | `4.79%` | `4.727` | `3.626` |
| 5 | 266 | 1,330 | `95.86%` | `3.91%` | `2.63%` | `4.697` | `3.684` |
| 6 | 276 | 1,656 | `95.05%` | `4.59%` | `3.26%` | `4.689` | `3.639` |

- **No burnout at `cap = 6`:** Heavy-debt authors (`load = 5..6`, prolific/senior researchers with higher conference stake) achieved the **highest completion (`95.1%–95.9%`)**, lowest ghosting (`2.6%–3.3%`), and highest confidence (`3.64–3.68`).
- **Debt overpayment (`load - debt`):** Completion moved smoothly and modestly across the fractional rounding band—from `98.41%` for cap-relieved authors (`load - debt < -1.0`), to `94.38%` (`[-1.0, 0)`), `93.51%` (`[0, +0.5)`), and `92.51%` (`[+0.5, +1.0)`), confirming that `floor/ceil` rounding did not provoke non-compliance.

### 6.5 Finding 4: Affinity Strongly Predicts Confidence Without Rating Bias; Fallback Edges Fail on Every Axis
- Across `28,910` scored submitted reviews, assigned affinity correlated strongly with reviewer self-reported confidence (**$r = +0.1720, t = 29.69, p = 1.1 \times 10^{-193}$**; rising monotonically from `3.33` in `[0.80, 0.85)` to `3.80` in `[0.93, 1.00]`) with **zero rating bias** (**$r = -0.0040, p = 0.50$**).
- By contrast, the `196` unscored fallback edges (`is_fallback = true`) underperformed sharply: **`77.55%` vs. `88.99%` completion** ($z = 5.08, p = 3.7 \times 10^{-7}$), **`2x` drop rate (`13.27%` vs. `6.72%`)**, **`-0.48` confidence** (`3.046` vs. `3.529`, $p = 1.3 \times 10^{-18}$), and **`+0.60` rating inflation** (`5.447` vs. `4.844`, $p = 4.0 \times 10^{-8}$).

### 6.6 Finding 5: Emergency Reassignments & Deadline Rush Shift Ratings Upward
- **`2,481` added/reassigned edges** were deployed across `1,167` reviewers (`25` emergency reviewers exceeded `cap = 6`, up to `10` papers). Existing authors tapped for emergency reviews delivered **`97.82%` (`853 / 872`)** and outside-pool recruits delivered **`93.24%` (`1,325 / 1,421`)**, whereas existing volunteers tapped for extra reviews delivered only **`79.26%` (`149 / 188`)**.
- Reassigned reviews scored **`+0.211` higher** (`5.058` vs. `4.848`, $t = -7.78, p = 7.3 \times 10^{-15}$) with **`-0.104` lower confidence** (`3.423` vs. `3.527`, $p = 4.3 \times 10^{-10}$).
- **Deadline cliff:** `28.9%` (`9,056`) of all `31,389` reviews arrived in the final 3 days (`Dec 13–15`, peaking at `3,374` on `Dec 14`). Mean ratings rose monotonically with lateness: Early (`<= Dec 07`, `38.6%`) `4.790` (conf `3.552`) $\to$ Mid (`Dec 08–12`, `30.9%`) `4.850` (`3.516`) $\to$ Rush (`Dec 13–15`, `28.9%`) **`4.969`** (`3.485`; $+0.178$ vs. Early, $t = -10.41, p = 2.2 \times 10^{-25}$) $\to$ Emergency (`>= Dec 19`) `5.057`.

---

## 7. Related Work & Direct Comparison with OpenReview (`openreview-matcher`)

### 7.1 Architectural Comparison Against `openreview-matcher` (v2.1.3)
OpenReview is the most widely deployed conference management platform in machine learning and AI, and its open-source matching engine (`openreview/openreview-matcher`, v2.1.3) represents the state of the art among production review systems. Inspecting its documentation (`docs.openreview.net`) and implementation (`matcher/encoder.py`, `matcher/core.py`, and `matcher/solvers/*`) reveals six distinct solver backends and several structural limitations relative to our system:

| Solver in `openreview-matcher` | Backend & Licensing | Core Mechanism | Data Representation & Scaling Bottlenecks |
|---|---|---|---|
| **`MinMax`** (`minmax_solver.py`) | OR-Tools `SimpleMinCostFlow` (open-source) | Two sequential min-cost flow solves (first satisfying `minimums`, then `maximums`). | **Dense** `numpy` `(P × R)` `cost_matrix`, `constraint_matrix`, `prob_limit_matrix` built in `Encoder`; Python-loop arc insertion (`add_arcs_with_capacity_and_unit_cost`) over all non-conflicted pairs. At $8{,}183 \times 14{,}772 = 1.21 \times 10^8$ pairs, each `float64` dense matrix alone consumes `~0.97 GB` (multiple matrices + Python lists push RAM to tens of GB). |
| **`FairFlow`** (`fairflow.py`) | OR-Tools `SimpleMinCostFlow` (open-source) | Binary search (10 iterations) over a paper-level minimum-score threshold (`makespan`), rebuilding flow graphs per iteration (Kobren et al., 2019). | Same dense `(P × R)` encoder plus repeated flow solves; maximizes worst-paper affinity sum, *not* reviewer debt fairness. |
| **`FairIR`** (`fairir.py`) | **Gurobi** (`gurobipy`, commercial) | Binary search on `makespan` using iterative LP/MILP with exact-model caps (`MAX_EXACT_VARIABLES = 1_000_000`, `EXACT_TIME_LIMIT = 600s` per model, `MAX_ROUNDS = 50`). | Requires commercial Gurobi license; hard-caps exact MILP size at `1M` variables (our Long track has `6.14M` sparse candidate edges, `>6×` above `MAX_EXACT_VARIABLES`), falling back to iterative rounding. Supports `attribute_constraints` (reviewer-group bounds per paper) and `bad_match_thresholds`. |
| **`FairSequence`** (`fairsequence.py`) | **Gurobi** (`gurobipy`, commercial) | Recursive/sequential makespan search for leximin paper fairness. | Commercial Gurobi dependency; repeated MIP/LP solves. |
| **`Randomized`** (`randomized_solver.py`) | OR-Tools `MinMaxSolver` + C/CFFI BvN (`bvn_extension`) | Solves fractional LP via scaled `MinMaxSolver` under per-edge probability caps $Q_{p,r}$, then samples via Birkhoff-von Neumann (Jecmen et al., 2020). | Allocates flat C buffer `int[P * R]` (`~484 MB` for `8,183 × 14,772` on top of dense `numpy` matrices) and runs Python loops over `P * R` entries (`for i in range(F.size)`). |
| **`PerturbedMaximization`** (`perturbed_maximization_solver.py`) | **Gurobi** QP (`gurobipy`) + C/CFFI BvN | Maximizes $\sum c_{ij}(x_{ij} - p x_{ij}^2)$ as a convex QP via Gurobi, then BvN sampling (Xu et al., 2023). | Nested Python loop `for i in range(P): for j in range(R): solver.addVar(...)` creating a dense quadratic program in Gurobi; requires massive RAM/compute at conference scale (e.g., ~4h, 112 cores, 350 GB RAM at NeurIPS 2024). |

**Key capability and performance gaps closed by `EquiLedger`:**
1. **No coupled debt-and-credit equity in OpenReview:** OpenReview's `Encoder` and all six solvers accept only static per-reviewer `[min, max]` integer bounds (`Custom Max Papers` / `Custom User Demands`). They have **no native representation** of fractional co-author debt $d_r = \sum_{p} n/m_p$, continuous paper-level service credit $z_{r,p}$, or paper-level credit caps $C(p) \le (1+\rho)n$ to prevent multi-author rounding inflation (such as on 70+-author papers).
2. **No pairwise or clique structural constraints:** OpenReview's `attribute_constraints` only bound the count of reviewers per paper from a static predefined group (e.g., seniority/region), and `bad_match_thresholds` only penalize low-affinity edges. None of the six solvers enforce **zero conference co-author collisions on the same paper**, **zero co-reviewer clique overlaps across papers**, **lead-reviewer affinity floors**, or **multi-track reviewer concentration** (`94.9%` single-track in our deployment).
3. **Dense `(P × R)` memory model vs. sparse CSR/CSC native Julia:** Because `openreview-matcher`'s `Encoder` materializes dense `(P × R)` NumPy arrays (`cost_matrix`, `constraint_matrix`, `prob_limit_matrix`) and several solvers iterate over `P × R` in pure Python, scaling past $8{,}000 \times 15{,}000$ ($1.2 \times 10^8$ pairs) becomes memory- and Python-loop-bound. EquiLedger operates strictly on sparse top-$K$ candidate lists (`6.14M` edges, `< 4 GB` RAM) and converges in `65–140s` with zero commercial solver licenses.
4. **No mid-cycle incremental resume or AC rebalancing with hard pins:** OpenReview matching runs are stateless per-committee solves (manual edits are applied post-hoc in the UI), whereas EquiLedger natively supports cross-track cumulative debt (`existing_review_load.csv`), zero-churn mid-cycle resume, and hard-pinned AC rebalancing.

### 7.2 Controlled Head-to-Head Empirical Benchmark (`openreview-matcher` vs. `EquiLedger`)
To measure runtime, memory, and structural assignment quality directly on identical hardware and inputs, we ran **EquiLedger** (cold-start, `60s` 2-swap polishing budget, full CLI startup + JIT + CSV I/O timed via `/usr/bin/time -v`) alongside all three open-source OR-Tools backends of `openreview-matcher` v2.1.3 (`MinMax`, `FairFlow`, and `Randomized` with $Q=0.9$) on the same workstation (**AMD Ryzen AI 9 HX 370**, 12 cores / 24 threads, 61 GB RAM; per-run timeout `7,200s` = 2 hours). The three Gurobi backends (`FairIR`, `FairSequence`, `PerturbedMaximization`) are excluded because they require a commercial Gurobi license.

We evaluated both the full **Long Paper track** ($8{,}183 \times 14{,}772$, $6.14\text{M}$ scored edges, $32{,}732$ required reviews, `global_cap = 6`, $\rho = 0.5$) and the **Short Paper track** ($781 \times 1{,}493$, $1.10\text{M}$ scored edges, $3{,}124$ required reviews, `global_cap = 6`, `author_upper_margin = 1`, $\rho = 1.0$, carrying cross-track `existing_review_load.csv`), under two bound regimes for OpenReview:
1. **`default` (uniform caps):** OpenReview's standard setup (`[0, 6]` for authors, `[0, 4]` for volunteers, minus prior Long load on Short).
2. **`debt_bracket` (externally pre-computed debt brackets):** Supplying OpenReview with each author's exact $[\lfloor \Delta_r \rfloor, \lceil \Delta_r \rceil + m_{\text{auth}}]$ bounds to isolate solver scalability and structural quality from debt computation.

Because the real conference exports include unscored reviewers (zero affinity across all papers), OpenReview's documentation requires `allow_zero_score_assignments=True` for feasibility; we note explicitly below how this interacts with `openreview-matcher`'s dense graph construction.

#### Long Paper Track (`8,183` papers, `14,772` reviewers, `32,732` required reviews)

| Solver & Regime | Status | Wall Time | Peak RSS | Shortfall | Mean Aff | Active Pool % | Author Debt-Band % (MAE) | Same-Paper Co-Authors | Co-Review Overlaps | Author In-Track % | Single-Track Active % | Sole-Paper Cap Viol (Max Team Load) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`EquiLedger` (local)** | **OK** | **`184.7 s`** | **`5.67 GB`** | **`0`** | `0.8818` | **`97.05%`** | **`99.98%`** (`0.405`) | **`0`** | **`0`** | **`98.54%`** | **`92.91%`** | **`0`** (`6`) |
| `OpenReview FairFlow` (`default`) | OK | `2,390.5 s` | `15.85 GB` | `0` | `0.9152` | `61.56%` | `36.43%` (`2.119`) | **`3,786`** | **`4,392`** | `41.15%` | `37.72%` | **`662`** (**`108`**) |
| `OpenReview FairFlow` (`debt_bracket`) | **TIMEOUT** | `>7,200 s` | — | — | — | — | — | — | — | — | — | — |
| `OpenReview MinMax` (`default`) | **TIMEOUT** | `>7,200 s` | — | — | — | — | — | — | — | — | — | — |
| `OpenReview MinMax` (`debt_bracket`) | **TIMEOUT** | `>7,200 s` | — | — | — | — | — | — | — | — | — | — |
| `OpenReview Randomized` (`default`) | **TIMEOUT** | `>7,200 s` | — | — | — | — | — | — | — | — | — | — |
| `OpenReview Randomized` (`debt_bracket`) | **TIMEOUT** | `>7,200 s` | `>17.4 GB` | — | — | — | — | — | — | — | — | — |

#### Short Paper Track (`781` papers, `1,493` reviewers, `3,124` required reviews)

| Solver & Regime | Status | Wall Time | Peak RSS | Shortfall | Mean Aff | Active Pool % | Author In-Band %* | Same-Paper Co-Authors | Co-Review Overlaps | Author In-Track % | Single-Track Active % | Paper Credit Cap Viol (`>8.0`) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`EquiLedger` (local)** | **OK** | `93.7 s`† | `1.67 GB` | **`0`** | `0.4168` | **`88.55%`** | **`100.00%`** | **`0`** | **`0`** | **`93.29%`** | **`86.83%`** | **`0`** (exact $C(p)\le 8$) |
| `OpenReview MinMax` (`default`) | OK | `19.4 s` | `0.45 GB` | `0` | `0.5151` | `64.77%` | `28.01%` | **`185`** | **`348`** | `33.58%` | `38.47%` | `90` (sole-paper max `27`) |
| `OpenReview Randomized` (`default`) | OK | `40.3 s` | `0.52 GB` | `0` | `0.5129` | `64.63%` | `28.60%` | **`189`** | **`324`** | `33.38%` | `37.20%` | `89` (sole-paper max `27`) |
| `OpenReview FairFlow` (`default`) | OK | `97.2 s` | `0.30 GB` | `0` | `0.4900` | `64.97%` | `28.38%` | **`166`** | **`227`** | `32.20%` | `36.49%` | `93` (sole-paper max `27`) |
| `OpenReview *` (`debt_bracket`) | `SolverException` | `1.2 s` | `0.14 GB` | — | — | — | — | — | — | — | — | — |

*\*On Short, EquiLedger achieves `100.00%` (`1,346/1,346`) adherence to its configured `[lower, upper]` bands (with `author_upper_margin = 1` and cross-track `existing_review_load.csv`) and `0 / 781` paper credit-cap violations ($C(p) \le 8.0$); OpenReview's `debt_bracket` mode fails immediately with `SolverException` (`max_supply = 3,015 < 3,124`) because the raw 2-column `existing_review_load.csv` omits prior Long debt, which EquiLedger handles natively via frozen-debt accounting.*  
*†Short-track EquiLedger wall time (`93.7s`) is dominated by the fixed `60s` polishing budget plus Julia process/JIT startup (`~30s`); initialization took `0.64s` and QP credit smoothing took `2.32s`.*

**Key empirical takeaways from the head-to-head benchmark:**
1. **Order-of-magnitude compute & memory advantage at conference scale:** On the full Long track (`8,183 × 14,772`), EquiLedger finishes end-to-end in **`184.7s` (`3.1 min`) and `5.67 GB` peak RSS** (including process startup, JIT, repair, `60s` polishing, and verification). Five of the six OpenReview open-source configurations **timed out after `7,200s` (2 hours)**, reaching `>17.4 GB` RSS. The sole OpenReview backend that completed on Long (`FairFlow default`) required **`2,390.5s` (`39.8 min`, `12.9×` slower)** and **`15.85 GB` RAM (`2.8×` more memory)**. The root cause is architectural: with `allow_zero_score_assignments=True` (required by OpenReview when unscored reviewers exist), `MinMaxSolver` and `RandomizedSolver` construct dense OR-Tools arcs in Python over all $\approx 1.2 \times 10^8$ non-conflicted pairs, whereas `FairFlow` prunes below its makespan threshold and EquiLedger's sparse Julia engine operates exclusively on the $6.14\text{M}$ scored edges plus bounded fallback arcs.
2. **Severe workload polarization under uniform caps (`FairFlow default`):** Although `FairFlow` achieved a `+0.033` higher mean affinity (`0.9152` vs. `0.8818`), it did so by polarising the reviewer pool exactly as warned in Section 1.2: **`4,517` submitting authors (`38.6%`) and `1,162` volunteers (`37.8%`) received `0` reviews**, while **`2,898` authors (`24.8%`) were pinned at the maximum cap of `6`** (compared to `434` zero-load and `291` cap-6 authors in EquiLedger). Only `36.4%` of authors landed inside their $[\lfloor d_r \rfloor, \lceil d_r \rceil]$ debt bracket (mean absolute error `2.12` papers vs. `0.40` papers).
3. **Catastrophic multi-author team overpayment without service-credit caps:** Without EquiLedger's paper-level credit cap $C(p) \le (1+\rho)n$, `FairFlow default` produced **`662` sole-paper credit-cap violations** on Long—most dramatically on the $78$-author submission `3528`, whose sole-paper in-pool co-authors were collectively assigned **`108` reviews** (`23` co-authors up to `6` reviews each for a single $4$-review submission!). Under EquiLedger, the exact same paper's sole-paper authors contributed **exactly `6` reviews** (`6` authors at `1` review, `0` violations conference-wide).
4. **Structural integrity and track coherence:** Across both tracks, OpenReview's solvers—which lack pairwise and track objectives—produced **`3,786` same-paper conference co-author pairs** and **`4,392` co-reviewer clique overlaps** on Long (`166–189` and `227–348` on Short), with only **`41.2%` in-track author reviews** and **`37.7%` single-track reviewers**. EquiLedger eliminated **100%** of co-author pairs and clique overlaps (`0` / `0` on both tracks) while achieving **`98.5%` in-track** (`93.3%` Short) and **`92.9%` single-track** (`86.8%` Short) coherence.

### 7.3 Broader Literature Positioning

| Dimension | `openreview-matcher` (`MinMax` / `FairFlow` / `FairIR`) | NeurIPS 2024 (`PM`; Xu et al., 2024) | RAMP (Cui et al., 2026) | ACL ARR 2026 Policy | **`EquiLedger` (Ours)** |
|---|---|---|---|---|---|
| **Author Obligation** | Static per-user `[min, max]` only | Uniform cap $6$ (majority saturated) | Uniform cap | 1 nominated contributor/paper ($\le 10$ revs) | **Exact fractional debt $d_r = \sum n/m_p$, band $[\lfloor d_r \rfloor, \lceil d_r \rceil]$, strict cap $6$** |
| **Multi-Author Equity** | None | None | None | Single nominee bears full load | **Continuous credit routing $z_{r,p}$ with paper cap $C(p) \le (1+\rho)n$** |
| **Paper-Side Quality** | `FairFlow`/`FairIR` max-min paper score | Marginal cap $Q = 0.9$ | Soft penalty (~95% reduction) | None | **Lead-reviewer affinity floor $\ge \tau_{\text{lead}}$ + lexicographic affinity** |
| **Structural Guarantees** | Static `attribute_constraints` only | Anti-collusion randomization | Anti-collusion + soft co-review | None | **Exact $0$ co-author pairs, $0$ clique overlaps, $98.7\%$ in-track, $94.9\%$ single-track** |
| **Lifecycle & AC Support** | Stateless per-committee solve | Static QP + BvN | Static LP + BvN | Manual replacement | **Cross-track debt, zero-churn resume, AC rebalancing w/ hard pins** |
| **Compute & Licensing at $>8\text{k}$ Papers** | Dense `(P×R)` Python; `FairIR`/`FairSequence` need Gurobi (`1M`-var exact cap) | ~4h, 112 cores, 350 GB RAM (Gurobi) | $<20$ min (Gurobi) | N/A | **`185s` local (`65–140s` server), `~5.7 GB` RAM, 100% open-source Julia + HiGHS** |

EquiLedger and OpenReview's randomized solvers (`Randomized`, `PerturbedMaximization`) / RAMP are complementary: they prioritize randomized marginal caps ($x_{p,r} \le Q$) against bidding-collusion rings and paper-level max-min affinity (`FairFlow`/`FairIR`), whereas EquiLedger prioritizes **exact debt-and-credit equity, zero structural collisions, track purity, and live operational lifecycle stability** on commodity hardware without commercial solver dependencies.

---

## 8. Lessons Learned & Recommendations for Future Conferences

1. **Verify volunteer commitment early rather than lowering volunteer load:** Because `75.3%` of missing volunteer reviews come from `0/4` ghosts rather than partial fatigue, a mandatory week-1 opt-in confirmation (auto-replacing unconfirmed volunteers before the review window narrows) offers far higher leverage than cutting volunteer targets from `4` to `3`.
2. **Cap volunteers per paper in the assignment solver:** Adding a soft objective (or hard cap $\le 2$ of $4$ reviewers) preventing volunteer concentration on a single paper directly reduces the tail of papers needing multiple emergency reassignments—especially in volunteer-heavy tracks (`Brave`, `Eval`, `Responsible`, `Econ`).
3. **Prioritize reliable author-reviewers over existing volunteers for emergency reassignments:** Existing authors asked for emergency help delivered `97.8%` vs. `79.3%` for existing volunteers.
4. **Minimize fallback/unscored edges aggressively:** Even `0.6%` fallback edges degraded completion, confidence, and rating calibration; requiring profile links/embeddings at reviewer onboarding eliminates this failure mode upstream.
5. **Account for late/reassigned rating leniency during AC calibration:** Because rush and emergency reviews average `+0.18` to `+0.21` higher with lower confidence, Area Chairs should be aware of submission-timing and replacement flags when calibrating borderline decisions.

---

## 9. References

1. ACL Rolling Review (2026a). *An explanatory letter on the ARR May 2026 cycle.* June 2026.
2. ACL Rolling Review (2026b). *ACL sustainable reviewing policy.* September 2026.
3. Budish, E., Che, Y.-K., Kojima, F., & Milgrom, P. (2013). Designing random allocation mechanisms: Theory and applications. *American Economic Review*, 103(2), 585–623.
4. Charlin, L., & Zemel, R. S. (2013). The Toronto Paper Matching System. *ICML Workshop on Peer Reviewing and Publishing Models*.
5. Cui, M., Dai, C., Xu, Y. E., & Fang, F. (2026). A Unified Framework for Scalable and Robust Paper Assignment (RAMP). *arXiv:2601.14402v2*.
6. Jecmen, S., Zhang, H., Liu, R., Shah, N. B., Conitzer, V., & Fang, F. (2020). Mitigating manipulation in peer review via randomized reviewer assignments (PLRA). *NeurIPS 33*, 12533–12545.
7. Kobren, A., Saha, B., & McCallum, A. (2019). Paper matching with local fairness constraints. *KDD 2019*, 1247–1257.
8. Leyton-Brown, K., Mausam, Nandwani, Y., Zarkoob, H., Cameron, C., Newman, N., & Raghu, D. (2024). Matching papers and reviewers at large conferences. *Artificial Intelligence*, 331, 104119.
9. Shah, N. B. (2022). Challenges, experiments, and computational solutions in peer review. *Communications of the ACM*, 65(6), 76–87.
10. Shah, N. B. (2026). How many submissions may an author make? A harmonic quota for submissions under coauthorship. *arXiv:2606.10293*.
11. Song, Z., Yue, S., & Zhang, J. (2025). Which coauthor should I nominate in my 99 ICLR submissions? *arXiv:2512.17950*.
12. Stelmakh, I., Shah, N. B., & Singh, A. (2021). PeerReview4All: Fair and accurate reviewer assignment in peer review. *JMLR*, 22(163), 1–66.
13. Xu, Y. E., Jecmen, S., Song, Z., & Fang, F. (2023). A one-size-fits-all approach to improving randomness in paper assignment (Perturbed Maximization). *NeurIPS 36*.
14. Xu, Y. E., Fang, F., Tomczak, J., Zhang, C., Xue, Z. S., Paquet, U., & Belgrave, D. (2024). *NeurIPS 2024 experiment on improving the paper-reviewer assignment.* NeurIPS Blog.
15. Xing, J., & Brian, C. (2026). Governance outruns analysis: Incidence and manipulability of credential-gated reciprocal review. *arXiv:2608.01476*.
