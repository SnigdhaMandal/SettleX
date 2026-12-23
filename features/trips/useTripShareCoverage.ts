"use client";

import { useMemo } from "react";
import { useContractEvents } from "@/features/payments/useContractEvents";
import { useTripSettlements } from "@/features/trips/useTripSettlements";
import { netSettledShares, type NetSettledReason } from "@/lib/settlement/netBalance";
import type { Expense } from "@/types/expense";
import type { Trip } from "@/types/trip";

// Netting must include the entire trip, even when only one expense is open.
export function useTripShareCoverage(trip: Trip | undefined, expenses: Expense[]) {
  const history = useContractEvents(trip?.id);
  const transfers = useTripSettlements(trip?.id);
  const tripExpenses = useMemo(
    () => trip ? expenses.filter((expense) => trip.expenseIds.includes(expense.id)) : [],
    [expenses, trip],
  );
  const coverage = useMemo(() => {
    const covered = netSettledShares(tripExpenses, transfers.settlements, history.events);
    const byExpense = new Map<string, Map<string, NetSettledReason>>();
    for (const expense of tripExpenses) {
      const members = new Map<string, NetSettledReason>();
      for (const share of expense.shares) {
        const reason = covered.get(`${expense.id}:${share.memberId}`);
        if (reason) members.set(share.memberId, reason);
      }
      byExpense.set(expense.id, members);
    }
    return byExpense;
  }, [tripExpenses, transfers.settlements, history.events]);

  return {
    ...transfers,
    tripExpenses,
    coverage,
    onChainEvents: history.events,
    eventsError: history.error,
    unavailable: Boolean(trip && (transfers.isLoading || transfers.error || history.isLoading)),
  };
}
