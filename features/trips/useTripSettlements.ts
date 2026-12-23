"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useWallet } from "@/features/wallet/useWallet";
import { userFacingMessage } from "@/lib/errors/userMessage";
import { fetchTripSettlements } from "@/lib/settlement/tripSettlements";
import type { TripSettlement } from "@/types/trip";

const POLL_INTERVAL_MS = 15_000;

export interface UseTripSettlementsResult {
  settlements: TripSettlement[];
  isLoading: boolean;
  error: string | null;
  /** Adds a settlement this client just recorded, without waiting for a poll. */
  addSettlement: (settlement: TripSettlement) => void;
  refresh: () => Promise<void>;
}

/** Merges by tx hash (one transfer is one settlement); keeps oldest first. */
export function mergeSettlements(
  current: TripSettlement[],
  incoming: TripSettlement[],
): TripSettlement[] {
  const byHash = new Map<string, TripSettlement>();
  for (const s of current) byHash.set(s.txHash.toLowerCase(), s);
  for (const s of incoming) byHash.set(s.txHash.toLowerCase(), s);
  return Array.from(byHash.values()).sort((a, b) => a.createdAt.localeCompare(b.createdAt));
}

/**
 * Settle-up transfers of one trip (Issue #203). Polls while the page is
 * visible, so every member sees the balances change after anyone settles.
 */
export function useTripSettlements(tripId: string | undefined): UseTripSettlementsResult {
  const { publicKey } = useWallet();
  const targetKey = tripId && publicKey ? `${tripId}:${publicKey}` : null;

  const [settlements, setSettlements] = useState<TripSettlement[]>([]);
  const [loadedKey, setLoadedKey] = useState<string | null>(null);
  const [isRefreshing, setIsRefreshing] = useState<boolean>(() => Boolean(targetKey));
  const [error, setError] = useState<string | null>(null);

  const requestKeyRef = useRef<string | null>(targetKey);
  requestKeyRef.current = targetKey;
  const tripIdRef = useRef(tripId);
  tripIdRef.current = tripId;

  const load = useCallback(async (showLoading: boolean) => {
    if (!tripId || !publicKey) return;
    const key = `${tripId}:${publicKey}`;
    if (showLoading) setIsRefreshing(true);

    try {
      const result = await fetchTripSettlements(publicKey, tripId);
      if (requestKeyRef.current !== key) return;

      if (result.ok) {
        setSettlements((prev) => mergeSettlements(prev, result.settlements));
        setError(null);
        setLoadedKey(key);
      } else {
        setError(result.error);
      }
    } catch (err) {
      if (requestKeyRef.current !== key) return;
      setError(userFacingMessage(err).message);
    } finally {
      if (showLoading && requestKeyRef.current === key) {
        setIsRefreshing(false);
      }
    }
  }, [tripId, publicKey]);

  const refresh = useCallback(async () => {
    await load(true);
  }, [load]);

  const addSettlement = useCallback((settlement: TripSettlement) => {
    if (settlement.tripId !== tripIdRef.current) return;
    setSettlements((prev) => mergeSettlements(prev, [settlement]));
  }, []);

  useEffect(() => {
    setSettlements([]);
    setLoadedKey(null);
    setError(null);
    if (!tripId || !publicKey) {
      setIsRefreshing(false);
      return;
    }

    void load(true);
    const timer = setInterval(() => {
      if (typeof document === "undefined" || document.visibilityState === "visible") {
        void load(false);
      }
    }, POLL_INTERVAL_MS);
    const onVisible = () => {
      if (document.visibilityState === "visible") void load(false);
    };
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [tripId, publicKey, load]);

  const isLoading = Boolean(targetKey) && (isRefreshing || (loadedKey !== targetKey && !error));

  return { settlements, isLoading, error, addSettlement, refresh };
}
