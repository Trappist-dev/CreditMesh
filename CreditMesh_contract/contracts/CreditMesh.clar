;; CreditMesh
;; Assesses lending-protocol creditworthiness by weighting repayment history,
;; collateral discipline, and utilization ratios.
;;
;; Score range: 0 - 1000
;;   - Repayment History   : up to 450 points (45%)
;;   - Collateral Discipline: up to 300 points (30%)
;;   - Utilization Ratio   : up to 250 points (25%)

;; ---------------------------------------------------------------------------
;; Constants
;; ---------------------------------------------------------------------------

(define-constant CONTRACT-OWNER tx-sender)

;; Score component maximums
(define-constant MAX-REPAYMENT-SCORE    u450)
(define-constant MAX-COLLATERAL-SCORE  u300)
(define-constant MAX-UTILIZATION-SCORE u250)
(define-constant MAX-TOTAL-SCORE       u1000)

;; Utilization thresholds (basis points, 10000 = 100%)
(define-constant UTIL-EXCELLENT  u2000)  ;; <= 20%  -> full utilization score
(define-constant UTIL-GOOD       u4000)  ;; <= 40%  -> good score
(define-constant UTIL-FAIR       u6000)  ;; <= 60%  -> fair score
(define-constant UTIL-POOR       u8000)  ;; <= 80%  -> poor score
                                         ;; >  80%  -> zero utilization score

;; Collateral thresholds (basis points of required collateral, 10000 = 100%)
;; Values represent how much collateral was maintained relative to requirement
(define-constant COLLAT-EXCELLENT u15000) ;; >= 150% -> full score
(define-constant COLLAT-GOOD      u13000) ;; >= 130%
(define-constant COLLAT-FAIR      u11000) ;; >= 110%
(define-constant COLLAT-POOR      u10000) ;; >= 100% (at minimum)
                                           ;; <  100% -> zero collateral score

;; Repayment grade boundaries (out of total-loans, in basis points)
(define-constant REPAY-PERFECT    u10000) ;; 100% on-time
(define-constant REPAY-EXCELLENT  u9500)  ;; >= 95%
(define-constant REPAY-GOOD       u9000)  ;; >= 90%
(define-constant REPAY-FAIR       u8000)  ;; >= 80%
(define-constant REPAY-POOR       u7000)  ;; >= 70%
                                           ;; <  70% -> zero repayment score

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-ALREADY-REGISTERED    (err u101))
(define-constant ERR-NOT-REGISTERED        (err u102))
(define-constant ERR-INVALID-PARAM         (err u103))
(define-constant ERR-ORACLE-NOT-AUTHORIZED (err u104))
(define-constant ERR-ZERO-DIVISION         (err u105))

;; ---------------------------------------------------------------------------
;; Data maps and vars
;; ---------------------------------------------------------------------------

;; Authorized oracles / reporters that can update borrower records
(define-map authorized-oracles principal bool)

;; Core borrower credit record
(define-map borrower-records principal
  {
    ;; Repayment history
    total-loans        : uint,   ;; lifetime number of loans taken
    on-time-repayments : uint,   ;; number of loans repaid on time
    late-repayments    : uint,   ;; number of loans repaid late
    defaults           : uint,   ;; number of defaults

    ;; Collateral discipline
    ;; Expressed as average collateral ratio maintained (basis points, 10000 = 100%)
    avg-collateral-ratio : uint,
    collateral-samples   : uint, ;; number of observations used for the average

    ;; Utilization ratio
    ;; Expressed as average utilization across all active / historical positions
    ;; (basis points, 10000 = 100%)
    avg-utilization-ratio : uint,
    utilization-samples   : uint,

    ;; Metadata
    registered-at : uint,  ;; stacks block height at registration
    last-updated  : uint   ;; stacks block height of most recent update
  }
)

;; Cached computed score - refreshed on every update
(define-map credit-scores principal
  {
    total-score       : uint,
    repayment-score   : uint,
    collateral-score  : uint,
    utilization-score : uint,
    computed-at       : uint
  }
)

