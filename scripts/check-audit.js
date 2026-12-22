// Temporary production exceptions for #359. Remove each chain as its
// wallet dependency is upgraded and a manual testnet payment succeeds.
const fs = require("node:fs");
const { packages } = require("../package-lock.json");
const report = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
if (report.error || report.auditReportVersion !== 2 || !report.metadata?.vulnerabilities?.high) {
  throw new Error("Unexpected npm audit failure");
}

// SDK 14 uses toml 3. Parsing hostile TOML risks denial of service and
// prototype pollution. SettleX does not request Stellar TOML resolution.
// Migrate the SDK separately because the new major changes runtime and APIs.
const exceptions = {
  "@stellar/stellar-sdk": "14.6.1",
  toml: "3.0.0",
  // Oversized collections can exhaust memory during Zod validation.
  // Wallet dependencies still require Zod 3. Forcing v4 can break signing.
  "@coinbase/cdp-sdk": "1.57.0",
  abitype: "1.0.6",
  zod: "3.25.76",
  "@reown/appkit-wallet/node_modules/zod": "3.22.4",
  "@reown/appkit": "1.8.21",
  "@reown/appkit-controllers": "1.8.21",
  "@reown/appkit-pay": "1.8.21",
  "@reown/appkit-scaffold-ui": "1.8.21",
  "@reown/appkit-ui": "1.8.21",
  "@reown/appkit-utils": "1.8.21",
  "@reown/appkit-wallet": "1.8.21",
};
const advisories = {
  toml: [
    "GHSA-82x6-q7mm-w9cf", "GHSA-v5mp-jgw5-2x6j", "GHSA-4qx8-w7c3-pj3p",
    "GHSA-9j65-hcg3-gc64", "GHSA-9qmh-m7c6-f92p", "GHSA-h895-cgqg-jf52",
  ],
  zod: ["GHSA-mrhx-c7xc-m3w5"],
};

const high = Object.values(report.vulnerabilities).filter(v => v.severity === "high");
if (report.metadata.vulnerabilities.critical !== 0 || high.length !== report.metadata.vulnerabilities.high) {
  throw new Error("Critical vulnerability or incomplete audit report");
}
for (const finding of high) {
  const known = finding.nodes.length && finding.nodes.every(path => {
    const version = exceptions[path.replace(/^node_modules\//, "")];
    return version && packages[path]?.version === version;
  });
  const unexpected = finding.via.filter(v => typeof v !== "string" &&
    ["critical", "high"].includes(v.severity) &&
    !advisories[finding.name]?.includes(v.url.split("/").pop()));
  if (!known || unexpected.length) {
    console.error("Unapproved production vulnerability", finding);
    process.exitCode = 1;
  } else {
    console.warn("Temporary #359 exception", finding.name);
  }
}
