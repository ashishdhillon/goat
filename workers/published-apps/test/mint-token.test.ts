import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { describe, expect, it } from "vitest";
import { hashHex } from "./helpers";

const execFileAsync = promisify(execFile);

describe("mint-token", () => {
  it("prints a random token and its matching KV registration command", async () => {
    const { stdout } = await execFileAsync(
      process.execPath,
      ["scripts/mint-token.ts", "account_test"],
      { cwd: process.cwd() },
    );
    const lines = stdout.trim().split("\n");
    const token = lines[1] ?? "";
    const command = lines.find((line) => line.startsWith("wrangler ")) ?? "";

    expect(token).toMatch(/^goat_pub_[A-Za-z0-9_-]{43}$/);
    expect(command).toContain(`tok:${hashHex(token)}`);
    expect(command).toContain("--binding META");
    expect(command).toContain("wrangler.local.toml");
    expect(command).not.toContain(token);
  });

  it("refuses an unsafe account identifier", async () => {
    await expect(
      execFileAsync(process.execPath, ["scripts/mint-token.ts", "../bad"], {
        cwd: process.cwd(),
      }),
    ).rejects.toMatchObject({ code: 1 });
  });
});