;; ---------------------------------------------------------------------------
;; Private helpers
;; ---------------------------------------------------------------------------

;; Safe integer division returning 0 on divide-by-zero
(define-private (safe-div (numerator uint) (denominator uint))
  (if (is-eq denominator u0)
    u0
    (/ numerator denominator)
  )
)

;; Compute repayment score (0 - MAX-REPAYMENT-SCORE)
;; repayment-rate-bp = on-time-repayments * 10000 / total-loans
(define-private (compute-repayment-score (total-loans uint) (on-time uint))
  (if (is-eq total-loans u0)
    ;; No loan history - neutral starting score (half max)
    (/ MAX-REPAYMENT-SCORE u2)
    (let (
      (rate-bp (safe-div (* on-time u10000) total-loans))
    )
      (if (>= rate-bp REPAY-PERFECT)
        MAX-REPAYMENT-SCORE
        (if (>= rate-bp REPAY-EXCELLENT)
          ;; 95-99.99% -> 391 pts
          (/ (* MAX-REPAYMENT-SCORE u87) u100)
          (if (>= rate-bp REPAY-GOOD)
            ;; 90-94.99% -> 315 pts
            (/ (* MAX-REPAYMENT-SCORE u70) u100)
            (if (>= rate-bp REPAY-FAIR)
              ;; 80-89.99% -> 225 pts
              (/ (* MAX-REPAYMENT-SCORE u50) u100)
              (if (>= rate-bp REPAY-POOR)
                ;; 70-79.99% -> 90 pts
                (/ (* MAX-REPAYMENT-SCORE u20) u100)
                ;; < 70% -> 0
                u0
              )
            )
          )
        )
      )
    )
  )
)

;; Compute collateral discipline score (0 - MAX-COLLATERAL-SCORE)
;; avg-collateral-ratio-bp: average collateral maintained in basis points
(define-private (compute-collateral-score (avg-collateral-ratio-bp uint))
  (if (is-eq avg-collateral-ratio-bp u0)
    ;; No collateral data - neutral starting score (half max)
    (/ MAX-COLLATERAL-SCORE u2)
    (if (>= avg-collateral-ratio-bp COLLAT-EXCELLENT)
      MAX-COLLATERAL-SCORE
      (if (>= avg-collateral-ratio-bp COLLAT-GOOD)
        ;; 130-149.99% -> 240 pts
        (/ (* MAX-COLLATERAL-SCORE u80) u100)
        (if (>= avg-collateral-ratio-bp COLLAT-FAIR)
          ;; 110-129.99% -> 180 pts
          (/ (* MAX-COLLATERAL-SCORE u60) u100)
          (if (>= avg-collateral-ratio-bp COLLAT-POOR)
            ;; 100-109.99% -> 90 pts
            (/ (* MAX-COLLATERAL-SCORE u30) u100)
            ;; < 100% (under-collateralized) -> 0
            u0
          )
        )
      )
    )
  )
)

;; Compute utilization score (0 - MAX-UTILIZATION-SCORE)
;; avg-utilization-bp: average utilization ratio in basis points
(define-private (compute-utilization-score (avg-utilization-bp uint))
  (if (is-eq avg-utilization-bp u0)
    ;; No utilization data - neutral starting score (half max)
    (/ MAX-UTILIZATION-SCORE u2)
    (if (<= avg-utilization-bp UTIL-EXCELLENT)
      MAX-UTILIZATION-SCORE
      (if (<= avg-utilization-bp UTIL-GOOD)
        ;; 20-40% -> 200 pts
        (/ (* MAX-UTILIZATION-SCORE u80) u100)
        (if (<= avg-utilization-bp UTIL-FAIR)
          ;; 40-60% -> 150 pts
          (/ (* MAX-UTILIZATION-SCORE u60) u100)
          (if (<= avg-utilization-bp UTIL-POOR)
            ;; 60-80% -> 75 pts
            (/ (* MAX-UTILIZATION-SCORE u30) u100)
            ;; > 80% -> 0
            u0
          )
        )
      )
    )
  )
)

