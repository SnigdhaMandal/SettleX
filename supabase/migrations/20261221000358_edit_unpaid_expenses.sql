CREATE OR REPLACE FUNCTION public.expense_allocations(
    p_stroops bigint, p_members jsonb, p_mode text
)
RETURNS TABLE (member jsonb, position_index bigint, stroops bigint)
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
    WITH weights AS (
        SELECT m, ord, CASE WHEN p_mode = 'custom' THEN (m->>'weight')::bigint ELSE 1 END AS w
        FROM jsonb_array_elements(p_members) WITH ORDINALITY AS members(m, ord)
    ), totals AS (
        SELECT *, (sum(w) OVER ())::bigint AS total_weight FROM weights
    ), allocations AS (
        SELECT m, ord, p_stroops * w / total_weight AS base,
               p_stroops * w % total_weight AS remainder
        FROM totals
    )
    SELECT m, ord, base + CASE WHEN row_number() OVER (ORDER BY remainder DESC, ord)
        <= p_stroops - sum(base) OVER () THEN 1 ELSE 0 END
    FROM allocations;
$$;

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
            WHERE (COALESCE((s->>'paid')::boolean, false) = true)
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
           OR (NOT p_allow_paid AND ((s->>'paid')::BOOLEAN OR NULLIF(s->>'txHash', '') IS NOT NULL))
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
        SELECT 1
        FROM public.expense_allocations(v_total_stroops, p_members, p_split_mode) expected
        JOIN pg_catalog.jsonb_array_elements(p_shares) AS s
          ON s->>'memberId' = expected.member->>'id'
        WHERE ((s->>'amount')::NUMERIC * 10000000)::BIGINT <> expected.stroops
    ) THEN
        RAISE EXCEPTION 'Share amounts do not reconcile to total_amount';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.validate_expense_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller TEXT;
    v_is_creator BOOLEAN;
    v_old_share JSONB;
    v_new_share JSONB;
    v_old_shares_count INTEGER;
    v_new_shares_count INTEGER;
    v_diff_count INTEGER := 0;
    v_idx INTEGER;
    v_all_paid BOOLEAN := true;
    v_share_elem JSONB;
    v_has_paid_share BOOLEAN := false;
    v_via_rpc BOOLEAN := false;
    v_via_trip_sync BOOLEAN := false;
    v_edit BOOLEAN := coalesce(current_setting('settlex.edit_expense', true), '') = OLD.id::text;
    v_terms_changed BOOLEAN;
