;; Cross-Chain Payment Infrastructure Smart Contract
;; Uses nonce-based approach with validator consensus

(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_AUTHORIZED (err u1001))
(define-constant ERR_INVALID_AMOUNT (err u1002))
(define-constant ERR_PAYMENT_NOT_FOUND (err u1003))
(define-constant ERR_PAYMENT_EXPIRED (err u1004))
(define-constant ERR_PAYMENT_ALREADY_PROCESSED (err u1005))
(define-constant ERR_INSUFFICIENT_VALIDATORS (err u1006))
(define-constant ERR_INVALID_CHAIN (err u1007))
(define-constant ERR_DUPLICATE_SIGNATURE (err u1008))
(define-constant ERR_INVALID_NONCE (err u1009))

;; Data structures
(define-map payments
    { payment-id: (buff 32) }
    {
        sender: principal,
        recipient: (buff 32), ;; Cross-chain recipient address
        amount: uint,
        source-chain: (string-ascii 32),
        destination-chain: (string-ascii 32),
        nonce: uint,
        created-at: uint, ;; Using stacks-block-height as timestamp alternative
        expiry: uint,
        status: (string-ascii 20), ;; "pending", "completed", "expired", "cancelled"
        validator-confirmations: uint,
        required-confirmations: uint
    }
)

(define-map validators
    { validator: principal }
    {
        active: bool,
        stake: uint,
        total-validations: uint,
        last-validation: uint
    }
)

(define-map validator-signatures
    { payment-id: (buff 32), validator: principal }
    {
        signature: (buff 65),
        timestamp: uint,
        chain-proof: (buff 256)
    }
)

(define-map chain-configs
    { chain-name: (string-ascii 32) }
    {
        active: bool,
        min-confirmations: uint,
        fee-rate: uint, ;; Fee in basis points (1/10000)
        bridge-address: (buff 32)
    }
)

(define-map user-nonces
    { user: principal }
    { nonce: uint }
)

;; Data variables
(define-data-var contract-owner principal CONTRACT_OWNER)
(define-data-var min-validator-stake uint u1000000) ;; 1 STX minimum stake
(define-data-var total-validators uint u0)
(define-data-var payment-counter uint u0)
(define-data-var protocol-fee uint u100) ;; 1% in basis points
(define-data-var fee-collector principal CONTRACT_OWNER)

;; Admin functions
(define-public (set-contract-owner (new-owner principal))
    (begin
        (asserts! (is-eq tx-sender (var-get contract-owner)) ERR_NOT_AUTHORIZED)
        (var-set contract-owner new-owner)
        (ok true)
    )
)

(define-public (add-validator (validator principal) (stake uint))
    (begin
        (asserts! (is-eq tx-sender (var-get contract-owner)) ERR_NOT_AUTHORIZED)
        (asserts! (>= stake (var-get min-validator-stake)) ERR_INVALID_AMOUNT)
        (map-set validators
            { validator: validator }
            {
                active: true,
                stake: stake,
                total-validations: u0,
                last-validation: u0
            }
        )
        (var-set total-validators (+ (var-get total-validators) u1))
        (ok true)
    )
)

(define-public (configure-chain 
    (chain-name (string-ascii 32))
    (min-confirmations uint)
    (fee-rate uint)
    (bridge-address (buff 32)))
    (begin
        (asserts! (is-eq tx-sender (var-get contract-owner)) ERR_NOT_AUTHORIZED)
        (map-set chain-configs
            { chain-name: chain-name }
            {
                active: true,
                min-confirmations: min-confirmations,
                fee-rate: fee-rate,
                bridge-address: bridge-address
            }
        )
        (ok true)
    )
)

;; Helper functions
(define-private (get-user-nonce (user principal))
    (default-to u0 (get nonce (map-get? user-nonces { user: user })))
)

(define-private (increment-user-nonce (user principal))
    (let ((current-nonce (get-user-nonce user)))
        (map-set user-nonces
            { user: user }
            { nonce: (+ current-nonce u1) }
        )
        (+ current-nonce u1)
    )
)

(define-private (calculate-payment-id 
    (sender principal)
    (recipient (buff 32))
    (amount uint)
    (nonce uint))
    (keccak256 (concat 
        (unwrap-panic (to-consensus-buff? sender))
        (concat recipient 
            (concat (unwrap-panic (to-consensus-buff? amount))
                (unwrap-panic (to-consensus-buff? nonce))))))
)

(define-private (calculate-fee (amount uint) (fee-rate uint))
    (/ (* amount fee-rate) u10000)
)

(define-private (is-chain-supported (chain-name (string-ascii 32)))
    (is-some (map-get? chain-configs { chain-name: chain-name }))
)

;; Core payment functions
(define-public (initiate-cross-chain-payment
    (recipient (buff 32))
    (amount uint)
    (destination-chain (string-ascii 32))
    (expiry-blocks uint))
    (let (
        (sender tx-sender)
        (user-nonce (increment-user-nonce sender))
        (payment-id (calculate-payment-id sender recipient amount user-nonce))
        (current-block stacks-block-height)
        (chain-config (unwrap! (map-get? chain-configs { chain-name: destination-chain }) ERR_INVALID_CHAIN))
        (required-confirmations (get min-confirmations chain-config))
        (protocol-fee-amount (calculate-fee amount (var-get protocol-fee)))
        (total-amount (+ amount protocol-fee-amount))
    )
        (asserts! (> amount u0) ERR_INVALID_AMOUNT)
        (asserts! (get active chain-config) ERR_INVALID_CHAIN)
        
        ;; Transfer payment amount + fee to contract
        (try! (stx-transfer? total-amount sender (as-contract tx-sender)))
        
        ;; Store payment details
        (map-set payments
            { payment-id: payment-id }
            {
                sender: sender,
                recipient: recipient,
                amount: amount,
                source-chain: "stacks",
                destination-chain: destination-chain,
                nonce: user-nonce,
                created-at: current-block,
                expiry: (+ current-block expiry-blocks),
                status: "pending",
                validator-confirmations: u0,
                required-confirmations: required-confirmations
            }
        )
        
        ;; Transfer protocol fee to fee collector
        (try! (as-contract (stx-transfer? protocol-fee-amount tx-sender (var-get fee-collector))))
        
        (var-set payment-counter (+ (var-get payment-counter) u1))
        (ok payment-id)
    )
)

