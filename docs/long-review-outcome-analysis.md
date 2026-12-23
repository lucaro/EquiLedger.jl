# Long Paper Track Post-Review Outcome Analysis (`2026-12-22`)

**Data sources:**
- Final OpenReview assignment and review status export: `/home/lucaro/Workspace/web27_openreview_tools/data/long_final_assignments_status_20261222.csv` (`32,957` rows, `8,166` papers, `14,101` reviewers, exported after the Long paper review period closed on `2026-12-22`).
- Deployed initial assignment: `output/20261103/ra_out_20261103/assignments.csv` (`32,684` edges across `8,171` papers and `14,260` active reviewers; matches `30,438 / 30,499 = 99.8%` of the `2026-11-06` OpenReview deployment batch) and `output/20261103/ra_out_20261103/reviewer_loads.csv`.
- Track mapping: `/home/lucaro/Workspace/web27_openreview_tools/exports/ac-assignment-20261125-final/paper_tracks.csv` (`8,140` papers across `12` tracks).

**Statistical methods:** Proportions are compared with two-sided pooled two-proportion $z$-tests; continuous means (rating on `1..10`, confidence on `1..5`) with two-sided Welch $t$-tests (normal tail approximation for large $n$); linear associations with Pearson $r$.

---

## 1. Executive Summary

Across the 6-week Long paper review cycle (`2026-11-06` deployment to `2026-12-22` close), the assignment system achieved **100% minimum-coverage resilience**: **zero active submissions (`0 / 7,429`) ended with fewer than 3 submitted reviews**, and **`73.64%` (`5,471 / 7,429`) of active papers required zero reassignments**.

Six empirical findings stand out for the paper and for future conference operations:

1. **Author-reviewers outperformed volunteers by `11.4` percentage points (`93.27%` vs `81.89%`, $z = 31.84, p < 10^{-200}$), driven by all-or-nothing ghosting.** Among volunteers assigned `4` papers, `13.7%` (`426 / 3,127`) submitted `0` reviews, accounting for ~72% of all missing volunteer reviews.
2. **Track-level completion variance is largely explained by track volunteer share ($r = -0.751, p = 3.2 \times 10^{-4}$).** Tracks with heavy volunteer reliance (`Brave` `64.4%`, `Eval` `50.8%`, `Responsible` `49.5%`, `Econ` `46.3%`) had `86.2%–87.4%` completion, whereas author-heavy tracks (`Graph` `31.2%`, `Security` `33.4%`, `WebMining` `34.8%`) achieved `90.3%–91.0%`.
3. **Higher assigned author load (`4–6` papers) did *not* reduce completion — it increased it.** Authors assigned `5–6` papers had the highest completion (`95.1%–95.9%`), lowest zero-submission rate (`2.6%–3.3%`), highest confidence (`3.64–3.68`), and strictest ratings (`4.69–4.70`).
4. **Debt overpayment (`load - debt`) had only a minor effect (~1 percentage point across the rounding band).** Fractional debt rounding within `[0, +1)` did not trigger significant non-compliance.
5. **Computed affinity strongly predicts reviewer self-reported confidence ($r = +0.172, p < 10^{-190}$) with zero rating bias ($r = -0.004, p = 0.50$), whereas unscored fallback edges fail on every axis.** Fallback edges (`n = 196`) had `2x` the drop rate (`13.27%` vs `6.72%`), `11.4` pp lower completion (`77.55%` vs `88.99%`, $p = 3.7 \times 10^{-7}$), `-0.48` lower confidence (`3.05` vs `3.53`, $p = 1.3 \times 10^{-18}$), and `+0.60` inflated ratings (`5.45` vs `4.84`, $p = 4.0 \times 10^{-8}$).
6. **Emergency reassignments and deadline-rush reviews are systematically more lenient and less confident.** Reassigned edges (`n = 2,481`) scored `+0.21` higher (`5.058` vs `4.848`, $p = 7.3 \times 10^{-15}$) with `-0.10` lower confidence (`3.423` vs `3.527`, $p = 4.3 \times 10^{-10}$). Reviews submitted during the `Dec 13–15` deadline rush (`28.9%` of all reviews) scored `+0.18` higher than early reviews (`<= Dec 07`: `4.969` vs `4.790`, $p = 2.2 \times 10^{-25}$).

