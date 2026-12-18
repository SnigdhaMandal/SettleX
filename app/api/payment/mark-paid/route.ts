/**
 * POST /api/payment/mark-paid
 *
 * Verifies a share payment on Stellar Horizon before recording it as paid in
 * `public.expenses` via the service-role-only `mark_share_paid_verified` RPC.
 * Direct RPC calls without Horizon verification only produce unverified claims.
 */
import { WALLET_CLAIM } from "@/lib/auth/constants";
import { verifyJwt } from "@/lib/auth/jwt";
import { AuthConfigError, getJwtSecret } from "@/lib/auth/serverConfig";
import { getSessionCookie } from "@/lib/auth/sessionCookie";
import { jsonWithCorrelation, requestLogger } from "@/lib/observability/requestLog";
import { xlmToStroops } from "@/lib/split/calculator";
import { isPaymentMemo, shareMemo } from "@/lib/stellar/memo";
import { verifyTransactionOnHorizon } from "@/lib/stellar/verifyPayment";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const NO_STORE = { "Cache-Control": "no-store" } as const;
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const TX_HASH_PATTERN = /^[0-9a-f]{64}$/i;
const DB_TIMEOUT_MS = 8_000;

interface ExpenseMemberRecord {
  id?: unknown;
  walletAddress?: unknown;
}

interface ExpenseShareRecord {
  memberId?: unknown;
  walletAddress?: unknown;
  amount?: unknown;
  paid?: unknown;
}

interface ExpenseRowRecord {
  id?: unknown;
  paid_by_member_id?: unknown;
  created_by_wallet?: unknown;
  members?: unknown;
  shares?: unknown;
}

function supabaseConfig() {
  const url = process.env.SUPABASE_URL || process.env.NEXT_PUBLIC_SUPABASE_URL;
  const anonKey = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY;
  const serviceRoleKey = process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !anonKey || !serviceRoleKey) return null;
  return {
    url: url.replace(/\/+$/, ""),
    anonKey,
    serviceRoleKey,
  };
}

function findMemberWallet(members: unknown, memberId: string): string | null {
  if (!Array.isArray(members)) return null;
  for (const entry of members) {
    if (!entry || typeof entry !== "object") continue;
    const member = entry as ExpenseMemberRecord;
    if (member.id === memberId && typeof member.walletAddress === "string" && member.walletAddress) {
      return member.walletAddress;
    }
  }
  return null;
}

function findShare(shares: unknown, memberId: string): ExpenseShareRecord | null {
  if (!Array.isArray(shares)) return null;
  for (const entry of shares) {
    if (!entry || typeof entry !== "object") continue;
    const share = entry as ExpenseShareRecord;
    if (share.memberId === memberId) return share;
  }
  return null;
}

function mapRpcErrorStatus(message: string, upstreamStatus: number): number {
  if (/already marked as paid|already used/i.test(message)) return 409;
  if (/not authorized|accept the expense invitation/i.test(message)) return 403;
  if (/not found/i.test(message)) return 404;
  if (upstreamStatus >= 400 && upstreamStatus < 500) return 400;
  return 502;
}

