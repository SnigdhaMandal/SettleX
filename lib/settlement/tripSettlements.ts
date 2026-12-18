/**
 * Settle-up transfers recorded as their own rows (Issue #203).
 *
 * A net settle-up payment is stored in `trip_settlements` via the
 * `record_trip_settlement` RPC and subtracted from member balances; it never
 * marks gross shares paid. Direct share payments still go through
 * `mark_share_paid`.
 *
 * Between submitting the Stellar transfer and recording the row, the transfer
 * is kept in localStorage as a pending settlement, so a failed write or a
 * reload cannot lead the debtor to pay again.
 */

import { getAuthenticatedClient, requireAuthenticatedClient } from "@/lib/supabase/session";
import { userFacingMessage } from "@/lib/errors/userMessage";
import { logWarn } from "@/lib/observability/logger";
import { supabaseErrorFields } from "@/lib/observability/supabaseError";
import { settlementMemo } from "@/lib/stellar/memo";
import { HORIZON_URL } from "@/lib/utils/constants";
import type { Database } from "@/types/supabase";
import type { TripSettlement } from "@/types/trip";

type SettlementRow = Database["public"]["Tables"]["trip_settlements"]["Row"];
type PendingSettlementRow = Database["public"]["Tables"]["pending_settlements"]["Row"];

const EXPIRY_GRACE_MS = 60_000;
const UNBOUNDED_EXPIRY_MS = 15 * 60_000;
const REMOTE_TIMEOUT_MS = 4_000;

export function rowToSettlement(row: SettlementRow): TripSettlement {
  return {
    id: row.id,
    tripId: row.trip_id,
    fromMemberId: row.from_member_id,
    toMemberId: row.to_member_id,
    fromWallet: row.from_wallet,
    toWallet: row.to_wallet,
    amount: row.amount,
    txHash: row.tx_hash,
    createdAt: row.created_at,
  };
}

/**
 * Contract `expense_id` for the on-chain receipt of one settlement. The
 * contract keys records by (expense_id, member), so each settlement gets its
 * own deterministic id derived from the transfer hash (60 chars, under the
 * contract's 64-char limit).
 */
export function settlementContractExpenseId(txHash: string): string {
  return `stl-${txHash.toLowerCase().slice(0, 56)}`;
}

/** True for the RPC's "this transfer is already recorded" rejection. */
export function isSettlementAlreadyRecorded(err: unknown): boolean {
  const message = (err as { message?: string })?.message ?? "";
  return /settlement already recorded/i.test(message);
}

export type FetchTripSettlementsResult =
  | { ok: true; settlements: TripSettlement[] }
  | { ok: false; error: string };

/** All settlements of a trip, oldest first. Never throws; returns `{ ok: false, error }` on failure. */
export async function fetchTripSettlements(
  walletAddress: string,
  tripId: string,
): Promise<FetchTripSettlementsResult> {
  let client;
  try {
    client = await getAuthenticatedClient(walletAddress, { interactive: false });
  } catch (err) {
    logWarn("settlement.fetch_failed", {
      fields: { tripId, ...supabaseErrorFields(err) },
    });
    return { ok: false, error: userFacingMessage(err).message };
  }
  if (!client) {
    return { ok: false, error: "Sign in with your wallet to load trip settlements." };
  }
  try {
    const { data, error } = await client
      .from("trip_settlements")
      .select("*")
      .eq("trip_id", tripId)
      .order("created_at", { ascending: true });
    if (error) throw error;
    return {
      ok: true,
      settlements: (data ?? []).map((row) => rowToSettlement(row as SettlementRow)),
    };
  } catch (err) {
    logWarn("settlement.fetch_failed", {
      fields: { tripId, ...supabaseErrorFields(err) },
    });
    return { ok: false, error: userFacingMessage(err).message };
  }
}

export interface RecordTripSettlementParams {
  tripId: string;
  fromMemberId: string;
  toMemberId: string;
  amount: string;
  txHash: string;
}

