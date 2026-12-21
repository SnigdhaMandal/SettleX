import {
  Contract,
  TransactionBuilder,
  Account,
  rpc,
  nativeToScVal,
  scValToNative,
  Address,
  xdr,
} from "@stellar/stellar-sdk";
import { sorobanServer } from "./soroban";
import { signXDR } from "@/lib/freighter";
import {
  CONTRACT_ID,
  NETWORK_PASSPHRASE,
  HORIZON_URL,
} from "@/lib/utils/constants";
import { logWarn, reportError } from "@/lib/observability/logger";
import { xlmToStroops } from "@/lib/split/calculator";
import type {
  ContractPaymentRecord,
  GetPaymentsResult,
  IsPaidResult,
} from "@/types/contract";
import { ContractErrorCode } from "@/types/contract";

const SOROBAN_BASE_FEE = "1000";
const MAX_POLL_ATTEMPTS = 20;
const POLL_INTERVAL_MS = 2500;
const PAYMENT_EXPENSE_PAGE_SIZE = 50;
const MAX_PAYMENT_PAGES = 1000;
const CONTRACT_ERROR_PATTERN = /Error\(Contract,\s*#(\d+)\)/;

/** Encodes a 64-character hex Stellar transaction hash into 32 raw bytes (`BytesN<32>`). */
export function txHashToBytes(txHash: string): Uint8Array {
  const normalized = txHash.trim().toLowerCase();
  if (!/^[0-9a-f]{64}$/.test(normalized)) {
    throw new Error("Transaction hash must be a 64-character hexadecimal string.");
  }
  const bytes = new Uint8Array(32);
  for (let i = 0; i < 32; i += 1) {
    bytes[i] = parseInt(normalized.slice(i * 2, i * 2 + 2), 16);
  }
  return bytes;
}

/** Decodes a contract `BytesN<32>` (or legacy string) `tx_hash` field into lowercase hex. */
export function decodeTxHash(raw: unknown): string {
  if (typeof raw === "string") {
    return raw.trim().toLowerCase();
  }
  if (raw instanceof Uint8Array || Array.isArray(raw)) {
    return Array.from(raw, (byte) => Number(byte).toString(16).padStart(2, "0")).join("");
  }
  return "";
}

export function decodeContractError(raw: string): string {
  const match = raw.match(CONTRACT_ERROR_PATTERN);
  if (match) {
    const code = Number(match[1]);

    switch (code) {
      case ContractErrorCode.InvalidAmount:
        return "Payment amount must be greater than zero.";
      case ContractErrorCode.AlreadyPaid:
        return "This expense was already settled on-chain. No double payment needed.";
      case ContractErrorCode.EmptyId:
        return "Trip ID or expense ID is missing — cannot record payment.";
      case ContractErrorCode.AlreadyInitialized:
        return "Contract is already initialized.";
      case ContractErrorCode.NotInitialized:
        return "Contract is not initialized yet.";
      case ContractErrorCode.InvalidActor:
        return "Invalid actor for this operation.";
      case ContractErrorCode.IdTooLong:
        return "Trip ID or expense ID is too long.";
      case ContractErrorCode.AmountTooLarge:
        return "Amount is above the allowed limit.";
      case ContractErrorCode.VersionMismatch:
        return "Contract storage version mismatch.";
      case ContractErrorCode.TxHashTooLong:
        return "Transaction hash is too long.";
      case ContractErrorCode.NotPaid:
        return "This expense has not been settled on-chain yet.";
      case ContractErrorCode.Unauthorized:
        return "Authorization failed for this operation.";
      case ContractErrorCode.InvalidPage:
        return "Payment history page size is invalid.";
      case ContractErrorCode.IndexOverflow:
        return "Payment history index is full.";
      case ContractErrorCode.TxHashAlreadyUsed:
        return "This transaction hash has already been recorded.";
      default:
        return `Contract error #${code}.`;
    }
  }
  return raw;
}

function extractDiagnosticError(events: unknown[] = []): string | undefined {
  for (const entry of events) {
    if (typeof entry === "string" && CONTRACT_ERROR_PATTERN.test(entry)) {
      return entry;
    }

    let diagnosticEvent: xdr.DiagnosticEvent;
    if (entry instanceof xdr.DiagnosticEvent) {
      diagnosticEvent = entry;
    } else if (typeof entry === "string") {
      try {
        diagnosticEvent = xdr.DiagnosticEvent.fromXDR(entry, "base64");
      } catch {
        continue;
      }
    } else {
      continue;
    }

    const event = diagnosticEvent.event();
    if (event.type().name !== "diagnostic") continue;

    const body = event.body().v0();
    for (const value of [...body.topics(), body.data()]) {
      if (value.switch().name !== "scvError") continue;
      const error = value.error();
      if (error.switch().name === "sceContract") {
        return `Error(Contract, #${error.contractCode()})`;
      }
    }
  }
}

function toBase64Xdr(value: unknown): string | undefined {
  if (typeof value === "string") return value;
  if (value && typeof value === "object" && "toXDR" in value && typeof value.toXDR === "function") {
    const encoded = value.toXDR("base64");
    return typeof encoded === "string" ? encoded : undefined;
  }
}

async function loadAccount(publicKey: string): Promise<Account> {
  const res = await fetch(
    `${HORIZON_URL}/accounts/${publicKey}?_ts=${Date.now()}`,
    { cache: "no-store", headers: { "Cache-Control": "no-cache" } }
  );
  if (!res.ok) {
    throw new Error(
      `Failed to load Stellar account (${res.status}). Verify your address is funded on testnet.`
    );
  }
  const data = (await res.json()) as { sequence: string };
  return new Account(publicKey, data.sequence);
}

// Dummy G-address for read simulations — sigs, balances, and sequences aren't checked.
const SIMULATION_ACCOUNT_ADDRESS = "GA7QYNF7SOWQ3GLR2BGMZEHXAVIRZA4KVWLTJJFC7MGXUA74P7UJUAAY";

function createSimulationAccount(callerPublicKey?: string): Account {
  const address =
    callerPublicKey && callerPublicKey.startsWith("G") && callerPublicKey.length === 56
      ? callerPublicKey
      : SIMULATION_ACCOUNT_ADDRESS;
  return new Account(address, "0");
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

function contractReady(caller: string): boolean {
  if (!CONTRACT_ID) {
    logWarn("contract.not_configured", {
      fields: { caller },
      message:
        "CONTRACT_ID not set — skipping on-chain step. Deploy the contract and " +
        "set NEXT_PUBLIC_CONTRACT_ID.",
    });
    return false;
  }
  return true;
}

// Note: the deployed contract inverts `payer` and `member` (Issue #208):
// `payer` is the creditor (bill payer receiving XLM) and `member` is the debtor (sending XLM).
// This wrapper sticks to creditor/debtor and maps onto the contract's argument order below.

export interface RecordPaymentParams {
  /**
   * DEBTOR: owner of the share, who sent the XLM. Signs the record
   * (the contract's `member`, which must `require_auth`).
   */
  debtorPublicKey: string;
  tripId: string;
  expenseId: string;
  /** CREDITOR: who received the XLM, the member who paid the bill (the contract's `payer`). */
  creditorPublicKey: string;
  amountXlm: string;
  txHash: string;
  onStatus?: (step: "simulating" | "signing" | "sending" | "confirming") => void;
}

export interface RecordPaymentResult {
  success: boolean;
  ledger?: number;
  error?: string;
}

export async function recordPaymentOnChain(
  params: RecordPaymentParams
): Promise<RecordPaymentResult> {
  if (!contractReady("recordPaymentOnChain")) {
    return { success: false, error: "Contract not configured." };
  }

  const {
    debtorPublicKey,
    tripId,
    expenseId,
    creditorPublicKey,
    amountXlm,
    txHash,
    onStatus,
  } = params;

  try {
    if (debtorPublicKey === creditorPublicKey) {
      // Contract rejects self-payments anyway (InvalidActor); fail before prompting to sign
      throw new Error("The sender and recipient of a share payment must differ.");
    }

    const account = await loadAccount(debtorPublicKey);
    const contract = new Contract(CONTRACT_ID);

    const amountStroops = xlmToStroops(amountXlm);
    // record_payment(trip_id, expense_id, payer, member, amount, tx_hash) — payer=creditor, member=debtor
    const contractArgs = [
      nativeToScVal(tripId, { type: "string" }),
      nativeToScVal(expenseId, { type: "string" }),
      new Address(creditorPublicKey).toScVal(),
      new Address(debtorPublicKey).toScVal(),
      nativeToScVal(amountStroops, { type: "i128" }),
      nativeToScVal(txHashToBytes(txHash), { type: "bytes" }),
    ];

    const tx = new TransactionBuilder(account, {
      fee: SOROBAN_BASE_FEE,
      networkPassphrase: NETWORK_PASSPHRASE,
    })
      .addOperation(contract.call("record_payment", ...contractArgs))
      .setTimeout(60)
      .build();

    onStatus?.("simulating");
    const simResult = await sorobanServer.simulateTransaction(tx);

    if (rpc.Api.isSimulationError(simResult)) {
      throw new Error(decodeContractError(simResult.error));
    }
    if (!rpc.Api.isSimulationSuccess(simResult)) {
      throw new Error("Contract simulation returned an unexpected result.");
    }

    const assembled = rpc.assembleTransaction(tx, simResult).build();

    onStatus?.("signing");
    const signedXdr = await signXDR(assembled.toXDR(), NETWORK_PASSPHRASE, debtorPublicKey);

    onStatus?.("sending");
    const sendResult = await sorobanServer.sendTransaction(
      TransactionBuilder.fromXDR(signedXdr, NETWORK_PASSPHRASE)
    );

    if (sendResult.status === "ERROR") {
      const sendEvents =
        (sendResult as { diagnosticEventsXdr?: unknown[]; diagnosticEvents?: unknown[] })
          .diagnosticEventsXdr ??
        (sendResult as { diagnosticEventsXdr?: unknown[]; diagnosticEvents?: unknown[] })
          .diagnosticEvents;
      const diagErr = extractDiagnosticError(sendEvents);
      if (diagErr) {
        throw new Error(decodeContractError(diagErr));
      }

      const errorDetail =
        (sendResult as { errorResult?: { result?: () => { toXDR?: (f?: string) => string }; toXDR?: (f?: string) => string }; errorResultXdr?: string })
          .errorResult?.result?.()?.toXDR?.("base64") ??
        (sendResult as { errorResult?: { toXDR?: (f?: string) => string } })
          .errorResult?.toXDR?.("base64") ??
        (sendResult as { errorResultXdr?: string }).errorResultXdr ??
        "unknown error";
      throw new Error(
        decodeContractError(`Contract send failed: ${errorDetail}`)
      );
    }
    if (sendResult.status === "TRY_AGAIN_LATER") {
      throw new Error("The network is currently busy. Please try submitting again later.");
    }
    if (sendResult.status === "DUPLICATE") {
      throw new Error("Transaction is a duplicate and was already submitted.");
    }
    if (sendResult.status !== "PENDING") {
      throw new Error(`Unexpected transaction submission status: ${sendResult.status}`);
    }

    onStatus?.("confirming");
    const txHash_ = sendResult.hash;

    for (let i = 0; i < MAX_POLL_ATTEMPTS; i++) {
      await sleep(POLL_INTERVAL_MS);
      const pollResult = await sorobanServer.getTransaction(txHash_);

      if (pollResult.status === rpc.Api.GetTransactionStatus.SUCCESS) {
        return { success: true, ledger: (pollResult as { ledger: number }).ledger };
      }
      if (pollResult.status === rpc.Api.GetTransactionStatus.FAILED) {
        const failedResult = pollResult as {
          resultXdr?: unknown;
          diagnosticEventsXdr?: unknown[];
          diagnosticEvents?: unknown[];
        };

        const events = failedResult.diagnosticEventsXdr ?? failedResult.diagnosticEvents;
        const diagnosticError = extractDiagnosticError(events);
        const resultXdrBase64 = toBase64Xdr(failedResult.resultXdr);

        const rawMsg =
          diagnosticError ??
          (resultXdrBase64
            ? `Contract error: ${resultXdrBase64}`
            : "Contract transaction was submitted but failed on-chain.");

        throw new Error(decodeContractError(rawMsg));
      }
    }

    throw new Error("Contract transaction timed out waiting for confirmation.");
  } catch (err) {
    const message = err instanceof Error ? err.message : "Contract call failed.";
    reportError("contract.record_payment_failed", err, {
      fields: { tripId, expenseId, txHash },
    });
    return { success: false, error: message };
  }
}

export async function getContractPayments(
  callerPublicKey: string,
  tripId: string
): Promise<GetPaymentsResult> {
  if (!contractReady("getContractPayments")) {
    return { payments: [], success: false, error: "Contract not configured." };
  }

  try {
    const account = createSimulationAccount(callerPublicKey);
    const contract = new Contract(CONTRACT_ID);

    type RawPayment = {
      expense_id: string;
      payer: string;
      member: string;
      amount: bigint;
      tx_hash: Uint8Array | number[] | string;
      timestamp: bigint;
      attested?: boolean;
      voided?: boolean;
    };
    type RawPaymentPage = {
      payments: RawPayment[];
      next_offset?: number | bigint | null;
    };

    // Pure simulation read; TTLs are maintained separately via extend_trip.
    const rawPayments: RawPayment[] = [];
    let offset = 0;

    for (let pageNumber = 0; pageNumber < MAX_PAYMENT_PAGES; pageNumber += 1) {
      const tx = new TransactionBuilder(account, {
        fee: SOROBAN_BASE_FEE,
        networkPassphrase: NETWORK_PASSPHRASE,
      })
        .addOperation(
          contract.call(
            "get_payments",
            nativeToScVal(tripId, { type: "string" }),
            nativeToScVal(offset, { type: "u32" }),
            nativeToScVal(PAYMENT_EXPENSE_PAGE_SIZE, { type: "u32" }),
          )
        )
        .setTimeout(30)
        .build();

      const simResult = await sorobanServer.simulateTransaction(tx);
      if (
        rpc.Api.isSimulationError(simResult) ||
        !rpc.Api.isSimulationSuccess(simResult)
      ) {
        const errDetail = rpc.Api.isSimulationError(simResult)
          ? decodeContractError(simResult.error)
          : "Simulation failed when reading trip payments.";
        throw new Error(errDetail);
      }

      const retval = simResult.result?.retval;
      if (!retval) break;

      const page = scValToNative(retval) as RawPaymentPage;
      rawPayments.push(...page.payments);

      if (page.next_offset == null) break;
      const nextOffset = Number(page.next_offset);
      if (!Number.isSafeInteger(nextOffset) || nextOffset <= offset) {
        throw new Error("Contract returned an invalid payment history cursor.");
      }
      offset = nextOffset;

      if (pageNumber === MAX_PAYMENT_PAGES - 1) {
        throw new Error("Payment history exceeded the client pagination limit.");
      }
    }

    const payments: ContractPaymentRecord[] = rawPayments.map((r) => ({
      tripId,
      expenseId: r.expense_id,
      payer: r.payer, // creditor
      member: r.member, // debtor
      amountStroops: r.amount,
      txHash: decodeTxHash(r.tx_hash),
      timestamp: Number(r.timestamp),
      // Older contract builds omit these flags; default to unverified and not voided.
      attested: r.attested === true,
      voided: r.voided === true,
    }));

    return { payments, success: true };
  } catch (err) {
    const message = err instanceof Error ? err.message : "Failed to read contract payments.";
    // Usually means Soroban RPC is down; warn so the silent [] fallback in the UI is observable
    logWarn("contract.read_payments_failed", {
      fields: { tripId, error: message },
    });
    return { payments: [], success: false, error: message };
  }
}

/**
 * Whether the DEBTOR's share of `expenseId` is recorded as paid on-chain
 * (the contract's `is_paid(expense_id, member)`). Pass the share owner's
 * wallet, the same account `recordPaymentOnChain` records as the debtor.
 */
export async function checkIsPaid(
  callerPublicKey: string,
  expenseId: string,
  debtorPublicKey: string
): Promise<IsPaidResult> {
  if (!contractReady("checkIsPaid")) {
    return { paid: false, success: false, error: "Contract not configured." };
  }

  try {
    const account = createSimulationAccount(callerPublicKey);
    const contract = new Contract(CONTRACT_ID);

    const tx = new TransactionBuilder(account, {
      fee: SOROBAN_BASE_FEE,
      networkPassphrase: NETWORK_PASSPHRASE,
    })
      .addOperation(
        contract.call(
          "is_paid",
          nativeToScVal(expenseId, { type: "string" }),
          new Address(debtorPublicKey).toScVal()
        )
      )
      .setTimeout(30)
      .build();

    // Read-only simulation; doesn't touch TTLs.
    const simResult = await sorobanServer.simulateTransaction(tx);

    if (
      rpc.Api.isSimulationError(simResult) ||
      !rpc.Api.isSimulationSuccess(simResult)
    ) {
      const errDetail = rpc.Api.isSimulationError(simResult)
        ? decodeContractError(simResult.error)
        : "Simulation failed when checking payment status.";
      throw new Error(errDetail);
    }

    const retval = simResult.result?.retval;
    const paid = retval ? (scValToNative(retval) as boolean) : false;

    return { paid, success: true };
  } catch (err) {
    const message = err instanceof Error ? err.message : "Failed to check on-chain payment status.";
    logWarn("contract.check_is_paid_failed", { fields: { expenseId, error: message } });
    return { paid: false, success: false, error: message };
  }
}
