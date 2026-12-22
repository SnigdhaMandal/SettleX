/** @jest-environment jsdom */

/**
 * Regression tests for the second half of "concurrent markSharePaid calls lose
 * updates on the shares JSONB blob".
 *
 * markSharePaid itself now goes through the row-locked mark_share_paid RPC.
 * updateExpense did not: it wrote the full row with no version predicate, so a
 * concurrent editor's write -- including a share someone had just settled
 * on-chain -- was silently clobbered by whoever wrote last.
 */
import React from "react";
import type { Expense } from "@/types/expense";
import { LS_EXPENSES, getWalletScopedKey } from "@/lib/utils/constants";

const { render, screen, waitFor, act } = require("@testing-library/react");

const WALLET = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3";

// Stable across renders: getClient lists `reconcile` as a dependency.
const mockReconcile = jest.fn(async () => {});
jest.mock("@/features/wallet/WalletContext", () => ({
  useWalletContext: () => ({ publicKey: WALLET, reconcile: mockReconcile }),
}));

jest.mock("@/lib/supabase/session", () => ({
  getAuthenticatedClient: jest.fn(),
  requireAuthenticatedClient: jest.fn(),
  clearWalletSession: jest.fn(),
  hasProvenSession: jest.fn(() => true),
  onSessionChange: jest.fn(() => () => {}),
}));

const { getAuthenticatedClient, requireAuthenticatedClient } = require("@/lib/supabase/session");
const { ExpenseProvider, useExpenseContext } = require("@/features/expenses/ExpenseContext");

/** The row as the database holds it, shared by the mock client below. */
let dbRow: Record<string, unknown>;
/** Set to simulate another writer committing between our read and our write. */
let concurrentWriter: (() => void) | null = null;
let updatePayloads: Record<string, unknown>[] = [];

function baseRow() {
  return {
    id: "exp-1",
    title: "Team Dinner",
    description: null,
    total_amount: "100.0000000",
    currency: "XLM",
    split_mode: "equal",
    paid_by_member_id: "m1",
    members: [{ id: "m1", name: "Alice" }, { id: "m2", name: "Bob" }],
    shares: [
      { memberId: "m1", name: "Alice", amount: "50.0000000", paid: false },
      { memberId: "m2", name: "Bob", amount: "50.0000000", paid: false },
    ],
    created_at: "2026-01-01T00:00:00Z",
    settled: false,
    version: 1,
    created_by_wallet: WALLET,
    member_wallets: [WALLET],
    accepted_wallets: [WALLET],
  };
}

// Simulate the RPC's row lock and version predicate.
function makeClient() {
  return {
    rpc: async (name: string, args: Record<string, unknown>) => {
      expect(name).toBe("update_expense");
      expect(args).not.toHaveProperty("p_shares");
      concurrentWriter?.();
      concurrentWriter = null;
      updatePayloads.push(args);
      if (args.p_version !== dbRow.version) return { data: [], error: null };
      dbRow.title = args.p_title;
      dbRow.version = Number(dbRow.version) + 1;
      return { data: [{ ...dbRow }], error: null };
    },
    from: () => {
      const builder = {
        select: () => builder,
        eq: () => builder,
        single: async () => ({ data: { ...dbRow }, error: null }),
        order: async () => ({ data: [{ ...dbRow }], error: null }),
      };
      return builder;
    },
    channel: () => {
      // `.on()` chains, so it has to return the channel itself.
      const ch: Record<string, unknown> = {};
      ch.on = () => ch;
      ch.subscribe = () => ch;
      return ch;
    },
    removeChannel: () => {},
  };
}

let ctx: { expenses: Expense[]; updateExpense: (id: string, u: Partial<Expense>) => Promise<void> };

function Probe() {
  ctx = useExpenseContext();
  return <div data-testid="titles">{ctx.expenses.map((e) => e.title).join("|")}</div>;
}

beforeEach(async () => {
  localStorage.clear();
  updatePayloads = [];
  concurrentWriter = null;
  dbRow = baseRow();

  const client = makeClient();
  getAuthenticatedClient.mockResolvedValue(client);
  requireAuthenticatedClient.mockResolvedValue(client);

  render(
    <ExpenseProvider>
      <Probe />
    </ExpenseProvider>,
  );
  await waitFor(() => expect(screen.getByTestId("titles").textContent).toBe("Team Dinner"));
});

describe("updateExpense concurrency", () => {
  it("guards the write with the version it read", async () => {
    await act(async () => {
      await ctx.updateExpense("exp-1", { title: "Renamed" });
    });

    expect(updatePayloads[0].p_version).toBe(1);
    expect(dbRow.title).toBe("Renamed");
  });

  it("uses the version captured by the form even after a refresh", async () => {
    let thrown: unknown;
    await act(async () => {
      await ctx.updateExpense("exp-1", { title: "Latest" });
    });
    await act(async () => {
      thrown = await ctx.updateExpense("exp-1", { title: "Stale", version: 1 }).catch((e: unknown) => e);
    });
    expect((thrown as Error).message).toMatch(/changed by someone else/i);
    expect(dbRow.title).toBe("Latest");
  });

  it("does not clobber a share settled by a concurrent writer", async () => {
    // Bob pays while Alice has the edit form open.
    concurrentWriter = () => {
      dbRow.version = 2;
      dbRow.shares = [
        { memberId: "m1", name: "Alice", amount: "50.0000000", paid: false },
        { memberId: "m2", name: "Bob", amount: "50.0000000", paid: true, txHash: "tx-bob" },
      ];
    };

    let thrown: unknown;
    await act(async () => {
      thrown = await ctx.updateExpense("exp-1", { title: "Renamed" }).catch((e: unknown) => e);
    });
    expect((thrown as Error).message).toMatch(/changed by someone else/i);

    // Bob's on-chain payment survived — the whole point of the guard.
    const shares = dbRow.shares as { memberId: string; paid: boolean }[];
    expect(shares.find((s) => s.memberId === "m2")?.paid).toBe(true);
    expect(dbRow.title).toBe("Team Dinner");
  });

  it("refreshes local state to the winning row instead of the stale copy", async () => {
    concurrentWriter = () => {
      dbRow.version = 2;
      dbRow.title = "Winner";
    };

    let thrown: unknown;
    await act(async () => {
      thrown = await ctx.updateExpense("exp-1", { title: "Loser" }).catch((e: unknown) => e);
    });
    expect((thrown as Error).message).toMatch(/changed by someone else/i);

    // Not rolled back to the pre-edit copy, and not left showing "Loser".
    await waitFor(() => expect(screen.getByTestId("titles").textContent).toBe("Winner"));
  });

  it("adopts the stored version so a follow-up edit is checked against it", async () => {
    await act(async () => {
      await ctx.updateExpense("exp-1", { title: "First" });
    });
    await act(async () => {
      await ctx.updateExpense("exp-1", { title: "Second" });
    });

    // Second write guarded on v2 (not a stale v1) and landed.
    expect(updatePayloads[1].p_version).toBe(2);
    expect(dbRow.title).toBe("Second");
  });
});