/** Records one settle-up transfer via the verified server route. Throws on rejection. */
export async function recordTripSettlement(
  walletAddress: string,
  params: RecordTripSettlementParams,
): Promise<TripSettlement> {
  await requireAuthenticatedClient(walletAddress);
  const response = await fetch("/api/settlement/record", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    credentials: "same-origin",
    cache: "no-store",
    body: JSON.stringify({
      tripId: params.tripId,
      fromMemberId: params.fromMemberId,
      toMemberId: params.toMemberId,
      amount: params.amount,
      txHash: params.txHash.toLowerCase(),
    }),
  });

  const payload = (await response.json().catch(() => null)) as
    | { settlement?: SettlementRow; error?: unknown }
    | null;

  if (!response.ok) {
    const message =
      payload && typeof payload.error === "string"
        ? payload.error
        : "The settlement could not be recorded. Please try again.";
    throw new Error(message);
  }

  if (!payload?.settlement) {
    throw new Error("The settlement could not be recorded. Please try again.");
  }
  return rowToSettlement(payload.settlement);
}

// Pending settlements cached in localStorage

export const LS_PENDING_SETTLEMENTS = "settlex:pendingSettlements";

export interface PendingSettlement extends RecordTripSettlementParams {
  /** The debtor's wallet, which signed the transfer. */
  fromWallet: string;
  toWallet: string;
  status: "signed" | "submitted";
  ledger: number | null;
  validUntil?: string | null;
  createdAt: string;
}

function storageKey(walletAddress: string) {
  return `${LS_PENDING_SETTLEMENTS}:${walletAddress}`;
}

export function pendingSettlementKey(tripId: string, fromMemberId: string, toMemberId: string): string {
  return `${tripId}:${fromMemberId}:${toMemberId}`;
}

function readStore(walletAddress: string): Record<string, PendingSettlement> {
  if (typeof window === "undefined" || !walletAddress) return {};
  try {
    const raw = window.localStorage.getItem(storageKey(walletAddress));
    const parsed = raw ? (JSON.parse(raw) as Record<string, PendingSettlement>) : {};
    const out: Record<string, PendingSettlement> = {};
    for (const [key, value] of Object.entries(parsed ?? {})) {
      if (
        value &&
        typeof value.txHash === "string" &&
        typeof value.tripId === "string" &&
        value.fromWallet === walletAddress
      ) {
        out[key] = value;
      }
    }
    return out;
  } catch {
    return {};
  }
}

function writeStore(walletAddress: string, store: Record<string, PendingSettlement>) {
  if (typeof window === "undefined" || !walletAddress) return;
  try {
    if (Object.keys(store).length === 0) {
      window.localStorage.removeItem(storageKey(walletAddress));
    } else {
      window.localStorage.setItem(storageKey(walletAddress), JSON.stringify(store));
    }
  } catch {
    // ignore storage errors (private mode, quota)
  }
}

export function savePendingSettlementLocal(entry: PendingSettlement): void {
  const store = readStore(entry.fromWallet);
  store[pendingSettlementKey(entry.tripId, entry.fromMemberId, entry.toMemberId)] = entry;
  writeStore(entry.fromWallet, store);
}

export function savePendingSettlement(entry: PendingSettlement): void {
  savePendingSettlementLocal(entry);
  void syncPendingSettlementRemote(entry);
}

export function getPendingSettlement(
  walletAddress: string,
  tripId: string,
  fromMemberId: string,
  toMemberId: string,
): PendingSettlement | null {
  return readStore(walletAddress)[pendingSettlementKey(tripId, fromMemberId, toMemberId)] ?? null;
}

/** Removes the entry locally, only if it still refers to `txHash`. */
export function removePendingSettlementLocal(
  walletAddress: string,
  tripId: string,
  fromMemberId: string,
  toMemberId: string,
  txHash: string,
): void {
  const store = readStore(walletAddress);
  const key = pendingSettlementKey(tripId, fromMemberId, toMemberId);
  if (store[key]?.txHash !== txHash) return;
  delete store[key];
  writeStore(walletAddress, store);
}

/** Removes the entry locally and remotely, only if it still refers to `txHash`. */
export function removePendingSettlement(
  walletAddress: string,
  tripId: string,
  fromMemberId: string,
  toMemberId: string,
  txHash: string,
): void {
  removePendingSettlementLocal(walletAddress, tripId, fromMemberId, toMemberId, txHash);
  void deletePendingSettlementRemote(walletAddress, tripId, fromMemberId, toMemberId, txHash);
}

