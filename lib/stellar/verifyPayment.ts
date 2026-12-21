import { xlmToStroops } from "@/lib/split/calculator";
import { HORIZON_URL } from "@/lib/utils/constants";

export interface HorizonVerificationOptions {
  expectedAmount?: string;
  destinationWallet?: string;
  sourceWallet?: string;
}

export interface HorizonVerificationResult {
  valid: boolean;
  exists: boolean;
  successful: boolean;
  flagged: boolean;
  ledger?: number;
  memo?: string;
  sourceAccount?: string;
  createdAt?: string;
  error?: string;
  warning?: string;
  operations?: Array<{
    type: string;
    from?: string;
    to?: string;
    amount?: string;
    /** Horizon `asset_type`, e.g. "native" for XLM. */
    assetType?: string;
  }>;
}

/**
 * Verifies a transaction hash directly against Stellar Horizon.
 * Flags or rejects transactions that do not exist, failed on ledger,
 * or do not match payment details.
 */
export async function verifyTransactionOnHorizon(
  txHash: string,
  options?: HorizonVerificationOptions
): Promise<HorizonVerificationResult> {
  if (!txHash || typeof txHash !== "string" || !/^[0-9a-fA-F]{64}$/.test(txHash)) {
    return {
      valid: false,
      exists: false,
      successful: false,
      flagged: true,
      error: "Invalid transaction hash format. Expected a 64-character hexadecimal string.",
    };
  }

  const normalizedHash = txHash.toLowerCase();

  try {
    const res = await fetch(`${HORIZON_URL}/transactions/${normalizedHash}`, {
      cache: "no-store",
      headers: {
        Accept: "application/json",
      },
    });

    if (res.status === 404) {
      return {
        valid: false,
        exists: false,
        successful: false,
        flagged: true,
        error: "Transaction not found on Stellar Horizon.",
      };
    }

    if (!res.ok) {
      return {
        valid: false,
        exists: false,
        successful: false,
        flagged: true,
        error: `Horizon error (${res.status}): failed to fetch transaction.`,
      };
    }

    const txData = await res.json();
    const transaction = {
      exists: true,
      successful: txData.successful === true,
      ledger: txData.ledger_attr ?? txData.ledger,
      memo: txData.memo,
      sourceAccount: txData.source_account,
      createdAt: txData.created_at,
    };
    let operations: NonNullable<HorizonVerificationResult["operations"]> = [];
    const reject = (error: string): HorizonVerificationResult => ({
      ...transaction, valid: false, flagged: true, error, warning: error, operations,
    });
    if (!transaction.successful) return reject("Transaction failed on the Stellar ledger.");

    try {
      const opsRes = await fetch(`${HORIZON_URL}/transactions/${normalizedHash}/operations?limit=200`, {
        cache: "no-store",
        headers: { Accept: "application/json" },
      });
      if (!opsRes.ok) return reject("Could not verify transaction operations on Horizon.");
      const records = (await opsRes.json())._embedded?.records;
      if (!Array.isArray(records) || !records.length) {
        return reject("Could not verify transaction operations on Horizon.");
      }
      operations = records.map(op => ({
        type: op.type,
        from: op.from ?? op.source_account,
        to: op.to,
        amount: op.amount,
        assetType: op.asset_type,
      }));
    } catch {
      return reject("Could not verify transaction operations on Horizon.");
    }

    // Narrow the same set at each step. The transaction fee payer cannot
    // establish who sent funds in an individual operation.
    const payments = operations.filter(op =>
      op.type === "payment" && op.assetType === "native" &&
      typeof op.from === "string" && op.from && typeof op.to === "string" && op.to
    );
    if (!payments.length) return reject("No native XLM payment operation found.");

    const destination = options?.destinationWallet?.toUpperCase();
    const recipients = payments.filter(op => destination === undefined || op.to?.toUpperCase() === destination);
    if (!recipients.length) return reject("Payment destination does not match expected member wallet.");

    const source = options?.sourceWallet?.toUpperCase();
    const senders = recipients.filter(op => source === undefined || op.from?.toUpperCase() === source);
    if (!senders.length) return reject("Transaction source does not match expected share owner.");

    const expected = options?.expectedAmount;
    const matches = senders.some(op => {
      if (typeof op.amount !== "string") return false;
      try {
        const amount = xlmToStroops(op.amount);
        return amount > BigInt(0) && (expected === undefined || amount === xlmToStroops(expected));
      } catch {
        return false;
      }
    });
    if (!matches) return reject("Payment amount does not match expected amount.");
    return { ...transaction, valid: true, flagged: false, operations };
  } catch (err) {
    return {
      valid: false,
      exists: false,
      successful: false,
      flagged: true,
      error: err instanceof Error ? err.message : "Failed to verify transaction on Horizon.",
    };
  }
}
