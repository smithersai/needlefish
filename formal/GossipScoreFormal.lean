/-!
# Needlefish GossipSub Fork-Topic Scoring Formal Specification

Mechanized Lean 4 proof of the GossipSub v1.1 fork-topic delivery-scoring invariant
implemented in commit `2d9b9e65` (`fix(p2p): score mesh-delivery deficits only on
the active fork topic`):

* `src/consensus/p2p/peers/score.zig`  — Base/OP-Stack "light" scoring parameters
* `src/consensus/p2p/gossip/peer_score.zig` — `TopicCounters`, `Counters.decay_masked`,
  `Counters.reset_mesh_activation`, `Counters.prune`, `Counters.compute`
* `src/consensus/p2p/gossip/router.zig` — `delivery_scored`, `set_topic_delivery_scoring`,
  `check_invariants`
* `src/consensus/p2p/gossip/handler.zig` — `BlockGossip.update_topic_delivery_scoring`

## Arithmetic Representation

Scores use fixed-point integer micro-units (`1_000_000 = 1.0`) and delivery counters use
hundredths (`100 = 1.00`), so the weights, thresholds and caps listed below for the 2-second
Base profile are represented exactly. The model is still quantized:

* `weightedP1` rounds down to a whole micro-unit (one quantum is `4_444`, not `4_444.44…`).
* Decay results are whole model units: hundredths for delivery counters, hundredths squared
  for `meshFailurePenalty`, and whole counts for `invalidDeliveries` and `behaviourPenalty`.
  Fractional results, such as `0.5` invalid deliveries, are outside the model.

Constants:

* `topic_weight = 0.8`
* `mesh_message_deliveries_weight = -0.7`, `threshold = 3.0` (`300` hundredths)
* Single-topic zero-delivery P3 penalty: `0.8 * (-0.7) * 3^2 = -5.04` (`-5_040_000`)
* Double-stacked two-topic zero-delivery P3 penalty: `-10.08` (`-10_080_000 < -10_000_000`)
* `gossip_threshold = -10.0` (`-10_000_000`)
* `graylist_threshold = -40.0` (`-40_000_000`)
* `invalid_message_deliveries_weight = -140.4475` → weighted `0.8 * (-140.4475) = -112.358`
  (`-112_358_000` micro-units per `invalid^2`)
* `mesh_message_deliveries_activation_ns = 48_000_000_000` (48 seconds)
-/

namespace Needlefish.GossipScore

/-- Up to `topics_max = 8` gossip topics, matching `peer_score.zig:18` (`u8` bitmask). -/
abbrev TopicId := Fin 8

/-- Boolean predicate modeling the `u8` bitmask `Router.delivery_scored` / `subscribed`. -/
abbrev TopicMask := TopicId → Bool

-- ── Exact Base 2s "light" scoring profile constants (`peers/score.zig`) ────────

def scoreScale : Int := 1_000_000
def deliveryScale : Nat := 100
def meshDeliveriesThreshold : Nat := 300           -- 3.00
def meshDeliveriesCap : Nat := 3_000               -- 30.00
def firstDeliveriesCap : Nat := 2_300              -- 23.00
def activationWindowNs : Nat := 48_000_000_000     -- 48 s (4 epochs * 6 slots * 2 s)
def timeInMeshQuantumNs : Nat := 2_000_000_000     -- 2 s
def timeInMeshCapQuanta : Nat := 1_800             -- 3600 / 2
def topicScoreCap : Int := 34_000_000              -- 34.0
def gossipThreshold : Int := -10_000_000           -- -10.0
def graylistThreshold : Int := -40_000_000         -- -40.0

/-- Weighted P3/P3b coefficient: `topic_weight (8/10) * mesh_weight (-7/10) = -56/100`.
    Multiplying by `deficit_hundredths^2` yields exact micro-units (`10^-6`). -/
def weightedMeshCoeff : Int := -56

/-- Weighted P4 coefficient: `0.8 * (-140.4475) = -112.358 = -112_358_000` micro-units. -/
def weightedInvalidCoeff : Int := -112_358_000

def ipColocationThreshold : Nat := 10
def ipColocationWeight : Int := -35_000_000
def behaviourPenaltyThreshold : Nat := 6
def behaviourPenaltyWeight : Int := -16_000_000

-- ── State model (`peer_score.zig`, `router.zig`) ───────────────────────────────

/-- Per-topic peer scoring counters (`peer_score.zig:20`). -/
structure TopicCounters where
  inMesh : Bool := false
  meshJoinedNs : Nat := 0
  firstDeliveries : Nat := 0
  meshDeliveries : Nat := 0
  meshDeliveriesActive : Bool := false
  /-- Sticky P3b penalty accumulated in `deficit_hundredths^2` units. -/
  meshFailurePenalty : Nat := 0
  /-- Invalid message count (integer units). -/
  invalidDeliveries : Nat := 0
  deriving DecidableEq, Repr

/-- Per-peer counters across all 8 topics (`peer_score.zig:30`). -/
structure Counters where
  topics : TopicId → TopicCounters := fun _ => {}
  behaviourPenalty : Nat := 0

/-- Monotonic counter decay family: maps `0` to `0` and never increases any counter. -/
structure DecayFn where
  apply : Nat → Nat
  zero_fixed : apply 0 = 0
  nonincreasing : ∀ x, apply x ≤ x

/-- Decay parameters for one decay interval: any maps on whole model units satisfying `DecayFn`.
    Real-valued decay is covered only after rounding to those units (e.g. `1 * 0.5` becomes
    `0` or `1`). -/
structure DecayModel where
  firstDecay : DecayFn
  meshDecay : DecayFn
  failureDecay : DecayFn
  invalidDecay : DecayFn
  behaviourDecay : DecayFn

/-- Router-level gossip scoring state for a peer (`router.zig:242`). -/
structure RouterState where
  subscribed : TopicMask
  deliveryScored : TopicMask
  counters : Counters

