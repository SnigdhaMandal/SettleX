/** @jest-environment jsdom */

import React from "react";
import { act, fireEvent, render, renderHook, screen, waitFor } from "@testing-library/react";
import ExpensesPage from "@/app/expenses/page";
import TripDetailPage from "@/app/trips/[id]/page";
import { useTripShareCoverage } from "@/features/trips/useTripShareCoverage";
import { useTripSettlements } from "@/features/trips/useTripSettlements";
import {
  fetchTripSettlements,
  type FetchTripSettlementsResult,
} from "@/lib/settlement/tripSettlements";
import type { Expense, Member } from "@/types/expense";
import type { Trip, TripSettlement } from "@/types/trip";

jest.mock("@/lib/freighter", () => ({ signXDR: jest.fn() }));

jest.mock("next/link", () => ({
  __esModule: true,
  default: ({
    children,
    href,
    onClick,
    ...props
  }: React.AnchorHTMLAttributes<HTMLAnchorElement> & {
    children: React.ReactNode;
    href: string;
  }) => (
    <a href={href} onClick={onClick} {...props}>
      {children}
    </a>
  ),
}));

jest.mock("next/navigation", () => ({
  useParams: () => ({ id: "trip-1" }),
}));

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

jest.mock("@/features/auth/components/AuthGuard", () => ({
  AuthGuard: ({ children }: { children: React.ReactNode }) => <>{children}</>,
}));

jest.mock("@/features/wallet/components/ConnectWalletButton", () => ({
  ConnectWalletButton: () => <button type="button">Connect Wallet</button>,
}));

jest.mock("@/components/ui/Modal", () => ({
  Modal: () => null,
}));

jest.mock("@/features/expenses/components/ExpenseForm", () => ({
  ExpenseForm: () => null,
}));

jest.mock("@/features/payments/components/PaymentStatus", () => ({
  PaymentStatus: () => null,
}));

jest.mock("@/features/payments/components/QRCodeDisplay", () => ({
  QRToggle: () => <div data-testid="qr-toggle" />,
}));

jest.mock("@/features/expenses/components/ReceiptModal", () => ({
  ReceiptModal: () => null,
}));

const ALICE_WALLET = "GAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
const BOB_WALLET = "GBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB";

const alice: Member = { id: "m-alice", name: "Alice", walletAddress: ALICE_WALLET };
const bob: Member = { id: "m-bob", name: "Bob", walletAddress: BOB_WALLET };

const trip: Trip = {
  id: "trip-1",
  name: "Weekend Trip",
  description: "Hotel and food",
  members: [alice, bob],
  expenseIds: ["exp-1"],
  settled: false,
  createdAt: "2026-01-01T00:00:00.000Z",
};

const expense: Expense = {
  id: "exp-1",
  title: "Hotel",
  totalAmount: "10.0000000",
  currency: "XLM",
  splitMode: "equal",
  paidByMemberId: alice.id,
  members: [alice, bob],
  shares: [
    { memberId: alice.id, name: "Alice", walletAddress: ALICE_WALLET, amount: "5.0000000", paid: true },
    { memberId: bob.id, name: "Bob", walletAddress: BOB_WALLET, amount: "5.0000000", paid: false },
  ],
  createdAt: "2026-01-01T00:00:00.000Z",
  settled: false,
};

const recordedSettlement: TripSettlement = {
  id: "s-1",
  tripId: "trip-1",
  fromMemberId: bob.id,
  toMemberId: alice.id,
  fromWallet: BOB_WALLET,
  toWallet: ALICE_WALLET,
  amount: "5.0000000",
  txHash: "a".repeat(64),
  createdAt: "2026-01-01T00:00:00.000Z",
};

jest.mock("@/features/wallet/useWallet", () => ({
  useWallet: () => ({
    publicKey: BOB_WALLET,
    isNetworkCompatible: true,
    refreshNetwork: jest.fn(async () => "TESTNET"),
    expectedNetwork: "TESTNET",
  }),
}));

