-- ============================================================================
-- SettleX Migration: 20261218000000_settlement_debt_cap_and_server_only.sql
-- Issue #348: Cap settlement amount at what is owed and restrict recording to
-- the verified server route (service_role).
-- ============================================================================

DROP FUNCTION IF EXISTS public.record_trip_settlement(UUID, TEXT, TEXT, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.record_trip_settlement(
    p_trip_id UUID,
    p_from_member_id TEXT,
    p_to_member_id TEXT,
    p_amount TEXT,
    p_tx_hash TEXT,
    p_caller_wallet TEXT DEFAULT NULL
)
RETURNS SETOF public.trip_settlements
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_caller_wallet TEXT;
    v_trip public.trips%ROWTYPE;
    v_from_wallet TEXT;
    v_to_wallet TEXT;
    v_amount_stroops BIGINT;
    v_from_balance BIGINT;
    v_to_balance BIGINT;
    v_max_owed_stroops BIGINT;
BEGIN
    v_caller_wallet := public.settlex_wallet();
    IF v_caller_wallet IS NULL THEN
        IF (
            pg_catalog.current_user = 'service_role'
            OR COALESCE(
                NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
                ''
            ) = 'service_role'
        ) AND NULLIF(p_caller_wallet, '') IS NOT NULL THEN
            v_caller_wallet := p_caller_wallet;
        ELSE
            RAISE EXCEPTION 'Not authenticated';
        END IF;
    END IF;

    IF p_tx_hash IS NULL OR NOT (p_tx_hash ~ '^[0-9a-f]{64}$') THEN
        RAISE EXCEPTION 'Valid transaction hash is required to record a settlement';
    END IF;

    IF p_amount IS NULL
       OR NOT (p_amount ~ '^[0-9]{1,9}(\.[0-9]{1,7})?$')
       OR p_amount::NUMERIC <= 0
       OR p_amount::NUMERIC > 100000000 THEN
        RAISE EXCEPTION 'Settlement amount is invalid';
    END IF;
    v_amount_stroops := pg_catalog.round(p_amount::NUMERIC * 10000000)::BIGINT;

    IF p_from_member_id IS NULL OR p_to_member_id IS NULL
       OR p_from_member_id = p_to_member_id THEN
        RAISE EXCEPTION 'A settlement needs two different members';
    END IF;

    -- One Stellar transaction records exactly one settlement, and can never
    -- also count as a share payment.
    IF EXISTS (SELECT 1 FROM public.trip_settlements WHERE tx_hash = p_tx_hash) THEN
        RAISE EXCEPTION 'Settlement already recorded for this transaction';
    END IF;
    IF EXISTS (SELECT 1 FROM public.payments WHERE tx_hash = p_tx_hash) THEN
        RAISE EXCEPTION 'Transaction hash already used on another payment';
    END IF;

    -- Lock the trip row exclusively so concurrent settlement writes cannot race
    -- past the outstanding debt cap.
    SELECT * INTO v_trip FROM public.trips WHERE id = p_trip_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Trip not found';
    END IF;

    IF NOT (
        v_caller_wallet = v_trip.created_by_wallet
        OR (
            v_caller_wallet = ANY(v_trip.member_wallets)
            AND v_caller_wallet = ANY(v_trip.accepted_wallets)
        )
    ) THEN
        RAISE EXCEPTION 'Accept the trip invitation before recording a settlement';
    END IF;

    IF v_trip.settled THEN
        RAISE EXCEPTION 'Trip is already settled';
    END IF;

    SELECT m->>'walletAddress' INTO v_from_wallet
    FROM pg_catalog.jsonb_array_elements(v_trip.members) AS m
    WHERE m->>'id' = p_from_member_id;

    SELECT m->>'walletAddress' INTO v_to_wallet
    FROM pg_catalog.jsonb_array_elements(v_trip.members) AS m
    WHERE m->>'id' = p_to_member_id;

    IF v_from_wallet IS NULL OR v_from_wallet = ''
       OR v_to_wallet IS NULL OR v_to_wallet = '' THEN
        RAISE EXCEPTION 'Both settlement members must belong to the trip and have a wallet';
    END IF;

    -- Only the sender records their own transfer.
    IF v_from_wallet <> v_caller_wallet THEN
        RAISE EXCEPTION 'Only the sender can record this settlement';
    END IF;

    -- Compute each party's net balance in stroops across unpaid trip shares
    -- and prior settlements (positive = is owed, negative = owes).
    WITH trip_expense_rows AS (
        SELECT e.id, e.paid_by_member_id, e.members, e.shares
        FROM public.expenses e
        WHERE e.id::TEXT = ANY(v_trip.expense_ids)
           OR EXISTS (
               SELECT 1
               FROM public.trip_expenses te
               WHERE te.trip_id = p_trip_id
                 AND te.expense_id = e.id
           )
    ),
    open_debts AS (
        SELECT
            COALESCE(
                NULLIF(s->>'walletAddress', ''),
                (
                    SELECT NULLIF(m->>'walletAddress', '')
                    FROM pg_catalog.jsonb_array_elements(e.members) AS m
                    WHERE m->>'id' = s->>'memberId'
                    LIMIT 1
                )
            ) AS debtor_wallet,
            s->>'memberId' AS debtor_member_id,
            (
                SELECT NULLIF(m->>'walletAddress', '')
                FROM pg_catalog.jsonb_array_elements(e.members) AS m
                WHERE m->>'id' = e.paid_by_member_id
                LIMIT 1
            ) AS creditor_wallet,
            e.paid_by_member_id AS creditor_member_id,
            pg_catalog.round((s->>'amount')::NUMERIC * 10000000)::BIGINT AS stroops
        FROM trip_expense_rows e,
             pg_catalog.jsonb_array_elements(e.shares) AS s
        WHERE s->>'memberId' <> e.paid_by_member_id
          AND COALESCE((s->>'paid')::BOOLEAN, false) = false
    ),
    share_deltas AS (
        SELECT
            COALESCE(
                pg_catalog.sum(
                    CASE
                        WHEN (creditor_wallet = v_from_wallet OR (creditor_wallet IS NULL AND creditor_member_id = p_from_member_id))
                         AND NOT (debtor_wallet = v_from_wallet OR (debtor_wallet IS NULL AND debtor_member_id = p_from_member_id))
                        THEN stroops
                        WHEN (debtor_wallet = v_from_wallet OR (debtor_wallet IS NULL AND debtor_member_id = p_from_member_id))
                         AND NOT (creditor_wallet = v_from_wallet OR (creditor_wallet IS NULL AND creditor_member_id = p_from_member_id))
                        THEN -stroops
                        ELSE 0
                    END
                ),
                0
            )::BIGINT AS from_share_bal,
            COALESCE(
                pg_catalog.sum(
                    CASE
                        WHEN (creditor_wallet = v_to_wallet OR (creditor_wallet IS NULL AND creditor_member_id = p_to_member_id))
                         AND NOT (debtor_wallet = v_to_wallet OR (debtor_wallet IS NULL AND debtor_member_id = p_to_member_id))
                        THEN stroops
                        WHEN (debtor_wallet = v_to_wallet OR (debtor_wallet IS NULL AND debtor_member_id = p_to_member_id))
                         AND NOT (creditor_wallet = v_to_wallet OR (creditor_wallet IS NULL AND creditor_member_id = p_to_member_id))
                        THEN -stroops
                        ELSE 0
                    END
                ),
                0
            )::BIGINT AS to_share_bal
        FROM open_debts
    ),
    settlement_deltas AS (
        SELECT
            COALESCE(
                pg_catalog.sum(
                    CASE
                        WHEN from_wallet = v_from_wallet OR from_member_id = p_from_member_id THEN pg_catalog.round(amount::NUMERIC * 10000000)::BIGINT
                        WHEN to_wallet = v_from_wallet OR to_member_id = p_from_member_id THEN -pg_catalog.round(amount::NUMERIC * 10000000)::BIGINT
                        ELSE 0
                    END
                ),
                0
            )::BIGINT AS from_settle_bal,
            COALESCE(
                pg_catalog.sum(
                    CASE
                        WHEN from_wallet = v_to_wallet OR from_member_id = p_to_member_id THEN pg_catalog.round(amount::NUMERIC * 10000000)::BIGINT
                        WHEN to_wallet = v_to_wallet OR to_member_id = p_to_member_id THEN -pg_catalog.round(amount::NUMERIC * 10000000)::BIGINT
                        ELSE 0
                    END
                ),
                0
            )::BIGINT AS to_settle_bal
        FROM public.trip_settlements
        WHERE trip_id = p_trip_id
    )
    SELECT
        (sd.from_share_bal + st.from_settle_bal)::BIGINT,
        (sd.to_share_bal + st.to_settle_bal)::BIGINT
    INTO v_from_balance, v_to_balance
    FROM share_deltas sd, settlement_deltas st;

    IF v_from_balance >= 0 THEN
        RAISE EXCEPTION 'Sender has no outstanding debt to settle in this trip';
    END IF;

    IF v_to_balance <= 0 THEN
        RAISE EXCEPTION 'Recipient is not owed any balance in this trip';
    END IF;

    v_max_owed_stroops := LEAST(-v_from_balance, v_to_balance);
    IF v_amount_stroops > v_max_owed_stroops THEN
        RAISE EXCEPTION 'Settlement amount exceeds the outstanding debt';
    END IF;

    RETURN QUERY
    INSERT INTO public.trip_settlements (
        trip_id, from_member_id, to_member_id, from_wallet, to_wallet, amount, tx_hash
    )
    VALUES (
        p_trip_id, p_from_member_id, p_to_member_id, v_from_wallet, v_to_wallet, p_amount, p_tx_hash
    )
    RETURNING *;
END;
$$;

REVOKE ALL ON FUNCTION public.record_trip_settlement(UUID, TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_trip_settlement(UUID, TEXT, TEXT, TEXT, TEXT, TEXT) TO service_role;
