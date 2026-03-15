;; YieldPrint
;; Profiles DeFi interaction patterns, protocol-hopping behavior,
;; and composability risk for any Stacks address.
;;
;; Architecture overview:
;;   - Protocol registry: admin-managed list of known DeFi protocols
;;   - Interaction ledger: per-address per-protocol activity log
;;   - Risk engine: on-chain scoring for composability risk
;;   - Snapshot store: point-in-time profile snapshots
;;   - Hop tracker: sequential protocol-switch recording

;; ============================================================
;; Constants
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER          (err u1000))
(define-constant ERR-PROTOCOL-EXISTS    (err u1001))
(define-constant ERR-PROTOCOL-NOT-FOUND (err u1002))
(define-constant ERR-INVALID-AMOUNT     (err u1003))
(define-constant ERR-INVALID-ACTION     (err u1004))
(define-constant ERR-ALREADY-RECORDED   (err u1005))
(define-constant ERR-NOT-AUTHORIZED     (err u1006))
(define-constant ERR-SNAPSHOT-NOT-FOUND (err u1007))
(define-constant ERR-MAX-PROTOCOLS      (err u1008))
(define-constant ERR-PAUSED             (err u1009))
(define-constant ERR-INVALID-RISK-TIER  (err u1010))
(define-constant ERR-NO-PROFILE         (err u1011))

;; Action type identifiers (stored as uint)
(define-constant ACTION-DEPOSIT    u1)
(define-constant ACTION-WITHDRAW   u2)
(define-constant ACTION-BORROW     u3)
(define-constant ACTION-REPAY      u4)
(define-constant ACTION-SWAP       u5)
(define-constant ACTION-STAKE      u6)
(define-constant ACTION-UNSTAKE    u7)
(define-constant ACTION-CLAIM      u8)
(define-constant ACTION-PROVIDE-LP u9)
(define-constant ACTION-REMOVE-LP  u10)

;; Risk tier thresholds (composability score 0-1000)
(define-constant RISK-LOW-MAX    u250)
(define-constant RISK-MEDIUM-MAX u500)
(define-constant RISK-HIGH-MAX   u750)
;; > 750 = critical

;; Scoring weights (out of 1000 total)
(define-constant WEIGHT-PROTOCOL-COUNT   u200)  ;; diversity penalty
(define-constant WEIGHT-HOP-FREQUENCY    u250)  ;; rapid switching
(define-constant WEIGHT-BORROW-RATIO     u200)  ;; leverage exposure
(define-constant WEIGHT-ACTION-DIVERSITY u150)  ;; action breadth
(define-constant WEIGHT-RECENCY          u200)  ;; recent activity

;; Caps
(define-constant MAX-PROTOCOLS     u100)
(define-constant MAX-HOPS-TRACKED  u50)
(define-constant HOP-WINDOW-BLOCKS u144)  ;; ~24 hours at 10 min/block

;; ============================================================
;; Data Variables
;; ============================================================

(define-data-var contract-paused             bool false)
(define-data-var protocol-count              uint u0)
(define-data-var total-interactions-recorded uint u0)
(define-data-var total-snapshots-taken       uint u0)

;; Sequential IDs
(define-data-var next-protocol-id uint u1)
(define-data-var next-snapshot-id uint u1)
(define-data-var next-hop-id      uint u1)

;; ============================================================
;; Data Maps
;; ============================================================

;; Protocol registry
(define-map protocols
  { protocol-id: uint }
  {
    name:          (string-ascii 64),
    category:      (string-ascii 32),  ;; e.g. "lending" "dex" "yield" "bridge" "staking"
    risk-base:     uint,               ;; admin-assigned base risk score 0-100
    active:        bool,
    registered-at: uint                ;; stacks-block-height at registration
  }
)

;; Reverse lookup: protocol name -> protocol-id
(define-map protocol-name-index
  { name: (string-ascii 64) }
  { protocol-id: uint }
)

