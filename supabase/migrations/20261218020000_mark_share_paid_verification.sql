-- ============================================================================
-- SettleX Migration: 20261218020000_mark_share_paid_verification.sql
-- Issue #350: Direct mark_share_paid() calls without Horizon verification only
-- record an unverified claim (paid = false, claimed = true, verified = false).
-- Verified paid shares are written exclusively through mark_share_paid_verified()
-- by the /api/payment/mark-paid server route after Horizon confirmation.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.assert_valid_expense_payload(
    p_total_amount TEXT,
    p_currency TEXT,
    p_split_mode TEXT,
    p_paid_by_member_id TEXT,
    p_members JSONB,
    p_shares JSONB,
    p_created_by_wallet TEXT,
    p_member_wallets TEXT[],
    p_allow_paid BOOLEAN DEFAULT false
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_total_stroops BIGINT;
    v_member_count INTEGER;
    v_expected_wallets TEXT[];
BEGIN
    IF p_currency <> 'XLM' OR p_split_mode NOT IN ('equal', 'custom') THEN
        RAISE EXCEPTION 'Invalid expense currency or split mode';
    END IF;

    IF p_total_amount IS NULL
       OR NOT (p_total_amount ~ '^(0|[1-9][0-9]*)(\.[0-9]{1,7})?$')
       OR p_total_amount::NUMERIC <= 0
       OR p_total_amount::NUMERIC > 100000000 THEN
        RAISE EXCEPTION 'total_amount must be a positive XLM amount with at most 7 decimals';
    END IF;
    v_total_stroops := (p_total_amount::NUMERIC * 10000000)::BIGINT;

    IF pg_catalog.jsonb_typeof(p_members) <> 'array'
       OR pg_catalog.jsonb_typeof(p_shares) <> 'array' THEN
        RAISE EXCEPTION 'members and shares must be JSON arrays';
    END IF;

    v_member_count := pg_catalog.jsonb_array_length(p_members);
    IF v_member_count < 2 THEN
        RAISE EXCEPTION 'An expense requires at least two members';
    END IF;
    IF v_member_count > 50 THEN
        RAISE EXCEPTION 'An expense supports at most 50 members';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_array_elements(p_members) AS m
        WHERE COALESCE(m->>'id', '') = ''
           OR COALESCE(m->>'name', '') = ''
           OR pg_catalog.char_length(m->>'name') > 50
           OR COALESCE(m->>'walletAddress', '') !~ '^G[A-Z2-7]{55}$'
    ) OR (
        SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT m->>'id')
        FROM pg_catalog.jsonb_array_elements(p_members) AS m
    ) OR (
        SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT m->>'walletAddress')
        FROM pg_catalog.jsonb_array_elements(p_members) AS m
    ) THEN
        RAISE EXCEPTION 'Expense members require unique ids, names, and valid Stellar wallets';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_array_elements(p_members) AS m
        WHERE m->>'walletAddress' = p_created_by_wallet
    ) THEN
        RAISE EXCEPTION 'The authenticated creator must be an expense member';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_array_elements(p_members) AS m
        WHERE m->>'id' = p_paid_by_member_id
    ) THEN
        RAISE EXCEPTION 'The expense payer must be a member';
    END IF;

    SELECT COALESCE(
        pg_catalog.array_agg(wallet ORDER BY wallet),
        ARRAY[]::TEXT[]
    )
    INTO v_expected_wallets
    FROM (
        SELECT DISTINCT m->>'walletAddress' AS wallet
        FROM pg_catalog.jsonb_array_elements(p_members) AS m
    ) AS wallets;

    IF p_member_wallets IS NULL
       OR pg_catalog.cardinality(p_member_wallets) <> pg_catalog.cardinality(v_expected_wallets)
       OR NOT (p_member_wallets @> v_expected_wallets AND v_expected_wallets @> p_member_wallets) THEN
        RAISE EXCEPTION 'member_wallets must exactly match expense members';
    END IF;

    IF pg_catalog.jsonb_array_length(p_shares) <> v_member_count - 1 THEN
        RAISE EXCEPTION 'Every non-payer must have exactly one expense share';
    END IF;

    IF p_allow_paid THEN
        IF EXISTS (
            SELECT 1
            FROM pg_catalog.jsonb_array_elements(p_shares) AS s
            WHERE (COALESCE((s->>'paid')::boolean, false) = true OR COALESCE((s->>'claimed')::boolean, false) = true)
              AND (s->>'txHash' IS NULL OR s->>'txHash' !~ '^[0-9a-f]{64}$')
        ) THEN
            RAISE EXCEPTION 'Valid transaction hash is required when marking share as paid';
        END IF;

        IF EXISTS (
            SELECT 1
            FROM pg_catalog.jsonb_array_elements(p_shares) AS s
            WHERE (COALESCE((s->>'paid')::boolean, false) = false)
              AND COALESCE((s->>'claimed')::boolean, false) = false
              AND NULLIF(s->>'txHash', '') IS NOT NULL
        ) THEN
            RAISE EXCEPTION 'Shares must be unique, unpaid, transaction-free, and match non-payer members';
        END IF;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_array_elements(p_shares) AS s
        WHERE COALESCE(s->>'memberId', '') = ''
           OR COALESCE(s->>'name', '') = ''
           OR pg_catalog.char_length(s->>'name') > 50
           OR s->>'memberId' = p_paid_by_member_id
           OR NOT (s ? 'paid')
           OR pg_catalog.jsonb_typeof(s->'paid') <> 'boolean'
           OR (NOT p_allow_paid AND ((s->>'paid')::BOOLEAN OR COALESCE((s->>'claimed')::BOOLEAN, false) OR NULLIF(s->>'txHash', '') IS NOT NULL))
           OR COALESCE(s->>'amount', '') !~ '^(0|[1-9][0-9]*)(\.[0-9]{1,7})?$'
           OR NOT EXISTS (
                SELECT 1
                FROM pg_catalog.jsonb_array_elements(p_members) AS m
                WHERE m->>'id' = s->>'memberId'
                  AND m->>'name' = s->>'name'
                  AND m->>'walletAddress' = s->>'walletAddress'
           )
    ) OR (
        SELECT pg_catalog.count(*) <> pg_catalog.count(DISTINCT s->>'memberId')
        FROM pg_catalog.jsonb_array_elements(p_shares) AS s
    ) THEN
        RAISE EXCEPTION 'Shares must be unique, unpaid, transaction-free, and match non-payer members';
    END IF;

    IF p_split_mode = 'custom' AND EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_array_elements(p_members) AS m
        WHERE COALESCE(m->>'weight', '') !~ '^[1-9][0-9]{0,3}$'
           OR (m->>'weight')::INTEGER > 1000
    ) THEN
        RAISE EXCEPTION 'Custom split weights must be integers from 1 to 1000';
    END IF;

    IF EXISTS (
        WITH member_weights AS (
            SELECT
                m,
                ordinality,
                CASE
                    WHEN p_split_mode = 'custom' THEN (m->>'weight')::BIGINT
                    ELSE 1::BIGINT
                END AS weight
            FROM pg_catalog.jsonb_array_elements(p_members) WITH ORDINALITY AS members(m, ordinality)
        ),
        allocations AS (
            SELECT
                m,
                ordinality,
                weight,
                pg_catalog.sum(weight) OVER () AS total_weight
            FROM member_weights
        ),
        bases AS (
            SELECT
                m,
                ordinality,
                (v_total_stroops * weight) / total_weight AS base_stroops,
                (v_total_stroops * weight) % total_weight AS remainder
            FROM allocations
        ),
        ranked AS (
            SELECT
                m,
                base_stroops,
                pg_catalog.row_number() OVER (ORDER BY remainder DESC, ordinality) AS remainder_rank,
                v_total_stroops - pg_catalog.sum(base_stroops) OVER () AS leftover
            FROM bases
        )
        SELECT 1
        FROM ranked AS expected
        JOIN LATERAL (
            SELECT s
            FROM pg_catalog.jsonb_array_elements(p_shares) AS s
            WHERE s->>'memberId' = expected.m->>'id'
        ) AS actual ON true
        WHERE expected.m->>'id' <> p_paid_by_member_id
          AND ((actual.s->>'amount')::NUMERIC * 10000000)::BIGINT
              <> expected.base_stroops
                 + CASE WHEN expected.remainder_rank <= expected.leftover THEN 1 ELSE 0 END
    ) THEN
        RAISE EXCEPTION 'Share amounts do not reconcile to total_amount';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_share_paid(
    p_expense_id UUID,
    p_member_id TEXT,
    p_tx_hash TEXT
)
RETURNS SETOF public.expenses
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller_wallet TEXT;
    v_creator_wallet TEXT;
    v_current_shares JSONB;
    v_current_members JSONB;
    v_accepted_wallets TEXT[];
    v_updated_shares JSONB;
    v_settled BOOLEAN;
    v_target_wallet TEXT;
    v_is_authorized BOOLEAN := false;
    v_is_manual BOOLEAN := false;
    v_target_found BOOLEAN := false;
    v_share_elem JSONB;
    v_share_is_paid BOOLEAN := false;