BEGIN
    IF OLD.settled AND NEW.shares IS DISTINCT FROM OLD.shares THEN
        RAISE EXCEPTION 'Cannot modify shares on a settled expense';
    END IF;

    v_caller := public.settlex_wallet();

    -- If executed without a verified wallet in an authenticated PostgREST request, reject
    IF v_caller IS NULL THEN
        IF current_setting('request.jwt.claims', true) IS NOT NULL AND current_setting('request.jwt.claims', true) <> '' THEN
            RAISE EXCEPTION 'Unauthorized: invalid or missing wallet session';
        END IF;
        -- Allow internal DB maintenance / service role
        RETURN NEW;
    END IF;

    -- 1. Immutable fields for ALL callers (including creator)
    IF NEW.id <> OLD.id THEN
        RAISE EXCEPTION 'Cannot modify expense id';
    END IF;

    IF NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'Cannot modify expense created_at';
    END IF;

    IF NEW.created_by_wallet <> OLD.created_by_wallet THEN
        RAISE EXCEPTION 'Cannot modify expense creator (created_by_wallet)';
    END IF;

    v_is_creator := (v_caller = OLD.created_by_wallet);
    v_via_rpc := (COALESCE(current_setting('settlex.via_rpc', true), 'off') = 'on');
    v_via_trip_sync := (
        COALESCE(pg_catalog.current_setting('settlex.via_trip_sync', true), 'off') = 'on'
        AND pg_catalog.pg_trigger_depth() >= 2
    );

    -- Acceptance is a self-service transition: a member may only add or remove
    -- their own wallet. Trip-to-expense auto-acceptance runs exclusively via the
    -- trusted sync_trip_expenses_accepted_wallets() trigger (Issue #351).
    IF NEW.accepted_wallets IS DISTINCT FROM OLD.accepted_wallets THEN
        IF NOT v_via_trip_sync THEN
            IF v_is_creator
               OR NOT (v_caller = ANY(OLD.member_wallets))
               OR NOT (
                   (
                       NOT (v_caller = ANY(OLD.accepted_wallets))
                       AND OLD.accepted_wallets <@ NEW.accepted_wallets
                       AND NEW.accepted_wallets <@ pg_catalog.array_append(OLD.accepted_wallets, v_caller)
                       AND pg_catalog.cardinality(NEW.accepted_wallets) = pg_catalog.cardinality(OLD.accepted_wallets) + 1
                       AND v_caller = ANY(NEW.accepted_wallets)
                   )
                   OR (
                       v_caller = ANY(OLD.accepted_wallets)
                       AND NEW.accepted_wallets <@ OLD.accepted_wallets
                       AND OLD.accepted_wallets <@ pg_catalog.array_append(NEW.accepted_wallets, v_caller)
                       AND pg_catalog.cardinality(NEW.accepted_wallets) = pg_catalog.cardinality(OLD.accepted_wallets) - 1
                       AND NOT (v_caller = ANY(NEW.accepted_wallets))
                   )
               ) THEN
                RAISE EXCEPTION 'A wallet may only accept its own pending expense invitation';
            END IF;
        END IF;

        IF NEW.title IS DISTINCT FROM OLD.title
           OR NEW.description IS DISTINCT FROM OLD.description
           OR NEW.total_amount IS DISTINCT FROM OLD.total_amount
           OR NEW.currency IS DISTINCT FROM OLD.currency
           OR NEW.split_mode IS DISTINCT FROM OLD.split_mode
           OR NEW.paid_by_member_id IS DISTINCT FROM OLD.paid_by_member_id
           OR NEW.members IS DISTINCT FROM OLD.members
           OR NEW.shares IS DISTINCT FROM OLD.shares
           OR NEW.created_at IS DISTINCT FROM OLD.created_at
           OR NEW.settled IS DISTINCT FROM OLD.settled
           OR NEW.created_by_wallet IS DISTINCT FROM OLD.created_by_wallet
           OR NEW.member_wallets IS DISTINCT FROM OLD.member_wallets
           OR (v_via_trip_sync AND NEW.declined_wallets IS DISTINCT FROM OLD.declined_wallets) THEN
            RAISE EXCEPTION 'Accepting an invitation cannot modify the expense';
        END IF;

        IF NEW.declined_wallets IS NOT DISTINCT FROM OLD.declined_wallets THEN
            RETURN NEW;
        END IF;
    END IF;

    -- Declining / leaving an expense
    IF NEW.declined_wallets IS DISTINCT FROM OLD.declined_wallets THEN
        IF v_is_creator
           OR NOT (v_caller = ANY(OLD.member_wallets))
           OR v_caller = ANY(OLD.declined_wallets)
           OR NOT (OLD.declined_wallets <@ NEW.declined_wallets)
           OR pg_catalog.cardinality(NEW.declined_wallets) <> pg_catalog.cardinality(OLD.declined_wallets) + 1
           OR NOT (v_caller = ANY(NEW.declined_wallets)) THEN
            RAISE EXCEPTION 'A wallet may only decline its own invitation';
        END IF;

        IF NEW.title IS DISTINCT FROM OLD.title
           OR NEW.description IS DISTINCT FROM OLD.description
           OR NEW.total_amount IS DISTINCT FROM OLD.total_amount
           OR NEW.currency IS DISTINCT FROM OLD.currency
           OR NEW.split_mode IS DISTINCT FROM OLD.split_mode
           OR NEW.paid_by_member_id IS DISTINCT FROM OLD.paid_by_member_id
           OR NEW.members IS DISTINCT FROM OLD.members
           OR NEW.shares IS DISTINCT FROM OLD.shares
           OR NEW.created_at IS DISTINCT FROM OLD.created_at
           OR NEW.settled IS DISTINCT FROM OLD.settled
           OR NEW.created_by_wallet IS DISTINCT FROM OLD.created_by_wallet
           OR NEW.member_wallets IS DISTINCT FROM OLD.member_wallets THEN
            RAISE EXCEPTION 'Declining an invitation cannot modify the expense';
        END IF;
        RETURN NEW;
    END IF;

    -- 2. Creator validations (SX-026: No early return)
    IF v_is_creator THEN
        v_terms_changed := NEW.total_amount::numeric IS DISTINCT FROM OLD.total_amount::numeric
            OR NEW.currency IS DISTINCT FROM OLD.currency
            OR NEW.split_mode IS DISTINCT FROM OLD.split_mode
            OR NEW.paid_by_member_id IS DISTINCT FROM OLD.paid_by_member_id
            OR NEW.members IS DISTINCT FROM OLD.members;

        IF NOT v_edit AND (v_terms_changed OR NEW.title IS DISTINCT FROM OLD.title
                           OR NEW.description IS DISTINCT FROM OLD.description) THEN
            RAISE EXCEPTION 'Use update_expense to edit an unpaid expense';
        END IF;

        -- Creator cannot drop themselves from member_wallets
        IF NOT (OLD.created_by_wallet = ANY(NEW.member_wallets)) THEN
            RAISE EXCEPTION 'Creator cannot be removed from member_wallets';
        END IF;

        SELECT EXISTS (
            SELECT 1 FROM jsonb_array_elements(OLD.shares) AS s
            WHERE COALESCE((s->>'paid')::boolean, false) = true
        ) INTO v_has_paid_share;

        -- Freeze amounts, currency, split_mode, paid_by_member_id, members once any share is paid (SX-026)
        IF v_has_paid_share THEN
            IF NEW.total_amount IS DISTINCT FROM OLD.total_amount
               OR NEW.currency IS DISTINCT FROM OLD.currency
               OR NEW.split_mode IS DISTINCT FROM OLD.split_mode
               OR NEW.paid_by_member_id IS DISTINCT FROM OLD.paid_by_member_id
               OR NEW.members IS DISTINCT FROM OLD.members
               OR NEW.member_wallets IS DISTINCT FROM OLD.member_wallets THEN
                RAISE EXCEPTION 'Cannot modify financial terms or members once shares have been paid';
            END IF;
        END IF;

        -- Creator cannot unmark a paid share (SX-034)
        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(OLD.shares) AS os
            JOIN jsonb_array_elements(NEW.shares) AS ns
              ON os->>'memberId' = ns->>'memberId'
            WHERE COALESCE((os->>'paid')::boolean, false) = true
              AND COALESCE((ns->>'paid')::boolean, false) = false
        ) THEN
            RAISE EXCEPTION 'Cannot unmark a paid share';
        END IF;

        -- Creator cannot directly modify shares unless through mark_share_paid RPC (SX-026 & SX-034)
        IF NEW.shares IS DISTINCT FROM OLD.shares AND NOT v_via_rpc AND NOT v_edit THEN
            RAISE EXCEPTION 'Expense creator cannot directly modify shares; use mark_share_paid';
        END IF;

        -- Once a share has been marked paid or assigned a txHash, paid and txHash are immutable (Issue #349)
        IF EXISTS (
            SELECT 1
            FROM jsonb_array_elements(OLD.shares) AS os
            JOIN jsonb_array_elements(NEW.shares) AS ns
              ON os->>'memberId' = ns->>'memberId'
            WHERE (
                COALESCE((os->>'paid')::boolean, false) = true
                OR NULLIF(os->>'txHash', '') IS NOT NULL
            )
              AND (
                COALESCE((ns->>'paid')::boolean, false) IS DISTINCT FROM COALESCE((os->>'paid')::boolean, false)
                OR NULLIF(ns->>'txHash', '') IS DISTINCT FROM NULLIF(os->>'txHash', '')
                OR (ns->>'paidBy') IS DISTINCT FROM (os->>'paidBy')
                OR (ns->>'markedAt') IS DISTINCT FROM (os->>'markedAt')
                OR (ns->>'manual') IS DISTINCT FROM (os->>'manual')
              )
        ) THEN
            RAISE EXCEPTION 'Cannot modify paid status or transaction hash of an already paid share';
        END IF;

        -- For creator edits, run assert_valid_expense_payload against NEW (allowing already-paid shares to keep paid/txHash) (SX-034)
        PERFORM public.assert_valid_expense_payload(
            NEW.total_amount,
            NEW.currency,
            NEW.split_mode,
            NEW.paid_by_member_id,
            NEW.members,
            NEW.shares,
            NEW.created_by_wallet,
            NEW.member_wallets,
            NOT v_edit
        );
        IF v_edit AND v_terms_changed THEN
            NEW.accepted_wallets := ARRAY[OLD.created_by_wallet];
            NEW.declined_wallets := ARRAY[]::text[];
        END IF;
    ELSE
        -- 3. Non-creator member validations: protect sensitive columns from tampering (SX-030)
        IF NEW.title <> OLD.title THEN
            RAISE EXCEPTION 'Only the expense creator can modify title';
        END IF;

        IF NEW.description IS DISTINCT FROM OLD.description THEN
            RAISE EXCEPTION 'Only the expense creator can modify description';
        END IF;

        IF NEW.total_amount <> OLD.total_amount THEN
            RAISE EXCEPTION 'Only the expense creator can modify total_amount';
        END IF;

        IF NEW.currency <> OLD.currency THEN
            RAISE EXCEPTION 'Only the expense creator can modify currency';
        END IF;

        IF NEW.split_mode <> OLD.split_mode THEN
            RAISE EXCEPTION 'Only the expense creator can modify split_mode';
        END IF;

        IF NEW.paid_by_member_id <> OLD.paid_by_member_id THEN
            RAISE EXCEPTION 'Only the expense creator can modify paid_by_member_id';
        END IF;

        IF NEW.members IS DISTINCT FROM OLD.members THEN
            RAISE EXCEPTION 'Only the expense creator can modify members';
        END IF;

        IF NEW.member_wallets IS DISTINCT FROM OLD.member_wallets THEN
            RAISE EXCEPTION 'Only the expense creator can modify member_wallets';
        END IF;

        -- Non-creator version check: must be OLD.version + 1 (SX-030)
        IF NEW.version IS DISTINCT FROM OLD.version THEN
            IF NEW.version <> OLD.version + 1 THEN
                RAISE EXCEPTION 'Version must increment by exactly 1';
            END IF;
        END IF;

        -- Non-creators modifying shares: payment fields may only change via mark_share_paid RPC,
        -- and paid / txHash are immutable once set (SX-030 & Issue #349)
        IF NEW.shares IS DISTINCT FROM OLD.shares THEN
            v_old_shares_count := jsonb_array_length(OLD.shares);
            v_new_shares_count := jsonb_array_length(NEW.shares);

            IF v_old_shares_count <> v_new_shares_count THEN
                RAISE EXCEPTION 'Cannot add or remove shares';
            END IF;

            FOR v_idx IN 0 .. (v_old_shares_count - 1) LOOP
                v_old_share := OLD.shares->v_idx;
                v_new_share := NEW.shares->v_idx;

                IF v_old_share IS DISTINCT FROM v_new_share THEN
                    v_diff_count := v_diff_count + 1;

                    -- Must be caller's own share (matches walletAddress on share or in members array)
                    IF COALESCE(v_old_share->>'walletAddress', '') <> v_caller THEN
                        IF NOT EXISTS (
                            SELECT 1 FROM jsonb_array_elements(OLD.members) AS m
                            WHERE m->>'id' = v_old_share->>'memberId'
                              AND m->>'walletAddress' = v_caller
                        ) THEN
                            RAISE EXCEPTION 'Cannot modify shares belonging to other members';
                        END IF;
                    END IF;

                    -- Immutable fields within the share (SX-030)
                    IF (v_old_share->>'memberId') IS DISTINCT FROM (v_new_share->>'memberId') OR
                       (v_old_share->>'walletAddress') IS DISTINCT FROM (v_new_share->>'walletAddress') OR
                       (v_old_share->>'name') IS DISTINCT FROM (v_new_share->>'name') OR
                       (v_old_share->>'amount') IS DISTINCT FROM (v_new_share->>'amount') OR
                       (v_old_share->>'currency') IS DISTINCT FROM (v_new_share->>'currency') OR
                       (v_old_share->>'shareType') IS DISTINCT FROM (v_new_share->>'shareType') OR
                       (v_old_share->>'weight') IS DISTINCT FROM (v_new_share->>'weight') OR
                       (v_old_share->>'percentage') IS DISTINCT FROM (v_new_share->>'percentage') THEN
                        RAISE EXCEPTION 'Cannot modify share attributes or allocation';
                    END IF;

                    -- Cannot forge paidBy address (SX-030)
                    IF (v_new_share->>'paidBy') IS NOT NULL AND (v_new_share->>'paidBy') <> v_caller THEN
                        RAISE EXCEPTION 'Cannot forge paidBy address';
                    END IF;

                    -- Valid status transition: paid false -> true only
                    IF COALESCE((v_old_share->>'paid')::boolean, false) = true AND
                       COALESCE((v_new_share->>'paid')::boolean, false) = false THEN
                        RAISE EXCEPTION 'Cannot unmark a paid share';
                    END IF;

                    -- Once paid or assigned a txHash, paid and txHash are unchangeable (Issue #349)
                    IF (
                        COALESCE((v_old_share->>'paid')::boolean, false) = true
                        OR NULLIF(v_old_share->>'txHash', '') IS NOT NULL
                    ) AND (
                        COALESCE((v_new_share->>'paid')::boolean, false) IS DISTINCT FROM COALESCE((v_old_share->>'paid')::boolean, false)
                        OR NULLIF(v_new_share->>'txHash', '') IS DISTINCT FROM NULLIF(v_old_share->>'txHash', '')
                        OR (v_new_share->>'paidBy') IS DISTINCT FROM (v_old_share->>'paidBy')
                        OR (v_new_share->>'markedAt') IS DISTINCT FROM (v_old_share->>'markedAt')
                        OR (v_new_share->>'manual') IS DISTINCT FROM (v_old_share->>'manual')
                    ) THEN
                        RAISE EXCEPTION 'Cannot modify paid status or transaction hash of an already paid share';
                    END IF;

                    -- Only mark_share_paid may change payment fields (Issue #349)
                    IF NOT v_via_rpc THEN
                        RAISE EXCEPTION 'Members cannot directly modify shares; use mark_share_paid';
                    END IF;

                    IF COALESCE((v_new_share->>'paid')::boolean, false) = true THEN
                        IF v_new_share->>'txHash' IS NULL OR NOT (v_new_share->>'txHash' ~ '^[0-9a-f]{64}$') THEN
                            RAISE EXCEPTION 'Valid transaction hash is required when marking share as paid';
                        END IF;
                        -- Global uniqueness check in payments table (SX-028), excluding this share's own row from mark_share_paid
                        IF EXISTS (
                            SELECT 1 FROM public.payments
                            WHERE tx_hash = v_new_share->>'txHash'
                              AND (expense_id <> NEW.id OR member_id <> (v_new_share->>'memberId'))
                        ) THEN
                            RAISE EXCEPTION 'Transaction hash already used on another payment';
                        END IF;
                        IF EXISTS (
                            SELECT 1 FROM jsonb_array_elements(NEW.shares) AS s
                            WHERE s->>'memberId' != v_new_share->>'memberId'
                            AND s->>'txHash' = v_new_share->>'txHash'
                        ) THEN
                            RAISE EXCEPTION 'Transaction hash already used on another share';
                        END IF;
                    END IF;
                END IF;
            END LOOP;

            IF v_diff_count > 1 THEN
                RAISE EXCEPTION 'Cannot modify multiple shares at once';
            END IF;
        END IF;
    END IF;

    -- Only the nested trip close can settle unpaid shares. A direct
    -- expense update still needs every individual share to be paid.
    IF NEW.settled AND NOT OLD.settled AND pg_trigger_depth() = 2
       AND NEW.shares = OLD.shares THEN
        RETURN NEW;
    END IF;

    -- Validate settled consistency for ALL callers (SX-026)
    IF NEW.settled IS DISTINCT FROM OLD.settled THEN
        FOR v_share_elem IN SELECT * FROM jsonb_array_elements(NEW.shares) LOOP
            IF COALESCE((v_share_elem->>'paid')::boolean, false) = false THEN
                v_all_paid := false;
                EXIT;
            END IF;
        END LOOP;

        IF NEW.settled = true AND NOT v_all_paid THEN
            RAISE EXCEPTION 'Cannot mark expense as settled while unpaid shares remain';
        END IF;

        IF OLD.settled = true AND NEW.settled = false THEN
            RAISE EXCEPTION 'Cannot reopen a settled expense';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

-- A stale edit returns no rows so the caller can reload the winning version.
CREATE OR REPLACE FUNCTION public.update_expense(
    p_expense_id uuid, p_version bigint, p_title text, p_description text,
    p_total_amount text, p_split_mode text, p_paid_by_member_id text, p_members jsonb
)
RETURNS SETOF public.expenses
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_caller text := public.settlex_wallet();
    v_old public.expenses%ROWTYPE;
    v_trip public.trips%ROWTYPE;
    v_wallets text[];
    v_shares jsonb;
BEGIN
    IF v_caller IS NULL OR NOT EXISTS (
        SELECT 1 FROM public.expenses WHERE id = p_expense_id AND created_by_wallet = v_caller
    ) THEN
        RAISE EXCEPTION 'Only the expense creator can edit this expense';
    END IF;
    IF p_split_mode IS NULL OR p_split_mode NOT IN ('equal','custom') OR p_paid_by_member_id IS NULL THEN
        RAISE EXCEPTION 'A valid split mode and payer are required';
    END IF;
    IF jsonb_typeof(p_members) IS DISTINCT FROM 'array' OR jsonb_array_length(p_members) NOT BETWEEN 2 AND 50 THEN
        RAISE EXCEPTION 'An expense requires 2 to 50 members';
    END IF;
    SELECT array_agg(m->>'walletAddress') INTO v_wallets FROM jsonb_array_elements(p_members) m;

    -- Match settlement lock order. A net transfer cannot be attributed to
    -- just one expense, so protect all expenses in the affected trip.
    FOR v_trip IN
        SELECT t.* FROM public.trips t WHERE p_expense_id::text = ANY(t.expense_ids)
            OR EXISTS (SELECT 1 FROM public.trip_expenses te
                       WHERE te.trip_id = t.id AND te.expense_id = p_expense_id)
        ORDER BY t.id FOR UPDATE
    LOOP
        IF v_trip.settled OR EXISTS (SELECT 1 FROM public.trip_settlements WHERE trip_id = v_trip.id)
           OR EXISTS (SELECT 1 FROM public.pending_settlements WHERE trip_id = v_trip.id) THEN
            RAISE EXCEPTION 'Cannot edit an expense after trip settlement has started';
        END IF;
        IF NOT (v_wallets <@ v_trip.member_wallets) THEN
            RAISE EXCEPTION 'All expense members must belong to the trip';
        END IF;
    END LOOP;

    SELECT * INTO v_old FROM public.expenses
    WHERE id = p_expense_id AND created_by_wallet = v_caller FOR UPDATE;
    IF NOT FOUND OR v_old.version IS DISTINCT FROM p_version THEN RETURN; END IF;
    IF v_old.settled OR EXISTS (
        SELECT 1 FROM jsonb_array_elements(v_old.shares) s
        WHERE (s->>'paid')::boolean OR nullif(s->>'txHash', '') IS NOT NULL
    ) OR EXISTS (SELECT 1 FROM public.payments WHERE expense_id = p_expense_id)
      OR EXISTS (SELECT 1 FROM public.pending_payments WHERE expense_id = p_expense_id) THEN
        RAISE EXCEPTION 'Cannot edit an expense with a recorded or pending payment';
    END IF;

    IF nullif(btrim(p_title), '') IS NULL THEN RAISE EXCEPTION 'Title is required'; END IF;
    IF p_total_amount IS NULL OR p_total_amount !~ '^(0|[1-9][0-9]{0,8})(\.[0-9]{1,7})?$'
       OR p_total_amount::numeric NOT BETWEEN 0.0000001 AND 100000000 THEN
        RAISE EXCEPTION 'Invalid XLM amount';
    END IF;
    IF p_split_mode = 'custom' AND EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_members) m
        WHERE coalesce(m->>'weight', '') !~ '^[1-9][0-9]{0,2}$|^1000$'
    ) THEN RAISE EXCEPTION 'Custom split weights must be integers from 1 to 1000'; END IF;

    SELECT jsonb_agg(jsonb_build_object(
        'memberId', member->>'id', 'name', member->>'name',
        'walletAddress', member->>'walletAddress', 'paid', false,
        'amount', (stroops::numeric / 10000000)::numeric(16,7)::text
    ) ORDER BY position_index) INTO v_shares
    FROM public.expense_allocations((p_total_amount::numeric * 10000000)::bigint, p_members, p_split_mode)
    WHERE member->>'id' <> p_paid_by_member_id;

    -- The trigger validates the complete payload and resets consent on changed terms.
    PERFORM set_config('settlex.edit_expense', p_expense_id::text, true);
    RETURN QUERY UPDATE public.expenses
        SET title = btrim(p_title), description = nullif(btrim(p_description), ''),
            total_amount = p_total_amount, split_mode = p_split_mode, members = p_members,
            member_wallets = v_wallets, paid_by_member_id = p_paid_by_member_id,
            shares = v_shares, version = version + 1
        WHERE id = p_expense_id RETURNING *;
    PERFORM set_config('settlex.edit_expense', '', true);
END;
$$;

REVOKE ALL ON FUNCTION public.update_expense(uuid,bigint,text,text,text,text,text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_expense(uuid,bigint,text,text,text,text,text,jsonb) TO authenticated;