;; Per-address, per-protocol interaction summary
(define-map address-protocol-stats
  { address: principal, protocol-id: uint }
  {
    total-deposited:   uint,
    total-withdrawn:   uint,
    total-borrowed:    uint,
    total-repaid:      uint,
    total-swapped:     uint,
    total-staked:      uint,
    total-claimed:     uint,
    interaction-count: uint,
    first-seen:        uint,  ;; block height
    last-seen:         uint,  ;; block height
    active-position:   bool
  }
)

;; Global profile per address
(define-map address-profiles
  { address: principal }
  {
    protocols-used:      uint,          ;; distinct protocol count
    total-interactions:  uint,
    total-volume:        uint,          ;; sum of amounts across all actions
    total-hops:          uint,          ;; total protocol switches
    recent-hops:         uint,          ;; hops since last reset
    composability-score: uint,          ;; 0-1000, higher = riskier
    risk-tier:           (string-ascii 8),  ;; "low" | "medium" | "high" | "critical"
    first-activity:      uint,
    last-activity:       uint,
    last-scored-block:   uint
  }
)

;; Sequential hop log
(define-map protocol-hops
  { hop-id: uint }
  {
    address:       principal,
    from-protocol: uint,
    to-protocol:   uint,
    block-height:  uint,
    action:        uint
  }
)

;; Per-address hop cursor
(define-map address-hop-cursor
  { address: principal }
  { latest-hop-id: uint, hop-count: uint }
)

;; Circular buffer: address + slot -> hop-id  (last MAX-HOPS-TRACKED hops)
(define-map address-hop-slots
  { address: principal, slot: uint }
  { hop-id: uint }
)

;; Point-in-time snapshots
(define-map snapshots
  { snapshot-id: uint }
  {
    address:             principal,
    protocols-used:      uint,
    total-interactions:  uint,
    total-volume:        uint,
    total-hops:          uint,
    composability-score: uint,
    risk-tier:           (string-ascii 8),
    taken-at:            uint,
    taken-by:            principal
  }
)

;; Address -> latest snapshot id
(define-map address-latest-snapshot
  { address: principal }
  { snapshot-id: uint }
)

;; Operator whitelist: allowed to record interactions on behalf of users
(define-map operators
  { operator: principal }
  { active: bool, added-at: uint }
)

;; Last protocol touched per address (used for hop detection)
(define-map address-last-protocol
  { address: principal }
  { protocol-id: uint, block-height: uint }
)

;; ============================================================
;; Private Helpers
;; ============================================================

(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (is-operator (caller principal))
  (match (map-get? operators { operator: caller })
    entry (get active entry)
    false
  )
)

(define-private (is-authorized)
  (or (is-owner) (is-operator tx-sender))
)

(define-private (check-not-paused)
  (if (var-get contract-paused)
    ERR-PAUSED
    (ok true)
  )
)

(define-private (valid-action (action uint))
  (and (>= action ACTION-DEPOSIT) (<= action ACTION-REMOVE-LP))
)

;; Clamp a uint to a maximum value
(define-private (clamp (val uint) (max-val uint))
  (if (> val max-val) max-val val)
)

;; Map a score to a risk-tier label
(define-private (score-to-tier (score uint))
  (if (<= score RISK-LOW-MAX)
    "low"
    (if (<= score RISK-MEDIUM-MAX)
      "medium"
      (if (<= score RISK-HIGH-MAX)
        "high"
        "critical"
      )
    )
  )
)

;; Normalise raw to 0-1000 given a saturation ceiling
(define-private (normalise (raw uint) (ceiling uint))
  (if (>= raw ceiling)
    u1000
    (/ (* raw u1000) ceiling)
  )
)