BEGIN
    v_caller_wallet := public.settlex_wallet();
    IF v_caller_wallet IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    IF p_tx_hash IS NULL OR NOT (p_tx_hash ~ '^[0-9a-f]{64}$') THEN
        RAISE EXCEPTION 'Valid transaction hash is required to mark a share as paid';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.payments WHERE tx_hash = p_tx_hash
    ) THEN
        RAISE EXCEPTION 'Transaction hash already used on another payment';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.expenses e, jsonb_array_elements(e.shares) AS s
        WHERE (e.id <> p_expense_id OR s->>'memberId' <> p_member_id)
        AND s->>'txHash' = p_tx_hash
    ) THEN
        RAISE EXCEPTION 'Transaction hash already used on another payment';
    END IF;

    SELECT shares, members, created_by_wallet, accepted_wallets
    INTO v_current_shares, v_current_members, v_creator_wallet, v_accepted_wallets
    FROM public.expenses
    WHERE id = p_expense_id
    FOR UPDATE;

    IF v_current_shares IS NULL THEN
        RAISE EXCEPTION 'Expense not found';
    END IF;

    IF v_caller_wallet <> v_creator_wallet
       AND NOT (v_caller_wallet = ANY(v_accepted_wallets))
       AND NOT EXISTS (
           SELECT 1 FROM public.trips t
           WHERE p_expense_id::TEXT = ANY(t.expense_ids)
             AND (
                 v_caller_wallet = t.created_by_wallet
                 OR (
                     v_caller_wallet = ANY(t.member_wallets)
                     AND v_caller_wallet = ANY(t.accepted_wallets)
                 )
             )
       ) THEN
        RAISE EXCEPTION 'Accept the expense invitation before recording a payment';
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_current_shares) AS s
        WHERE s->>'memberId' != p_member_id
        AND s->>'txHash' = p_tx_hash
    ) THEN
        RAISE EXCEPTION 'Transaction hash already used on another share';
    END IF;

    FOR v_share_elem IN SELECT * FROM jsonb_array_elements(v_current_shares) LOOP
        IF v_share_elem->>'memberId' = p_member_id THEN
            v_target_found := true;
            v_share_is_paid := COALESCE((v_share_elem->>'paid')::boolean, false);
            v_target_wallet := v_share_elem->>'walletAddress';

            IF v_share_is_paid
               OR COALESCE((v_share_elem->>'claimed')::boolean, false)
               OR ((v_share_elem->>'txHash') IS NOT NULL AND (v_share_elem->>'txHash') <> '') THEN
                RAISE EXCEPTION 'Share is already marked as paid';
            END IF;

            IF v_target_wallet IS NULL OR v_target_wallet = '' THEN
                SELECT m->>'walletAddress' INTO v_target_wallet
                FROM jsonb_array_elements(v_current_members) AS m
                WHERE m->>'id' = p_member_id;
            END IF;

            IF v_target_wallet = v_caller_wallet THEN
                v_is_authorized := true;
            END IF;
        END IF;
    END LOOP;

    IF NOT v_target_found THEN
        RAISE EXCEPTION 'Member share not found in expense';
    END IF;

    IF v_caller_wallet = v_creator_wallet THEN
        v_is_authorized := true;
        IF v_target_wallet IS NULL OR v_caller_wallet <> v_target_wallet THEN
            v_is_manual := true;
        END IF;
    END IF;

    IF NOT v_is_authorized THEN
        RAISE EXCEPTION 'Not authorized to mark this share as paid';
    END IF;

    PERFORM set_config('settlex.via_rpc', 'on', true);

    SELECT
        pg_catalog.jsonb_agg(
            CASE
                WHEN elem->>'memberId' = p_member_id THEN
                    pg_catalog.jsonb_set(
                        pg_catalog.jsonb_set(
                            pg_catalog.jsonb_set(
                                pg_catalog.jsonb_set(
                                    pg_catalog.jsonb_set(
                                        pg_catalog.jsonb_set(
                                            pg_catalog.jsonb_set(elem, '{paid}', 'false'::jsonb),
                                            '{claimed}',
                                            'true'::jsonb
                                        ),
                                        '{verified}',
                                        'false'::jsonb
                                    ),
                                    '{txHash}',
                                    pg_catalog.to_jsonb(p_tx_hash)
                                ),
                                '{paidBy}',
                                pg_catalog.to_jsonb(v_caller_wallet)
                            ),
                            '{markedAt}',
                            pg_catalog.to_jsonb(pg_catalog.to_char(pg_catalog.now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
                        ),
                        '{manual}',
                        pg_catalog.to_jsonb(v_is_manual)
                    )
                ELSE elem
            END
        ),
        pg_catalog.bool_and(
            CASE
                WHEN elem->>'memberId' = p_member_id THEN false
                ELSE COALESCE((elem->>'paid')::boolean, false)
            END
        )
    INTO v_updated_shares, v_settled
    FROM pg_catalog.jsonb_array_elements(v_current_shares) AS elem;

    RETURN QUERY
    UPDATE public.expenses
    SET
        shares = v_updated_shares,
        settled = COALESCE(v_settled, false),
        version = COALESCE(version, 0) + 1,
        updated_at = pg_catalog.now()
    WHERE id = p_expense_id
    RETURNING *;

    INSERT INTO public.payments (tx_hash, expense_id, member_id, paid_by_wallet, manual)
    VALUES (p_tx_hash, p_expense_id, p_member_id, v_caller_wallet, v_is_manual);
END;
$$;

REVOKE ALL ON FUNCTION public.mark_share_paid(UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_share_paid(UUID, TEXT, TEXT) TO authenticated;

CREATE OR REPLACE FUNCTION public.mark_share_paid_verified(
    p_expense_id UUID,
    p_member_id TEXT,
    p_tx_hash TEXT,
    p_caller_wallet TEXT
)
RETURNS SETOF public.expenses
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_caller_wallet TEXT;
    v_creator_wallet TEXT;
    v_current_shares JSONB;
    v_current_members JSONB;
    v_accepted_wallets TEXT[];
    v_updated_shares JSONB;
    v_settled BOOLEAN;
    v_target_wallet TEXT;
    v_is_authorized BOOLEAN := false;
    v_is_manual BOOLEAN := false;
    v_target_found BOOLEAN := false;
    v_share_elem JSONB;
    v_share_is_paid BOOLEAN := false;
BEGIN
    IF NOT (
        pg_catalog.current_user = 'service_role'
        OR COALESCE(
            NULLIF(pg_catalog.current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
            ''
        ) = 'service_role'
    ) THEN
        RAISE EXCEPTION 'Not authorized';
    END IF;

    v_caller_wallet := NULLIF(p_caller_wallet, '');
    IF v_caller_wallet IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    IF p_tx_hash IS NULL OR NOT (p_tx_hash ~ '^[0-9a-f]{64}$') THEN
        RAISE EXCEPTION 'Valid transaction hash is required to mark a share as paid';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.trip_settlements WHERE tx_hash = p_tx_hash
    ) THEN
        RAISE EXCEPTION 'Transaction hash already used on another payment';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.payments
        WHERE tx_hash = p_tx_hash
          AND (expense_id <> p_expense_id OR member_id <> p_member_id)
    ) THEN
        RAISE EXCEPTION 'Transaction hash already used on another payment';
    END IF;

    IF EXISTS (
        SELECT 1 FROM public.expenses e, pg_catalog.jsonb_array_elements(e.shares) AS s
        WHERE (e.id <> p_expense_id OR s->>'memberId' <> p_member_id)
          AND s->>'txHash' = p_tx_hash
    ) THEN
        RAISE EXCEPTION 'Transaction hash already used on another payment';
    END IF;

    SELECT shares, members, created_by_wallet, accepted_wallets
    INTO v_current_shares, v_current_members, v_creator_wallet, v_accepted_wallets
    FROM public.expenses
    WHERE id = p_expense_id
    FOR UPDATE;

    IF v_current_shares IS NULL THEN
        RAISE EXCEPTION 'Expense not found';
    END IF;

    IF v_caller_wallet <> v_creator_wallet
       AND NOT (v_caller_wallet = ANY(v_accepted_wallets))
       AND NOT EXISTS (
           SELECT 1 FROM public.trips t
           WHERE p_expense_id::TEXT = ANY(t.expense_ids)
             AND (
                 v_caller_wallet = t.created_by_wallet
                 OR (
                     v_caller_wallet = ANY(t.member_wallets)
                     AND v_caller_wallet = ANY(t.accepted_wallets)
                 )
             )
       ) THEN
        RAISE EXCEPTION 'Accept the expense invitation before recording a payment';
    END IF;

    IF EXISTS (
        SELECT 1 FROM pg_catalog.jsonb_array_elements(v_current_shares) AS s
        WHERE s->>'memberId' <> p_member_id
          AND s->>'txHash' = p_tx_hash
    ) THEN
        RAISE EXCEPTION 'Transaction hash already used on another share';
    END IF;

    FOR v_share_elem IN SELECT * FROM pg_catalog.jsonb_array_elements(v_current_shares) LOOP
        IF v_share_elem->>'memberId' = p_member_id THEN
            v_target_found := true;
            v_share_is_paid := COALESCE((v_share_elem->>'paid')::boolean, false);
            v_target_wallet := v_share_elem->>'walletAddress';

            IF v_share_is_paid THEN
                RAISE EXCEPTION 'Share is already marked as paid';
            END IF;

            IF v_target_wallet IS NULL OR v_target_wallet = '' THEN
                SELECT m->>'walletAddress' INTO v_target_wallet
                FROM pg_catalog.jsonb_array_elements(v_current_members) AS m
                WHERE m->>'id' = p_member_id;
            END IF;

            IF v_target_wallet = v_caller_wallet THEN
                v_is_authorized := true;
            END IF;
        END IF;
    END LOOP;

    IF NOT v_target_found THEN
        RAISE EXCEPTION 'Member share not found in expense';
    END IF;

    IF v_caller_wallet = v_creator_wallet THEN
        v_is_authorized := true;
        IF v_target_wallet IS NULL OR v_caller_wallet <> v_target_wallet THEN
            v_is_manual := true;
        END IF;
    END IF;

    IF NOT v_is_authorized THEN
        RAISE EXCEPTION 'Not authorized to mark this share as paid';
    END IF;

    DELETE FROM public.payments
    WHERE tx_hash = p_tx_hash
      AND expense_id = p_expense_id
      AND member_id = p_member_id;

    PERFORM pg_catalog.set_config('settlex.via_rpc', 'on', true);
    PERFORM pg_catalog.set_config(
        'request.jwt.claims',
        pg_catalog.jsonb_build_object('role', 'authenticated', 'wallet_address', v_caller_wallet)::text,
        true
    );

    SELECT
        pg_catalog.jsonb_agg(
            CASE
                WHEN elem->>'memberId' = p_member_id THEN
                    pg_catalog.jsonb_set(
                        pg_catalog.jsonb_set(
                            pg_catalog.jsonb_set(
                                pg_catalog.jsonb_set(
                                    pg_catalog.jsonb_set(
                                        pg_catalog.jsonb_set(
                                            pg_catalog.jsonb_set(elem, '{paid}', 'true'::jsonb),
                                            '{claimed}',
                                            'false'::jsonb
                                        ),
                                        '{verified}',
                                        'true'::jsonb
                                    ),
                                    '{txHash}',
                                    pg_catalog.to_jsonb(p_tx_hash)
                                ),
                                '{paidBy}',
                                pg_catalog.to_jsonb(v_caller_wallet)
                            ),
                            '{markedAt}',
                            pg_catalog.to_jsonb(pg_catalog.to_char(pg_catalog.now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
                        ),
                        '{manual}',
                        pg_catalog.to_jsonb(v_is_manual)
                    )
                ELSE elem
            END
        ),
        pg_catalog.bool_and(
            CASE
                WHEN elem->>'memberId' = p_member_id THEN true
                ELSE COALESCE((elem->>'paid')::boolean, false)
            END
        )
    INTO v_updated_shares, v_settled
    FROM pg_catalog.jsonb_array_elements(v_current_shares) AS elem;

    RETURN QUERY
    UPDATE public.expenses
    SET
        shares = v_updated_shares,
        settled = COALESCE(v_settled, false),
        version = COALESCE(version, 0) + 1,
        updated_at = pg_catalog.now()
    WHERE id = p_expense_id
    RETURNING *;

    INSERT INTO public.payments (tx_hash, expense_id, member_id, paid_by_wallet, manual)
    VALUES (p_tx_hash, p_expense_id, p_member_id, v_caller_wallet, v_is_manual);
END;
$$;

REVOKE ALL ON FUNCTION public.mark_share_paid_verified(UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_share_paid_verified(UUID, TEXT, TEXT, TEXT) TO service_role;
