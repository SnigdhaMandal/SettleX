/**
 * POST /api/settlement/record
 *
 * Verifies a settle-up transfer on Stellar Horizon and records it in
 * `public.trip_settlements` via the service-role-only `record_trip_settlement`
 * RPC. Keeping this behind the server route prevents debtors from recording
 * settlements with fabricated transaction hashes or unverified amounts.
 */
import { WALLET_CLAIM } from "@/lib/auth/constants";
import { verifyJwt } from "@/lib/auth/jwt";
import { AuthConfigError, getJwtSecret } from "@/lib/auth/serverConfig";
import { getSessionCookie } from "@/lib/auth/sessionCookie";
import { jsonWithCorrelation, requestLogger } from "@/lib/observability/requestLog";
import { xlmToStroops } from "@/lib/split/calculator";
import { isPaymentMemo, settlementMemo } from "@/lib/stellar/memo";
import { verifyTransactionOnHorizon } from "@/lib/stellar/verifyPayment";
import { MAX_AMOUNT_STROOPS } from "@/lib/utils/constants";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const NO_STORE = { "Cache-Control": "no-store" } as const;
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const AMOUNT_PATTERN = /^[0-9]{1,9}(\.[0-9]{1,7})?$/;
const TX_HASH_PATTERN = /^[0-9a-f]{64}$/i;
const DB_TIMEOUT_MS = 8_000;

interface TripMemberRecord {
  id?: unknown;
  walletAddress?: unknown;
}

interface TripRowRecord {
  id?: unknown;
  settled?: unknown;
  members?: unknown;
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

function parsePositiveAmount(raw: unknown): { amount: string; stroops: bigint } | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!AMOUNT_PATTERN.test(trimmed)) return null;
  try {
    const stroops = xlmToStroops(trimmed);
    if (stroops <= 0n || stroops > MAX_AMOUNT_STROOPS) return null;
    return { amount: trimmed, stroops };
  } catch {
    return null;
  }
}

function findMemberWallet(members: unknown, memberId: string): string | null {
  if (!Array.isArray(members)) return null;
  for (const entry of members) {
    if (!entry || typeof entry !== "object") continue;
    const member = entry as TripMemberRecord;
    if (member.id === memberId && typeof member.walletAddress === "string" && member.walletAddress) {
      return member.walletAddress;
    }
  }
  return null;
}

function mapRpcErrorStatus(message: string, upstreamStatus: number): number {
  if (/already recorded|already used|already settled/i.test(message)) return 409;
  if (/only the sender|accept the trip invitation/i.test(message)) return 403;
  if (/trip not found/i.test(message)) return 404;
  if (/exceeds|no outstanding debt|not owed/i.test(message)) return 422;
  if (upstreamStatus >= 400 && upstreamStatus < 500) return 400;
  return 502;
}