---

## 2. Overall Retention, Coverage, and Paper Status

### 2.1 Final Export Breakdown by Paper Status

| Paper Status | Papers | Final Assignments | Submitted Reviews | Submission Rate | Mean Rating |
|---|---:|---:|---:|---:|---:|
| `Submission` (active) | 7,429 | 30,002 | 28,672 | `95.57%` | `4.931` |
| `Withdrawn_Submission` | 715 | 2,867 | 2,667 | `93.02%` | `4.145` |
| `Desk_Rejected_Submission` | 22 | 88 | 50 | `56.82%` | `4.360` |
| **Total** | **8,166** | **32,957** | **31,389** | **`95.24%`** | **`4.863`** |

- Overall submitted reviews (`n = 31,389`): mean rating `4.863` (SD `1.221`), mean confidence `3.519` (SD `0.763`).
- Withdrawn papers scored **`0.786` points lower** on average than active submissions (`4.145` vs `4.931`).

### 2.2 Active Paper (`Submission`, `n = 7,429`) Final Coverage & Churn

- **Submitted reviews per active paper:** `{3: 1,181 (15.9%), 4: 6,112 (82.3%), 5: 135 (1.8%), 6: 1 (0.01%)}` — **`0` active papers with `< 3` submitted reviews**.
- **Total assigned reviewers per active paper (including unsubmitted):** `{3: 142, 4: 6,941, 5: 303, 6: 20, 7: 11, 8: 8, 9: 4}`. `23` papers required `7–9` total assignments (e.g., Papers `586`, `2393`, `7699`, `8257` had `9` assigned reviewers to obtain `3–5` completed reviews).
- **Reassignments per active paper:** `{0: 5,471 (73.64%), 1: 1,671 (22.49%), 2: 249 (3.35%), 3: 23 (0.31%), 4: 10 (0.13%), 5: 5 (0.07%)}`.
- **Rating spread (`max - min`) on active papers with `>= 3` reviews:** mean `2.04`; `70.4%` had spread `<= 2`, `9.5%` had spread `>= 4`, and `2.5%` had spread `>= 5`.

### 2.3 Fate of the `32,684` Originally Deployed Edges

| Outcome of Original Deployed Edge (`2026-11-03` run) | Count | Share |
|---|---:|---:|
| Retained in final export & review submitted | 29,062 | `88.92%` |
| Retained in final export & review unsubmitted | 1,414 | `4.33%` |
| Dropped/removed on an active `Submission` | 2,017 | `6.17%` |
| Dropped/removed on a `Withdrawn`/`Desk_Rejected` paper | 191 | `0.58%` |
| **Total originally deployed edges** | **32,684** | **`100.00%`** |

---

## 3. Author-Reviewers vs. Volunteers (Original Deployed Cohort)

| Cohort | Active Revs | Original Slots | Completed % | Unsubmitted % | Dropped % | 0%-Submit Revs | 100%-Submit Revs | Mean Rating (SD) | Mean Conf (SD) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **Author-reviewers** | 11,128 | 20,173 | `93.27%` | `0.51%` | `6.23%` | `722` (`6.49%`) | `10,259` (`92.19%`) | `4.763` (`1.171`) | `3.565` (`0.748`) |
| **Volunteers** | 3,133 | 12,501 | `81.89%` | `10.50%` | `7.62%` | `433` (`13.82%`) | `2,383` (`76.06%`) | `5.003` (`1.281`) | `3.457` (`0.781`) |

- **Statistical tests (Authors vs Volunteers):**
  - Completion rate: `+11.38` pp ($z = 31.84, p = 1.6 \times 10^{-222}$).
  - Rating: `-0.240` points stricter ($t = -15.72, p = 1.1 \times 10^{-55}$).
  - Confidence: `+0.108` points higher ($t = 11.46, p = 2.1 \times 10^{-30}$).
