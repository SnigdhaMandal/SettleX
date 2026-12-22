/** @jest-environment jsdom */

import React from "react";
import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { SettlementSummary } from "@/features/trips/components/SettlementSummary";
import { buildPaymentTransaction } from "@/lib/stellar/buildTransaction";
import { settlementMemo } from "@/lib/stellar/memo";
import { recordPaymentOnChain } from "@/lib/stellar/contract";
import { getAuthenticatedClient } from "@/lib/supabase/session";
import {
  deletePendingSettlementRemote,
  fetchPendingSettlementRemote,
  findRecentSettlementTransfer,
  recordTripSettlement,
  syncPendingSettlementRemote,
  type PendingSettlement,
} from "@/lib/settlement/tripSettlements";
import type { Expense, Member } from "@/types/expense";
import type { Trip, TripSettlement } from "@/types/trip";

jest.mock("framer-motion", () => {
  const strip = ({
    children,
    layout,
    initial,
    animate,
    exit,
    transition,
    ...props
  }: React.HTMLAttributes<HTMLDivElement> & Record<string, unknown>) => (
    <div {...props}>{children}</div>
  );
  return {
    motion: { div: strip },
    AnimatePresence: ({ children }: { children: React.ReactNode }) => <>{children}</>,
  };
});

jest.mock("@/lib/stellar/buildTransaction", () => ({
  buildPaymentTransaction: jest.fn(),
}));

jest.mock("@/lib/stellar/submitTransaction", () => ({
  submitSignedTransaction: jest.fn(),
  inspectSignedTransaction: jest.fn(() => ({
    hash: "b".repeat(64),
    validUntil: null,
  })),
  isSubmissionIndeterminate: jest.fn(() => false),
}));

jest.mock("@/lib/stellar/contract", () => ({
  recordPaymentOnChain: jest.fn(),
}));

jest.mock("@/lib/freighter", () => ({
  signXDR: jest.fn(),
}));

jest.mock("@/features/wallet/useWallet", () => ({
  useWallet: jest.fn(),
}));

jest.mock("@/components/ui/Toast", () => ({
  useToast: jest.fn(),
}));

jest.mock("@/lib/supabase/session", () => ({
  getAuthenticatedClient: jest.fn(),
  requireAuthenticatedClient: jest.fn(async () => {
    throw new Error("not used: recordTripSettlement is mocked");
  }),
}));

jest.mock("@/lib/settlement/tripSettlements", () => ({
  ...jest.requireActual("@/lib/settlement/tripSettlements"),
  recordTripSettlement: jest.fn(),
}));

const SENDER_WALLET = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const RECEIVER_WALLET = "GBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";
const TX_HASH = "d".repeat(64);
const OLD_HASH = "e".repeat(64);

const alice: Member = { id: "member-alice", name: "Alice", walletAddress: RECEIVER_WALLET };
const bob: Member = { id: "member-bob", name: "Bob", walletAddress: SENDER_WALLET };

const trip: Trip = {
  id: "trip-1",
  name: "Mountain Trip",
  description: "Cabin",
  members: [alice, bob],
  expenseIds: ["exp-1"],
  settled: false,
  createdAt: "2026-01-01T00:00:00.000Z",
};

const expenses: Expense[] = [
  {
    id: "exp-1",
    title: "Cabin",
    totalAmount: "20.0000000",
    currency: "XLM",
    splitMode: "equal",
    paidByMemberId: alice.id,
    members: [alice, bob],
    shares: [
      { memberId: alice.id, name: "Alice", walletAddress: RECEIVER_WALLET, amount: "10.0000000", paid: true },
      { memberId: bob.id, name: "Bob", walletAddress: SENDER_WALLET, amount: "10.0000000", paid: false },
    ],
    createdAt: "2026-01-01T00:00:00.000Z",
    settled: false,
  },
];