;; ============================================================
;; Scoring Engine
;; ============================================================
;;
;; Composability risk score (0-1000), higher = riskier.
;;
;; Five weighted components:
;;   1. Protocol count   - breadth of protocols used          (weight 200)
;;   2. Hop frequency    - recent inter-protocol switches      (weight 250)
;;   3. Borrow ratio     - leverage proxy                      (weight 200)
;;   4. Action diversity - interaction count proxy             (weight 150)
;;   5. Recency          - how recently the address was active (weight 200)
;;
(define-private (compute-score (address principal))
  (match (map-get? address-profiles { address: address })
    profile
    (let
      (
        ;; 1. Protocol count (saturates at 20 distinct protocols)
        (proto-norm      (normalise (get protocols-used profile) u20))
        (proto-component (/ (* proto-norm WEIGHT-PROTOCOL-COUNT) u1000))

        ;; 2. Hop frequency (saturates at 10 recent hops)
        (hop-norm      (normalise (get recent-hops profile) u10))
        (hop-component (/ (* hop-norm WEIGHT-HOP-FREQUENCY) u1000))

        ;; 3. Borrow ratio proxy: interaction-count * 500 / (volume + 1)
        (total-vol       (+ (get total-volume profile) u1))
        (borrow-ratio    (/ (* (get total-interactions profile) u500) total-vol))
        (borrow-clamped  (clamp borrow-ratio u1000))
        (borrow-component (/ (* borrow-clamped WEIGHT-BORROW-RATIO) u1000))

        ;; 4. Action diversity proxy: interaction count (saturates at 200)
        (action-norm      (normalise (get total-interactions profile) u200))
        (action-component (/ (* action-norm WEIGHT-ACTION-DIVERSITY) u1000))

        ;; 5. Recency: full weight if active within HOP-WINDOW-BLOCKS
        (blocks-since    (- stacks-block-height (get last-activity profile)))
        (recency-norm    (if (<= blocks-since HOP-WINDOW-BLOCKS)
          (- u1000 (/ (* blocks-since u1000) HOP-WINDOW-BLOCKS))
          u0
        ))
        (recency-component (/ (* recency-norm WEIGHT-RECENCY) u1000))

        ;; Aggregate
        (raw-score (+ proto-component
                   (+ hop-component
                   (+ borrow-component
                   (+ action-component
                      recency-component)))))
      )
      (clamp raw-score u1000)
    )
    ;; No profile found -> zero risk
    u0
  )
)

;; ============================================================
;; Internal Profile Helpers
;; ============================================================

;; Create a blank profile for address if one does not already exist.
(define-private (ensure-profile (address principal) (current-block uint))
  (match (map-get? address-profiles { address: address })
    existing true
    (begin
      (map-set address-profiles
        { address: address }
        {
          protocols-used:      u0,
          total-interactions:  u0,
          total-volume:        u0,
          total-hops:          u0,
          recent-hops:         u0,
          composability-score: u0,
          risk-tier:           "low",
          first-activity:      current-block,
          last-activity:       current-block,
          last-scored-block:   current-block
        }
      )
      true
    )
  )
)

;; Refresh aggregate profile counters and re-score after an interaction.
(define-private (refresh-profile
  (address         principal)
  (protocol-id     uint)
  (amount          uint)
  (is-new-protocol bool)
  (current-block   uint)
)
  (match (map-get? address-profiles { address: address })
    profile
    (let
      (
        (new-proto-count
          (if is-new-protocol
            (+ (get protocols-used profile) u1)
            (get protocols-used profile)
          )
        )
        (new-interactions (+ (get total-interactions profile) u1))
        (new-volume       (+ (get total-volume profile) amount))
        (hop-detected
          (match (map-get? address-last-protocol { address: address })
            lp (not (is-eq (get protocol-id lp) protocol-id))
            false
          )
        )
        (new-total-hops
          (if hop-detected (+ (get total-hops profile) u1) (get total-hops profile))
        )
        (new-recent-hops
          (if hop-detected (+ (get recent-hops profile) u1) (get recent-hops profile))
        )
        (interim
          {
            protocols-used:      new-proto-count,
            total-interactions:  new-interactions,
            total-volume:        new-volume,
            total-hops:          new-total-hops,
            recent-hops:         new-recent-hops,
            composability-score: (get composability-score profile),
            risk-tier:           (get risk-tier profile),
            first-activity:      (get first-activity profile),
            last-activity:       current-block,
            last-scored-block:   (get last-scored-block profile)
          }
        )
      )
      ;; Write interim so compute-score reads updated counters
      (map-set address-profiles { address: address } interim)
      (let
        (
          (new-score (compute-score address))
          (new-tier  (score-to-tier new-score))
        )
        (map-set address-profiles
          { address: address }
          (merge interim
            {
              composability-score: new-score,
              risk-tier:           new-tier,
              last-scored-block:   current-block
            }
          )
        )
      )
      ;; Track last protocol for next hop detection
      (map-set address-last-protocol
        { address: address }
        { protocol-id: protocol-id, block-height: current-block }
      )
      (ok true)
    )
    (err u9999)
  )
)

