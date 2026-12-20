"use client";

import React, { useEffect, useState } from "react";
import Link from "next/link";
import { useParams } from "next/navigation";
import { motion, AnimatePresence } from "framer-motion";
import {
  ArrowLeft,
  ReceiptText,
  Scale,
  Plus,
  Users,
  CheckCheck,
  ExternalLink,
  ChevronRight,
  Inbox,
  CheckCircle2,
} from "lucide-react";
import { useTrip } from "@/hooks/useTrip";
import { useExpense } from "@/hooks/useExpense";
import { usePayment } from "@/hooks/usePayment";
import { useContractEvents } from "@/hooks/useContractEvents";
import { useTripSettlements } from "@/hooks/useTripSettlements";
import { deriveRawDebts, memberBalances, netSettledShares, type NetSettledReason } from "@/lib/settlement/netBalance";
import { ConnectWalletButton } from "@/components/wallet/ConnectWalletButton";
import { AuthGuard } from "@/components/auth/AuthGuard";
import { Modal } from "@/components/ui/Modal";
import { ExpenseForm } from "@/components/expenses/ExpenseForm";
import { SplitCalculator } from "@/components/expenses/SplitCalculator";
import { SettlementSummary } from "@/components/trips/SettlementSummary";
import { PaymentStatus } from "@/components/payment/PaymentStatus";
import { useWallet } from "@/hooks/useWallet";
import { useAuth } from "@/context/AuthContext";
import { useToast } from "@/components/ui/Toast";
import { reportError } from "@/lib/observability/logger";
import { formatXLM } from "@/lib/utils";
import { stroopsToXlm, xlmToStroops } from "@/lib/split/calculator";
import type { Expense, Member, SplitShare } from "@/types/expense";

type Tab = "expenses" | "settle";

// ─── Expandable Expense Card (with full payment capability) ───────────────────

