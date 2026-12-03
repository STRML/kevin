import { closeSync, openSync, readSync, fstatSync } from "node:fs";

export const MAX_BLOB_BYTES = 16 * 1024 * 1024;

export class BlobHttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

/**
 * Reads exact byte range [offset, offset + length) from a validated transcript file.
 */
export function readBlobSlice(canonicalPath, offset, length) {
  if (!Number.isSafeInteger(offset) || offset < 0) {
    throw new BlobHttpError(400, "offset must be a non-negative integer");
  }
  if (!Number.isSafeInteger(length) || length <= 0) {
    throw new BlobHttpError(400, "length must be a positive integer");
  }
  if (length > MAX_BLOB_BYTES) {
    throw new BlobHttpError(400, `length exceeds ${MAX_BLOB_BYTES} byte cap`);
  }

  let fd;
  try {
    fd = openSync(canonicalPath, "r");
  } catch (error) {
    if (error && (error.code === "ENOENT" || error.code === "ENOTDIR")) {
      throw new BlobHttpError(404, "transcript file not found");
    }
    throw new BlobHttpError(500, error?.message ?? "failed to open file");
  }

  try {
    const st = fstatSync(fd);
    if (!st.isFile()) {
      throw new BlobHttpError(400, "path is not a regular file");
    }
    if (offset >= st.size) {
      throw new BlobHttpError(416, "offset is past end of file");
    }
    const toRead = Math.min(length, st.size - offset);
    const buffer = Buffer.allocUnsafe(toRead);
    let total = 0;
    while (total < toRead) {
      const n = readSync(fd, buffer, total, toRead - total, offset + total);
      if (n <= 0) break;
      total += n;
    }
    return {
      data: total === toRead ? buffer : buffer.subarray(0, total),
      fileSize: st.size,
    };
  } finally {
    try {
      closeSync(fd);
    } catch {
      // Ignore close error.
    }
  }
}
