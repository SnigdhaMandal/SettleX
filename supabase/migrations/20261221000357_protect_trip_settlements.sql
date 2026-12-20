-- Retain the ledger even if a future cleanup path bypasses the friendly error.
ALTER TABLE public.trip_settlements
    DROP CONSTRAINT IF EXISTS trip_settlements_trip_id_fkey,
    ADD CONSTRAINT trip_settlements_trip_id_fkey FOREIGN KEY (trip_id)
        REFERENCES public.trips(id) ON DELETE RESTRICT;

ALTER TABLE public.trips ADD COLUMN IF NOT EXISTS archived boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.validate_trip_archive()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
    IF public.settlex_wallet() IS DISTINCT FROM OLD.created_by_wallet THEN
        RAISE EXCEPTION 'Only the trip creator can archive or restore a trip';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS validate_trip_archive ON public.trips;
CREATE TRIGGER validate_trip_archive BEFORE UPDATE OF archived ON public.trips
FOR EACH ROW WHEN (OLD.archived IS DISTINCT FROM NEW.archived)
EXECUTE FUNCTION public.validate_trip_archive();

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

    IF EXISTS (SELECT 1 FROM public.trip_settlements WHERE trip_id = OLD.id) THEN
        RAISE EXCEPTION 'This trip has recorded transfers. Archive it instead to keep the payment history.';
    END IF;

    -- Deleting a trip with paid shares or settled status is strictly forbidden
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

    -- Clean up all associated expenses belonging to this trip
    IF OLD.expense_ids IS NOT NULL AND pg_catalog.cardinality(OLD.expense_ids) > 0 THEN
        DELETE FROM public.expenses
        WHERE id::TEXT = ANY(OLD.expense_ids);
    END IF;

    RETURN OLD;
END;
$$;