;; Write a hop entry into the circular buffer.
(define-private (record-hop
  (address       principal)
  (from-proto    uint)
  (to-proto      uint)
  (action        uint)
  (current-block uint)
)
  (let
    (
      (hop-id (var-get next-hop-id))
      (cursor (default-to
        { latest-hop-id: u0, hop-count: u0 }
        (map-get? address-hop-cursor { address: address })
      ))
      (new-count (+ (get hop-count cursor) u1))
      (slot      (mod new-count MAX-HOPS-TRACKED))
    )
    (map-set protocol-hops
      { hop-id: hop-id }
      {
        address:       address,
        from-protocol: from-proto,
        to-protocol:   to-proto,
        block-height:  current-block,
        action:        action
      }
    )
    (map-set address-hop-slots  { address: address, slot: slot } { hop-id: hop-id })
    (map-set address-hop-cursor { address: address }             { latest-hop-id: hop-id, hop-count: new-count })
    (var-set next-hop-id (+ hop-id u1))
  )
)

;; ============================================================
;; Admin Functions
;; ============================================================

(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (var-set contract-paused paused)
    (ok paused)
  )
)

(define-public (add-operator (operator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set operators
      { operator: operator }
      { active: true, added-at: stacks-block-height }
    )
    (ok true)
  )
)

(define-public (remove-operator (operator principal))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (map-set operators
      { operator: operator }
      { active: false, added-at: stacks-block-height }
    )
    (ok true)
  )
)

;; Register a new DeFi protocol in the registry.
(define-public (register-protocol
  (name      (string-ascii 64))
  (category  (string-ascii 32))
  (risk-base uint)
)
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (try! (check-not-paused))
    (asserts! (is-none (map-get? protocol-name-index { name: name })) ERR-PROTOCOL-EXISTS)
    (asserts! (< (var-get protocol-count) MAX-PROTOCOLS) ERR-MAX-PROTOCOLS)
    (asserts! (<= risk-base u100) ERR-INVALID-RISK-TIER)
    (let ((pid (var-get next-protocol-id)))
      (map-set protocols
        { protocol-id: pid }
        {
          name:          name,
          category:      category,
          risk-base:     risk-base,
          active:        true,
          registered-at: stacks-block-height
        }
      )
      (map-set protocol-name-index { name: name } { protocol-id: pid })
      (var-set next-protocol-id (+ pid u1))
      (var-set protocol-count   (+ (var-get protocol-count) u1))
      (ok pid)
    )
  )
)

;; Deactivate or reactivate a registered protocol.
(define-public (set-protocol-active (protocol-id uint) (active bool))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (match (map-get? protocols { protocol-id: protocol-id })
      proto
      (begin
        (map-set protocols { protocol-id: protocol-id } (merge proto { active: active }))
        (ok true)
      )
      ERR-PROTOCOL-NOT-FOUND
    )
  )
)