- **All-or-nothing ghosting vs. partial completion (reviewers with original load `>= 2`):**
  - **Authors (`N = 4,945`):** `4,518` (`91.4%`) completed all, `147` (`3.0%`) partial, `280` (`5.7%`) completed zero.
  - **Volunteers (`N = 3,132`):** `2,382` (`76.1%`) completed all, `322` (`10.3%`) partial, `428` (`13.7%`) completed zero.
  - Exact submitted-review distribution for volunteers assigned `4` papers (`N = 3,127`): **`{0: 426, 1: 77, 2: 80, 3: 165, 4: 2,374}`**. The `426` zero-submission volunteers alone account for `1,704` of the `2,262` uncompleted volunteer slots (`75.3%`).

---

## 4. Workload & Debt-Fairness Effects

### 4.1 Completion & Calibration by Original Assigned Load (`1..6`)

| Orig Load | Kind | Reviewers | Slots | Completed % | Unsubmitted % | Dropped % | 0%-Revs | Mean Rating | Mean Conf |
|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|
| 1 | Author | 6,183 | 6,190 | `92.83%` | `0.66%` | `6.51%` | `7.15%` | `4.830` | `3.499` |
| 2 | Author | 2,821 | 5,645 | `92.70%` | `0.51%` | `6.78%` | `6.03%` | `4.753` | `3.547` |
| 3 | Author | 976 | 2,928 | `92.38%` | `0.38%` | `7.24%` | `6.66%` | `4.744` | `3.587` |
| 4 | Author | 606 | 2,424 | `94.14%` | `0.50%` | `5.36%` | `4.79%` | `4.727` | `3.626` |
| 5 | Author | 266 | 1,330 | `95.86%` | `0.23%` | `3.91%` | `2.63%` | `4.697` | `3.684` |
| 6 | Author | 276 | 1,656 | `95.05%` | `0.36%` | `4.59%` | `3.26%` | `4.689` | `3.639` |
| 4 | Volunteer | 3,127 | 12,488 | `81.90%` | `10.49%` | `7.61%` | `13.78%` | `5.003` | `3.457` |

*(Six volunteers had load `1..3` due to candidate-graph sparsity: `1` at load 1, `3` at load 2, `2` at load 3.)*

**Key observation:** Higher-load authors (`load = 4..6`) are multi-submission senior researchers/PIs with higher conference stake; capping them at `global_cap = 6` did not induce fatigue or defection. Instead, completion peaked at `95.86%` (`load = 5`) and `95.05%` (`load = 6`), while confidence rose monotonically from `3.499` (`load = 1`) to `3.684` (`load = 5`).

### 4.2 Author Load Minus Original Debt (`load - debt`)

| `load - debt` Bin | Authors | Slots | Completed % | Unsubmitted % | Dropped % | Mean Rating | Mean Conf |
|---|---:|---:|---:|---:|---:|---:|---:|
| `[-10.0, -1.0)` (cap-relieved) | 96 | 566 | `98.41%` | `0.18%` | `1.41%` | `4.679` | `3.664` |
| `[-1.0, -0.01)` (rounded down) | 357 | 836 | `94.38%` | `0.24%` | `5.38%` | `4.631` | `3.612` |
| `[-0.01, +0.50)` (exact / small round-up) | 6,287 | 9,960 | `93.51%` | `0.59%` | `5.89%` | `4.766` | `3.555` |
| `[+0.50, +1.00)` (larger round-up) | 4,381 | 8,759 | `92.51%` | `0.46%` | `7.03%` | `4.777` | `3.563` |

Overpaying fractional debt increases the drop rate smoothly and modestly (`5.89%` to `7.03%` across the rounding band), validating that the `floor/ceil` fairness band avoids compliance cliffs.

---

## 5. Affinity Score Calibration & Fallback Edge Penalty

### 5.1 Outcome by Assigned Affinity Bin (Original Deployed Edges)

| Affinity Bin | Edges | Completed % | Unsubmitted % | Dropped % | Mean Rating | Mean Conf |
|---|---:|---:|---:|---:|---:|---:|
| `[0.00, 0.70)` | 202 | `78.22%` | `8.91%` | `12.87%` | `5.437` | `3.051` |
| `[0.70, 0.80)` | 482 | `91.29%` | `3.53%` | `5.19%` | `4.766` | `3.377` |
| `[0.80, 0.85)` | 3,970 | `89.52%` | `4.26%` | `6.22%` | `4.845` | `3.331` |
| `[0.85, 0.90)` | 15,555 | `88.82%` | `4.70%` | `6.48%` | `4.859` | `3.463` |
| `[0.90, 0.93)` | 9,422 | `88.47%` | `4.10%` | `7.43%` | `4.833` | `3.643` |
| `[0.93, 1.01)` | 3,053 | `90.34%` | `3.05%` | `6.62%` | `4.818` | `3.798` |