(define-public (validate-cross-chain-payment
    (payment-id (buff 32))
    (signature (buff 65))
    (chain-proof (buff 256)))
    (let (
        (payment (unwrap! (map-get? payments { payment-id: payment-id }) ERR_PAYMENT_NOT_FOUND))
        (validator-info (unwrap! (map-get? validators { validator: tx-sender }) ERR_NOT_AUTHORIZED))
        (current-block stacks-block-height)
    )
        (asserts! (get active validator-info) ERR_NOT_AUTHORIZED)
        (asserts! (is-eq (get status payment) "pending") ERR_PAYMENT_ALREADY_PROCESSED)
        (asserts! (< current-block (get expiry payment)) ERR_PAYMENT_EXPIRED)
        
        ;; Check if validator already signed
        (asserts! (is-none (map-get? validator-signatures 
            { payment-id: payment-id, validator: tx-sender })) ERR_DUPLICATE_SIGNATURE)
        
        ;; Store validator signature
        (map-set validator-signatures
            { payment-id: payment-id, validator: tx-sender }
            {
                signature: signature,
                timestamp: current-block,
                chain-proof: chain-proof
            }
        )
        
        ;; Update payment confirmations
        (let ((new-confirmations (+ (get validator-confirmations payment) u1)))
            (map-set payments
                { payment-id: payment-id }
                (merge payment { validator-confirmations: new-confirmations })
            )
            
            ;; Check if enough confirmations reached
            (if (>= new-confirmations (get required-confirmations payment))
                (begin
                    (map-set payments
                        { payment-id: payment-id }
                        (merge payment { 
                            status: "completed",
                            validator-confirmations: new-confirmations 
                        })
                    )
                    (ok "payment-completed")
                )
                (ok "validation-recorded")
            )
        )
    )
)

(define-public (claim-refund (payment-id (buff 32)))
    (let (
        (payment (unwrap! (map-get? payments { payment-id: payment-id }) ERR_PAYMENT_NOT_FOUND))
        (current-block stacks-block-height)
    )
        (asserts! (is-eq tx-sender (get sender payment)) ERR_NOT_AUTHORIZED)
        (asserts! (is-eq (get status payment) "pending") ERR_PAYMENT_ALREADY_PROCESSED)
        (asserts! (>= current-block (get expiry payment)) ERR_PAYMENT_EXPIRED)
        
        ;; Update payment status
        (map-set payments
            { payment-id: payment-id }
            (merge payment { status: "expired" })
        )
        
        ;; Refund the payment amount (not the fee)
        (try! (as-contract (stx-transfer? (get amount payment) tx-sender (get sender payment))))
        (ok true)
    )
)

(define-public (cancel-payment (payment-id (buff 32)))
    (let (
        (payment (unwrap! (map-get? payments { payment-id: payment-id }) ERR_PAYMENT_NOT_FOUND))
    )
        (asserts! (is-eq tx-sender (get sender payment)) ERR_NOT_AUTHORIZED)
        (asserts! (is-eq (get status payment) "pending") ERR_PAYMENT_ALREADY_PROCESSED)
        (asserts! (is-eq (get validator-confirmations payment) u0) ERR_PAYMENT_ALREADY_PROCESSED)
        
        ;; Update payment status
        (map-set payments
            { payment-id: payment-id }
            (merge payment { status: "cancelled" })
        )
        
        ;; Refund the payment amount (protocol keeps the fee for processing)
        (try! (as-contract (stx-transfer? (get amount payment) tx-sender (get sender payment))))
        (ok true)
    )
)

;; Query functions
(define-read-only (get-payment (payment-id (buff 32)))
    (map-get? payments { payment-id: payment-id })
)

(define-read-only (get-validator-info (validator principal))
    (map-get? validators { validator: validator })
)

(define-read-only (get-chain-config (chain-name (string-ascii 32)))
    (map-get? chain-configs { chain-name: chain-name })
)

(define-read-only (get-user-payment-nonce (user principal))
    (get-user-nonce user)
)

(define-read-only (get-validator-signature (payment-id (buff 32)) (validator principal))
    (map-get? validator-signatures { payment-id: payment-id, validator: validator })
)

(define-read-only (get-contract-stats)
    {
        total-validators: (var-get total-validators),
        payment-counter: (var-get payment-counter),
        protocol-fee: (var-get protocol-fee),
        min-validator-stake: (var-get min-validator-stake)
    }
)

;; Events (using print for event logging)
(define-private (emit-payment-initiated (payment-id (buff 32)) (sender principal) (amount uint))
    (print {
        event: "payment-initiated",
        payment-id: payment-id,
        sender: sender,
        amount: amount,
        block: stacks-block-height
    })
)

(define-private (emit-payment-validated (payment-id (buff 32)) (validator principal))
    (print {
        event: "payment-validated", 
        payment-id: payment-id,
        validator: validator,
        block: stacks-block-height
    })
)

(define-private (emit-payment-completed (payment-id (buff 32)))
    (print {
        event: "payment-completed",
        payment-id: payment-id,
        block: stacks-block-height
    })
)