// Best-effort database mirror (mirrors pending_payments pattern)

function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("Timed out")), ms);
    promise.then(
      (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      (err) => {
        clearTimeout(timer);
        reject(err);
      },
    );
  });
}

async function remoteClient(walletAddress: string) {
  try {
    return await withTimeout(
      getAuthenticatedClient(walletAddress, { interactive: false }),
      REMOTE_TIMEOUT_MS,
    );
  } catch {
    return null;
  }
}

function rowToPendingSettlement(row: PendingSettlementRow): PendingSettlement {
  return {
    tripId: row.trip_id,
    fromMemberId: row.from_member_id,
    toMemberId: row.to_member_id,
    fromWallet: row.from_wallet,
    toWallet: row.to_wallet,
    amount: row.amount,
    txHash: row.tx_hash,
    status: row.status,
    ledger: row.ledger,
    validUntil: row.valid_until,
    createdAt: row.created_at,
  };
}

/** Upserts the pending settlement row in Supabase. Never throws; returns whether it succeeded. */
export async function syncPendingSettlementRemote(entry: PendingSettlement): Promise<boolean> {
  const client = await remoteClient(entry.fromWallet);
  if (!client) return false;
  try {
    const { error } = await withTimeout(
      Promise.resolve(
        client.from("pending_settlements").upsert(
          {
            trip_id: entry.tripId,
            from_member_id: entry.fromMemberId,
            to_member_id: entry.toMemberId,
            from_wallet: entry.fromWallet,
            to_wallet: entry.toWallet,
            amount: entry.amount,
            tx_hash: entry.txHash.toLowerCase(),
            status: entry.status,
            ledger: entry.ledger,
            valid_until: entry.validUntil ?? null,
          },
          { onConflict: "trip_id,from_member_id,to_member_id" },
        ),
      ),
      REMOTE_TIMEOUT_MS,
    );
    if (error) throw error;
    return true;
  } catch (err) {
    logWarn("settlement.pending_sync_failed", {
      fields: { tripId: entry.tripId, ...supabaseErrorFields(err) },
    });
    return false;
  }
}

/** Deletes the pending settlement row if it still points to `txHash`. Never throws. */
export async function deletePendingSettlementRemote(
  walletAddress: string,
  tripId: string,
  fromMemberId: string,
  toMemberId: string,
  txHash: string,
): Promise<void> {
  const client = await remoteClient(walletAddress);
  if (!client) return;
  try {
    const { error } = await withTimeout(
      Promise.resolve(
        client
          .from("pending_settlements")
          .delete()
          .eq("trip_id", tripId)
          .eq("from_member_id", fromMemberId)
          .eq("to_member_id", toMemberId)
          .eq("tx_hash", txHash.toLowerCase()),
      ),
      REMOTE_TIMEOUT_MS,
    );
    if (error) throw error;
  } catch (err) {
    logWarn("settlement.pending_delete_failed", {
      fields: { tripId, ...supabaseErrorFields(err) },
    });
  }
}

/** Fetches one pending settlement row for this sender and member pair from the DB. Never throws. */
export async function fetchPendingSettlementRemote(
  walletAddress: string,
  tripId: string,
  fromMemberId: string,
  toMemberId: string,
): Promise<PendingSettlement | null> {
  const client = await remoteClient(walletAddress);
  if (!client) return null;
  try {
    const { data, error } = await withTimeout(
      Promise.resolve(
        client
          .from("pending_settlements")
          .select("*")
          .eq("trip_id", tripId)
          .eq("from_member_id", fromMemberId)
          .eq("to_member_id", toMemberId)
          .eq("from_wallet", walletAddress)
          .maybeSingle(),
      ),
      REMOTE_TIMEOUT_MS,
    );
    if (error) throw error;
    return data ? rowToPendingSettlement(data as PendingSettlementRow) : null;
  } catch (err) {
    logWarn("settlement.pending_fetch_failed", {
      fields: { tripId, ...supabaseErrorFields(err) },
    });
    return null;
  }
}