describe("Cross-device pending settlement protection (Issue #346)", () => {
  const originalFetch = global.fetch;
  const mockedGetClient = jest.mocked(getAuthenticatedClient);
  const mockedUseWallet = jest.requireMock("@/features/wallet/useWallet").useWallet;
  const mockedUseToast = jest.requireMock("@/components/ui/Toast").useToast;

  beforeEach(() => {
    jest.clearAllMocks();
    window.localStorage.clear();
    mockedGetClient.mockResolvedValue(null);
    (global as unknown as { fetch: jest.Mock }).fetch = jest.fn(async () => ({
      status: 404,
      ok: false,
      json: async () => ({}),
    }));
    mockedUseWallet.mockReturnValue({
      publicKey: SENDER_WALLET,
      isNetworkCompatible: true,
      refreshNetwork: jest.fn(async () => "TESTNET"),
      expectedNetwork: "TESTNET",
    });
    mockedUseToast.mockReturnValue({
      success: jest.fn(),
      error: jest.fn(),
      info: jest.fn(),
    });
    jest.mocked(recordPaymentOnChain).mockResolvedValue({ success: true, ledger: 200 });
    jest.mocked(recordTripSettlement).mockResolvedValue({
      id: "s-1",
      tripId: "trip-1",
      fromMemberId: bob.id,
      toMemberId: alice.id,
      fromWallet: SENDER_WALLET,
      toWallet: RECEIVER_WALLET,
      amount: "10.0000000",
      txHash: TX_HASH,
      createdAt: "2026-01-01T00:00:00.000Z",
    } satisfies TripSettlement);
  });

  afterAll(() => {
    global.fetch = originalFetch;
  });

  it("mirrors pending settlements to and from Supabase pending_settlements", async () => {
    const upsert = jest.fn().mockResolvedValue({ error: null });
    const maybeSingle = jest.fn().mockResolvedValue({
      data: {
        trip_id: "trip-1",
        from_member_id: bob.id,
        to_member_id: alice.id,
        from_wallet: SENDER_WALLET,
        to_wallet: RECEIVER_WALLET,
        amount: "10.0000000",
        tx_hash: TX_HASH,
        status: "submitted",
        ledger: 123,
        valid_until: null,
        created_at: "2026-01-01T00:00:00.000Z",
        updated_at: "2026-01-01T00:00:00.000Z",
      },
      error: null,
    });
    const eqSelectWallet = jest.fn(() => ({ maybeSingle }));
    const eqSelectTo = jest.fn(() => ({ eq: eqSelectWallet }));
    const eqSelectFrom = jest.fn(() => ({ eq: eqSelectTo }));
    const eqSelectTrip = jest.fn(() => ({ eq: eqSelectFrom }));
    const select = jest.fn(() => ({ eq: eqSelectTrip }));

    const eqDeleteHash = jest.fn().mockResolvedValue({ error: null });
    const eqDeleteTo = jest.fn(() => ({ eq: eqDeleteHash }));
    const eqDeleteFrom = jest.fn(() => ({ eq: eqDeleteTo }));
    const eqDeleteTrip = jest.fn(() => ({ eq: eqDeleteFrom }));
    const del = jest.fn(() => ({ eq: eqDeleteTrip }));

    mockedGetClient.mockResolvedValue({
      from: jest.fn(() => ({ upsert, select, delete: del })),
    } as never);

    const entry: PendingSettlement = {
      tripId: "trip-1",
      fromMemberId: bob.id,
      toMemberId: alice.id,
      fromWallet: SENDER_WALLET,
      toWallet: RECEIVER_WALLET,
      amount: "10.0000000",
      txHash: TX_HASH,
      status: "submitted",
      ledger: 123,
      createdAt: "2026-01-01T00:00:00.000Z",
    };

    expect(await syncPendingSettlementRemote(entry)).toBe(true);
    expect(upsert).toHaveBeenCalledWith(
      expect.objectContaining({
        trip_id: "trip-1",
        from_member_id: bob.id,
        to_member_id: alice.id,
        tx_hash: TX_HASH,
        status: "submitted",
      }),
      { onConflict: "trip_id,from_member_id,to_member_id" },
    );

    const fetched = await fetchPendingSettlementRemote(SENDER_WALLET, "trip-1", bob.id, alice.id);
    expect(fetched).toMatchObject({ txHash: TX_HASH, status: "submitted", ledger: 123 });

    await deletePendingSettlementRemote(SENDER_WALLET, "trip-1", bob.id, alice.id, TX_HASH);
    expect(eqDeleteHash).toHaveBeenCalledWith("tx_hash", TX_HASH);
  });

  it("blocks Pay on a second device when pending_settlements has a sent unrecorded transfer", async () => {
    const maybeSingle = jest.fn().mockResolvedValue({
      data: {
        trip_id: "trip-1",
        from_member_id: bob.id,
        to_member_id: alice.id,
        from_wallet: SENDER_WALLET,
        to_wallet: RECEIVER_WALLET,
        amount: "10.0000000",
        tx_hash: TX_HASH,
        status: "submitted",
        ledger: 456,
        valid_until: null,
        created_at: "2026-01-01T00:00:00.000Z",
        updated_at: "2026-01-01T00:00:00.000Z",
      },
      error: null,
    });
    const eqSelectWallet = jest.fn(() => ({ maybeSingle }));
    const eqSelectTo = jest.fn(() => ({ eq: eqSelectWallet }));
    const eqSelectFrom = jest.fn(() => ({ eq: eqSelectTo }));
    const eqSelectTrip = jest.fn(() => ({ eq: eqSelectFrom }));
    const select = jest.fn(() => ({ eq: eqSelectTrip }));
    const eqDeleteHash = jest.fn().mockResolvedValue({ error: null });
    const eqDeleteTo = jest.fn(() => ({ eq: eqDeleteHash }));
    const eqDeleteFrom = jest.fn(() => ({ eq: eqDeleteTo }));
    const eqDeleteTrip = jest.fn(() => ({ eq: eqDeleteFrom }));
    const del = jest.fn(() => ({ eq: eqDeleteTrip }));

    mockedGetClient.mockResolvedValue({
      from: jest.fn(() => ({ select, delete: del })),
    } as never);

    render(<SettlementSummary trip={trip} expenses={expenses} />);

    // Second device has empty localStorage; DB mirror blocks Pay and offers Retry recording.
    await waitFor(() => {
      expect(screen.getByText("Retry recording")).toBeTruthy();
    });
    expect(screen.queryByRole("button", { name: /pay 10/i })).toBeNull();
    expect(buildPaymentTransaction).not.toHaveBeenCalled();

    fireEvent.click(screen.getByText("Retry recording"));
    await waitFor(() => {
      expect(recordTripSettlement).toHaveBeenCalledWith(
        SENDER_WALLET,
        expect.objectContaining({ txHash: TX_HASH }),
      );
    });
  });

  it("blocks Pay on a second device when Horizon shows a recent unrecorded transfer with the settlement memo", async () => {
    const memo = settlementMemo("trip-1", SENDER_WALLET, RECEIVER_WALLET);
    (global as unknown as { fetch: jest.Mock }).fetch = jest.fn(async () => ({
      ok: true,
      status: 200,
      json: async () => ({
        _embedded: {
          records: [
            // Failed attempt and already-recorded settlement must be ignored
            { hash: "f".repeat(64), successful: false, memo_type: "text", memo },
            { hash: OLD_HASH, successful: true, memo_type: "text", memo },
            {
              hash: TX_HASH,
              successful: true,
              memo_type: "text",
              memo,
              ledger: 789,
              created_at: "2026-01-01T00:05:00.000Z",
            },
          ],
        },
      }),
    }));

    const found = await findRecentSettlementTransfer({
      tripId: "trip-1",
      fromWallet: SENDER_WALLET,
      toWallet: RECEIVER_WALLET,
      fromMemberId: bob.id,
      toMemberId: alice.id,
      amount: "10.0000000",
      recordedTxHashes: [OLD_HASH],
    });
    expect(found).toMatchObject({ txHash: TX_HASH, status: "submitted", ledger: 789 });

    render(<SettlementSummary trip={trip} expenses={expenses} />);

    await waitFor(() => {
      expect(screen.getByText("Retry recording")).toBeTruthy();
    });
    expect(screen.queryByRole("button", { name: /pay 10/i })).toBeNull();
    expect(buildPaymentTransaction).not.toHaveBeenCalled();
  });
});
