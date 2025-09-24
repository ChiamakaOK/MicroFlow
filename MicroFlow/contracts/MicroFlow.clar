;; MicroFlow - Continuous Micropayments Platform
;; A smart contract for real-time payment streaming on Stacks

;; Constants
(define-constant owner tx-sender)
(define-constant err-owner-access-only (err u200))
(define-constant err-flow-not-found (err u201))
(define-constant err-insufficient-funds (err u202))
(define-constant err-invalid-parameters (err u203))
(define-constant err-flow-inactive (err u204))
(define-constant err-access-denied (err u205))

;; Data Variables
(define-data-var service-fee-rate uint u300) ;; 3% service fee
(define-data-var minimum-flow-value uint u500) ;; Minimum 500 micro-STX per flow

;; Data Maps
(define-map payment-flows
    { flow-id: uint }
    {
        creator: principal,
        beneficiary: principal,
        rate-per-block: uint,
        total-value: uint,
        start-height: uint,
        end-height: uint,
        claimed-amount: uint,
        is-active: bool
    }
)

(define-map account-deposits
    { account: principal }
    { deposit: uint }
)

(define-map flow-id-tracker
    { tracker: bool }
    { next-id: uint }
)

;; Initialize flow ID tracker
(map-set flow-id-tracker { tracker: true } { next-id: u0 })

;; Read-only functions

(define-read-only (get-payment-flow (flow-id uint))
    (map-get? payment-flows { flow-id: flow-id })
)

(define-read-only (get-account-deposit (account principal))
    (default-to u0 (get deposit (map-get? account-deposits { account: account })))
)

(define-read-only (get-service-fee-rate)
    (var-get service-fee-rate)
)

(define-read-only (get-minimum-flow-value)
    (var-get minimum-flow-value)
)

(define-read-only (calculate-claimable (flow-id uint))
    (match (map-get? payment-flows { flow-id: flow-id })
        flow-data
        (let
            (
                (current-height stacks-block-height)
                (start-height (get start-height flow-data))
                (end-height (get end-height flow-data))
                (rate-per-block (get rate-per-block flow-data))
                (claimed-amount (get claimed-amount flow-data))
                (is-active (get is-active flow-data))
            )
            (if (and is-active (>= current-height start-height))
                (let
                    (
                        (elapsed-blocks (if (>= current-height end-height)
                                          (- end-height start-height)
                                          (- current-height start-height)))
                        (total-accrued (* elapsed-blocks rate-per-block))
                    )
                    (if (>= total-accrued claimed-amount)
                        (ok (- total-accrued claimed-amount))
                        (ok u0)
                    )
                )
                (ok u0)
            )
        )
        (err err-flow-not-found)
    )
)

;; Public functions

(define-public (add-deposit (amount uint))
    (let
        (
            (current-deposit (get-account-deposit tx-sender))
        )
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        (map-set account-deposits 
            { account: tx-sender } 
            { deposit: (+ current-deposit amount) }
        )
        (ok true)
    )
)

(define-public (withdraw-deposit (amount uint))
    (let
        (
            (current-deposit (get-account-deposit tx-sender))
        )
        (asserts! (>= current-deposit amount) err-insufficient-funds)
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        (map-set account-deposits 
            { account: tx-sender } 
            { deposit: (- current-deposit amount) }
        )
        (ok true)
    )
)

(define-public (create-payment-flow (beneficiary principal) (rate-per-block uint) (duration uint))
    (let
        (
            (flow-id (+ (default-to u0 (get next-id (map-get? flow-id-tracker { tracker: true }))) u1))
            (total-value (* rate-per-block duration))
            (creator-deposit (get-account-deposit tx-sender))
        )
        ;; Validate parameters
        (asserts! (>= total-value (var-get minimum-flow-value)) err-invalid-parameters)
        (asserts! (> rate-per-block u0) err-invalid-parameters)
        (asserts! (> duration u0) err-invalid-parameters)
        (asserts! (>= creator-deposit total-value) err-insufficient-funds)
        
        ;; Deduct from creator deposit
        (map-set account-deposits 
            { account: tx-sender } 
            { deposit: (- creator-deposit total-value) }
        )
        
        ;; Create payment flow
        (map-set payment-flows
            { flow-id: flow-id }
            {
                creator: tx-sender,
                beneficiary: beneficiary,
                rate-per-block: rate-per-block,
                total-value: total-value,
                start-height: stacks-block-height,
                end-height: (+ stacks-block-height duration),
                claimed-amount: u0,
                is-active: true
            }
        )
        
        ;; Update flow ID tracker
        (map-set flow-id-tracker { tracker: true } { next-id: flow-id })
        
        (ok flow-id)
    )
)