export async function POST(request: Request) {
  const logger = requestLogger("POST /api/payment/mark-paid", request);

  const origin = request.headers.get("origin");
  if (origin && origin !== new URL(request.url).origin) {
    logger.warn("payment.mark_paid_origin_rejected");
    logger.finish("payment.mark_paid_completed", 403, { reason: "cross_origin" });
    return jsonWithCorrelation(
      logger,
      { error: "Cross-origin requests are not allowed." },
      { status: 403, headers: NO_STORE },
    );
  }

  const token = getSessionCookie(request);
  if (!token) {
    logger.finish("payment.mark_paid_completed", 401, { reason: "missing_session" });
    return jsonWithCorrelation(
      logger,
      { error: "Wallet sign-in is required." },
      { status: 401, headers: NO_STORE },
    );
  }

  let claims: Record<string, unknown> | null;
  try {
    claims = verifyJwt(token, getJwtSecret());
  } catch (error) {
    if (!(error instanceof AuthConfigError)) throw error;
    logger.error("payment.mark_paid_auth_config_missing", error);
    logger.finish("payment.mark_paid_completed", 503, { reason: "auth_config_missing" });
    return jsonWithCorrelation(
      logger,
      { error: "Wallet authentication is not configured on this server." },
      { status: 503, headers: NO_STORE },
    );
  }

  const callerWallet = claims?.[WALLET_CLAIM];
  if (!claims || typeof callerWallet !== "string" || claims.role !== "authenticated") {
    logger.finish("payment.mark_paid_completed", 401, { reason: "invalid_session" });
    return jsonWithCorrelation(
      logger,
      { error: "Wallet sign-in is required." },
      { status: 401, headers: NO_STORE },
    );
  }

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    logger.finish("payment.mark_paid_completed", 400, { reason: "malformed_json" });
    return jsonWithCorrelation(
      logger,
      { error: "A JSON body is required." },
      { status: 400, headers: NO_STORE },
    );
  }

  const { expenseId, memberId, txHash } = (body ?? {}) as {
    expenseId?: unknown;
    memberId?: unknown;
    txHash?: unknown;
  };

  if (typeof expenseId !== "string" || !UUID_PATTERN.test(expenseId)) {
    logger.finish("payment.mark_paid_completed", 400, { reason: "invalid_expense_id" });
    return jsonWithCorrelation(
      logger,
      { error: "A valid expense ID is required." },
      { status: 400, headers: NO_STORE },
    );
  }

  if (typeof memberId !== "string" || !memberId || memberId.length > 128) {
    logger.finish("payment.mark_paid_completed", 400, { reason: "invalid_member_id" });
    return jsonWithCorrelation(
      logger,
      { error: "A valid member ID is required." },
      { status: 400, headers: NO_STORE },
    );
  }

  if (typeof txHash !== "string" || !TX_HASH_PATTERN.test(txHash)) {
    logger.finish("payment.mark_paid_completed", 400, { reason: "invalid_tx_hash" });
    return jsonWithCorrelation(
      logger,
      { error: "Valid transaction hash is required to mark a share as paid." },
      { status: 400, headers: NO_STORE },
    );
  }
  const normalizedHash = txHash.toLowerCase();

  const db = supabaseConfig();
  if (!db) {
    logger.error("payment.mark_paid_db_config_missing", undefined, {
      detail: "SUPABASE_SERVICE_ROLE_KEY or Supabase URL/anon key is not set.",
    });
    logger.finish("payment.mark_paid_completed", 503, { reason: "db_config_missing" });
    return jsonWithCorrelation(
      logger,
      { error: "Payment recording is not configured on this server." },
      { status: 503, headers: NO_STORE },
    );
  }

  // Load the expense under the caller's session token so RLS and token
  // revocation are enforced before reading member wallets.
  let expense: ExpenseRowRecord | null = null;
  const expenseController = new AbortController();
  const expenseTimer = setTimeout(() => expenseController.abort(), DB_TIMEOUT_MS);
  try {
    const expenseUrl =
      `${db.url}/rest/v1/expenses?id=eq.${encodeURIComponent(expenseId)}` +
      "&select=id,paid_by_member_id,created_by_wallet,members,shares";
    const expenseRes = await fetch(expenseUrl, {
      method: "GET",
      headers: {
        Accept: "application/json",
        apikey: db.anonKey,
        Authorization: `Bearer ${token}`,
      },
      cache: "no-store",
      signal: expenseController.signal,
    });

    if (expenseRes.status === 401) {
      logger.finish("payment.mark_paid_completed", 401, { reason: "session_rejected" });
      return jsonWithCorrelation(
        logger,
        { error: "Wallet sign-in is required." },
        { status: 401, headers: NO_STORE },
      );
    }

    if (!expenseRes.ok) {
      logger.warn("payment.mark_paid_expense_fetch_failed", { status: expenseRes.status, expenseId });
      logger.finish("payment.mark_paid_completed", 502, { reason: "expense_fetch_failed" });
      return jsonWithCorrelation(
        logger,
        { error: "Could not load the expense right now. Please try again." },
        { status: 502, headers: NO_STORE },
      );
    }

    const rows = (await expenseRes.json()) as unknown;
    expense = Array.isArray(rows) && rows.length > 0 ? (rows[0] as ExpenseRowRecord) : null;
  } catch (error) {
    logger.error("payment.mark_paid_expense_fetch_error", error, { expenseId });
    logger.finish("payment.mark_paid_completed", 502, { reason: "expense_fetch_error" });
    return jsonWithCorrelation(
      logger,
      { error: "Could not reach the database right now. Please try again." },
      { status: 502, headers: NO_STORE },
    );
  } finally {
    clearTimeout(expenseTimer);
  }

  if (!expense) {
    logger.finish("payment.mark_paid_completed", 404, { reason: "expense_not_found" });
    return jsonWithCorrelation(
      logger,
      { error: "Expense not found." },
      { status: 404, headers: NO_STORE },
    );
  }

  const targetShare = findShare(expense.shares, memberId);
  if (!targetShare) {
    logger.finish("payment.mark_paid_completed", 404, { reason: "share_not_found" });
    return jsonWithCorrelation(
      logger,
      { error: "Member share not found in expense." },
      { status: 404, headers: NO_STORE },
    );
  }

  if (targetShare.paid === true) {
    logger.finish("payment.mark_paid_completed", 409, { reason: "already_paid" });
    return jsonWithCorrelation(
      logger,
      { error: "Share is already marked as paid." },
      { status: 409, headers: NO_STORE },
    );
  }

  const shareOwnerWallet =
    typeof targetShare.walletAddress === "string" && targetShare.walletAddress
      ? targetShare.walletAddress
      : findMemberWallet(expense.members, memberId);

  const creditorId = typeof expense.paid_by_member_id === "string" ? expense.paid_by_member_id : "";
  const creditorWallet = creditorId ? findMemberWallet(expense.members, creditorId) : null;
  const creatorWallet = typeof expense.created_by_wallet === "string" ? expense.created_by_wallet : "";

  if (callerWallet !== creatorWallet && callerWallet !== shareOwnerWallet) {
    logger.finish("payment.mark_paid_completed", 403, { reason: "not_authorized" });
    return jsonWithCorrelation(
      logger,
      { error: "Not authorized to mark this share as paid." },
      { status: 403, headers: NO_STORE },
    );
  }

  if (!shareOwnerWallet || !creditorWallet || typeof targetShare.amount !== "string") {
    logger.finish("payment.mark_paid_completed", 400, { reason: "missing_payment_metadata" });
    return jsonWithCorrelation(
      logger,
      { error: "Expense members must have valid Stellar wallets and share amounts." },
      { status: 400, headers: NO_STORE },
    );
  }

  let expectedStroops: bigint;
  try {
    expectedStroops = xlmToStroops(targetShare.amount);
  } catch {
    logger.finish("payment.mark_paid_completed", 400, { reason: "invalid_share_amount" });
    return jsonWithCorrelation(
      logger,
      { error: "Share amount is invalid." },
      { status: 400, headers: NO_STORE },
    );
  }

  // Verify the transaction on Stellar Horizon before marking the share paid.
  const verification = await verifyTransactionOnHorizon(normalizedHash, {
    sourceWallet: shareOwnerWallet,
    destinationWallet: creditorWallet,
    expectedAmount: targetShare.amount,
  });

  if (!verification.exists) {
    const isUpstreamFailure = Boolean(
      verification.error && /Horizon error|failed to fetch/i.test(verification.error),
    );
    const status = isUpstreamFailure ? 502 : 404;
    logger.warn("payment.mark_paid_horizon_missing", {
      expenseId,
      memberId,
      txHash: normalizedHash,
      error: verification.error,
    });
    logger.finish("payment.mark_paid_completed", status, { reason: "horizon_missing" });
    return jsonWithCorrelation(
      logger,
      {
        error: isUpstreamFailure
          ? "Could not verify the transaction on Stellar Horizon. Please try again."
          : (verification.error ?? "Transaction not found on Stellar Horizon."),
      },
      { status, headers: NO_STORE },
    );
  }

  if (!verification.successful || !verification.valid || verification.flagged) {
    logger.warn("payment.mark_paid_horizon_rejected", {
      expenseId,
      memberId,
      txHash: normalizedHash,
      error: verification.error,
    });
    logger.finish("payment.mark_paid_completed", 422, { reason: "horizon_invalid" });
    return jsonWithCorrelation(
      logger,
      { error: verification.error ?? "Transaction failed Horizon verification." },
      { status: 422, headers: NO_STORE },
    );
  }

  const operations = verification.operations ?? [];
  const hasMatchingOperation = operations.some((op) => {
    if (op.type && op.type !== "payment" && op.type !== "create_account") return false;
    if (op.assetType && op.assetType !== "native") return false;
    if (!op.to || op.to.toUpperCase() !== creditorWallet.toUpperCase()) return false;
    const opSource = op.from || verification.sourceAccount;
    if (!opSource || opSource.toUpperCase() !== shareOwnerWallet.toUpperCase()) return false;
    if (!op.amount) return false;
    try {
      return xlmToStroops(op.amount) === expectedStroops;
    } catch {
      return false;
    }
  });

  if (!hasMatchingOperation) {
    logger.warn("payment.mark_paid_operation_mismatch", { expenseId, memberId, txHash: normalizedHash });
    logger.finish("payment.mark_paid_completed", 422, { reason: "operation_mismatch" });
    return jsonWithCorrelation(
      logger,
      { error: "Horizon transaction does not contain a matching XLM payment for this share." },
      { status: 422, headers: NO_STORE },
    );
  }

  if (verification.memo && isPaymentMemo(verification.memo)) {
    const expectedMemo = shareMemo(expenseId, memberId);
    if (verification.memo.trim() !== expectedMemo) {
      logger.warn("payment.mark_paid_memo_mismatch", { expenseId, memberId, txHash: normalizedHash });
      logger.finish("payment.mark_paid_completed", 422, { reason: "memo_mismatch" });
      return jsonWithCorrelation(
        logger,
        { error: "Transaction memo does not match this share." },
        { status: 422, headers: NO_STORE },
      );
    }
  }

  // Record the Horizon-verified payment via the service-role-only RPC.
  const rpcController = new AbortController();
  const rpcTimer = setTimeout(() => rpcController.abort(), DB_TIMEOUT_MS);
  try {
    const rpcRes = await fetch(`${db.url}/rest/v1/rpc/mark_share_paid_verified`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        apikey: db.serviceRoleKey,
        Authorization: `Bearer ${db.serviceRoleKey}`,
      },
      body: JSON.stringify({
        p_expense_id: expenseId,
        p_member_id: memberId,
        p_tx_hash: normalizedHash,
        p_caller_wallet: callerWallet,
      }),
      cache: "no-store",
      signal: rpcController.signal,
    });

    const payload = (await rpcRes.json().catch(() => null)) as
      | Record<string, unknown>[]
      | { message?: unknown; error?: unknown }
      | null;

    if (!rpcRes.ok) {
      const rawMessage =
        payload && !Array.isArray(payload) && typeof payload.message === "string"
          ? payload.message
          : payload && !Array.isArray(payload) && typeof payload.error === "string"
            ? payload.error
            : "The payment could not be recorded. Please try again.";
      const status = mapRpcErrorStatus(rawMessage, rpcRes.status);
      logger.warn("payment.mark_paid_rpc_rejected", {
        expenseId,
        memberId,
        txHash: normalizedHash,
        status: rpcRes.status,
        message: rawMessage,
      });
      logger.finish("payment.mark_paid_completed", status, { reason: "rpc_rejected" });
      return jsonWithCorrelation(logger, { error: rawMessage }, { status, headers: NO_STORE });
    }

    if (!Array.isArray(payload) || payload.length === 0) {
      logger.warn("payment.mark_paid_rpc_empty", { expenseId, memberId, txHash: normalizedHash });
      logger.finish("payment.mark_paid_completed", 502, { reason: "rpc_empty" });
      return jsonWithCorrelation(
        logger,
        { error: "The payment could not be recorded. Please try again." },
        { status: 502, headers: NO_STORE },
      );
    }

    logger.finish("payment.mark_paid_completed", 200, {
      expenseId,
      memberId,
      txHash: normalizedHash,
      ledger: verification.ledger,
    });
    return jsonWithCorrelation(logger, { expense: payload[0] }, { status: 200, headers: NO_STORE });
  } catch (error) {
    logger.error("payment.mark_paid_rpc_error", error, { expenseId, memberId, txHash: normalizedHash });
    logger.finish("payment.mark_paid_completed", 502, { reason: "rpc_error" });
    return jsonWithCorrelation(
      logger,
      { error: "The payment could not be recorded right now. Please try again." },
      { status: 502, headers: NO_STORE },
    );
  } finally {
    clearTimeout(rpcTimer);
  }
}