;; Update the admin-assigned base risk score of a protocol.
(define-public (update-protocol-risk (protocol-id uint) (risk-base uint))
  (begin
    (asserts! (is-owner) ERR-NOT-OWNER)
    (asserts! (<= risk-base u100) ERR-INVALID-RISK-TIER)
    (match (map-get? protocols { protocol-id: protocol-id })
      proto
      (begin
        (map-set protocols { protocol-id: protocol-id } (merge proto { risk-base: risk-base }))
        (ok true)
      )
      ERR-PROTOCOL-NOT-FOUND
    )
  )
)

;; ============================================================
;; Interaction Recording
;; ============================================================

;; Record a DeFi interaction for an address.
;; Callable by: the address itself, or any authorized operator / owner.
(define-public (record-interaction
  (address     principal)
  (protocol-id uint)
  (action      uint)
  (amount      uint)
)
  (begin
    (try! (check-not-paused))
    (asserts! (or (is-authorized) (is-eq tx-sender address)) ERR-NOT-AUTHORIZED)
    (asserts! (valid-action action)  ERR-INVALID-ACTION)
    (asserts! (> amount u0)          ERR-INVALID-AMOUNT)
    (let ((proto (unwrap! (map-get? protocols { protocol-id: protocol-id }) ERR-PROTOCOL-NOT-FOUND)))
      (asserts! (get active proto) ERR-PROTOCOL-NOT-FOUND)
      (let
        (
          (current-block  stacks-block-height)
          (existing-stats (map-get? address-protocol-stats { address: address, protocol-id: protocol-id }))
          (is-new-protocol (is-none existing-stats))
          (stats
            (default-to
              {
                total-deposited:   u0,
                total-withdrawn:   u0,
                total-borrowed:    u0,
                total-repaid:      u0,
                total-swapped:     u0,
                total-staked:      u0,
                total-claimed:     u0,
                interaction-count: u0,
                first-seen:        current-block,
                last-seen:         current-block,
                active-position:   false
              }
              existing-stats
            )
          )
          (prev-last-proto (map-get? address-last-protocol { address: address }))
          (hop-occurred
            (match prev-last-proto
              lp (not (is-eq (get protocol-id lp) protocol-id))
              false
            )
          )
        )
        ;; Bootstrap profile if this is the address's first interaction
        (ensure-profile address current-block)
        ;; Update per-protocol stats
        (map-set address-protocol-stats
          { address: address, protocol-id: protocol-id }
          (merge stats
            {
              interaction-count: (+ (get interaction-count stats) u1),
              last-seen:         current-block,
              active-position:
                (or (is-eq action ACTION-DEPOSIT)
                (or (is-eq action ACTION-STAKE)
                (or (is-eq action ACTION-BORROW)
                    (is-eq action ACTION-PROVIDE-LP)))),
              total-deposited:
                (if (is-eq action ACTION-DEPOSIT)
                  (+ (get total-deposited stats) amount)
                  (get total-deposited stats)),
              total-withdrawn:
                (if (is-eq action ACTION-WITHDRAW)
                  (+ (get total-withdrawn stats) amount)
                  (get total-withdrawn stats)),
              total-borrowed:
                (if (is-eq action ACTION-BORROW)
                  (+ (get total-borrowed stats) amount)
                  (get total-borrowed stats)),
              total-repaid:
                (if (is-eq action ACTION-REPAY)
                  (+ (get total-repaid stats) amount)
                  (get total-repaid stats)),
              total-swapped:
                (if (is-eq action ACTION-SWAP)
                  (+ (get total-swapped stats) amount)
                  (get total-swapped stats)),
              total-staked:
                (if (or (is-eq action ACTION-STAKE) (is-eq action ACTION-PROVIDE-LP))
                  (+ (get total-staked stats) amount)
                  (get total-staked stats)),
              total-claimed:
                (if (is-eq action ACTION-CLAIM)
                  (+ (get total-claimed stats) amount)
                  (get total-claimed stats))
            }
          )
        )
        ;; Record hop in circular buffer if protocol changed
        (if hop-occurred
          (record-hop
            address
            (get protocol-id (unwrap-panic prev-last-proto))
            protocol-id
            action
            current-block
          )
          true
        )
        ;; Refresh aggregate profile + re-score
        (try! (refresh-profile address protocol-id amount is-new-protocol current-block))
        (var-set total-interactions-recorded (+ (var-get total-interactions-recorded) u1))
        (print {
          event:        "interaction-recorded",
          address:      address,
          protocol-id:  protocol-id,
          action:       action,
          amount:       amount,
          block-height: current-block,
          hop-occurred: hop-occurred
        })
        (ok true)
      )
    )
  )
)

