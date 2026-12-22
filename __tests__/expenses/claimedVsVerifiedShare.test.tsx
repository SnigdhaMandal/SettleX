/** @jest-environment jsdom */

import React from "react";
import { render, screen } from "@testing-library/react";
import { PaymentRow } from "@/features/expenses/components/PaymentRow";
import { deriveRawDebts } from "@/lib/settlement/netBalance";
import type { Expense, SplitShare } from "@/types/expense";

jest.mock("@/features/wallet/useWallet", () => ({
  useWallet: () => ({ isNetworkCompatible: true }),
}));

describe("Verified vs Claimed share payments (Issue #350)", () => {
  const CREDITOR_WALLET = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAWHF";
  const DEBTOR_WALLET = "GDQNY3PBOJOKYZSRMK2S7LHHGWZIUISD4QORETLMXEWXBI7KFZZMKTL3";
  const TX_HASH = "f".repeat(64);

  it("shows unverified shares as Claimed (not Paid) to the creditor", () => {
    const claimedShare: SplitShare = {
      memberId: "m-bob",
      name: "Bob",
      walletAddress: DEBTOR_WALLET,
      amount: "25.0000000",
      paid: false,
      claimed: true,
      verified: false,
      txHash: TX_HASH,
      paidBy: DEBTOR_WALLET,
    };

    render(
      <PaymentRow
        share={claimedShare}
        expenseId="exp-1"
        index={0}
        connectedWalletAddress={CREDITOR_WALLET}
        payerWalletAddress={CREDITOR_WALLET}
      />,
    );

    expect(screen.getByText("Claimed")).toBeDefined();
    expect(screen.queryByText(/✓ Paid/i)).toBeNull();
    expect(screen.getByText("View receipt")).toBeDefined();
  });

  it("shows Horizon-verified shares as Verified and Paid to the creditor", () => {
    const verifiedShare: SplitShare = {
      memberId: "m-bob",
      name: "Bob",
      walletAddress: DEBTOR_WALLET,
      amount: "25.0000000",
      paid: true,
      claimed: false,
      verified: true,
      txHash: TX_HASH,
      paidBy: DEBTOR_WALLET,
    };

    render(
      <PaymentRow
        share={verifiedShare}
        expenseId="exp-1"
        index={0}
        connectedWalletAddress={CREDITOR_WALLET}
        payerWalletAddress={CREDITOR_WALLET}
      />,
    );

    expect(screen.getByText("Verified")).toBeDefined();
    expect(screen.getByText(/✓ Paid/i)).toBeDefined();
    expect(screen.queryByText("Claimed")).toBeNull();
  });

  it("does not clear net debts for claimed/unverified shares", () => {
    const expense: Expense = {
      id: "exp-1",
      title: "Dinner",
      totalAmount: "50.0000000",
      currency: "XLM",
      splitMode: "equal",
      paidByMemberId: "m-alice",
      members: [
        { id: "m-alice", name: "Alice", walletAddress: CREDITOR_WALLET },
        { id: "m-bob", name: "Bob", walletAddress: DEBTOR_WALLET },
      ],
      shares: [
        {
          memberId: "m-bob",
          name: "Bob",
          walletAddress: DEBTOR_WALLET,
          amount: "25.0000000",
          paid: false,
          claimed: true,
          verified: false,
          txHash: TX_HASH,
        },
      ],
      createdAt: "2026-01-01T00:00:00.000Z",
      settled: false,
    };

    expect(deriveRawDebts([expense])).toHaveLength(1);
  });
});