;; Recalculate and persist score for a borrower from their current record
(define-private (refresh-score (borrower principal))
  (match (map-get? borrower-records borrower)
    record
      (let (
        (rep-score  (compute-repayment-score
                      (get total-loans record)
                      (get on-time-repayments record)))
        (col-score  (compute-collateral-score
                      (get avg-collateral-ratio record)))
        (util-score (compute-utilization-score
                      (get avg-utilization-ratio record)))
        (total      (+ (+ rep-score col-score) util-score))
      )
        (map-set credit-scores borrower
          {
            total-score       : total,
            repayment-score   : rep-score,
            collateral-score  : col-score,
            utilization-score : util-score,
            computed-at       : stacks-block-height
          }
        )
        total
      )
    u0  ;; borrower not found - return 0
  )
)

;; Update a running average given current average, current sample count, and new value.
;; Returns new average in same units as inputs.
(define-private (update-running-avg
  (current-avg   uint)
  (current-count uint)
  (new-value     uint)
)
  (safe-div
    (+ (* current-avg current-count) new-value)
    (+ current-count u1)
  )
)

;; ---------------------------------------------------------------------------
;; Oracle management (owner only)
;; ---------------------------------------------------------------------------

(define-public (add-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set authorized-oracles oracle true)
    (ok true)
  )
)

(define-public (remove-oracle (oracle principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-delete authorized-oracles oracle)
    (ok true)
  )
)

(define-read-only (is-oracle (who principal))
  (default-to false (map-get? authorized-oracles who))
)

;; ---------------------------------------------------------------------------
;; Borrower registration
;; ---------------------------------------------------------------------------

;; A borrower registers themselves, or an oracle/owner registers on their behalf.
(define-public (register-borrower (borrower principal))
  (begin
    (asserts!
      (or
        (is-eq tx-sender borrower)
        (is-eq tx-sender CONTRACT-OWNER)
        (is-oracle tx-sender)
      )
      ERR-NOT-AUTHORIZED
    )
    (asserts! (is-none (map-get? borrower-records borrower)) ERR-ALREADY-REGISTERED)
    (map-set borrower-records borrower
      {
        total-loans           : u0,
        on-time-repayments    : u0,
        late-repayments       : u0,
        defaults              : u0,
        avg-collateral-ratio  : u0,
        collateral-samples    : u0,
        avg-utilization-ratio : u0,
        utilization-samples   : u0,
        registered-at         : stacks-block-height,
        last-updated          : stacks-block-height
      }
    )
    ;; Initialize score at neutral values (half of each component maximum)
    (map-set credit-scores borrower
      {
        total-score       : (+
                              (+
                                (/ MAX-REPAYMENT-SCORE u2)
                                (/ MAX-COLLATERAL-SCORE u2)
                              )
                              (/ MAX-UTILIZATION-SCORE u2)
                            ),
        repayment-score   : (/ MAX-REPAYMENT-SCORE u2),
        collateral-score  : (/ MAX-COLLATERAL-SCORE u2),
        utilization-score : (/ MAX-UTILIZATION-SCORE u2),
        computed-at       : stacks-block-height
      }
    )
    (ok true)
  )
)

;; ---------------------------------------------------------------------------
;; Record a repayment event (oracle / owner only)
;;
;; on-time: true if payment was made on or before the due date
;; ---------------------------------------------------------------------------

(define-public (record-repayment (borrower principal) (on-time bool))
  (begin
    (asserts!
      (or (is-oracle tx-sender) (is-eq tx-sender CONTRACT-OWNER))
      ERR-ORACLE-NOT-AUTHORIZED
    )
    (match (map-get? borrower-records borrower)
      record
        (let (
          (new-total  (+ (get total-loans record) u1))
          (new-ontime (if on-time
                        (+ (get on-time-repayments record) u1)
                        (get on-time-repayments record)))
          (new-late   (if on-time
                        (get late-repayments record)
                        (+ (get late-repayments record) u1)))
          (updated-record
            (merge record
              {
                total-loans        : new-total,
                on-time-repayments : new-ontime,
                late-repayments    : new-late,
                last-updated       : stacks-block-height
              }
            )
          )
        )
          (map-set borrower-records borrower updated-record)
          (ok (refresh-score borrower))
        )
      ERR-NOT-REGISTERED
    )
  )
)