-- ── Helper: updating a single topic entry ──────────────────────────────────────

def Counters.updateTopic (c : Counters) (t : TopicId) (f : TopicCounters → TopicCounters) :
    Counters :=
  { c with topics := fun i => if i = t then f (c.topics i) else c.topics i }

@[simp]
theorem Counters.updateTopic_same (c : Counters) (t : TopicId) (f : TopicCounters → TopicCounters) :
    (c.updateTopic t f).topics t = f (c.topics t) := by
  simp [Counters.updateTopic]

@[simp]
theorem Counters.updateTopic_other (c : Counters) (t i : TopicId)
    (f : TopicCounters → TopicCounters) (h : i ≠ t) :
    (c.updateTopic t f).topics i = c.topics i := by
  simp [Counters.updateTopic, h]

-- ── Counter transitions (`peer_score.zig`) ─────────────────────────────────────

def Counters.graft (c : Counters) (t : TopicId) (nowNs : Nat) : Counters :=
  c.updateTopic t fun tc =>
    { tc with
      inMesh := true
      meshJoinedNs := nowNs
      meshDeliveriesActive := false }

def deliveryDeficit (tc : TopicCounters) : Nat :=
  if tc.meshDeliveriesActive && tc.meshDeliveries < meshDeliveriesThreshold then
    meshDeliveriesThreshold - tc.meshDeliveries
  else
    0

def Counters.prune (c : Counters) (t : TopicId) : Counters :=
  c.updateTopic t fun tc =>
    let deficit := deliveryDeficit tc
    { tc with
      meshFailurePenalty := tc.meshFailurePenalty + deficit * deficit
      inMesh := false
      meshDeliveriesActive := false }

def Counters.meshDelivery (c : Counters) (t : TopicId) : Counters :=
  c.updateTopic t fun tc =>
    if tc.inMesh then
      { tc with meshDeliveries := min (tc.meshDeliveries + deliveryScale) meshDeliveriesCap }
    else
      tc

def Counters.firstDelivery (c : Counters) (t : TopicId) : Counters :=
  let c1 := c.updateTopic t fun tc =>
    { tc with firstDeliveries := min (tc.firstDeliveries + deliveryScale) firstDeliveriesCap }
  if (c1.topics t).inMesh then c1.meshDelivery t else c1

def Counters.invalidDelivery (c : Counters) (t : TopicId) : Counters :=
  c.updateTopic t fun tc =>
    { tc with invalidDeliveries := tc.invalidDeliveries + 1 }

/-- `peer_score.zig:87`: reset activation clock on warm mesh; clear active deficit immediately. -/
def Counters.resetMeshActivation (c : Counters) (t : TopicId) (nowNs : Nat) : Counters :=
  c.updateTopic t fun tc =>
    { tc with
      meshJoinedNs := if tc.inMesh then nowNs else tc.meshJoinedNs
      meshDeliveriesActive := false }

/-- `peer_score.zig:102`: decay counters; activate `meshDeliveriesActive` ONLY on topics
    whose bit is set in `deliveryScored`. -/
