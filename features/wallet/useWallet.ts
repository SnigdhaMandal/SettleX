"use client";

import { useWalletContext } from "@/features/wallet/WalletContext";

export function useWallet() {
  return useWalletContext();
}