jest.mock("@/features/auth/AuthContext", () => ({
  useAuth: () => ({
    user: { id: "u-1", displayName: "Bob" },
  }),
}));

jest.mock("@/components/ui/Toast", () => ({
  useToast: () => ({
    success: jest.fn(),
    error: jest.fn(),
    info: jest.fn(),
  }),
}));

jest.mock("@/features/trips/useTrip", () => ({
  useTrip: () => ({
    trips: [trip],
    getTrip: () => trip,
    settleTrip: jest.fn(async () => {}),
    addExpenseToTrip: jest.fn(),
  }),
}));

jest.mock("@/features/expenses/useExpense", () => ({
  useExpense: () => ({
    expenses: [expense],
    addExpense: jest.fn(),
    markSharePaid: jest.fn(),
  }),
}));

jest.mock("@/features/payments/useContractEvents", () => ({
  useContractEvents: () => ({
    events: [],
    latestLedger: 0,
    isLoading: false,
    error: null,
    refresh: jest.fn(async () => {}),
  }),
}));

jest.mock("@/features/payments/usePayment", () => ({
  usePayment: () => ({
    payShare: jest.fn(async () => {}),
    reconcileQrPayment: jest.fn(async () => false),
    paymentState: { status: "idle" },
    reset: jest.fn(),
    retryOnChainRecord: jest.fn(async () => {}),
    retryRecording: jest.fn(async () => {}),
    pendingShareIds: [],
  }),
}));

jest.mock("@/lib/settlement/tripSettlements", () => ({
  ...jest.requireActual("@/lib/settlement/tripSettlements"),
  fetchPendingSettlementRemote: jest.fn(async () => null),
  findRecentSettlementTransfer: jest.fn(async () => null),
  fetchTripSettlements: jest.fn(),
}));