(define-public (claim-from-flow (flow-id uint))
    (match (map-get? payment-flows { flow-id: flow-id })
        flow-data
        (let
            (
                (beneficiary (get beneficiary flow-data))
                (claimable-result (calculate-claimable flow-id))
            )
            (asserts! (is-eq tx-sender beneficiary) err-access-denied)
            (asserts! (get is-active flow-data) err-flow-inactive)
            
            (match claimable-result
                claimable-amount
                (if (> claimable-amount u0)
                    (let
                        (
                            (service-fee (/ (* claimable-amount (var-get service-fee-rate)) u10000))
                            (payout-amount (- claimable-amount service-fee))
                            (current-claimed (get claimed-amount flow-data))
                        )
                        ;; Transfer to beneficiary
                        (try! (as-contract (stx-transfer? payout-amount tx-sender beneficiary)))
                        
                        ;; Transfer service fee to owner
                        (try! (as-contract (stx-transfer? service-fee tx-sender owner)))
                        
                        ;; Update flow claimed amount
                        (map-set payment-flows
                            { flow-id: flow-id }
                            (merge flow-data { claimed-amount: (+ current-claimed claimable-amount) })
                        )
                        
                        (ok payout-amount)
                    )
                    (ok u0)
                )
                error-code
                error-code
            )
        )
        err-flow-not-found
    )
)

(define-public (terminate-flow (flow-id uint))
    (match (map-get? payment-flows { flow-id: flow-id })
        flow-data
        (let
            (
                (creator (get creator flow-data))
                (beneficiary (get beneficiary flow-data))
                (total-value (get total-value flow-data))
                (claimed-amount (get claimed-amount flow-data))
            )
            (asserts! (or (is-eq tx-sender creator) (is-eq tx-sender beneficiary)) err-access-denied)
            (asserts! (get is-active flow-data) err-flow-inactive)
            
            ;; First, allow beneficiary to claim any pending amount
            (match (calculate-claimable flow-id)
                claimable-amount
                (if (> claimable-amount u0)
                    (let
                        (
                            (service-fee (/ (* claimable-amount (var-get service-fee-rate)) u10000))
                            (payout-amount (- claimable-amount service-fee))
                        )
                        (try! (as-contract (stx-transfer? payout-amount tx-sender beneficiary)))
                        (try! (as-contract (stx-transfer? service-fee tx-sender owner)))
                        (map-set payment-flows
                            { flow-id: flow-id }
                            (merge flow-data { claimed-amount: (+ claimed-amount claimable-amount) })
                        )
                        true
                    )
                    true
                )
                error-code
                false
            )
            
            ;; Return remaining balance to creator
            (let
                (
                    (updated-claimed (get claimed-amount (unwrap-panic (map-get? payment-flows { flow-id: flow-id }))))
                    (remaining-balance (- total-value updated-claimed))
                    (creator-deposit (get-account-deposit creator))
                )
                (if (> remaining-balance u0)
                    (map-set account-deposits 
                        { account: creator } 
                        { deposit: (+ creator-deposit remaining-balance) }
                    )
                    true
                )
            )
            
            ;; Mark flow as inactive
            (map-set payment-flows
                { flow-id: flow-id }
                (merge flow-data { is-active: false })
            )
            
            (ok true)
        )
        err-flow-not-found
    )
)

;; Admin functions

(define-public (update-service-fee (new-fee-rate uint))
    (begin
        (asserts! (is-eq tx-sender owner) err-owner-access-only)
        (asserts! (<= new-fee-rate u1500) err-invalid-parameters) ;; Max 15% fee
        (var-set service-fee-rate new-fee-rate)
        (ok true)
    )
)

(define-public (update-minimum-flow-value (new-minimum uint))
    (begin
        (asserts! (is-eq tx-sender owner) err-owner-access-only)
        (var-set minimum-flow-value new-minimum)
        (ok true)
    )
)