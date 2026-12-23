"use client";

import React, { useState } from "react";
import Link from "next/link";
import { motion, AnimatePresence } from "framer-motion";
import {
  Plus,
  ArrowLeft,
  ReceiptText,
  Trash2,
  ChevronRight,
  Inbox,
} from "lucide-react";
import { useWallet } from "@/features/wallet/useWallet";
import { useAuth } from "@/features/auth/AuthContext";
import { useExpense } from "@/features/expenses/useExpense";
import { usePayment } from "@/features/payments/usePayment";
import { useTripShareCoverage } from "@/features/trips/useTripShareCoverage";
import { useTrip } from "@/features/trips/useTrip";
import { ConnectWalletButton } from "@/features/wallet/components/ConnectWalletButton";
import { AuthGuard } from "@/features/auth/components/AuthGuard";
import { Modal } from "@/components/ui/Modal";
import { ExpenseForm } from "@/features/expenses/components/ExpenseForm";
import { SplitCalculator } from "@/features/expenses/components/SplitCalculator";
import { PaymentStatus } from "@/features/payments/components/PaymentStatus";
import { useToast } from "@/components/ui/Toast";
import { formatXLM } from "@/lib/utils/formatters";
import type { Expense, SplitShare } from "@/types/expense";
import type { Trip } from "@/types/trip";

// ─── Expense Card ─────────────────────────────────────────────────────────────