describe("useTripSettlements and TripDetailPage settlement loading (Issue #345)", () => {
  const mockedFetch = jest.mocked(fetchTripSettlements);

  beforeEach(() => {
    jest.clearAllMocks();
  });

  it("nets across the entire trip and excludes unrelated expenses with the same member IDs", async () => {
    const reverse: Expense = {
      ...expense,
      id: "return",
      paidByMemberId: bob.id,
      shares: [{ ...expense.shares[0], paid: false }],
    };
    const linked = { ...trip, expenseIds: [expense.id, reverse.id] };
    const expenses = [expense, reverse, { ...expense, id: "unrelated" }];
    mockedFetch.mockResolvedValueOnce({ ok: true, settlements: [] });
    const { result } = renderHook(() => useTripShareCoverage(linked, expenses));
    await waitFor(() => expect(result.current.unavailable).toBe(false));
    expect(result.current.coverage.get(expense.id)?.get(bob.id)).toBe("offset");
    expect(result.current.coverage.get(reverse.id)?.get(alice.id)).toBe("offset");
    expect(result.current.coverage.has("unrelated")).toBe(false);
  });

  it.each([ExpensesPage, TripDetailPage])("hides Pay and QR on %p after a settlement", async (Page) => {
    mockedFetch.mockResolvedValueOnce({ ok: true, settlements: [recordedSettlement] });
    render(<Page />);
    fireEvent.click(screen.getByText("Hotel"));
    expect(screen.queryByTestId("qr-toggle")).toBeNull();
    expect(await screen.findByText(/Settled via net transfer/i)).toBeTruthy();
    expect(screen.queryByRole("button", { name: /^Pay\b/i })).toBeNull();
    expect(screen.queryByTestId("qr-toggle")).toBeNull();
    expect(screen.queryByText(/I paid via QR/i)).toBeNull();
  });

  it("keeps payment controls disabled on Expenses until a successful retry", async () => {
    mockedFetch.mockResolvedValueOnce({ ok: false, error: "Offline" });
    render(<ExpensesPage />);
    fireEvent.click(screen.getByText("Hotel"));
    await screen.findByRole("alert");
    expect((screen.getByRole("button", { name: /^Pay\b/i }) as HTMLButtonElement).disabled).toBe(true);
    expect(screen.queryByTestId("qr-toggle")).toBeNull();

    mockedFetch.mockResolvedValueOnce({ ok: true, settlements: [] });
    fireEvent.click(screen.getByRole("button", { name: "Retry" }));
    expect(await screen.findByTestId("qr-toggle")).toBeTruthy();
    expect((screen.getByRole("button", { name: /^Pay\b/i }) as HTMLButtonElement).disabled).toBe(false);
  });

  it("exposes loading and error states and clears error on retry", async () => {
    let resolveFirst!: (value: FetchTripSettlementsResult) => void;
    mockedFetch.mockImplementationOnce(
      () =>
        new Promise<FetchTripSettlementsResult>((resolve) => {
          resolveFirst = resolve;
        }),
    );

    const { result } = renderHook(() => useTripSettlements("trip-1"));
    expect(result.current.isLoading).toBe(true);
    expect(result.current.error).toBeNull();

    await act(async () => {
      resolveFirst({ ok: false, error: "Could not load settlements." });
    });

    await waitFor(() => {
      expect(result.current.isLoading).toBe(false);
    });
    expect(result.current.error).toBe("Could not load settlements.");
    expect(result.current.settlements).toEqual([]);

    mockedFetch.mockResolvedValueOnce({ ok: true, settlements: [recordedSettlement] });
    await act(async () => {
      await result.current.refresh();
    });

    expect(result.current.isLoading).toBe(false);
    expect(result.current.error).toBeNull();
    expect(result.current.settlements).toEqual([recordedSettlement]);
  });

  it("disables Pay and shows an error with Retry when settlements fail to load", async () => {
    let resolvePending!: (value: FetchTripSettlementsResult) => void;
    mockedFetch.mockImplementationOnce(
      () =>
        new Promise<FetchTripSettlementsResult>((resolve) => {
          resolvePending = resolve;
        }),
    );

    render(<TripDetailPage />);

    // While loading, expanding the expense shows Pay disabled
    fireEvent.click(screen.getByText("Hotel"));
    const expensePayWhileLoading = screen.getByRole("button", { name: /^Pay\b/i });
    expect((expensePayWhileLoading as HTMLButtonElement).disabled).toBe(true);

    // Also disabled on the Settle Up tab while loading
    fireEvent.click(screen.getByRole("button", { name: /Settle Up/i }));
    const settlePayWhileLoading = screen.getByRole("button", { name: /^Pay\b/i });
    expect((settlePayWhileLoading as HTMLButtonElement).disabled).toBe(true);

    // Fail the request
    await act(async () => {
      resolvePending({ ok: false, error: "Unable to reach server." });
    });

    const alert = await screen.findByRole("alert");
    expect(alert.textContent).toContain("Unable to reach server.");
    const retryButton = screen.getByRole("button", { name: /^Retry$/i });

    // Pay stays disabled on failure
    expect((screen.getByRole("button", { name: /^Pay\b/i }) as HTMLButtonElement).disabled).toBe(true);
    fireEvent.click(screen.getByRole("button", { name: /Expenses/i }));
    fireEvent.click(screen.getByText("Hotel"));
    expect((screen.getByRole("button", { name: /^Pay\b/i }) as HTMLButtonElement).disabled).toBe(true);

    // Retry succeeds with the recorded settlement, clearing the error and settling the trip
    mockedFetch.mockResolvedValueOnce({ ok: true, settlements: [recordedSettlement] });
    await act(async () => {
      fireEvent.click(retryButton);
    });

    await waitFor(() => {
      expect(screen.queryByRole("alert")).toBeNull();
    });
    expect(screen.getByText(/Settled via net transfer/i)).toBeTruthy();
  });
});