;; ---------------------------------------------------------------------------
;; Record a default event (oracle / owner only)
;; ---------------------------------------------------------------------------

(define-public (record-default (borrower principal))
  (begin
    (asserts!
      (or (is-oracle tx-sender) (is-eq tx-sender CONTRACT-OWNER))
      ERR-ORACLE-NOT-AUTHORIZED
    )
    (match (map-get? borrower-records borrower)
      record
        (let (
          (updated-record
            (merge record
              {
                total-loans  : (+ (get total-loans record) u1),
                defaults     : (+ (get defaults record) u1),
                last-updated : stacks-block-height
              }
            )
          )
        )
          (map-set borrower-records borrower updated-record)
          (ok (refresh-score borrower))
        )
      ERR-NOT-REGISTERED
    )
  )
)

;; ---------------------------------------------------------------------------
;; Update collateral ratio observation (oracle / owner only)
;;
;; collateral-ratio-bp: current collateral ratio in basis points (10000 = 100%)
;; ---------------------------------------------------------------------------

(define-public (update-collateral-ratio (borrower principal) (collateral-ratio-bp uint))
  (begin
    (asserts!
      (or (is-oracle tx-sender) (is-eq tx-sender CONTRACT-OWNER))
      ERR-ORACLE-NOT-AUTHORIZED
    )
    (asserts! (> collateral-ratio-bp u0) ERR-INVALID-PARAM)
    (match (map-get? borrower-records borrower)
      record
        (let (
          (new-avg   (update-running-avg
                       (get avg-collateral-ratio record)
                       (get collateral-samples record)
                       collateral-ratio-bp))
          (new-count (+ (get collateral-samples record) u1))
          (updated-record
            (merge record
              {
                avg-collateral-ratio : new-avg,
                collateral-samples   : new-count,
                last-updated         : stacks-block-height
              }
            )
          )
        )
          (map-set borrower-records borrower updated-record)
          (ok (refresh-score borrower))
        )
      ERR-NOT-REGISTERED
    )
  )
)

;; ---------------------------------------------------------------------------
;; Update utilization ratio observation (oracle / owner only)
;;
;; utilization-bp: current utilization ratio in basis points (10000 = 100%)
;; ---------------------------------------------------------------------------

(define-public (update-utilization-ratio (borrower principal) (utilization-bp uint))
  (begin
    (asserts!
      (or (is-oracle tx-sender) (is-eq tx-sender CONTRACT-OWNER))
      ERR-ORACLE-NOT-AUTHORIZED
    )
    (asserts! (<= utilization-bp u10000) ERR-INVALID-PARAM)
    (match (map-get? borrower-records borrower)
      record
        (let (
          (new-avg   (update-running-avg
                       (get avg-utilization-ratio record)
                       (get utilization-samples record)
                       utilization-bp))
          (new-count (+ (get utilization-samples record) u1))
          (updated-record
            (merge record
              {
                avg-utilization-ratio : new-avg,
                utilization-samples   : new-count,
                last-updated          : stacks-block-height
              }
            )
          )
        )
          (map-set borrower-records borrower updated-record)
          (ok (refresh-score borrower))
        )
      ERR-NOT-REGISTERED
    )
  )
)

;; ---------------------------------------------------------------------------
;; Batch update - push collateral + utilization in one transaction
;; (oracle / owner only)
;; ---------------------------------------------------------------------------

