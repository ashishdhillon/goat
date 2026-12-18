import { randomBytes } from "node:crypto";
import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex, utf8ToBytes } from "@noble/hashes/utils.js";

const accountId = process.argv[2] ?? "";
if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/.test(accountId)) {
  process.stderr.write(
    "Usage: pnpm --filter @goat2/published-apps-worker mint-token -- <accountId>\n" +
      "accountId: 1-128 letters, digits, underscores, or hyphens; start with a letter or digit.\n",
  );
  process.exitCode = 1;
} else {
  const token = `goat_pub_${randomBytes(32).toString("base64url")}`;
  const tokenHash = bytesToHex(sha256(utf8ToBytes(token)));
  const quote = (value: string) => `'${value.replaceAll("'", `'\\''`)}'`;
  const value = JSON.stringify(accountId);

  process.stdout.write(
    [
      "# Account token. Copy it to the host secret configuration now; it is not stored here.",
      token,
      "",
      "# Register the token's SHA-256 digest in the provisioned KV namespace.",
      `wrangler kv key put ${quote(`tok:${tokenHash}`)} ${quote(value)} --binding META --config workers/published-apps/wrangler.local.toml`,
      "",
    ].join("\n"),
  );
}
