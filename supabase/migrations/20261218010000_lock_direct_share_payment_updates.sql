-- ============================================================================
-- SettleX Migration: 20261218010000_lock_direct_share_payment_updates.sql
-- Issue #349: Only allow changes to share payment fields through
-- mark_share_paid(), and make paid / txHash unchangeable once set.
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

    -- Acceptance is an append-only, self-service transition. The RPC below is
    -- SECURITY DEFINER so a pending invitee can accept without first receiving
    -- SELECT/UPDATE access to the expense row.
    IF NEW.accepted_wallets IS DISTINCT FROM OLD.accepted_wallets THEN
        IF (
            v_is_creator
            OR NOT (v_caller = ANY(OLD.member_wallets))
            OR v_caller = ANY(OLD.accepted_wallets)
            OR NOT (OLD.accepted_wallets <@ NEW.accepted_wallets)
            OR pg_catalog.cardinality(NEW.accepted_wallets) <> pg_catalog.cardinality(OLD.accepted_wallets) + 1
            OR NOT (v_caller = ANY(NEW.accepted_wallets))
        ) AND NOT EXISTS (
            SELECT 1 FROM public.trips t
            WHERE NEW.id::TEXT = ANY(t.expense_ids)
              AND (
                  v_caller = t.created_by_wallet
                  OR (v_caller = ANY(t.member_wallets) AND v_caller = ANY(t.accepted_wallets))
              )
        ) THEN
            RAISE EXCEPTION 'A wallet may only accept its own pending expense invitation';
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
            RAISE EXCEPTION 'Accepting an invitation cannot modify the expense';
        END IF;
        RETURN NEW;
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
