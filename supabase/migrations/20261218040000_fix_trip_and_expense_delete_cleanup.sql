-- ============================================================================
-- SettleX Migration: 20261218040000_fix_trip_and_expense_delete_cleanup.sql
-- Issue #355: Allow cleanup_expense_delete() and validate_and_cleanup_trip_delete()
-- to delete unpaid trip expenses and trips containing only unpaid expenses
-- via trusted nested-trigger GUC, while keeping direct expense_ids removals
-- blocked in validate_trip_update().
-- ============================================================================

DROP POLICY IF EXISTS "Creator can delete expense" ON public.expenses;
CREATE POLICY "Creator can delete expense" ON public.expenses
FOR DELETE
USING (
    created_by_wallet = public.settlex_wallet()
);

DROP POLICY IF EXISTS "Creator can delete trip" ON public.trips;
CREATE POLICY "Creator can delete trip" ON public.trips
FOR DELETE
USING (
    created_by_wallet = public.settlex_wallet()
);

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
    v_via_delete_cleanup BOOLEAN := false;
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
    v_via_delete_cleanup := (
        COALESCE(pg_catalog.current_setting('settlex.via_expense_delete', true), 'off') = 'on'
        AND pg_catalog.pg_trigger_depth() >= 2
    );

    -- Acceptance is an append-only, self-service transition
    IF NEW.accepted_wallets IS DISTINCT FROM OLD.accepted_wallets THEN
        IF v_is_creator
           OR NOT (v_caller = ANY(OLD.member_wallets))
           OR v_caller = ANY(OLD.accepted_wallets)
           OR NOT (OLD.accepted_wallets <@ NEW.accepted_wallets)
           OR pg_catalog.cardinality(NEW.accepted_wallets) <> pg_catalog.cardinality(OLD.accepted_wallets) + 1
           OR NOT (v_caller = ANY(NEW.accepted_wallets)) THEN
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
        RETURN NEW;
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
        IF v_via_delete_cleanup THEN
            -- Trusted cleanup from cleanup_expense_delete(): may ONLY remove expense IDs
            -- that no longer exist in public.expenses, without altering other columns (Issue #355).
            IF NOT (NEW.expense_ids <@ OLD.expense_ids)
               OR EXISTS (
                   SELECT 1 FROM pg_catalog.unnest(OLD.expense_ids) AS eid
                   WHERE NOT (eid = ANY(NEW.expense_ids))
                     AND EXISTS (
                         SELECT 1 FROM public.expenses e WHERE e.id::TEXT = eid
                     )
               )
               OR NEW.name IS DISTINCT FROM OLD.name
               OR NEW.description IS DISTINCT FROM OLD.description
               OR NEW.members IS DISTINCT FROM OLD.members
               OR NEW.member_wallets IS DISTINCT FROM OLD.member_wallets
               OR NEW.accepted_wallets IS DISTINCT FROM OLD.accepted_wallets
               OR NEW.declined_wallets IS DISTINCT FROM OLD.declined_wallets
               OR NEW.settled IS DISTINCT FROM OLD.settled THEN
                RAISE EXCEPTION 'Cannot remove existing expenses from trip';
            END IF;
        ELSE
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

CREATE OR REPLACE FUNCTION public.validate_expense_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller TEXT;
BEGIN
    v_caller := public.settlex_wallet();

    IF v_caller IS NOT NULL THEN
        IF v_caller <> OLD.created_by_wallet AND NOT EXISTS (
            SELECT 1 FROM public.trips t
            WHERE OLD.id::TEXT = ANY(t.expense_ids) AND t.created_by_wallet = v_caller
        ) THEN
            RAISE EXCEPTION 'Not authorized to delete this expense';
        END IF;
    END IF;

    IF OLD.settled THEN
        RAISE EXCEPTION 'Cannot delete a settled expense';
    END IF;

    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(OLD.shares) AS s
        WHERE (s->>'paid')::boolean = true
    ) OR EXISTS (
        SELECT 1 FROM public.payments WHERE expense_id = OLD.id
    ) THEN
        RAISE EXCEPTION 'Cannot delete an expense with paid shares or payments';
    END IF;

    RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS validate_expenses_delete ON public.expenses;
CREATE TRIGGER validate_expenses_delete
BEFORE DELETE ON public.expenses
FOR EACH ROW
EXECUTE FUNCTION public.validate_expense_delete();

CREATE OR REPLACE FUNCTION public.cleanup_expense_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM pg_catalog.set_config('settlex.via_expense_delete', 'on', true);
    BEGIN
        UPDATE public.trips
        SET expense_ids = pg_catalog.array_remove(expense_ids, OLD.id::TEXT),
            updated_at = pg_catalog.now()
        WHERE OLD.id::TEXT = ANY(expense_ids)
          AND id::TEXT IS DISTINCT FROM NULLIF(pg_catalog.current_setting('settlex.deleting_trip_id', true), '');
        PERFORM pg_catalog.set_config('settlex.via_expense_delete', 'off', true);
    EXCEPTION WHEN OTHERS THEN
        PERFORM pg_catalog.set_config('settlex.via_expense_delete', 'off', true);
        RAISE;
    END;

    RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS cleanup_expenses_delete ON public.expenses;
CREATE TRIGGER cleanup_expenses_delete
AFTER DELETE ON public.expenses
FOR EACH ROW
EXECUTE FUNCTION public.cleanup_expense_delete();

CREATE OR REPLACE FUNCTION public.validate_and_cleanup_trip_delete()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_caller TEXT;
BEGIN
    v_caller := public.settlex_wallet();

    IF v_caller IS NOT NULL AND v_caller <> OLD.created_by_wallet THEN
        RAISE EXCEPTION 'Only trip creator can delete trip';
    END IF;

    IF OLD.settled THEN
        RAISE EXCEPTION 'Cannot delete a settled trip';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM public.expenses e
        WHERE e.id::TEXT = ANY(OLD.expense_ids)
          AND (
              e.settled = true
              OR EXISTS (
                  SELECT 1 FROM jsonb_array_elements(e.shares) AS s
                  WHERE (s->>'paid')::boolean = true
              )
              OR EXISTS (
                  SELECT 1 FROM public.payments p WHERE p.expense_id = e.id
              )
          )
    ) THEN
        RAISE EXCEPTION 'Cannot delete a trip with paid shares or payments';
    END IF;

    IF OLD.expense_ids IS NOT NULL AND pg_catalog.cardinality(OLD.expense_ids) > 0 THEN
        PERFORM pg_catalog.set_config('settlex.deleting_trip_id', OLD.id::TEXT, true);
        BEGIN
            DELETE FROM public.expenses
            WHERE id::TEXT = ANY(OLD.expense_ids);
            PERFORM pg_catalog.set_config('settlex.deleting_trip_id', '', true);
        EXCEPTION WHEN OTHERS THEN
            PERFORM pg_catalog.set_config('settlex.deleting_trip_id', '', true);
            RAISE;
        END;
    END IF;

    RETURN OLD;
END;
$$;

DROP TRIGGER IF EXISTS validate_and_cleanup_trips_delete ON public.trips;
CREATE TRIGGER validate_and_cleanup_trips_delete
BEFORE DELETE ON public.trips
FOR EACH ROW
EXECUTE FUNCTION public.validate_and_cleanup_trip_delete();