;; ============================================================
;; Snapshot Functions
;; ============================================================

;; Capture a point-in-time snapshot of an address's yield profile.
;; Anyone may call this for any address that has a profile.
(define-public (take-snapshot (address principal))
  (begin
    (try! (check-not-paused))
    (match (map-get? address-profiles { address: address })
      profile
      (let
        (
          (snap-id (var-get next-snapshot-id))
          (current-block stacks-block-height)
        )
        (map-set snapshots
          { snapshot-id: snap-id }
          {
            address:             address,
            protocols-used:      (get protocols-used profile),
            total-interactions:  (get total-interactions profile),
            total-volume:        (get total-volume profile),
            total-hops:          (get total-hops profile),
            composability-score: (get composability-score profile),
            risk-tier:           (get risk-tier profile),
            taken-at:            current-block,
            taken-by:            tx-sender
          }
        )
        (map-set address-latest-snapshot { address: address } { snapshot-id: snap-id })
        (var-set next-snapshot-id      (+ snap-id u1))
        (var-set total-snapshots-taken (+ (var-get total-snapshots-taken) u1))
        (print {
          event:        "snapshot-taken",
          snapshot-id:  snap-id,
          address:      address,
          score:        (get composability-score profile),
          tier:         (get risk-tier profile),
          block-height: current-block
        })
        (ok snap-id)
      )
      ERR-NO-PROFILE
    )
  )
)

;; Trigger an on-demand score recalculation for an address.
(define-public (refresh-score (address principal))
  (begin
    (try! (check-not-paused))
    (match (map-get? address-profiles { address: address })
      profile
      (let
        (
          (new-score (compute-score address))
          (new-tier  (score-to-tier new-score))
        )
        (map-set address-profiles
          { address: address }
          (merge profile
            {
              composability-score: new-score,
              risk-tier:           new-tier,
              last-scored-block:   stacks-block-height
            }
          )
        )
        (ok new-score)
      )
      ERR-NO-PROFILE
    )
  )
)

;; Reset the recent-hops counter for an address.
;; Callable by the address itself or an authorized operator.
(define-public (reset-recent-hops (address principal))
  (begin
    (asserts! (or (is-authorized) (is-eq tx-sender address)) ERR-NOT-AUTHORIZED)
    (match (map-get? address-profiles { address: address })
      profile
      (begin
        (map-set address-profiles
          { address: address }
          (merge profile { recent-hops: u0 })
        )
        (ok true)
      )
      ERR-NO-PROFILE
    )
  )
)

;; ============================================================
;; Read-Only: Protocol Queries
;; ============================================================

(define-read-only (get-protocol (protocol-id uint))
  (map-get? protocols { protocol-id: protocol-id })
)

(define-read-only (get-protocol-by-name (name (string-ascii 64)))
  (match (map-get? protocol-name-index { name: name })
    idx (map-get? protocols { protocol-id: (get protocol-id idx) })
    none
  )
)

(define-read-only (get-protocol-count)
  (var-get protocol-count)
)

;; ============================================================
;; Read-Only: Profile Queries
;; ============================================================

(define-read-only (get-profile (address principal))
  (map-get? address-profiles { address: address })
)