function ExpenseCard({
  expense,
  onDelete,
  onEdit,
  currentUserPublicKey,
  owningTrip,
}: {
  expense: Expense;
  onEdit: (expense: Expense) => void;
  onDelete: (id: string) => void;
  currentUserPublicKey?: string | null;
  owningTrip?: Trip;
}) {
  const [expanded, setExpanded] = useState(false);
  const [payingShareId, setPayingShareId] = useState<string | null>(null);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const { expenses } = useExpense();
  const { isLoading: tripsLoading } = useTrip();
  // Only poll settlement history while the card exposes payment controls.
  const { coverage, unavailable, error, refresh } = useTripShareCoverage(
    expanded ? owningTrip : undefined,
    expenses,
  );
  const netSettledShares = coverage.get(expense.id);

  // Only the payer (the person who created/paid the expense) can delete it.
  const payerMember = expense.members.find((m) => m.id === expense.paidByMemberId);
  const isOwner =
    !!currentUserPublicKey &&
    !!payerMember?.walletAddress &&
    payerMember.walletAddress === currentUserPublicKey;
  const { payShare, reconcileQrPayment, paymentState, reset, retryOnChainRecord, retryRecording, pendingShareIds } = usePayment({ expenseId: expense.id, netSettledShares });

  const paidCount = expense.settled ? expense.shares.length : expense.shares.filter((s) => s.paid).length;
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
      tripId: owningTrip?.id,
    });
    setPayingShareId(null);
  };

  const handleReconcileQr = (share: SplitShare, txHash: string) =>
    reconcileQrPayment({
      share,
      payerWalletAddress: payer?.walletAddress ?? "",
      tripId: owningTrip?.id,
      txHash,
    });

  return (
    <motion.div
      layout
      initial={{ opacity: 0, y: 12 }}
      animate={{ opacity: 1, y: 0 }}
      exit={{ opacity: 0, scale: 0.97 }}
      className="bg-white rounded-2xl border border-[#E5E5E5] overflow-hidden hover:border-[#D0D0D0] transition-all"
    >
      {/* Header row */}
      <div
        role="button"
        tabIndex={0}
        className="w-full flex items-start sm:items-center justify-between gap-3 p-4 text-left cursor-pointer select-none"
        onClick={() => setExpanded((v) => !v)}
        onKeyDown={(e) => {
          if (e.key === "Enter" || e.key === " ") {
            e.preventDefault();
            setExpanded((v) => !v);
          }
        }}
      >
        <div className="flex items-center gap-3 min-w-0">
          <div className="w-9 h-9 rounded-xl bg-[#0F0F14] flex items-center justify-center shrink-0">
            <ReceiptText size={15} className="text-[#B9FF66]" />
          </div>
          <div className="min-w-0">
            <div className="flex items-center gap-2 flex-wrap">
              <p className="text-sm font-bold text-[#0F0F14] truncate">
                {expense.title}
              </p>
              {owningTrip && (
                <Link
                  href={`/trips/${owningTrip.id}`}
                  onClick={(e) => e.stopPropagation()}
                  className="inline-flex items-center text-[10px] font-semibold px-2 py-0.5 rounded-full bg-[#F0F0F0] text-[#555] hover:bg-[#E5E5E5] hover:text-[#0F0F14] transition-colors max-w-[200px] truncate"
                >
                  Trip: {owningTrip.name}
                </Link>
              )}
            </div>
            <p className="text-xs text-[#AAA] leading-relaxed">
              {formatXLM(expense.totalAmount)} XLM &middot; {expense.members.length} members
              &middot; {createdAt}
            </p>
          </div>
        </div>

        <div className="flex items-center gap-2 shrink-0">
          {expense.settled ? (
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
            className={`text-[#CCC] transition-transform duration-200 ${
              expanded ? "rotate-90" : ""
            }`}
          />
        </div>
      </div>

      {/* Progress bar */}
      {expense.shares.length > 0 && (
        <div className="h-0.5 w-full bg-[#F0F0F0]">
          <div
            className="h-full bg-[#B9FF66] transition-all duration-500"
            style={{
              width: `${(paidCount / expense.shares.length) * 100}%`,
            }}
          />
        </div>
      )}

      {/* Expanded detail */}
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
                <p className="text-xs text-[#888] mb-3 leading-relaxed">
                  {expense.description}
                </p>
              )}

              {owningTrip && error && (
                <p role="alert" className="mb-3 text-sm text-red-700">
                  Unable to check trip settlements.{" "}
                  <button className="underline" onClick={() => void refresh()}>Retry</button>
                </p>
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
                netSettledShares={netSettledShares ?? (expense.settled
                  ? new Map(expense.shares.map((share) => [share.memberId, "offset" as const]))
                  : undefined)}
                disablePay={expense.settled || tripsLoading || unavailable}
                connectedWalletAddress={currentUserPublicKey}
              />

              {!owningTrip && (
                <div className="mt-3 px-3 py-2 bg-amber-50 rounded-xl border border-amber-100 flex items-start gap-2">
                  <Inbox size={14} className="text-amber-600 mt-0.5 shrink-0" />
                  <p className="text-xs text-amber-700 leading-relaxed">
                    <strong>Not linked to a trip</strong> — Payments for standalone expenses are processed peer-to-peer but do not generate an on-chain record.
                  </p>
                </div>
              )}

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
                {confirmDelete ? (
                  /* ── Confirmation strip ── */
                  <div className="flex flex-col sm:flex-row sm:items-center justify-between gap-2 px-3 py-2 rounded-xl bg-red-50 border border-red-200">
                    <p className="text-xs text-red-600 font-medium">
                      Delete &ldquo;{expense.title}&rdquo;? This cannot be undone.
                    </p>
                    <div className="flex items-center gap-2 shrink-0">
                      <button
                        onClick={(e) => { e.stopPropagation(); setConfirmDelete(false); }}
                        className="text-xs font-semibold text-[#888] hover:text-[#0F0F14] transition-colors"
                      >
                        Cancel
                      </button>
                      <button
                        onClick={(e) => { e.stopPropagation(); onDelete(expense.id); }}
                        className="inline-flex items-center gap-1 text-xs font-bold text-white bg-red-500 hover:bg-red-600 px-3 py-1 rounded-lg transition-colors"
                      >
                        <Trash2 size={11} />
                        Delete
                      </button>
                    </div>
                  </div>
                ) : (
                  <div className="flex items-center justify-between">
                    <span className="text-[10px] uppercase tracking-wider font-semibold text-[#CCC] break-words">
                      Split: {expense.splitMode}
                    </span>
                    {currentUserPublicKey && expense.createdByWallet === currentUserPublicKey &&
                      !owningTrip?.settled && !expense.settled && !expense.shares.some((s) => s.paid || s.txHash) && (
                        <button
                          type="button"
                          onClick={() => onEdit(expense)}
                          className="text-xs font-semibold text-[#0F0F14] hover:underline"
                        >
                          Edit expense
                        </button>
                      )}
                    {isOwner ? (
                      <button
                        onClick={(e) => { e.stopPropagation(); setConfirmDelete(true); }}
                        className="flex items-center gap-1.5 text-xs font-medium text-[#CCC] hover:text-red-500 transition-colors"
                      >
                        <Trash2 size={12} />
                        Delete
                      </button>
                    ) : (
                      <span className="text-[10px] text-[#CCC] italic">
                        Only the payer can delete
                      </span>
                    )}
                  </div>
                )}
              </div>
            </div>
          </motion.div>
        )}
      </AnimatePresence>
    </motion.div>
  );
}

// ─── Empty state ──────────────────────────────────────────────────────────────