export async function POST(request: Request) {
  const logger = requestLogger("POST /api/settlement/record", request);

  const origin = request.headers.get("origin");
  if (origin && origin !== new URL(request.url).origin) {
    logger.warn("settlement.record_origin_rejected");
    logger.finish("settlement.record_completed", 403, { reason: "cross_origin" });
    return jsonWithCorrelation(
      logger,
      { error: "Cross-origin requests are not allowed." },
      { status: 403, headers: NO_STORE },
    );
  }

  const token = getSessionCookie(request);
  if (!token) {
    logger.finish("settlement.record_completed", 401, { reason: "missing_session" });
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
    logger.error("settlement.record_auth_config_missing", error);
    logger.finish("settlement.record_completed", 503, { reason: "auth_config_missing" });
    return jsonWithCorrelation(
      logger,
      { error: "Wallet authentication is not configured on this server." },
      { status: 503, headers: NO_STORE },
    );
  }

  const callerWallet = claims?.[WALLET_CLAIM];
  if (!claims || typeof callerWallet !== "string" || claims.role !== "authenticated") {
    logger.finish("settlement.record_completed", 401, { reason: "invalid_session" });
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
    logger.finish("settlement.record_completed", 400, { reason: "malformed_json" });
    return jsonWithCorrelation(
      logger,
      { error: "A JSON body is required." },
      { status: 400, headers: NO_STORE },
    );
  }

  const { tripId, fromMemberId, toMemberId, amount, txHash } = (body ?? {}) as {
    tripId?: unknown;
    fromMemberId?: unknown;
    toMemberId?: unknown;
    amount?: unknown;
    txHash?: unknown;
  };

  if (typeof tripId !== "string" || !UUID_PATTERN.test(tripId)) {
    logger.finish("settlement.record_completed", 400, { reason: "invalid_trip_id" });
    return jsonWithCorrelation(
      logger,
      { error: "A valid trip ID is required." },
      { status: 400, headers: NO_STORE },
    );
  }

  if (
    typeof fromMemberId !== "string" ||
    typeof toMemberId !== "string" ||
    !fromMemberId ||
    !toMemberId ||
    fromMemberId.length > 128 ||
    toMemberId.length > 128 ||
    fromMemberId === toMemberId
  ) {
    logger.finish("settlement.record_completed", 400, { reason: "invalid_members" });
    return jsonWithCorrelation(
      logger,
      { error: "A settlement needs two different trip members." },
      { status: 400, headers: NO_STORE },
    );
  }

  const parsedAmount = parsePositiveAmount(amount);
  if (!parsedAmount) {
    logger.finish("settlement.record_completed", 400, { reason: "invalid_amount" });
    return jsonWithCorrelation(
      logger,
      { error: "Settlement amount is invalid." },
      { status: 400, headers: NO_STORE },
    );
  }

  if (typeof txHash !== "string" || !TX_HASH_PATTERN.test(txHash)) {
    logger.finish("settlement.record_completed", 400, { reason: "invalid_tx_hash" });
    return jsonWithCorrelation(
      logger,
      { error: "Valid transaction hash is required to record a settlement." },
      { status: 400, headers: NO_STORE },
    );
  }
  const normalizedHash = txHash.toLowerCase();

  const db = supabaseConfig();
  if (!db) {
    logger.error("settlement.record_db_config_missing", undefined, {
      detail: "SUPABASE_SERVICE_ROLE_KEY or Supabase URL/anon key is not set.",
    });
    logger.finish("settlement.record_completed", 503, { reason: "db_config_missing" });
    return jsonWithCorrelation(
      logger,
      { error: "Settlement recording is not configured on this server." },
      { status: 503, headers: NO_STORE },
    );
  }

  // Fetch the trip under the caller's session token so RLS and token
  // revocation are enforced before reading member wallets.
  let trip: TripRowRecord | null = null;
  const tripController = new AbortController();
  const tripTimer = setTimeout(() => tripController.abort(), DB_TIMEOUT_MS);
  try {
    const tripUrl =
      `${db.url}/rest/v1/trips?id=eq.${encodeURIComponent(tripId)}` +
      "&select=id,settled,members";
    const tripRes = await fetch(tripUrl, {
      method: "GET",
      headers: {
        Accept: "application/json",
        apikey: db.anonKey,
        Authorization: `Bearer ${token}`,
      },
      cache: "no-store",
      signal: tripController.signal,
    });

    if (tripRes.status === 401) {
      logger.finish("settlement.record_completed", 401, { reason: "session_rejected" });
      return jsonWithCorrelation(
        logger,
        { error: "Wallet sign-in is required." },
        { status: 401, headers: NO_STORE },
      );
    }

    if (!tripRes.ok) {
      logger.warn("settlement.record_trip_fetch_failed", { status: tripRes.status, tripId });
      logger.finish("settlement.record_completed", 502, { reason: "trip_fetch_failed" });
      return jsonWithCorrelation(
        logger,
        { error: "Could not load the trip right now. Please try again." },
        { status: 502, headers: NO_STORE },
      );
    }

    const rows = (await tripRes.json()) as unknown;
    trip = Array.isArray(rows) && rows.length > 0 ? (rows[0] as TripRowRecord) : null;
  } catch (error) {
    logger.error("settlement.record_trip_fetch_error", error, { tripId });
    logger.finish("settlement.record_completed", 502, { reason: "trip_fetch_error" });
    return jsonWithCorrelation(
      logger,
      { error: "Could not reach the database right now. Please try again." },
      { status: 502, headers: NO_STORE },
    );
  } finally {
    clearTimeout(tripTimer);
  }

  if (!trip) {
    logger.finish("settlement.record_completed", 404, { reason: "trip_not_found" });
    return jsonWithCorrelation(
      logger,
      { error: "Trip not found or you are not an accepted member." },
      { status: 404, headers: NO_STORE },
    );
  }

  if (trip.settled === true) {
    logger.finish("settlement.record_completed", 409, { reason: "trip_settled" });
    return jsonWithCorrelation(
      logger,
      { error: "Trip is already settled." },
      { status: 409, headers: NO_STORE },
    );
  }

  const fromWallet = findMemberWallet(trip.members, fromMemberId);
  const toWallet = findMemberWallet(trip.members, toMemberId);
  if (!fromWallet || !toWallet) {
    logger.finish("settlement.record_completed", 400, { reason: "member_wallet_missing" });
    return jsonWithCorrelation(
      logger,
      { error: "Both settlement members must belong to the trip and have a wallet." },
      { status: 400, headers: NO_STORE },
    );
  }

  if (fromWallet !== callerWallet) {
    logger.warn("settlement.record_sender_mismatch", { tripId, callerWallet, fromWallet });
    logger.finish("settlement.record_completed", 403, { reason: "sender_mismatch" });
    return jsonWithCorrelation(
      logger,
      { error: "Only the sender can record this settlement." },
      { status: 403, headers: NO_STORE },
    );
  }

  // Verify the transfer on Stellar Horizon against the authoritative member wallets and amount.
  const verification = await verifyTransactionOnHorizon(normalizedHash, {
    sourceWallet: fromWallet,
    destinationWallet: toWallet,
    expectedAmount: parsedAmount.amount,
  });

  if (!verification.exists) {
    const isUpstreamFailure = Boolean(
      verification.error && /Horizon error|failed to fetch/i.test(verification.error),
    );
    const status = isUpstreamFailure ? 502 : 404;
    logger.warn("settlement.record_horizon_not_found", {
      tripId,
      txHash: normalizedHash,
      error: verification.error,
    });
    logger.finish("settlement.record_completed", status, { reason: "horizon_missing" });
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
    logger.warn("settlement.record_horizon_rejected", {
      tripId,
      txHash: normalizedHash,
      error: verification.error,
    });
    logger.finish("settlement.record_completed", 422, { reason: "horizon_invalid" });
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
    if (!op.to || op.to.toUpperCase() !== toWallet.toUpperCase()) return false;
    const opSource = op.from || verification.sourceAccount;
    if (!opSource || opSource.toUpperCase() !== fromWallet.toUpperCase()) return false;
    if (!op.amount) return false;
    try {
      return xlmToStroops(op.amount) === parsedAmount.stroops;
    } catch {
      return false;
    }
  });

  if (!hasMatchingOperation) {
    logger.warn("settlement.record_operation_mismatch", { tripId, txHash: normalizedHash });
    logger.finish("settlement.record_completed", 422, { reason: "operation_mismatch" });
    return jsonWithCorrelation(
      logger,
      { error: "Horizon transaction does not contain a matching XLM payment between these members." },
      { status: 422, headers: NO_STORE },
    );
  }

  if (verification.memo && isPaymentMemo(verification.memo)) {
    const expectedMemo = settlementMemo(tripId, fromWallet, toWallet);
    if (verification.memo.trim() !== expectedMemo) {
      logger.warn("settlement.record_memo_mismatch", { tripId, txHash: normalizedHash });
      logger.finish("settlement.record_completed", 422, { reason: "memo_mismatch" });
      return jsonWithCorrelation(
        logger,
        { error: "Transaction memo does not match this trip settlement." },
        { status: 422, headers: NO_STORE },
      );
    }
  }

  // Record the settlement via the service-role-only RPC.
  const rpcController = new AbortController();
  const rpcTimer = setTimeout(() => rpcController.abort(), DB_TIMEOUT_MS);
  try {
    const rpcRes = await fetch(`${db.url}/rest/v1/rpc/record_trip_settlement`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json",
        apikey: db.serviceRoleKey,
        Authorization: `Bearer ${db.serviceRoleKey}`,
      },
      body: JSON.stringify({
        p_trip_id: tripId,
        p_from_member_id: fromMemberId,
        p_to_member_id: toMemberId,
        p_amount: parsedAmount.amount,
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
            : "The settlement could not be recorded. Please try again.";
      const status = mapRpcErrorStatus(rawMessage, rpcRes.status);
      logger.warn("settlement.record_rpc_rejected", {
        tripId,
        txHash: normalizedHash,
        status: rpcRes.status,
        message: rawMessage,
      });
      logger.finish("settlement.record_completed", status, { reason: "rpc_rejected" });
      return jsonWithCorrelation(logger, { error: rawMessage }, { status, headers: NO_STORE });
    }

    if (!Array.isArray(payload) || payload.length === 0) {
      logger.warn("settlement.record_rpc_empty", { tripId, txHash: normalizedHash });
      logger.finish("settlement.record_completed", 502, { reason: "rpc_empty" });
      return jsonWithCorrelation(
        logger,
        { error: "The settlement could not be recorded. Please try again." },
        { status: 502, headers: NO_STORE },
      );
    }

    logger.finish("settlement.record_completed", 200, {
      tripId,
      txHash: normalizedHash,
      ledger: verification.ledger,
    });
    return jsonWithCorrelation(logger, { settlement: payload[0] }, { status: 200, headers: NO_STORE });
  } catch (error) {
    logger.error("settlement.record_rpc_error", error, { tripId, txHash: normalizedHash });
    logger.finish("settlement.record_completed", 502, { reason: "rpc_error" });
    return jsonWithCorrelation(
      logger,
      { error: "The settlement could not be recorded right now. Please try again." },
      { status: 502, headers: NO_STORE },
    );
  } finally {
    clearTimeout(rpcTimer);
  }
}