(define-public (batch-update
  (borrower            principal)
  (collateral-ratio-bp uint)
  (utilization-bp      uint)
)
  (begin
    (asserts!
      (or (is-oracle tx-sender) (is-eq tx-sender CONTRACT-OWNER))
      ERR-ORACLE-NOT-AUTHORIZED
    )
    (asserts! (> collateral-ratio-bp u0) ERR-INVALID-PARAM)
    (asserts! (<= utilization-bp u10000) ERR-INVALID-PARAM)
    (match (map-get? borrower-records borrower)
      record
        (let (
          (new-col-avg    (update-running-avg
                            (get avg-collateral-ratio record)
                            (get collateral-samples record)
                            collateral-ratio-bp))
          (new-col-count  (+ (get collateral-samples record) u1))
          (new-util-avg   (update-running-avg
                            (get avg-utilization-ratio record)
                            (get utilization-samples record)
                            utilization-bp))
          (new-util-count (+ (get utilization-samples record) u1))
          (updated-record
            (merge record
              {
                avg-collateral-ratio  : new-col-avg,
                collateral-samples    : new-col-count,
                avg-utilization-ratio : new-util-avg,
                utilization-samples   : new-util-count,
                last-updated          : stacks-block-height
              }
            )
          )
        )
          (map-set borrower-records borrower updated-record)
          (ok (refresh-score borrower))
        )
      ERR-NOT-REGISTERED
    )
  )
)

;; ---------------------------------------------------------------------------
;; Read-only queries
;; ---------------------------------------------------------------------------

;; Get the current total credit score for a borrower (0-1000)
(define-read-only (get-credit-score (borrower principal))
  (match (map-get? credit-scores borrower)
    score (ok (get total-score score))
    ERR-NOT-REGISTERED
  )
)

;; Get the full credit score breakdown
(define-read-only (get-score-breakdown (borrower principal))
  (match (map-get? credit-scores borrower)
    score (ok score)
    ERR-NOT-REGISTERED
  )
)

;; Get the raw borrower record
(define-read-only (get-borrower-record (borrower principal))
  (match (map-get? borrower-records borrower)
    record (ok record)
    ERR-NOT-REGISTERED
  )
)

;; Derive a human-readable credit tier from total score:
;;   Platinum  : 850 - 1000
;;   Gold      : 700 -  849
;;   Silver    : 550 -  699
;;   Bronze    : 400 -  549
;;   Subprime  : 200 -  399
;;   High-Risk :   0 -  199
(define-read-only (get-credit-tier (borrower principal))
  (match (map-get? credit-scores borrower)
    score
      (let ((s (get total-score score)))
        (ok
          (if (>= s u850)
            "Platinum"
            (if (>= s u700)
              "Gold"
              (if (>= s u550)
                "Silver"
                (if (>= s u400)
                  "Bronze"
                  (if (>= s u200)
                    "Subprime"
                    "High-Risk"
                  )
                )
              )
            )
          )
        )
      )
    ERR-NOT-REGISTERED
  )
)

;; Check whether a borrower meets a minimum score threshold
(define-read-only (meets-threshold (borrower principal) (min-score uint))
  (match (map-get? credit-scores borrower)
    score (ok (>= (get total-score score) min-score))
    ERR-NOT-REGISTERED
  )
)

;; Compute a hypothetical score without persisting - useful for pre-loan simulations
(define-read-only (simulate-score
  (total-loans           uint)
  (on-time-repayments    uint)
  (avg-collateral-ratio  uint)
  (avg-utilization-ratio uint)
)
  (let (
    (rep-score  (compute-repayment-score total-loans on-time-repayments))
    (col-score  (compute-collateral-score avg-collateral-ratio))
    (util-score (compute-utilization-score avg-utilization-ratio))
  )
    (ok {
      total-score       : (+ (+ rep-score col-score) util-score),
      repayment-score   : rep-score,
      collateral-score  : col-score,
      utilization-score : util-score
    })
  )
)

;; Get repayment rate in basis points for a borrower (0 - 10000)
(define-read-only (get-repayment-rate-bp (borrower principal))
  (match (map-get? borrower-records borrower)
    record
      (ok
        (safe-div
          (* (get on-time-repayments record) u10000)
          (get total-loans record)
        )
      )
    ERR-NOT-REGISTERED
  )
)