function EmptyState({ onNew }: { onNew: () => void }) {
  return (
    <motion.div
      initial={{ opacity: 0, y: 16 }}
      animate={{ opacity: 1, y: 0 }}
      className="flex flex-col items-center justify-center py-16 px-4 text-center"
    >
      <div className="w-16 h-16 rounded-2xl bg-[#F0F0F0] flex items-center justify-center mb-5">
        <Inbox size={24} className="text-[#CCC]" />
      </div>
      <h3 className="text-base font-bold text-[#0F0F14] mb-1">
        No expenses yet
      </h3>
      <p className="text-sm text-[#AAA] mb-6 max-w-xs">
        Create your first expense and split the bill instantly using Stellar.
      </p>
      <button
        onClick={onNew}
        className="inline-flex items-center gap-2 px-5 py-2.5 rounded-xl bg-[#0F0F14] text-[#B9FF66] text-sm font-bold hover:bg-[#1A1A22] transition-all"
      >
        <Plus size={15} />
        New Expense
      </button>
    </motion.div>
  );
}

// ─── Page ─────────────────────────────────────────────────────────────────────

export default function ExpensesPage() {
  const { publicKey } = useWallet();
  const { user } = useAuth();
  const { expenses, deleteExpense } = useExpense();
  const { trips } = useTrip();
  const { success: toastSuccess, error: toastError } = useToast();
  const [showForm, setShowForm] = useState(false);

  const [editing, setEditing] = useState<Expense>();
  const closeForm = () => {
    setShowForm(false);
    setEditing(undefined);
  };

  const handleDeleteExpense = async (id: string) => {
    try {
      await deleteExpense(id);
      toastSuccess("Expense deleted", "The expense was removed successfully.");
    } catch (err: any) {
      toastError("Delete failed", err?.message || "Could not delete expense. Check your permissions or connection.");
    }
  };

  return (
    <AuthGuard>
      <div className="min-h-screen bg-[#F6F6F6]">
        {/* Nav */}
        <nav className="sticky top-0 z-40 flex items-center justify-between gap-2 px-4 sm:px-6 py-3 border-b border-[#E5E5E5] bg-white/90 backdrop-blur-xl">
          <div className="flex items-center gap-2 sm:gap-3 min-w-0">
            <Link href="/dashboard" className="flex items-center gap-1.5 text-sm text-[#888] hover:text-[#0F0F14] transition-colors shrink-0">
              <ArrowLeft size={14} />
              <span className="hidden sm:inline">Dashboard</span>
            </Link>
            <span className="text-[#E5E5E5] hidden sm:inline">/</span>
            <span className="text-sm font-bold text-[#0F0F14] truncate">Expenses</span>
          </div>
          <ConnectWalletButton className="shrink-0" />
        </nav>

        <main className="max-w-2xl mx-auto px-4 sm:px-6 py-8">
          {/* Page header */}
          <div className="flex items-center justify-between gap-3 mb-6">
            <div>
              <h1 className="text-xl font-black text-[#0F0F14]">Expenses</h1>
              <p className="text-sm text-[#888] mt-0.5">
                {expenses.length === 0
                  ? "No expenses yet"
                  : `${expenses.length} expense${expenses.length !== 1 ? "s" : ""}`}
              </p>
            </div>

            {expenses.length > 0 && (
              <button
                onClick={() => setShowForm(true)}
                className="inline-flex items-center gap-2 px-4 py-2.5 rounded-xl bg-[#0F0F14] text-[#B9FF66] text-sm font-bold hover:bg-[#1A1A22] transition-all shrink-0"
              >
                <Plus size={14} />
                New
              </button>
            )}
          </div>

          {/* Expense list or empty state */}
          {expenses.length === 0 ? (
            <EmptyState onNew={() => setShowForm(true)} />
          ) : (
            <div className="space-y-3">
              <AnimatePresence mode="popLayout">
                {expenses.map((expense: Expense) => {
                  const owningTrip = trips.find((t) => t.expenseIds.includes(expense.id));
                  return (
                    <ExpenseCard
                      key={expense.id}
                      expense={expense}
                      owningTrip={owningTrip}
                      onEdit={setEditing}
                      onDelete={handleDeleteExpense}
                      currentUserPublicKey={publicKey}
                    />
                  );
                })}
              </AnimatePresence>
            </div>
          )}


        </main>
      </div>

      <Modal
        open={showForm || !!editing}
        onClose={closeForm}
        title={editing ? "Edit expense" : "New Expense"}
        description={editing
          ? "Changing the split, amount or participants resets member acceptance."
          : "Split a bill and track who owes what."}
        size="lg"
      >
        <ExpenseForm
          key={editing?.id ?? "new"}
          initialExpense={editing}
          defaultMembers={editing ? trips.find((t) => t.expenseIds.includes(editing.id))?.members : undefined}
          currentUserPublicKey={publicKey}
          currentUserName={user?.displayName}
          onSuccess={closeForm}
          onCancel={closeForm}
        />
      </Modal>
    </AuthGuard>
  );
}