- **Scored edges (`n = 28,910` submitted):**
  - Affinity vs. self-reported confidence: **$r = +0.1720$** ($t = 29.69, p = 1.1 \times 10^{-193}$).
  - Affinity vs. rating: **$r = -0.0040$** ($t = -0.68, p = 0.50$, statistically zero).
- **Scored (`is_fallback = false`, `n = 32,488`) vs. Fallback (`is_fallback = true`, `n = 196`):**
  - Completion: `88.99%` vs `77.55%` ($z = 5.08, p = 3.7 \times 10^{-7}$); drop rate `6.72%` vs `13.27%`.
  - Confidence: `3.529` (SD `0.761`) vs `3.046` (SD `0.674`) ($t = 8.81, p = 1.3 \times 10^{-18}$).
  - Rating: `4.844` (SD `1.215`) vs `5.447` (SD `1.351`) ($t = -5.49, p = 4.0 \times 10^{-8}$).

**Interpretation:** Higher topical affinity produces measurably more confident reviewers without introducing scoring bias. Conversely, unscored fallback assignments suffer simultaneously from double the drop rate, substantially lower expertise/confidence, and `+0.60` leniency inflation.

---

## 6. Track-Level Variation & Volunteer-Share Confounding

| Track | Orig Slots | Volunteer Share | Completed % | Unsubmitted % | Dropped % | Mean Rating | Mean Conf |
|---|---:|---:|---:|---:|---:|---:|---:|
| `Brave` | 264 | `64.4%` | `86.36%` | `4.17%` | `9.47%` | `4.838` | `3.281` |
| `Eval` | 2,020 | `50.8%` | `87.23%` | `5.59%` | `7.18%` | `4.834` | `3.446` |
| `Responsible` | 988 | `49.5%` | `87.35%` | `5.47%` | `7.19%` | `5.005` | `3.488` |
| `Econ` | 1,724 | `46.3%` | `86.19%` | `5.57%` | `8.24%` | `4.970` | `3.378` |
| `UserModel` | 1,688 | `45.3%` | `88.45%` | `6.28%` | `5.27%` | `4.867` | `3.522` |
| `Social` | 1,312 | `43.1%` | `87.88%` | `5.49%` | `6.63%` | `4.849` | `3.599` |
| `WebInfra` | 4,140 | `40.2%` | `88.19%` | `4.08%` | `7.73%` | `4.810` | `3.431` |
| `Semantics` | 1,840 | `40.1%` | `91.96%` | `3.32%` | `4.73%` | `4.822` | `3.569` |
| `WebMining` | 3,620 | `34.8%` | `90.97%` | `3.62%` | `5.41%` | `4.815` | `3.528` |
| `Search` | 7,780 | `34.1%` | `88.97%` | `3.60%` | `7.43%` | `4.912` | `3.601` |
| `Security` | 4,336 | `33.4%` | `90.84%` | `2.86%` | `6.30%` | `4.695` | `3.491` |
| `Graph` | 2,848 | `31.2%` | `90.27%` | `3.58%` | `6.14%` | `4.897` | `3.634` |

- Across the 12 tracks, `Pearson r(volunteer_share, completion_rate) = -0.7513` ($t = -3.60, p = 3.19 \times 10^{-4}$). Track-level operational risk is thus predictable *before* deployment directly from the track's volunteer-to-author slot ratio.
- *(Note: `124` original slots belonged to `31` papers not present in the `2026-11-25` AC track map, i.e., papers withdrawn or desk-rejected prior to `2026-11-25`.)*

---

## 7. Reassignments, Emergency Reviewers, and Final Load Tail