(define-read-only (get-composability-score (address principal))
  (match (map-get? address-profiles { address: address })
    profile (ok (get composability-score profile))
    ERR-NO-PROFILE
  )
)

(define-read-only (get-risk-tier (address principal))
  (match (map-get? address-profiles { address: address })
    profile (ok (get risk-tier profile))
    ERR-NO-PROFILE
  )
)

(define-read-only (get-address-protocol-stats (address principal) (protocol-id uint))
  (map-get? address-protocol-stats { address: address, protocol-id: protocol-id })
)

;; ============================================================
;; Read-Only: Hop Queries
;; ============================================================

(define-read-only (get-hop-cursor (address principal))
  (map-get? address-hop-cursor { address: address })
)

(define-read-only (get-hop-by-slot (address principal) (slot uint))
  (match (map-get? address-hop-slots { address: address, slot: slot })
    s (map-get? protocol-hops { hop-id: (get hop-id s) })
    none
  )
)

(define-read-only (get-hop (hop-id uint))
  (map-get? protocol-hops { hop-id: hop-id })
)

;; ============================================================
;; Read-Only: Snapshot Queries
;; ============================================================

(define-read-only (get-snapshot (snapshot-id uint))
  (map-get? snapshots { snapshot-id: snapshot-id })
)

(define-read-only (get-latest-snapshot (address principal))
  (match (map-get? address-latest-snapshot { address: address })
    idx (map-get? snapshots { snapshot-id: (get snapshot-id idx) })
    none
  )
)

(define-read-only (get-total-snapshots)
  (var-get total-snapshots-taken)
)

;; ============================================================
;; Read-Only: Operator Queries
;; ============================================================

(define-read-only (is-active-operator (operator principal))
  (is-operator operator)
)

;; ============================================================
;; Read-Only: Global Stats
;; ============================================================

(define-read-only (get-global-stats)
  {
    protocol-count:              (var-get protocol-count),
    total-interactions-recorded: (var-get total-interactions-recorded),
    total-snapshots-taken:       (var-get total-snapshots-taken),
    contract-paused:             (var-get contract-paused),
    current-block:               stacks-block-height
  }
)

;; ============================================================
;; Read-Only: Risk Analysis Helpers
;; ============================================================

;; Full risk breakdown for an address.
(define-read-only (get-risk-breakdown (address principal))
  (match (map-get? address-profiles { address: address })
    profile
    (some {
      address:             address,
      composability-score: (get composability-score profile),
      risk-tier:           (get risk-tier profile),
      protocols-used:      (get protocols-used profile),
      total-interactions:  (get total-interactions profile),
      total-volume:        (get total-volume profile),
      total-hops:          (get total-hops profile),
      recent-hops:         (get recent-hops profile),
      first-activity:      (get first-activity profile),
      last-activity:       (get last-activity profile),
      blocks-since-active: (- stacks-block-height (get last-activity profile)),
      last-scored-block:   (get last-scored-block profile)
    })
    none
  )
)

;; Side-by-side risk comparison of two addresses.
(define-read-only (compare-risk (addr-a principal) (addr-b principal))
  (let
    (
      (score-a
        (match (map-get? address-profiles { address: addr-a })
          p (get composability-score p)
          u0
        )
      )
      (score-b
        (match (map-get? address-profiles { address: addr-b })
          p (get composability-score p)
          u0
        )
      )
    )
    {
      addr-a:      addr-a,
      score-a:     score-a,
      addr-b:      addr-b,
      score-b:     score-b,
      higher-risk: (if (>= score-a score-b) addr-a addr-b),
      score-delta: (if (>= score-a score-b) (- score-a score-b) (- score-b score-a))
    }
  )
)

;; Returns true if the address's composability score exceeds the given threshold.
(define-read-only (exceeds-risk-threshold (address principal) (threshold uint))
  (match (map-get? address-profiles { address: address })
    profile (> (get composability-score profile) threshold)
    false
  )
)
