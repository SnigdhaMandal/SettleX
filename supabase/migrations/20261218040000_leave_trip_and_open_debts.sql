-- ============================================================================
-- SettleX Migration: 20261218040000_leave_trip_and_open_debts.sql
-- Issue #354: Allow accepted members to leave a trip or expense via
-- leave_trip / decline_invitation when they have no open debts, while
-- blocking direct accepted_wallets removal outside those RPCs.
-- ============================================================================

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
BEGIN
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
    -- their own wallet (removal requires decline_invitation RPC). Trip-to-expense
    -- auto-acceptance runs exclusively via sync_trip_expenses_accepted_wallets().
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
                       v_via_rpc
                       AND v_caller = ANY(OLD.accepted_wallets)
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
        IF NEW.shares IS DISTINCT FROM OLD.shares AND NOT v_via_rpc THEN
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
            true
        );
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

CREATE OR REPLACE FUNCTION public.validate_trip_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller TEXT;
    v_is_creator BOOLEAN;
    v_unsettled_count INTEGER;
    v_expected_wallets TEXT[];
    v_via_rpc BOOLEAN := false;
BEGIN
    v_caller := public.settlex_wallet();

    IF v_caller IS NULL THEN
        IF current_setting('request.jwt.claims', true) IS NOT NULL AND current_setting('request.jwt.claims', true) <> '' THEN
            RAISE EXCEPTION 'Unauthorized: invalid or missing wallet session';
        END IF;
        RETURN NEW;
    END IF;

    -- 1. Immutable fields for ALL callers
    IF NEW.id <> OLD.id THEN
        RAISE EXCEPTION 'Cannot modify trip id';
    END IF;

    IF NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'Cannot modify trip created_at';
    END IF;

    IF NEW.created_by_wallet <> OLD.created_by_wallet THEN
        RAISE EXCEPTION 'Cannot modify trip creator (created_by_wallet)';
    END IF;

    v_is_creator := (v_caller = OLD.created_by_wallet);
    v_via_rpc := (COALESCE(pg_catalog.current_setting('settlex.via_rpc', true), 'off') = 'on');

    -- Acceptance is an append-only self-service transition; removal is allowed only via decline_invitation / leave_trip RPC (Issue #354)
    IF NEW.accepted_wallets IS DISTINCT FROM OLD.accepted_wallets THEN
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
                   v_via_rpc
                   AND v_caller = ANY(OLD.accepted_wallets)
                   AND NEW.accepted_wallets <@ OLD.accepted_wallets
                   AND OLD.accepted_wallets <@ pg_catalog.array_append(NEW.accepted_wallets, v_caller)
                   AND pg_catalog.cardinality(NEW.accepted_wallets) = pg_catalog.cardinality(OLD.accepted_wallets) - 1
                   AND NOT (v_caller = ANY(NEW.accepted_wallets))
               )
           ) THEN
            RAISE EXCEPTION 'A wallet may only accept its own pending trip invitation';
        END IF;

        IF NEW.name IS DISTINCT FROM OLD.name
           OR NEW.description IS DISTINCT FROM OLD.description
           OR NEW.members IS DISTINCT FROM OLD.members
           OR NEW.expense_ids IS DISTINCT FROM OLD.expense_ids
           OR NEW.created_at IS DISTINCT FROM OLD.created_at
           OR NEW.settled IS DISTINCT FROM OLD.settled
           OR NEW.created_by_wallet IS DISTINCT FROM OLD.created_by_wallet
           OR NEW.member_wallets IS DISTINCT FROM OLD.member_wallets THEN
            RAISE EXCEPTION 'Accepting an invitation cannot modify the trip';
        END IF;

        IF NEW.declined_wallets IS NOT DISTINCT FROM OLD.declined_wallets THEN
            RETURN NEW;
        END IF;
    END IF;

    -- Declining / leaving a trip
    IF NEW.declined_wallets IS DISTINCT FROM OLD.declined_wallets THEN
        IF v_is_creator
           OR NOT (v_caller = ANY(OLD.member_wallets))
           OR v_caller = ANY(OLD.declined_wallets)
           OR NOT (OLD.declined_wallets <@ NEW.declined_wallets)
           OR pg_catalog.cardinality(NEW.declined_wallets) <> pg_catalog.cardinality(OLD.declined_wallets) + 1
           OR NOT (v_caller = ANY(NEW.declined_wallets)) THEN
            RAISE EXCEPTION 'A wallet may only decline or leave its own trip invitation';
        END IF;

        IF NEW.name IS DISTINCT FROM OLD.name
           OR NEW.description IS DISTINCT FROM OLD.description
           OR NEW.members IS DISTINCT FROM OLD.members
           OR NEW.expense_ids IS DISTINCT FROM OLD.expense_ids
           OR NEW.created_at IS DISTINCT FROM OLD.created_at
           OR NEW.settled IS DISTINCT FROM OLD.settled
           OR NEW.created_by_wallet IS DISTINCT FROM OLD.created_by_wallet
           OR NEW.member_wallets IS DISTINCT FROM OLD.member_wallets THEN
            RAISE EXCEPTION 'Declining an invitation cannot modify the trip';
        END IF;
        RETURN NEW;
    END IF;

    -- 2. Creator validations (SX-027: No early return)
    IF v_is_creator THEN
        IF NOT (OLD.created_by_wallet = ANY(NEW.member_wallets)) THEN
            RAISE EXCEPTION 'Creator cannot be removed from member_wallets';
        END IF;

        IF NEW.members IS DISTINCT FROM OLD.members OR NEW.member_wallets IS DISTINCT FROM OLD.member_wallets THEN
            IF jsonb_typeof(NEW.members) <> 'array'
               OR jsonb_array_length(NEW.members) < 2 THEN
                RAISE EXCEPTION 'A trip requires at least two members';
            END IF;
            IF jsonb_array_length(NEW.members) > 50 THEN
                RAISE EXCEPTION 'A trip supports at most 50 members';
            END IF;
            IF EXISTS (
                SELECT 1
                FROM jsonb_array_elements(NEW.members) AS m
                WHERE COALESCE(m->>'id', '') = ''
                   OR COALESCE(m->>'name', '') = ''
                   OR char_length(m->>'name') > 50
                   OR COALESCE(m->>'walletAddress', '') !~ '^G[A-Z2-7]{55}$'
            ) OR (
                SELECT count(*) <> count(DISTINCT m->>'id')
                FROM jsonb_array_elements(NEW.members) AS m
            ) OR (
                SELECT count(*) <> count(DISTINCT m->>'walletAddress')
                FROM jsonb_array_elements(NEW.members) AS m
            ) THEN
                RAISE EXCEPTION 'Trip members require unique ids, names, and valid Stellar wallets';
            END IF;

            IF NOT EXISTS (
                SELECT 1
                FROM jsonb_array_elements(NEW.members) AS m
                WHERE m->>'walletAddress' = OLD.created_by_wallet
            ) THEN
                RAISE EXCEPTION 'Trip creator must be a trip member';
            END IF;

            SELECT COALESCE(
                pg_catalog.array_agg(wallet ORDER BY wallet),
                ARRAY[]::TEXT[]
            )
            INTO v_expected_wallets
            FROM (
                SELECT DISTINCT m->>'walletAddress' AS wallet
                FROM jsonb_array_elements(NEW.members) AS m
            ) AS wallets;

            IF NEW.member_wallets IS NULL
               OR pg_catalog.cardinality(NEW.member_wallets) <> pg_catalog.cardinality(v_expected_wallets)
               OR NOT (NEW.member_wallets @> v_expected_wallets AND v_expected_wallets @> NEW.member_wallets) THEN
                RAISE EXCEPTION 'member_wallets must exactly match trip members';
            END IF;
        END IF;
    ELSE
        -- 3. Non-creator member validations
        IF NEW.name <> OLD.name THEN
            RAISE EXCEPTION 'Only trip creator can modify trip name';
        END IF;

        IF NEW.description IS DISTINCT FROM OLD.description THEN
            RAISE EXCEPTION 'Only trip creator can modify trip description';
        END IF;

        IF NEW.members IS DISTINCT FROM OLD.members THEN
            RAISE EXCEPTION 'Only trip creator can modify trip members';
        END IF;

        IF NEW.member_wallets IS DISTINCT FROM OLD.member_wallets THEN
            RAISE EXCEPTION 'Only trip creator can modify member_wallets';
        END IF;
    END IF;

    -- Version check: must be OLD.version + 1
    IF NEW.version IS DISTINCT FROM OLD.version THEN
        IF NEW.version <> OLD.version + 1 THEN
            RAISE EXCEPTION 'Version must increment by exactly 1';
        END IF;
    END IF;

    -- Check expense_ids modifications for ALL callers (SX-027 & SX-029)
    IF NEW.expense_ids IS DISTINCT FROM OLD.expense_ids THEN
        IF OLD.settled = true THEN
            RAISE EXCEPTION 'Cannot add expenses to a settled trip';
        END IF;

        IF NOT (OLD.expense_ids <@ NEW.expense_ids) THEN
            RAISE EXCEPTION 'Cannot remove existing expenses from trip';
        END IF;

        -- Must be valid UUID format (SX-029)
        IF EXISTS (
            SELECT 1 FROM unnest(NEW.expense_ids) AS eid
            WHERE eid !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        ) THEN
            RAISE EXCEPTION 'Invalid expense ID in trip: must be a valid UUID';
        END IF;

        -- Newly appended expense ids must exist, caller must belong to them, and all expense members must be trip members (SX-029)
        IF EXISTS (
            SELECT 1 FROM unnest(NEW.expense_ids) AS eid
            WHERE NOT (eid = ANY(OLD.expense_ids))
              AND NOT EXISTS (
                  SELECT 1 FROM public.expenses e
                  WHERE e.id::TEXT = eid
                    AND (
                        v_caller = e.created_by_wallet
                        OR (v_caller = ANY(e.member_wallets) AND v_caller = ANY(e.accepted_wallets))
                    )
                    AND e.member_wallets <@ NEW.member_wallets
              )
        ) THEN
            RAISE EXCEPTION 'Cannot link foreign expense or expense caller does not belong to';
        END IF;

        -- Keep trip_expenses join table in sync (SX-029)
        INSERT INTO public.trip_expenses (trip_id, expense_id, added_by_wallet)
        SELECT NEW.id, eid::UUID, v_caller
        FROM unnest(NEW.expense_ids) AS eid
        WHERE NOT (eid = ANY(OLD.expense_ids))
        ON CONFLICT (trip_id, expense_id) DO NOTHING;
    END IF;

    -- Settled status transition check for ALL callers (SX-027 & SX-029)
    IF NEW.settled IS DISTINCT FROM OLD.settled THEN
        IF OLD.settled = true AND NEW.settled = false THEN
            RAISE EXCEPTION 'Cannot reopen a settled trip';
        END IF;

        IF NEW.settled = true THEN
            IF NEW.expense_ids IS DISTINCT FROM OLD.expense_ids THEN
                RAISE EXCEPTION 'Cannot modify expenses while settling trip';
            END IF;

            IF EXISTS (
                SELECT 1 FROM unnest(NEW.expense_ids) AS eid
                WHERE eid !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
            ) THEN
                RAISE EXCEPTION 'Invalid expense ID in trip: must be a valid UUID';
            END IF;

            IF cardinality(NEW.expense_ids) > 0 THEN
                SELECT count(*)
                INTO v_unsettled_count
                FROM public.expenses e
                WHERE e.id::TEXT = ANY(NEW.expense_ids)
                  AND e.settled = false;

                IF v_unsettled_count > 0 THEN
                    RAISE EXCEPTION 'Cannot settle trip while linked expenses remain unsettled';
                END IF;
            END IF;
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.decline_invitation(
    p_entity_type TEXT,
    p_entity_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
    v_caller TEXT;
    v_updated_id UUID;
    v_expense public.expenses%ROWTYPE;
    v_trip public.trips%ROWTYPE;
    v_net_balance_stroops BIGINT;
BEGIN
    v_caller := public.settlex_wallet();
    IF v_caller IS NULL THEN
        RAISE EXCEPTION 'Not authenticated';
    END IF;

    IF p_entity_type = 'expense' THEN
        SELECT * INTO v_expense
        FROM public.expenses
        WHERE id = p_entity_id
        FOR UPDATE;

        IF NOT FOUND
           OR NOT (v_caller = ANY(v_expense.member_wallets))
           OR v_caller = ANY(v_expense.declined_wallets)
           OR v_caller = v_expense.created_by_wallet THEN
            RAISE EXCEPTION 'Pending invitation not found';
        END IF;

        -- Accepted members cannot leave an expense while they still owe an unpaid share (Issue #354).
        -- Pending invitees may always decline without consent.
        IF v_caller = ANY(v_expense.accepted_wallets) THEN
            IF EXISTS (
                SELECT 1
                FROM pg_catalog.jsonb_array_elements(v_expense.shares) AS s
                WHERE COALESCE((s->>'paid')::BOOLEAN, false) = false
                  AND (
                      NULLIF(s->>'walletAddress', '') = v_caller
                      OR EXISTS (
                          SELECT 1
                          FROM pg_catalog.jsonb_array_elements(v_expense.members) AS m
                          WHERE m->>'id' = s->>'memberId'
                            AND m->>'walletAddress' = v_caller
                      )
                  )
            ) THEN
                RAISE EXCEPTION 'Cannot leave expense with an unpaid share';
            END IF;
        END IF;

        PERFORM pg_catalog.set_config('settlex.via_rpc', 'on', true);
        BEGIN
            UPDATE public.expenses
            SET declined_wallets = pg_catalog.array_append(declined_wallets, v_caller),
                accepted_wallets = pg_catalog.array_remove(accepted_wallets, v_caller)
            WHERE id = p_entity_id
              AND v_caller = ANY(member_wallets)
              AND NOT (v_caller = ANY(declined_wallets))
              AND v_caller <> created_by_wallet
            RETURNING id INTO v_updated_id;
            PERFORM pg_catalog.set_config('settlex.via_rpc', 'off', true);
        EXCEPTION WHEN OTHERS THEN
            PERFORM pg_catalog.set_config('settlex.via_rpc', 'off', true);
            RAISE;
        END;
    ELSIF p_entity_type = 'trip' THEN
        SELECT * INTO v_trip
        FROM public.trips
        WHERE id = p_entity_id
        FOR UPDATE;

        IF NOT FOUND
           OR NOT (v_caller = ANY(v_trip.member_wallets))
           OR v_caller = ANY(v_trip.declined_wallets)
           OR v_caller = v_trip.created_by_wallet THEN
            RAISE EXCEPTION 'Pending invitation not found';
        END IF;

        -- Accepted members may leave a trip only when they have no open net debt (Issue #354).
        -- Pending invitees may always decline.
        IF v_caller = ANY(v_trip.accepted_wallets) THEN
            WITH trip_expense_rows AS (
                SELECT e.id, e.paid_by_member_id, e.members, e.shares
                FROM public.expenses e
                WHERE e.id::TEXT = ANY(v_trip.expense_ids)
                   OR EXISTS (
                       SELECT 1
                       FROM public.trip_expenses te
                       WHERE te.trip_id = p_entity_id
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
                    (
                        SELECT NULLIF(m->>'walletAddress', '')
                        FROM pg_catalog.jsonb_array_elements(e.members) AS m
                        WHERE m->>'id' = e.paid_by_member_id
                        LIMIT 1
                    ) AS creditor_wallet,
                    pg_catalog.round((s->>'amount')::NUMERIC * 10000000)::BIGINT AS stroops
                FROM trip_expense_rows e,
                     pg_catalog.jsonb_array_elements(e.shares) AS s
                WHERE s->>'memberId' <> e.paid_by_member_id
                  AND COALESCE((s->>'paid')::BOOLEAN, false) = false
            ),
            share_delta AS (
                SELECT COALESCE(
                    pg_catalog.sum(
                        CASE
                            WHEN creditor_wallet = v_caller AND debtor_wallet IS DISTINCT FROM v_caller THEN stroops
                            WHEN debtor_wallet = v_caller AND creditor_wallet IS DISTINCT FROM v_caller THEN -stroops
                            ELSE 0
                        END
                    ),
                    0
                )::BIGINT AS bal
                FROM open_debts
            ),
            settlement_delta AS (
                SELECT COALESCE(
                    pg_catalog.sum(
                        CASE
                            WHEN from_wallet = v_caller THEN pg_catalog.round(amount::NUMERIC * 10000000)::BIGINT
                            WHEN to_wallet = v_caller THEN -pg_catalog.round(amount::NUMERIC * 10000000)::BIGINT
                            ELSE 0
                        END
                    ),
                    0
                )::BIGINT AS bal
                FROM public.trip_settlements
                WHERE trip_id = p_entity_id
            )
            SELECT (sd.bal + st.bal)::BIGINT
            INTO v_net_balance_stroops
            FROM share_delta sd, settlement_delta st;

            IF COALESCE(v_net_balance_stroops, 0) < 0 THEN
                RAISE EXCEPTION 'Cannot leave trip with open debts';
            END IF;
        END IF;

        PERFORM pg_catalog.set_config('settlex.via_rpc', 'on', true);
        BEGIN
            UPDATE public.trips
            SET declined_wallets = pg_catalog.array_append(declined_wallets, v_caller),
                accepted_wallets = pg_catalog.array_remove(accepted_wallets, v_caller)
            WHERE id = p_entity_id
              AND v_caller = ANY(member_wallets)
              AND NOT (v_caller = ANY(declined_wallets))
              AND v_caller <> created_by_wallet
            RETURNING id INTO v_updated_id;
            PERFORM pg_catalog.set_config('settlex.via_rpc', 'off', true);
        EXCEPTION WHEN OTHERS THEN
            PERFORM pg_catalog.set_config('settlex.via_rpc', 'off', true);
            RAISE;
        END;
    ELSE
        RAISE EXCEPTION 'Unknown invitation type';
    END IF;

    IF v_updated_id IS NULL THEN
        RAISE EXCEPTION 'Pending invitation not found';
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.leave_trip(
    p_trip_id UUID
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
    PERFORM public.decline_invitation('trip', p_trip_id);
END;
$$;

REVOKE ALL ON FUNCTION public.decline_invitation(TEXT, UUID) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.leave_trip(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.decline_invitation(TEXT, UUID) TO authenticated, anon;
GRANT EXECUTE ON FUNCTION public.leave_trip(UUID) TO authenticated, anon;