/** Fetches all pending settlement rows for this wallet and trip from the DB. Never throws. */
export async function fetchPendingSettlementsRemote(
  walletAddress: string,
  tripId: string,
): Promise<PendingSettlement[]> {
  const client = await remoteClient(walletAddress);
  if (!client) return [];
  try {
    const { data, error } = await withTimeout(
      Promise.resolve(
        client
          .from("pending_settlements")
          .select("*")
          .eq("trip_id", tripId)
          .eq("from_wallet", walletAddress),
      ),
      REMOTE_TIMEOUT_MS,
    );
    if (error) throw error;
    return (data ?? []).map((row) => rowToPendingSettlement(row as PendingSettlementRow));
  } catch (err) {
    logWarn("settlement.pending_fetch_failed", {
      fields: { tripId, ...supabaseErrorFields(err) },
    });
    return [];
  }
}

/**
 * True once a signed settlement missing from Horizon can no longer make it into
 * a ledger, so its pending entry can safely be dropped.
 */
export function isPendingSettlementPastValidity(
  entry: PendingSettlement,
  now = Date.now(),
): boolean {
  const deadline = entry.validUntil
    ? Date.parse(entry.validUntil)
    : Date.parse(entry.createdAt) + UNBOUNDED_EXPIRY_MS;
  if (!Number.isFinite(deadline)) return false;
  return now > deadline + EXPIRY_GRACE_MS;
}

export interface FindRecentSettlementParams {
  tripId: string;
  fromWallet: string;
  toWallet: string;
  fromMemberId: string;
  toMemberId: string;
  amount: string;
  /** Hashes already recorded in `trip_settlements`, so older settled rounds are ignored. */
  recordedTxHashes?: Iterable<string>;
}

interface HorizonAccountTransaction {
  hash?: string;
  successful?: boolean;
  memo_type?: string;
  memo?: string;
  ledger?: number;
  ledger_attr?: number;
  created_at?: string;
}

/**
 * Checks Horizon for a recent unrecorded Stellar transaction from `fromWallet`
 * carrying this trip settlement's memo (`settlementMemo(tripId, fromWallet, toWallet)`).
 * Never throws; returns null when unavailable or no matching unrecorded transfer exists.
 */
export async function findRecentSettlementTransfer({
  tripId,
  fromWallet,
  toWallet,
  fromMemberId,
  toMemberId,
  amount,
  recordedTxHashes,
}: FindRecentSettlementParams): Promise<PendingSettlement | null> {
  if (!tripId || !fromWallet || !toWallet || typeof fetch !== "function") return null;

  let expectedMemo: string;
  try {
    expectedMemo = settlementMemo(tripId, fromWallet, toWallet);
  } catch {
    return null;
  }

  const recorded = new Set(Array.from(recordedTxHashes ?? [], (h) => h.toLowerCase()));
  const controller = typeof AbortController === "function" ? new AbortController() : null;
  const timer = controller ? setTimeout(() => controller.abort(), REMOTE_TIMEOUT_MS) : null;

  try {
    const url = `${HORIZON_URL}/accounts/${encodeURIComponent(fromWallet)}/transactions?order=desc&limit=50`;
    const res = await withTimeout(
      fetch(url, {
        cache: "no-store",
        headers: { Accept: "application/json" },
        signal: controller?.signal,
      }),
      REMOTE_TIMEOUT_MS,
    );
    if (!res.ok) return null;

    const body = (await res.json()) as { _embedded?: { records?: HorizonAccountTransaction[] } };
    for (const tx of body._embedded?.records ?? []) {
      if (tx.successful === false) continue;
      if (typeof tx.hash !== "string" || !/^[0-9a-f]{64}$/i.test(tx.hash)) continue;
      const txHash = tx.hash.toLowerCase();
      if (recorded.has(txHash)) continue;
      if (tx.memo_type !== "text" || tx.memo !== expectedMemo) continue;

      return {
        tripId,
        fromMemberId,
        toMemberId,
        fromWallet,
        toWallet,
        amount,
        txHash,
        status: "submitted",
        ledger: Number(tx.ledger_attr ?? tx.ledger ?? 0) || null,
        createdAt: typeof tx.created_at === "string" ? tx.created_at : new Date().toISOString(),
      };
    }
    return null;
  } catch {
    return null;
  } finally {
    if (timer) clearTimeout(timer);
  }
}
