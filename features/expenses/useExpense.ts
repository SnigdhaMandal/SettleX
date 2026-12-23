import { useExpenseContext } from "@/features/expenses/ExpenseContext";

export function useExpense() {
  return useExpenseContext();
}
