function accountPrefix(accountId: string): string {
  return `accounts/${encodeURIComponent(accountId)}`;
}

export const keys = {
  token(tokenSha256: string): string {
    return `tok:${tokenSha256}`;
  },
  locator(snapshotId: string): string {
    return `ids/${snapshotId}`;
  },
  object(accountId: string, snapshotId: string): string {
    return `${accountPrefix(accountId)}:object:${snapshotId}`;
  },
  metadata(accountId: string, snapshotId: string): string {
    return `${accountPrefix(accountId)}:meta:${snapshotId}`;
  },
  tombstone(accountId: string, snapshotId: string): string {
    return `${accountPrefix(accountId)}:tombstone:${snapshotId}`;
  },
  usage(accountId: string): string {
    return `${accountPrefix(accountId)}:usage`;
  },
  ownerToken(accountId: string, snapshotId: string, tokenHash: string): string {
    return `${accountPrefix(accountId)}:owner:${snapshotId}:${tokenHash}`;
  },
  lockout(accountId: string, snapshotId: string, ipHash: string): string {
    return `${accountPrefix(accountId)}:lock:${snapshotId}:${ipHash}`;
  },
};