function TripExpenseCard({
  expense,
  currentUserPublicKey,
  tripId,
  netSettled,
  disablePay = false,
}: {
  expense: Expense;
  currentUserPublicKey?: string | null;
  tripId: string;
  /** Unpaid shares of this expense covered by netting, by member id (Issue #203). */
  netSettled: Map<string, NetSettledReason>;
  disablePay?: boolean;
}) {
  const [expanded, setExpanded] = useState(false);
  const [payingShareId, setPayingShareId] = useState<string | null>(null);
  const { payShare, reconcileQrPayment, paymentState, reset, retryOnChainRecord, retryRecording, pendingShareIds } = usePayment({ expenseId: expense.id });

  const paidCount = expense.shares.filter((s) => s.paid || netSettled.has(s.memberId)).length;
  const fullySettled = expense.settled || paidCount === expense.shares.length;
  const payer = expense.members.find((m) => m.id === expense.paidByMemberId);
  const createdAt = new Date(expense.createdAt).toLocaleDateString("en-US", {
    month: "short",
    day: "numeric",
    year: "numeric",
  });

  const handlePay = async (share: SplitShare) => {
    setPayingShareId(share.memberId);
    await payShare({
      share,
      expenseTitle: expense.title,
      payerWalletAddress: payer?.walletAddress ?? "",
      tripId,
    });
    setPayingShareId(null);
  };

  const handleReconcileQr = (share: SplitShare, txHash: string) =>
    reconcileQrPayment({
      share,
      payerWalletAddress: payer?.walletAddress ?? "",
      tripId: tripId,
      txHash,
    });

  return (
    <motion.div
      layout
      initial={{ opacity: 0, y: 10 }}
      animate={{ opacity: 1, y: 0 }}
      exit={{ opacity: 0, scale: 0.97 }}
      className="bg-white rounded-2xl border border-[#E5E5E5] overflow-hidden hover:border-[#D0D0D0] transition-all"
    >
      {/* Header row — click to expand */}
      <button
        className="w-full flex items-start sm:items-center justify-between gap-3 p-4 text-left"
        onClick={() => setExpanded((v) => !v)}
      >
        <div className="flex items-center gap-3 min-w-0">
          <div className="w-9 h-9 rounded-xl bg-[#0F0F14] flex items-center justify-center shrink-0">
            <ReceiptText size={15} className="text-[#B9FF66]" />
          </div>
          <div className="min-w-0">
            <p className="text-sm font-bold text-[#0F0F14] truncate">{expense.title}</p>
            <p className="text-xs text-[#AAA] leading-relaxed">
              {formatXLM(expense.totalAmount)} XLM &middot; {expense.members.length} members &middot; {createdAt}
            </p>
          </div>
        </div>
        <div className="flex items-center gap-2 shrink-0">
          {fullySettled ? (
            <span className="text-[10px] font-bold uppercase tracking-wider px-2 py-0.5 bg-[#B9FF66]/30 text-[#2D6600] rounded-full">
              Settled
            </span>
          ) : (
            <span className="text-xs text-[#888]">
              {paidCount}/{expense.shares.length} paid
            </span>
          )}
          <ChevronRight
            size={14}
            className={`text-[#CCC] transition-transform duration-200 ${expanded ? "rotate-90" : ""}`}
          />
        </div>
      </button>

      {/* Progress bar */}
      {expense.shares.length > 0 && (
        <div className="h-0.5 w-full bg-[#F0F0F0]">
          <div
            className="h-full bg-[#B9FF66] transition-all duration-500"
            style={{ width: `${(paidCount / expense.shares.length) * 100}%` }}
          />
        </div>
      )}

      {/* Expanded — SplitCalculator with Pay buttons */}
      <AnimatePresence initial={false}>
        {expanded && (
          <motion.div
            key="detail"
            initial={{ height: 0, opacity: 0 }}
            animate={{ height: "auto", opacity: 1 }}
            exit={{ height: 0, opacity: 0 }}
            transition={{ duration: 0.25, ease: [0.22, 1, 0.36, 1] }}
            className="overflow-hidden"
          >
            <div className="px-4 pt-3 pb-4 border-t border-[#F5F5F5]">
              {expense.description && (
                <p className="text-xs text-[#888] mb-3 leading-relaxed">{expense.description}</p>
              )}
              <SplitCalculator
                shares={expense.shares}
                expenseId={expense.id}
                payerName={payer?.name ?? "Payer"}
                payerWalletAddress={payer?.walletAddress}
                totalAmount={expense.totalAmount}
                expenseTitle={expense.title}
                onPay={handlePay}
                onReconcileQr={handleReconcileQr}
                payingShareId={payingShareId ?? undefined}
                pendingShareIds={pendingShareIds}
                netSettledShares={netSettled}
                disablePay={disablePay}
                connectedWalletAddress={currentUserPublicKey}
              />
              {paymentState.status !== "idle" && (
                <div className="mt-3">
                  <PaymentStatus
                    state={paymentState}
                    onReset={reset}
                    onRetryOnChain={retryOnChainRecord}
                    onRetryRecording={retryRecording}
                  />
                </div>
              )}
              <div className="mt-3 pt-3 border-t border-[#F5F5F5]">
                <span className="text-[10px] uppercase tracking-wider font-semibold text-[#CCC]">
                  Split: {expense.splitMode}
                </span>
              </div>
            </div>
          </motion.div>
        )}
      </AnimatePresence>
    </motion.div>
  );
}

// ─── Page ─────────────────────────────────────────────────────────────────────