- **`2,481` replacement/emergency edges** were added across `1,167` reviewers after the initial `2026-11-06` deployment (`1,899` by `Program_Chairs` with `94.4%` completion, `565` by `Conference_Long_Papers` with `91.7%` completion, `15` by `Senior_Area_Chairs` with `100.0%` completion, `2` empty `assigned_by`).
- **Completion of added edges by reviewer origin:**
  - Existing author-reviewers tapped for extra reviews: `872` edges, **`97.82%`** submitted (`853 / 872`).
  - Newly recruited outside-pool reviewers: `1,421` edges, **`93.24%`** submitted (`1,325 / 1,421`).
  - Existing volunteers tapped for extra reviews: `188` edges, **`79.26%`** submitted (`149 / 188`).
- **Quality/calibration shift (Original vs. Reassigned submitted reviews):**
  - Rating: `4.848` (SD `1.217`) vs `5.058` (SD `1.261`), difference `+0.211` ($t = -7.78, p = 7.3 \times 10^{-15}$).
  - Confidence: `3.527` (SD `0.762`) vs `3.423` (SD `0.770`), difference `-0.104` ($t = 6.24, p = 4.3 \times 10^{-10}$).
- **Final reviewer load distribution (`14,101` reviewers in final CSV):** `{1: 5,862, 2: 2,876, 3: 1,197, 4: 3,457, 5: 369, 6: 315, 7: 15, 8: 7, 9: 2, 10: 1}`.
  - `25` emergency reviewers exceeded the original `global_cap = 6` (`15` at 7, `7` at 8, `2` at 9, `1` at 10 — e.g., `~Yang_Hu27` `1 -> 10` with `10/10` submitted; `~Shixin_Hong1` `5 -> 9`, `9/9`; `~Tianhao_Shi2` `1 -> 9`, `9/9`).

---

## 8. Submission Timing & Deadline Rush

- **Submission volume by window (`n = 31,389` submitted reviews):**

| Submission Window | Reviews | Share | Mean Rating | Mean Conf |
|---|---:|---:|---:|---:|
| Early (`<= 2026-12-07`) | 12,109 | `38.6%` | `4.790` | `3.552` |
| Mid (`2026-12-08 .. 12`) | 9,705 | `30.9%` | `4.850` | `3.516` |
| Deadline Rush (`2026-12-13 .. 15`) | 9,056 | `28.9%` | `4.969` | `3.485` |
| Late (`2026-12-16 .. 18`) | 397 | `1.3%` | `4.940` | `3.390` |
| Emergency (`>= 2026-12-19`) | 122 | `0.4%` | `5.057` | `3.467` |

- Peak daily submissions: `2026-12-14` (`3,374`, `10.75%`), `2026-12-13` (`3,325`, `10.59%`), `2026-12-12` (`2,584`, `8.23%`), `2026-12-15` (`2,357`, `7.51%`).
- Early vs. Deadline Rush rating shift: `+0.178` points more lenient during the rush ($t = -10.41, p = 2.2 \times 10^{-25}$).

---

## 9. Data Quirks & Design Implications for Future Conferences

- **Data quirks observed in `long_final_assignments_status_20261222.csv`:**
  - `25` rows have `assignment_active = False` with empty `assignment_edge_id`, `assigned_at_utc`, and `assigned_by`, yet `review_submitted = True` (reviews submitted before/after edge removal).
  - `primary_area` is empty across all `32,957` rows (track metadata must be joined from the paper export).
- **Concrete recommendations for future deployments / paper discussion:**
  1. **Prioritize volunteer commitment verification over volunteer load reduction:** Volunteer failure is bimodal (`0/4` vs `4/4`), not a smooth fatigue curve. An early active-confirmation checkpoint (or automatic replacement of unconfirmed volunteers at week 1) directly targets the `13.7%` ghosting tail.
  2. **Avoid concentrating volunteers on the same paper:** Because volunteers have an `18.1%` non-completion rate vs `6.7%` for authors, adding a soft constraint capping the number of volunteers per paper (e.g., `<= 2` of `4`) would reduce the tail of papers needing multiple emergency reassignments — especially in volunteer-heavy tracks (`Brave`, `Eval`, `Responsible`, `Econ`).
  3. **Tap reliable author-reviewers (not existing volunteers) for emergency reassignments:** Existing authors asked to take emergency reviews delivered `97.8%` vs `79.3%` for existing volunteers.
  4. **Keep fallback-edge minimization as a top-tier objective:** Even `196` fallback edges (`0.6%` of deployment) showed sharply worse completion, confidence, and rating calibration.