def Counters.decayMasked (c : Counters) (dm : DecayModel) (nowNs : Nat)
    (deliveryScored : TopicMask) : Counters :=
  { behaviourPenalty := dm.behaviourDecay.apply c.behaviourPenalty
    topics := fun t =>
      let tc := c.topics t
      let active' :=
        if !deliveryScored t then
          false
        else if tc.inMesh && nowNs - tc.meshJoinedNs ≥ activationWindowNs then
          true
        else
          tc.meshDeliveriesActive
      { tc with
        firstDeliveries := dm.firstDecay.apply tc.firstDeliveries
        meshDeliveries := dm.meshDecay.apply tc.meshDeliveries
        meshFailurePenalty := dm.failureDecay.apply tc.meshFailurePenalty
        invalidDeliveries := dm.invalidDecay.apply tc.invalidDeliveries
        meshDeliveriesActive := active' } }

-- ── Router & BlockGossip transitions (`router.zig`, `handler.zig`) ─────────────

/-- `router.zig:359`: enable/disable delivery scoring for `t`; reset activation on transitions. -/
def RouterState.setTopicDeliveryScoring (r : RouterState) (t : TopicId) (enabled : Bool)
    (nowNs : Nat) : RouterState :=
  let was := r.deliveryScored t
  let mask' : TopicMask := fun i => if i = t then enabled else r.deliveryScored i
  let counters' :=
    if was == enabled then r.counters else r.counters.resetMeshActivation t nowNs
  { r with deliveryScored := mask', counters := counters' }

/-- `handler.zig:373`: enable P3/P3b delivery scoring ONLY on `activeFork` (if subscribed).
    Applies `setTopicDeliveryScoring` across all 8 topics so every toggled topic resets its
    activation clock and silent future/retiring topics have `deliveryScored = false`. -/
def RouterState.updateTopicDeliveryScoring (r : RouterState) (activeFork : TopicId)
    (nowNs : Nat) : RouterState :=
  (List.finRange 8).foldl
    (fun st t => st.setTopicDeliveryScoring t (decide (t = activeFork) && st.subscribed t) nowNs)
    r

def RouterState.decay (r : RouterState) (dm : DecayModel) (nowNs : Nat) : RouterState :=
  { r with counters := r.counters.decayMasked dm nowNs r.deliveryScored }

-- ── Fixed-Point Scoring Function (`peer_score.zig:146-196`) ────────────────────

/-- Weighted P1 (time in mesh), rounded down to a whole micro-unit;
    always `0 ≤ weightedP1 ≤ 8_000_000` (`8.0`). -/
def weightedP1 (tc : TopicCounters) (nowNs : Nat) : Int :=
  if tc.inMesh then
    let quanta := min ((nowNs - tc.meshJoinedNs) / timeInMeshQuantumNs) timeInMeshCapQuanta
    ((quanta * 8_000_000 / timeInMeshCapQuanta : Nat) : Int)
  else
    0

/-- Weighted P2 (first message deliveries), always `0 ≤ weightedP2 ≤ 18_400_000` (`18.4`). -/
def weightedP2 (tc : TopicCounters) : Int :=
  ((min tc.firstDeliveries firstDeliveriesCap * 8_000 : Nat) : Int)

/-- Weighted P3 (mesh delivery deficit penalty), always `≤ 0`. -/
def weightedP3 (tc : TopicCounters) : Int :=
  let d := deliveryDeficit tc
  weightedMeshCoeff * ((d * d : Nat) : Int)

/-- Weighted P3b (sticky mesh failure penalty), always `≤ 0`. -/
def weightedP3b (tc : TopicCounters) : Int :=
  weightedMeshCoeff * (tc.meshFailurePenalty : Int)

/-- Weighted P4 (invalid message delivery penalty), always `≤ 0`. -/
def weightedP4 (tc : TopicCounters) : Int :=
  weightedInvalidCoeff * ((tc.invalidDeliveries * tc.invalidDeliveries : Nat) : Int)

/-- Weighted score contribution of a single topic (`topic_weight * topic_score`). -/
def weightedTopicScore (tc : TopicCounters) (nowNs : Nat) : Int :=
  weightedP1 tc nowNs + weightedP2 tc + weightedP3 tc + weightedP3b tc + weightedP4 tc

def sumTopicScores (c : Counters) (nowNs : Nat) : Int :=
  (List.finRange 8).foldl (fun acc t => acc + weightedTopicScore (c.topics t) nowNs) 0

def ipColocationPenalty (peersOnIp : Nat) : Int :=
  if peersOnIp > ipColocationThreshold then
    let s := peersOnIp - ipColocationThreshold
    ipColocationWeight * ((s * s : Nat) : Int)
  else
    0

def behaviourPenaltyTerm (bp : Nat) : Int :=
  if bp > behaviourPenaltyThreshold then
    let e := bp - behaviourPenaltyThreshold
    behaviourPenaltyWeight * ((e * e : Nat) : Int)
  else
    0

/-- Fixed-point total peer score in micro-units, with P1 rounded down (`peer_score.zig:146`). -/
def Counters.compute (c : Counters) (peersOnIp : Nat) (nowNs : Nat) : Int :=
  min (sumTopicScores c nowNs) topicScoreCap
    + ipColocationPenalty peersOnIp
    + behaviourPenaltyTerm c.behaviourPenalty

-- ── Structural Invariants ──────────────────────────────────────────────────────

/-- Router invariant enforced by `router.zig:1147`:
    no unscored topic ever has `meshDeliveriesActive = true`. -/
def DeliveryMaskInvariant (r : RouterState) : Prop :=
  ∀ t : TopicId, r.deliveryScored t = false → (r.counters.topics t).meshDeliveriesActive = false

/-- At most one topic has delivery scoring enabled (`handler.zig:381` `enabled_count <= 1`). -/
def AtMostOneScored (mask : TopicMask) : Prop :=
  ∀ t₁ t₂ : TopicId, mask t₁ = true → mask t₂ = true → t₁ = t₂

-- ── Core Arithmetic Lemmas ─────────────────────────────────────────────────────

private theorem finRange8_nodup : (List.finRange 8).Nodup := by
  decide

theorem weightedP1_nonneg (tc : TopicCounters) (nowNs : Nat) :
    0 ≤ weightedP1 tc nowNs := by
  unfold weightedP1
  split
  · exact Int.natCast_nonneg _
  · omega

theorem weightedP2_nonneg (tc : TopicCounters) :
    0 ≤ weightedP2 tc := by
  unfold weightedP2
  omega

theorem weightedP1_le_cap (tc : TopicCounters) (nowNs : Nat) :
    weightedP1 tc nowNs ≤ 8_000_000 := by
  unfold weightedP1 timeInMeshCapQuanta
  split
  · dsimp only
    have hmin : min ((nowNs - tc.meshJoinedNs) / timeInMeshQuantumNs) 1800 ≤ 1800 :=
      Nat.min_le_right _ _
    have hdiv : min ((nowNs - tc.meshJoinedNs) / timeInMeshQuantumNs) 1800 * 8_000_000 / 1800 ≤
        8_000_000 := by omega
    omega
  · omega

theorem weightedP2_le_cap (tc : TopicCounters) :
    weightedP2 tc ≤ 18_400_000 := by
  unfold weightedP2 firstDeliveriesCap
  have hmin : min tc.firstDeliveries 2_300 ≤ 2_300 := Nat.min_le_right _ _
  omega

theorem deliveryDeficit_eq_zero_of_inactive (tc : TopicCounters)
    (h : tc.meshDeliveriesActive = false) :
    deliveryDeficit tc = 0 := by
  simp [deliveryDeficit, h]

theorem deliveryDeficit_le_threshold (tc : TopicCounters) :
    deliveryDeficit tc ≤ meshDeliveriesThreshold := by
  unfold deliveryDeficit meshDeliveriesThreshold
  split <;> omega

/-- Even with `0` deliveries, a single topic's weighted P3 penalty is bounded below by `-5.04`. -/
theorem weightedP3_ge_single_topic_floor (tc : TopicCounters) :
    weightedP3 tc ≥ -5_040_000 := by
  unfold weightedP3 weightedMeshCoeff
  dsimp only
  have hd : deliveryDeficit tc ≤ 300 := deliveryDeficit_le_threshold tc
  have hsq : deliveryDeficit tc * deliveryDeficit tc ≤ 90_000 := by
    calc deliveryDeficit tc * deliveryDeficit tc
        ≤ 300 * 300 := Nat.mul_le_mul hd hd
      _ = 90_000 := by decide
  omega

theorem weightedP3_eq_zero_of_inactive (tc : TopicCounters)
    (h : tc.meshDeliveriesActive = false) :
    weightedP3 tc = 0 := by
  simp [weightedP3, deliveryDeficit_eq_zero_of_inactive tc h]

theorem weightedP3_nonpos (tc : TopicCounters) : weightedP3 tc ≤ 0 := by
  unfold weightedP3 weightedMeshCoeff
  dsimp only
  omega

theorem weightedP3b_nonpos (tc : TopicCounters) : weightedP3b tc ≤ 0 := by
  unfold weightedP3b weightedMeshCoeff
  omega

theorem weightedP4_nonpos (tc : TopicCounters) : weightedP4 tc ≤ 0 := by
  unfold weightedP4 weightedInvalidCoeff
  omega

-- ── Theorem 1: Inactive topics contribute 0 P3 delivery deficit ────────────────

/-- Under `decayMasked`, any topic `t` excluded from `deliveryScored` has
    `meshDeliveriesActive = false` and weighted P3 penalty identically `0`,
    regardless of how long the peer has been in the warm mesh or how large `nowNs` is. -/
theorem inactive_topic_zero_p3_after_decay
    (c : Counters) (dm : DecayModel) (nowNs : Nat) (mask : TopicMask)
    (t : TopicId) (hInactive : mask t = false) :
    let tc' := (c.decayMasked dm nowNs mask).topics t
    tc'.meshDeliveriesActive = false ∧ weightedP3 tc' = 0 := by
  have hAct : ((c.decayMasked dm nowNs mask).topics t).meshDeliveriesActive = false := by
    simp [Counters.decayMasked, hInactive]
  exact ⟨hAct, weightedP3_eq_zero_of_inactive _ hAct⟩

-- ── Theorem 2: Pruning an inactive topic accrues 0 P3b failure penalty ─────────

/-- Pruning a peer from any topic whose `meshDeliveriesActive = false` (such as any
    unscored future/retiring fork topic after `decayMasked` or `resetMeshActivation`)
    adds `0` to `meshFailurePenalty`. -/
theorem inactive_topic_zero_p3b_on_prune
    (c : Counters) (t : TopicId)
    (hInactive : (c.topics t).meshDeliveriesActive = false) :
    ((c.prune t).topics t).meshFailurePenalty = (c.topics t).meshFailurePenalty := by
  simp [Counters.prune, deliveryDeficit_eq_zero_of_inactive _ hInactive]

theorem decay_then_prune_inactive_zero_p3b
    (c : Counters) (dm : DecayModel) (nowNs : Nat) (mask : TopicMask)
    (t : TopicId) (hInactive : mask t = false) :
    (((c.decayMasked dm nowNs mask).prune t).topics t).meshFailurePenalty
      = dm.failureDecay.apply (c.topics t).meshFailurePenalty := by
  have hAct := (inactive_topic_zero_p3_after_decay c dm nowNs mask t hInactive).1
  rw [inactive_topic_zero_p3b_on_prune _ t hAct]
  simp [Counters.decayMasked]

-- ── Theorem 3: `updateTopicDeliveryScoring` enables at most one topic ──────────

private theorem foldl_set_mask_spec (l : List TopicId) (r : RouterState)
    (activeFork : TopicId) (nowNs : Nat) (hNodup : l.Nodup) :
    ∀ t : TopicId,
      (l.foldl
        (fun st i => st.setTopicDeliveryScoring i (decide (i = activeFork) && st.subscribed i) nowNs)
        r).deliveryScored t =
      if t ∈ l then (decide (t = activeFork) && r.subscribed t) else r.deliveryScored t := by
  induction l generalizing r with
  | nil =>
      intro t; simp
  | cons hd tl ih =>
      intro t
      have hsub :
          (r.setTopicDeliveryScoring hd (decide (hd = activeFork) && r.subscribed hd) nowNs).subscribed
            = r.subscribed := rfl
      have hNodup' : hd ∉ tl ∧ tl.Nodup := List.nodup_cons.mp hNodup
      simp only [List.foldl_cons]
      rw [ih _ hNodup'.2 t, hsub]
      by_cases ht : t ∈ tl
      · have hne : t ≠ hd := fun h => hNodup'.1 (h ▸ ht)
        simp [ht, List.mem_cons, hne]
      · simp only [ht, ↓reduceIte, List.mem_cons]
        by_cases hhd : t = hd
        · subst hhd
          simp [RouterState.setTopicDeliveryScoring]
        · simp [hhd, RouterState.setTopicDeliveryScoring]

/-- `BlockGossip.update_topic_delivery_scoring` sets `deliveryScored t` iff
    `t = activeFork ∧ subscribed t`. -/
theorem updateTopicDeliveryScoring_mask_iff
    (r : RouterState) (activeFork : TopicId) (nowNs : Nat) (t : TopicId) :
    (r.updateTopicDeliveryScoring activeFork nowNs).deliveryScored t =
      (decide (t = activeFork) && r.subscribed t) := by
  unfold RouterState.updateTopicDeliveryScoring
  have h := foldl_set_mask_spec (List.finRange 8) r activeFork nowNs finRange8_nodup t
  simpa [List.mem_finRange] using h

/-- `BlockGossip.update_topic_delivery_scoring` guarantees `AtMostOneScored`
    (`assert(enabled_count <= 1)` in `handler.zig:381`). -/
theorem updateTopicDeliveryScoring_atMostOne
    (r : RouterState) (activeFork : TopicId) (nowNs : Nat) :
    AtMostOneScored (r.updateTopicDeliveryScoring activeFork nowNs).deliveryScored := by
  intro t₁ t₂ h₁ h₂
  rw [updateTopicDeliveryScoring_mask_iff] at h₁ h₂
  have ht1 : t₁ = activeFork := by
    cases hsub : r.subscribed t₁ <;> simp [hsub] at h₁
    exact h₁
  have ht2 : t₂ = activeFork := by
    cases hsub : r.subscribed t₂ <;> simp [hsub] at h₂
    exact h₂
  exact ht1.trans ht2.symm

-- ── Theorem 4: Regression Witness (Double-Stacked `-10.08 < -10.0` Stall) ──────

/-- Before commit `2d9b9e65`: a peer grafted into both an active topic (`v3`, id 2) and a
    silent future fork topic (`v4`, id 3) with delivery scoring enabled on BOTH suffers
    double-stacked zero-delivery deficits after 48 s: `2 * (-5.04) = -10.08 < -10.0`
    (`gossipThreshold`). While both topics stay in mesh, P1 credit keeps the full score at
    `-9.866668`, just above the threshold. Pruning both removes that credit and turns the
    deficits into sticky P3b, so the score falls to `-10.08` and IHAVE/IWANT gossip stalls. -/
theorem double_stack_regression_witness :
    let v3 : TopicId := ⟨2, by decide⟩
    let v4 : TopicId := ⟨3, by decide⟩
    let c0 : Counters := {}
    let c1 := (c0.graft v3 0).graft v4 0
    let idDecay : DecayFn := ⟨id, rfl, fun _ => Nat.le_refl _⟩
    let dm : DecayModel := ⟨idDecay, idDecay, idDecay, idDecay, idDecay⟩
    let bothScored : TopicMask := fun t => decide (t = v3 ∨ t = v4)
    let c2 := c1.decayMasked dm activationWindowNs bothScored
    let cPruned := (c2.prune v3).prune v4
    weightedP3 (c2.topics v3) + weightedP3 (c2.topics v4) = -10_080_000
      ∧ weightedP3 (c2.topics v3) + weightedP3 (c2.topics v4) < gossipThreshold
      ∧ c2.compute 1 activationWindowNs = -9_866_668
      ∧ c2.compute 1 activationWindowNs > gossipThreshold
      ∧ cPruned.compute 1 activationWindowNs = -10_080_000
      ∧ cPruned.compute 1 activationWindowNs < gossipThreshold := by
  decide

-- ── Theorem 5: Main Safety Theorem (No Double-Stacked Gossip Stall) ────────────

private theorem foldl_add_nonneg (l : List TopicId) (f : TopicId → Int)
    (hAll : ∀ t, t ∈ l → f t ≥ 0) :
    ∀ acc : Int, l.foldl (fun s t => s + f t) acc ≥ acc := by
  induction l with
  | nil => intro acc; simp
  | cons y ys ih =>
      intro acc
      simp only [List.foldl_cons]
      have h1 := ih (fun z hz => hAll z (List.mem_cons_of_mem y hz)) (acc + f y)
      have h2 := hAll y List.mem_cons_self
      omega

private theorem foldl_add_ge_single_active
    (l : List TopicId) (hNodup : l.Nodup) (f : TopicId → Int)
    (hBound : ∀ t, f t ≥ -5_040_000)
    (hNonnegExcept : ∃ a : TopicId, ∀ t, t ≠ a → f t ≥ 0) :
    ∀ acc : Int, l.foldl (fun s t => s + f t) acc ≥ acc - 5_040_000 := by
  rcases hNonnegExcept with ⟨a, ha⟩
  induction l with
  | nil =>
      intro acc
      simp only [List.foldl_nil]
      omega
  | cons hd tl ih =>
      intro acc
      have ⟨hNotIn, hTlNodup⟩ := List.nodup_cons.mp hNodup
      simp only [List.foldl_cons]
      by_cases hEq : hd = a
      · have hTailAll : ∀ y, y ∈ tl → f y ≥ 0 := by
          intro y hy
          have hne : y ≠ a := by
            intro hya
            exact hNotIn ((hEq.trans hya.symm) ▸ hy)
          exact ha y hne
        have h1 := foldl_add_nonneg tl f hTailAll (acc + f hd)
        have h2 := hBound hd
        omega
      · have h1 := ih hTlNodup (acc + f hd)
        have h2 := ha hd hEq
        omega

/-- **Main Safety Theorem**:
    Suppose the router maintains `DeliveryMaskInvariant` with `AtMostOneScored` (as enforced
    by `BlockGossip.update_topic_delivery_scoring`), and a peer has committed no invalid
    messages (`invalidDeliveries = 0`), has no sticky P3b failure penalties
    (`meshFailurePenalty = 0`), is not IP-colocated (`peersOnIp ≤ 10`), and has no excess
    behaviour penalty (`behaviourPenalty ≤ 6`).

    Then for **ANY** subset of warm subscribed topics (even all 8 topics grafted in mesh!),
    **ANY** timestamp `nowNs`, and **ANY** delivery counts (even `0` deliveries everywhere),
    the peer's score is **strictly above `gossipThreshold` (`-10.0`)** — specifically
    `≥ -5.04 > -10.0`! Double-stacked `-10.08 < -10.0` gossip stall is impossible. -/
theorem active_only_prevents_gossip_stall
    (r : RouterState) (nowNs : Nat) (peersOnIp : Nat)
    (hInv : DeliveryMaskInvariant r)
    (hOne : AtMostOneScored r.deliveryScored)
    (hNoP3b : ∀ t : TopicId, (r.counters.topics t).meshFailurePenalty = 0)
    (hNoInv : ∀ t : TopicId, (r.counters.topics t).invalidDeliveries = 0)
    (hIp : peersOnIp ≤ ipColocationThreshold)
    (hBeh : r.counters.behaviourPenalty ≤ behaviourPenaltyThreshold) :
    r.counters.compute peersOnIp nowNs ≥ -5_040_000
      ∧ r.counters.compute peersOnIp nowNs > gossipThreshold := by
  have hEachBound : ∀ t : TopicId, weightedTopicScore (r.counters.topics t) nowNs ≥ -5_040_000 := by
    intro t
    unfold weightedTopicScore
    have hp1 := weightedP1_nonneg (r.counters.topics t) nowNs
    have hp2 := weightedP2_nonneg (r.counters.topics t)
    have hp3 := weightedP3_ge_single_topic_floor (r.counters.topics t)
    have hp3b : weightedP3b (r.counters.topics t) = 0 := by
      simp [weightedP3b, hNoP3b t]
    have hp4 : weightedP4 (r.counters.topics t) = 0 := by
      simp [weightedP4, hNoInv t]
    omega
  have hNonnegExcept :
      ∃ a : TopicId, ∀ t : TopicId, t ≠ a → weightedTopicScore (r.counters.topics t) nowNs ≥ 0 := by
    by_cases hEx : ∃ a : TopicId, r.deliveryScored a = true
    · rcases hEx with ⟨a, ha⟩
      refine ⟨a, fun t hne => ?_⟩
      have hFalse : r.deliveryScored t = false := by
        cases hdt : r.deliveryScored t with
        | false => rfl
        | true => exact False.elim (hne (hOne t a hdt ha))
      have hAct : (r.counters.topics t).meshDeliveriesActive = false := hInv t hFalse
      unfold weightedTopicScore
      have hp1 := weightedP1_nonneg (r.counters.topics t) nowNs
      have hp2 := weightedP2_nonneg (r.counters.topics t)
      have hp3 := weightedP3_eq_zero_of_inactive (r.counters.topics t) hAct
      have hp3b : weightedP3b (r.counters.topics t) = 0 := by simp [weightedP3b, hNoP3b t]
      have hp4 : weightedP4 (r.counters.topics t) = 0 := by simp [weightedP4, hNoInv t]
      omega
    · refine ⟨⟨0, by decide⟩, fun t _ => ?_⟩
      have hFalse : r.deliveryScored t = false := by
        cases hdt : r.deliveryScored t with
        | false => rfl
        | true => exact False.elim (hEx ⟨t, hdt⟩)
      have hAct : (r.counters.topics t).meshDeliveriesActive = false := hInv t hFalse
      unfold weightedTopicScore
      have hp1 := weightedP1_nonneg (r.counters.topics t) nowNs
      have hp2 := weightedP2_nonneg (r.counters.topics t)
      have hp3 := weightedP3_eq_zero_of_inactive (r.counters.topics t) hAct
      have hp3b : weightedP3b (r.counters.topics t) = 0 := by simp [weightedP3b, hNoP3b t]
      have hp4 : weightedP4 (r.counters.topics t) = 0 := by simp [weightedP4, hNoInv t]
      omega
  have hSum : sumTopicScores r.counters nowNs ≥ -5_040_000 := by
    unfold sumTopicScores
    have h := foldl_add_ge_single_active (List.finRange 8) finRange8_nodup
      (fun t => weightedTopicScore (r.counters.topics t) nowNs) hEachBound hNonnegExcept 0
    omega
  have hIpZero : ipColocationPenalty peersOnIp = 0 := by
    unfold ipColocationPenalty
    split
    · omega
    · rfl
  have hBehZero : behaviourPenaltyTerm r.counters.behaviourPenalty = 0 := by
    unfold behaviourPenaltyTerm
    split
    · omega
    · rfl
  have hScore : r.counters.compute peersOnIp nowNs ≥ -5_040_000 := by
    unfold Counters.compute topicScoreCap
    rw [hIpZero, hBehZero]
    omega
  exact ⟨hScore, by unfold gossipThreshold; omega⟩

-- ── Theorem 6: Fork Activation Resets the 48 s Deficit Window ──────────────────

/-- When a future fork topic `t` (already warm in mesh since `t0`) becomes delivery-scored
    at `forkNs`, `setTopicDeliveryScoring` calls `resetMeshActivation t forkNs`:
    1. `meshJoinedNs` resets to `forkNs` and `meshDeliveriesActive` becomes `false`.
    2. For ANY `nowNs < forkNs + activationWindowNs` (during the fresh 48 s grace window),
       `decay` keeps `meshDeliveriesActive = false` (so P3 deficit is `0`).
    3. Once `nowNs ≥ forkNs + activationWindowNs` (after the full 48 s grace window elapses
       while still in mesh), `decay` activates `meshDeliveriesActive = true`. -/
theorem fork_activation_resets_window
    (r : RouterState) (dm : DecayModel) (t : TopicId) (forkNs : Nat)
    (hWasOff : r.deliveryScored t = false)
    (hInMesh : (r.counters.topics t).inMesh = true) :
    let rActivated := r.setTopicDeliveryScoring t true forkNs
    (rActivated.counters.topics t).meshJoinedNs = forkNs
    ∧ (rActivated.counters.topics t).meshDeliveriesActive = false
    ∧ (∀ nowNs, nowNs < forkNs + activationWindowNs →
        ((rActivated.decay dm nowNs).counters.topics t).meshDeliveriesActive = false
        ∧ weightedP3 ((rActivated.decay dm nowNs).counters.topics t) = 0)
    ∧ (∀ nowNs, nowNs ≥ forkNs + activationWindowNs →
        ((rActivated.decay dm nowNs).counters.topics t).meshDeliveriesActive = true) := by
  dsimp only
  have hJoined : ((r.setTopicDeliveryScoring t true forkNs).counters.topics t).meshJoinedNs = forkNs := by
    simp [RouterState.setTopicDeliveryScoring, hWasOff, Counters.resetMeshActivation, hInMesh]
  have hAct0 : ((r.setTopicDeliveryScoring t true forkNs).counters.topics t).meshDeliveriesActive = false := by
    simp [RouterState.setTopicDeliveryScoring, hWasOff, Counters.resetMeshActivation]
  have hMesh : ((r.setTopicDeliveryScoring t true forkNs).counters.topics t).inMesh = true := by
    simp [RouterState.setTopicDeliveryScoring, hWasOff, Counters.resetMeshActivation, hInMesh]
  have hMask : (r.setTopicDeliveryScoring t true forkNs).deliveryScored t = true := by
    simp [RouterState.setTopicDeliveryScoring]
  refine ⟨hJoined, hAct0, ?_, ?_⟩
  · intro nowNs hLt
    have hGeFalse : ¬(nowNs - forkNs ≥ activationWindowNs) := by
      unfold activationWindowNs at hLt ⊢
      omega
    have hDecAct :
        (((r.setTopicDeliveryScoring t true forkNs).decay dm nowNs).counters.topics t).meshDeliveriesActive = false := by
      simp [RouterState.decay, Counters.decayMasked, hMask, hMesh, hJoined, hAct0, hGeFalse]
    exact ⟨hDecAct, weightedP3_eq_zero_of_inactive _ hDecAct⟩
  · intro nowNs hGe
    have hSub : nowNs - forkNs ≥ activationWindowNs := by omega
    simp [RouterState.decay, Counters.decayMasked, hMask, hMesh, hJoined, hSub]

-- ── Theorem 7: P4 Invalid-Message Penalty Remains Active on ALL Topics ─────────

/-- `invalidDelivery` increments `invalidDeliveries` regardless of `deliveryScored`, and
    `decayMasked` updates `invalidDeliveries` solely via `invalidDecay` (independent of
    `deliveryScored`). -/
theorem p4_invalid_counter_independent_of_mask
    (c : Counters) (dm : DecayModel) (nowNs : Nat) (m₁ m₂ : TopicMask) (t : TopicId) :
    ((c.decayMasked dm nowNs m₁).topics t).invalidDeliveries
      = ((c.decayMasked dm nowNs m₂).topics t).invalidDeliveries := by
  simp [Counters.decayMasked]

/-- A single invalid message (`invalidDeliveries ≥ 1`) on ANY topic `t` — even an unscored
    future fork topic with maximum P1+P2 credit (`26.4`) — makes that topic's weighted score
    strictly below `graylistThreshold` (`-40.0`, specifically `≤ -85.958`). -/
theorem p4_single_invalid_sinks_topic_below_graylist
    (tc : TopicCounters) (nowNs : Nat) (hInv : tc.invalidDeliveries ≥ 1) :
    weightedTopicScore tc nowNs ≤ -85_958_000
      ∧ weightedTopicScore tc nowNs < graylistThreshold := by
  unfold weightedTopicScore
  have hp1 := weightedP1_le_cap tc nowNs
  have hp2 := weightedP2_le_cap tc
  have hp3 := weightedP3_nonpos tc
  have hp3b := weightedP3b_nonpos tc
  have hp4 : weightedP4 tc ≤ -112_358_000 := by
    unfold weightedP4 weightedInvalidCoeff
    have hsq : tc.invalidDeliveries * tc.invalidDeliveries ≥ 1 :=
      Nat.mul_le_mul hInv hInv
    omega
  refine ⟨by omega, ?_⟩
  unfold graylistThreshold
  omega

private theorem foldl_add_nonpos (l : List TopicId) (f : TopicId → Int)
    (hAll : ∀ i, i ∈ l → f i ≤ 0) :
    ∀ acc : Int, l.foldl (fun s i => s + f i) acc ≤ acc := by
  induction l with
  | nil => intro acc; simp
  | cons y ys ih =>
      intro acc
      simp only [List.foldl_cons]
      have h1 := ih (fun z hz => hAll z (List.mem_cons_of_mem y hz)) (acc + f y)
      have h2 := hAll y List.mem_cons_self
      omega

private theorem foldl_add_le_with_sink (l : List TopicId) (target : TopicId) (f : TopicId → Int)
    (hMem : target ∈ l) (hSink : f target ≤ -85_958_000)
    (hAllNonpos : ∀ i, f i ≤ 0) :
    ∀ acc : Int, l.foldl (fun s i => s + f i) acc ≤ acc - 85_958_000 := by
  induction l with
  | nil => cases hMem
  | cons hd tl ih =>
      intro acc
      simp only [List.foldl_cons]
      by_cases hEq : hd = target
      · rw [hEq]
        have h1 := foldl_add_nonpos tl f (fun i _ => hAllNonpos i) (acc + f target)
        omega
      · have hInTl : target ∈ tl := by
          rcases List.mem_cons.mp hMem with rfl | h
          · exact False.elim (hEq rfl)
          · exact h
        have h1 := ih hInTl (acc + f hd)
        have h2 := hAllNonpos hd
        omega

/-- On a peer without positive credit on other topics, a single invalid message on ANY topic
    `t` — even an inactive future fork topic (`deliveryScored t = false`) — immediately sinks
    total `Counters.compute` strictly below `graylistThreshold` (`-40.0`). -/
theorem p4_single_invalid_on_inactive_topic_graylists_peer
    (c : Counters) (t : TopicId) (peersOnIp : Nat) (nowNs : Nat)
    (hOthersZero : ∀ i : TopicId, i ≠ t → weightedTopicScore (c.topics i) nowNs ≤ 0) :
    (c.invalidDelivery t).compute peersOnIp nowNs < graylistThreshold := by
  have hT : weightedTopicScore ((c.invalidDelivery t).topics t) nowNs ≤ -85_958_000 := by
    have hInv : ((c.invalidDelivery t).topics t).invalidDeliveries ≥ 1 := by
      simp [Counters.invalidDelivery]
    exact (p4_single_invalid_sinks_topic_below_graylist _ nowNs hInv).1
  have hAllNonpos : ∀ i : TopicId, weightedTopicScore ((c.invalidDelivery t).topics i) nowNs ≤ 0 := by
    intro i
    by_cases hi : i = t
    · rw [hi]; omega
    · simpa [Counters.invalidDelivery, Counters.updateTopic_other _ _ _ _ hi] using hOthersZero i hi
  have hSumLe : sumTopicScores (c.invalidDelivery t) nowNs ≤ -85_958_000 := by
    unfold sumTopicScores
    have h := foldl_add_le_with_sink (List.finRange 8) t
      (fun i => weightedTopicScore ((c.invalidDelivery t).topics i) nowNs)
      (List.mem_finRange t) hT hAllNonpos 0
    omega
  have hIpLe : ipColocationPenalty peersOnIp ≤ 0 := by
    unfold ipColocationPenalty ipColocationWeight
    split
    · dsimp only; omega
    · omega
  have hBehLe : behaviourPenaltyTerm (c.invalidDelivery t).behaviourPenalty ≤ 0 := by
    unfold behaviourPenaltyTerm behaviourPenaltyWeight
    split
    · dsimp only; omega
    · omega
  unfold Counters.compute topicScoreCap graylistThreshold
  omega

-- ── Theorem 8: Inductive Preservation of `DeliveryMaskInvariant` ───────────────

theorem deliveryMaskInvariant_init (sub mask : TopicMask) :
    DeliveryMaskInvariant { subscribed := sub, deliveryScored := mask, counters := {} } := by
  intro _ _
  rfl

theorem deliveryMaskInvariant_graft (r : RouterState) (t : TopicId) (nowNs : Nat)
    (hInv : DeliveryMaskInvariant r) :
    DeliveryMaskInvariant { r with counters := r.counters.graft t nowNs } := by
  intro i hi
  by_cases h : i = t
  · subst h; simp [Counters.graft]
  · simp [Counters.graft, h, hInv i hi]

theorem deliveryMaskInvariant_prune (r : RouterState) (t : TopicId)
    (hInv : DeliveryMaskInvariant r) :
    DeliveryMaskInvariant { r with counters := r.counters.prune t } := by
  intro i hi
  by_cases h : i = t
  · subst h; simp [Counters.prune]
  · simp [Counters.prune, h, hInv i hi]

theorem deliveryMaskInvariant_invalidDelivery (r : RouterState) (t : TopicId)
    (hInv : DeliveryMaskInvariant r) :
    DeliveryMaskInvariant { r with counters := r.counters.invalidDelivery t } := by
  intro i hi
  by_cases h : i = t
  · subst h; simpa [Counters.invalidDelivery] using hInv i hi
  · simp [Counters.invalidDelivery, h, hInv i hi]

theorem deliveryMaskInvariant_meshDelivery (r : RouterState) (t : TopicId)
    (hInv : DeliveryMaskInvariant r) :
    DeliveryMaskInvariant { r with counters := r.counters.meshDelivery t } := by
  intro i hi
  by_cases h : i = t
  · subst h
    simp only [Counters.meshDelivery, Counters.updateTopic_same]
    split <;> exact hInv i hi
  · simp [Counters.meshDelivery, h, hInv i hi]

theorem deliveryMaskInvariant_firstDelivery (r : RouterState) (t : TopicId)
    (hInv : DeliveryMaskInvariant r) :
    DeliveryMaskInvariant { r with counters := r.counters.firstDelivery t } := by
  unfold Counters.firstDelivery
  dsimp only
  let c1 := r.counters.updateTopic t fun tc =>
    { tc with firstDeliveries := min (tc.firstDeliveries + deliveryScale) firstDeliveriesCap }
  have hInv1 : DeliveryMaskInvariant { r with counters := c1 } := by
    intro i hi
    by_cases h : i = t
    · subst h; simpa [c1] using hInv i hi
    · simp [c1, h, hInv i hi]
  by_cases hMesh : (r.counters.topics t).inMesh = true
  · simpa [c1, hMesh] using deliveryMaskInvariant_meshDelivery { r with counters := c1 } t hInv1
  · simpa [c1, hMesh] using hInv1

theorem deliveryMaskInvariant_setTopicDeliveryScoring
    (r : RouterState) (t : TopicId) (enabled : Bool) (nowNs : Nat)
    (hInv : DeliveryMaskInvariant r) :
    DeliveryMaskInvariant (r.setTopicDeliveryScoring t enabled nowNs) := by
  intro i hi
  unfold RouterState.setTopicDeliveryScoring at hi ⊢
  dsimp only at hi ⊢
  by_cases h : i = t
  · subst h
    simp only [↓reduceIte] at hi
    cases hwas : r.deliveryScored i with
    | false =>
        simp [hi, hInv i hwas]
    | true =>
        simp [hi, Counters.resetMeshActivation]
  · simp only [h, ↓reduceIte] at hi
    split
    · exact hInv i hi
    · simp [Counters.resetMeshActivation, h, hInv i hi]

theorem deliveryMaskInvariant_updateTopicDeliveryScoring
    (r : RouterState) (activeFork : TopicId) (nowNs : Nat)
    (hInv : DeliveryMaskInvariant r) :
    DeliveryMaskInvariant (r.updateTopicDeliveryScoring activeFork nowNs) := by
  unfold RouterState.updateTopicDeliveryScoring
  suffices ∀ (l : List TopicId) (st : RouterState),
      DeliveryMaskInvariant st →
      DeliveryMaskInvariant
        (l.foldl (fun s t => s.setTopicDeliveryScoring t (decide (t = activeFork) && s.subscribed t) nowNs) st) by
    exact this (List.finRange 8) r hInv
  intro l
  induction l with
  | nil => intro st h; exact h
  | cons hd tl ih =>
      intro st h
      simp only [List.foldl_cons]
      exact ih _ (deliveryMaskInvariant_setTopicDeliveryScoring st hd _ nowNs h)

theorem deliveryMaskInvariant_decay (r : RouterState) (dm : DecayModel) (nowNs : Nat) :
    DeliveryMaskInvariant (r.decay dm nowNs) := by
  intro t ht
  exact (inactive_topic_zero_p3_after_decay r.counters dm nowNs r.deliveryScored t ht).1

end Needlefish.GossipScore