export default function TripDetailPage() {
  const params = useParams<{ id: string }>();
  const { getTrip, settleTrip, addExpenseToTrip } = useTrip();
  const { expenses, addExpense } = useExpense();
  const { publicKey } = useWallet();
  const { user } = useAuth();
  const { success: toastSuccess, error: toastError } = useToast();

  const [activeTab, setActiveTab] = useState<Tab>("expenses");
  const [showExpenseForm, setShowExpenseForm] = useState(false);

  const trip = getTrip(params.id);

  const { events: onChainEvents, error: eventsError } = useContractEvents(trip?.id);
  const {
    settlements,
    isLoading: settlementsLoading,
    error: settlementsError,
    addSettlement,
    refresh: refreshSettlements,
  } = useTripSettlements(trip?.id);
  const settlementsUnavailable = settlementsLoading || Boolean(settlementsError);

  // Use persisted payments only. The database rechecks under row locks.
  useEffect(() => {
    if (!trip || trip.settled || settlementsUnavailable) return;
    const linked = expenses.filter((e) => trip.expenseIds.includes(e.id));
    if (!linked.length || linked.length !== trip.expenseIds.length) return;

    // A linked expense may use different local member IDs for the same wallet.
    const balances = memberBalances(
      deriveRawDebts(linked).map((d) => ({
        ...d, fromId: d.fromWallet || d.fromId, toId: d.toWallet || d.toId,
      })),
      settlements.map((s) => ({
        ...s, fromMemberId: s.fromWallet || s.fromMemberId, toMemberId: s.toWallet || s.toMemberId,
      })),
    );
    if (Array.from(balances.values()).some((balance) => balance !== 0n)) return;

    settleTrip(trip.id).catch((err) => {
      reportError("trip.auto_settle_failed", err, { fields: { tripId: trip.id } });
    });
  }, [expenses, trip, settlements, settlementsUnavailable, settleTrip]);

  // Trip not found
  if (!trip) {
    return (
      <AuthGuard>
        <div className="min-h-screen bg-[#F6F6F6] flex flex-col items-center justify-center gap-4">
          <p className="text-[#888]">Trip not found.</p>
          <Link
            href="/trips"
            className="text-sm font-semibold text-[#0F0F14] underline"
          >
            Back to Trips
          </Link>
        </div>
      </AuthGuard>
    );
  }

  const tripExpenses = expenses.filter((e) => trip.expenseIds.includes(e.id));
  // Shares a recorded settle-up transfer (or exact offsetting) has covered,
  // keyed `${expenseId}:${memberId}` (Issue #203).
  const netCovered = netSettledShares(tripExpenses, settlements, onChainEvents);
  const netCoveredFor = (expenseId: string) => {
    const out = new Map<string, NetSettledReason>();
    netCovered.forEach((reason, key) => {
      const [eid, memberId] = [key.slice(0, key.indexOf(":")), key.slice(key.indexOf(":") + 1)];
      if (eid === expenseId) out.set(memberId, reason);
    });
    return out;
  };
  const isShareSettled = (expenseId: string, share: SplitShare) =>
    share.paid || netCovered.has(`${expenseId}:${share.memberId}`);
  const totalStroops = tripExpenses.reduce(
    (sum, e) => {
      try {
        return sum + xlmToStroops(e.totalAmount || "0");
      } catch {
        return sum;
      }
    },
    0n
  );
  const paidShares = tripExpenses
    .flatMap((e) => e.shares.map((s) => isShareSettled(e.id, s)))
    .filter(Boolean).length;
  const totalShares = tripExpenses.flatMap((e) => e.shares).length;

  // Per-member settlement: find all shares belonging to the connected wallet
  const myShares = tripExpenses.flatMap((e) =>
    e.shares
      .filter((s) => s.walletAddress === publicKey)
      .map((s) => ({ share: s, settled: isShareSettled(e.id, s) }))
  );
  const myPaidShares = myShares.filter((s) => s.settled);
  const myFullySettled = myShares.length > 0 && myShares.every((s) => s.settled);

  return (
    <AuthGuard>
      <div className="min-h-screen bg-[#F6F6F6]">
        {/* Nav */}
        <nav className="sticky top-0 z-40 flex items-center justify-between gap-2 px-4 sm:px-6 py-3 border-b border-[#E5E5E5] bg-white/90 backdrop-blur-xl">
          <div className="flex items-center gap-2 sm:gap-3 min-w-0">
            <Link
              href="/trips"
              className="flex items-center gap-1.5 text-sm text-[#888] hover:text-[#0F0F14] transition-colors shrink-0"
            >
              <ArrowLeft size={14} />
              <span className="hidden sm:inline">Trips</span>
            </Link>
            <span className="text-[#E5E5E5] hidden sm:inline">/</span>
            <span className="text-sm font-bold text-[#0F0F14] max-w-[120px] sm:max-w-[220px] truncate">
              {trip.name}
            </span>
          </div>
          <ConnectWalletButton className="shrink-0" />
        </nav>

        <main className="max-w-2xl mx-auto px-4 sm:px-6 py-8">
          {/* Trip header */}
          <div className="bg-white rounded-2xl border border-[#E5E5E5] p-5 mb-6">
            <div className="flex items-start justify-between gap-3">
              <div>
                <div className="flex items-center gap-2 mb-1">
                  <h1 className="text-lg font-black text-[#0F0F14]">{trip.name}</h1>
                  {trip.settled && (
                    <span className="inline-flex items-center gap-1 text-[10px] font-bold uppercase px-2 py-0.5 bg-[#B9FF66]/30 text-[#2D6600] rounded-full">
                      <CheckCheck size={9} />
                      Settled
                    </span>
                  )}
                </div>
                {trip.description && (
                  <p className="text-sm text-[#888] mb-3">{trip.description}</p>
                )}
                <div className="flex flex-wrap gap-4 text-xs text-[#AAA]">
                  <span className="flex items-center gap-1">
                    <Users size={11} />
                    {trip.members.length} members
                  </span>
                  <span className="flex items-center gap-1">
                    <ReceiptText size={11} />
                    {tripExpenses.length} expense{tripExpenses.length !== 1 ? "s" : ""}
                  </span>
                  {totalStroops > 0n && (
                    <span className="font-semibold text-[#555]">
                      {formatXLM(stroopsToXlm(totalStroops))} XLM total
                    </span>
                  )}
                  {totalShares > 0 && (
                    <span className="text-[#2D6600]">
                      {paidShares}/{totalShares} shares settled
                    </span>
                  )}
                </div>
              </div>


            </div>

            {/* Members row */}
            <div className="mt-4 pt-4 border-t border-[#F5F5F5]">
              <p className="text-[10px] uppercase tracking-wider font-semibold text-[#AAA] mb-2">
                Members
              </p>
              <div className="flex flex-wrap gap-2">
                {trip.members.map((m: Member) => (
                  <div
                    key={m.id}
                    className="flex items-center gap-1.5 px-2.5 py-1 bg-[#F6F6F6] rounded-lg border border-[#EBEBEB]"
                  >
                    <div className="w-5 h-5 rounded-full bg-[#0F0F14] flex items-center justify-center text-[9px] font-bold text-[#B9FF66]">
                      {m.name.charAt(0).toUpperCase()}
                    </div>
                    <span className="text-xs font-medium text-[#555]">{m.name}</span>
                    {m.walletAddress && (
                      <a
                        href={`https://stellar.expert/explorer/testnet/account/${m.walletAddress}`}
                        target="_blank"
                        rel="noopener noreferrer"
                        className="text-[#CCC] hover:text-[#888]"
                      >
                        <ExternalLink size={9} />
                      </a>
                    )}
                  </div>
                ))}
              </div>
            </div>
          </div>

          {/* Tabs */}
          {eventsError && (
            <div className="flex items-center gap-2 mb-4 px-4 py-3 bg-red-50 border border-red-200 rounded-xl">
              <div className="min-w-0">
                <p className="text-sm font-bold text-red-700">Unable to verify on-chain settlements</p>
                <p className="text-xs text-red-600">{eventsError} — showing degraded settlement state</p>
              </div>
            </div>
          )}
          {settlementsError && (
            <div
              role="alert"
              className="flex items-center justify-between gap-3 mb-4 px-4 py-3 bg-red-50 border border-red-200 rounded-xl"
            >
              <div className="min-w-0">
                <p className="text-sm font-bold text-red-700">Unable to load trip settlements</p>
                <p className="text-xs text-red-600">
                  {settlementsError} — Pay is disabled until settlements finish loading.
                </p>
              </div>
              <button
                type="button"
                onClick={() => void refreshSettlements()}
                disabled={settlementsLoading}
                className="shrink-0 text-xs font-bold px-3 py-1.5 rounded-lg bg-red-700 text-white hover:bg-red-800 disabled:opacity-50 disabled:cursor-not-allowed transition-colors"
              >
                {settlementsLoading ? "Retrying…" : "Retry"}
              </button>
            </div>
          )}
          {/* Per-member settlement banner — visible to the connected user */}
          {publicKey && myShares.length > 0 && (
            <div
              className={`flex items-center gap-3 px-4 py-3 rounded-xl border mb-4 ${
                myFullySettled
                  ? "bg-[#F0FFDB] border-[#B9FF66]/50"
                  : "bg-white border-[#E5E5E5]"
              }`}
            >
              <CheckCircle2
                size={18}
                className={myFullySettled ? "text-[#2D6600] shrink-0" : "text-[#CCC] shrink-0"}
              />
              <div className="flex-1 min-w-0">
                {myFullySettled ? (
                  <>
                    <p className="text-sm font-bold text-[#2D6600]">Your part is fully settled!</p>
                    <p className="text-xs text-[#5a9400]">
                      All {myShares.length} of your share{myShares.length !== 1 ? "s" : ""} in this trip {myShares.length !== 1 ? "are" : "is"} settled.
                    </p>
                  </>
                ) : (
                  <>
                    <p className="text-sm font-bold text-[#0F0F14]">Your payment progress</p>
                    <p className="text-xs text-[#888]">
                      {myPaidShares.length} of {myShares.length} share{myShares.length !== 1 ? "s" : ""} settled
                    </p>
                  </>
                )}
              </div>
              {!myFullySettled && (
                <span className="text-xs font-bold text-[#888] shrink-0">
                  {myShares.length - myPaidShares.length} remaining
                </span>
              )}
            </div>
          )}

          <div className="flex gap-1 p-1 bg-[#EBEBEB] rounded-xl mb-5">
            {(["expenses", "settle"] as Tab[]).map((tab) => (
              <button
                key={tab}
                onClick={() => setActiveTab(tab)}
                className={`flex-1 flex items-center justify-center gap-1 sm:gap-1.5 py-2.5 rounded-lg text-xs sm:text-sm font-semibold transition-all ${
                  activeTab === tab
                    ? "bg-white text-[#0F0F14] shadow-sm"
                    : "text-[#888] hover:text-[#0F0F14]"
                }`}
              >
                {tab === "expenses" ? (
                  <>
                    <ReceiptText size={13} />
                    Expenses
                  </>
                ) : (
                  <>
                    <Scale size={13} />
                    Settle Up
                  </>
                )}
              </button>
            ))}
          </div>

          {/* Tab content */}
          <AnimatePresence mode="wait">
            {activeTab === "expenses" ? (
              <motion.div
                key="expenses"
                initial={{ opacity: 0, y: 8 }}
                animate={{ opacity: 1, y: 0 }}
                exit={{ opacity: 0, y: -8 }}
                transition={{ duration: 0.15 }}
              >
                <div className="flex items-center justify-between mb-3">
                  <h2 className="text-sm font-bold text-[#0F0F14]">
                    Expenses ({tripExpenses.length})
                  </h2>
                  <button
                    onClick={() => setShowExpenseForm(true)}
                    className="flex items-center gap-1.5 text-xs font-bold px-3 py-2 rounded-xl bg-[#0F0F14] text-[#B9FF66] hover:bg-[#1A1A22] transition-all"
                  >
                    <Plus size={12} />
                    Add Expense
                  </button>
                </div>
                {tripExpenses.length === 0 ? (
                  <div className="flex flex-col items-center justify-center py-10 px-4 text-center rounded-xl border border-dashed border-[#E5E5E5]">
                    <ReceiptText size={20} className="text-[#CCC] mb-2" />
                    <p className="text-sm text-[#AAA]">No expenses in this trip yet.</p>
                  </div>
                ) : (
                  <div className="space-y-3">
                    <AnimatePresence mode="popLayout">
                      {tripExpenses.map((expense: Expense) => (
                        <TripExpenseCard
                          key={expense.id}
                          expense={expense}
                          currentUserPublicKey={publicKey}
                          tripId={trip.id}
                          netSettled={netCoveredFor(expense.id)}
                          disablePay={trip.settled || settlementsUnavailable}
                        />
                      ))}
                    </AnimatePresence>
                  </div>
                )}
              </motion.div>
            ) : (
              <motion.div
                key="settle"
                initial={{ opacity: 0, y: 8 }}
                animate={{ opacity: 1, y: 0 }}
                exit={{ opacity: 0, y: -8 }}
                transition={{ duration: 0.15 }}
              >
                <SettlementSummary
                  trip={trip}
                  expenses={tripExpenses}
                  onChainEvents={onChainEvents}
                  settlements={settlements}
                  disablePay={trip.settled || settlementsUnavailable}
                  onSettlementRecorded={addSettlement}
                  onSettlementsStale={() => void refreshSettlements()}
                />
              </motion.div>
            )}
          </AnimatePresence>
        </main>
      </div>

      {/* Add Expense modal — pre-populates with trip members */}
      <Modal
        open={showExpenseForm}
        onClose={() => setShowExpenseForm(false)}
        title="Add Expense"
        description={`Add an expense to "${trip.name}"`}
        size="lg"
      >
        <ExpenseForm
          currentUserPublicKey={publicKey}
          currentUserName={user?.displayName}
          defaultMembers={trip.members}
          tripId={trip.id}
          onSuccess={() => {
            setShowExpenseForm(false);
          }}
          onCancel={() => setShowExpenseForm(false)}
        />
      </Modal>
    </AuthGuard>
  );
}
