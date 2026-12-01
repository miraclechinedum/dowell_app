import {Storage} from "firebase-admin/storage";
import {HttpsError} from "firebase-functions/v2/https";

/** Host of Firebase Storage download URLs (`getDownloadURL()`). */
export const DOWNLOAD_HOST = "firebasestorage.googleapis.com";
const DOWNLOAD_PATH = /^\/v0\/b\/([^/]+)\/o\/([^/]+)$/;
const FILE_NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/;
const TOKEN = /^[A-Za-z0-9-]{1,256}$/;

/** A submitted evidence photo: its object path and download token. */
export interface EvidenceRef {
  path: string;
  token: string;
}

/** The Storage bucket that holds evidence, and a way to inspect objects. */
export interface EvidenceStore {
  bucket: string;
  /** Current download tokens for an object, or null if it does not exist. */
  downloadTokens(path: string): Promise<string[] | null>;
}

function invalid(message: string): HttpsError {
  return new HttpsError("invalid-argument", message);
}

/**
 * Parses a Firebase Storage download URL for an object in `bucket`.
 * Only the exact form produced by `getDownloadURL()` is accepted.
 */
export function parseEvidenceDownloadUrl(url: string, bucket: string): EvidenceRef {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw invalid("Evidence URL is malformed.");
  }
  if (parsed.protocol !== "https:" || parsed.hostname !== DOWNLOAD_HOST ||
      parsed.port !== "" || parsed.username !== "" || parsed.password !== "" ||
      parsed.hash !== "") {
    throw invalid("Evidence URL is not a Firebase Storage download URL.");
  }
  const match = DOWNLOAD_PATH.exec(parsed.pathname);
  if (!match) throw invalid("Evidence URL is not a Firebase Storage download URL.");

  let urlBucket: string;
  let path: string;
  try {
    urlBucket = decodeURIComponent(match[1]);
    path = decodeURIComponent(match[2]);
  } catch {
    throw invalid("Evidence URL is incorrectly encoded.");
  }
  if (urlBucket !== bucket) throw invalid("Evidence URL is from another bucket.");

  const keys = [...parsed.searchParams.keys()].sort();
  const token = parsed.searchParams.get("token");
  if (keys.length !== 2 || keys[0] !== "alt" || keys[1] !== "token" ||
      parsed.searchParams.get("alt") !== "media" || token == null || !TOKEN.test(token)) {
    throw invalid("Evidence URL is not a Firebase Storage download URL.");
  }
  return {path, token};
}

/** True only for exactly `task_evidence/{uid}/{requestId}/{fileName}`. */
export function isOwnEvidencePath(path: string, uid: string, requestId: string): boolean {
  const segments = path.split("/");
  return segments.length === 4 && segments[0] === "task_evidence" &&
    segments[1] === uid && segments[2] === requestId && FILE_NAME.test(segments[3]);
}

/**
 * Checks that `imageUrls[i]` is a download URL for exactly `imagePaths[i]`,
 * that every path is the caller's own evidence for this request, and that
 * there are no duplicates. Pure: no Storage access.
 */
export function validateEvidenceReferences(
  imageUrls: string[], imagePaths: string[], uid: string, requestId: string, bucket: string,
): EvidenceRef[] {
  if (imageUrls.length !== imagePaths.length || imageUrls.length === 0) {
    throw invalid("Evidence URLs and paths do not correspond.");
  }
  if (new Set(imageUrls).size !== imageUrls.length ||
      new Set(imagePaths).size !== imagePaths.length) {
    throw invalid("Evidence contains duplicate entries.");
  }
  return imageUrls.map((url, index) => {
    const ref = parseEvidenceDownloadUrl(url, bucket);
    if (ref.path !== imagePaths[index]) {
      throw invalid("Evidence URL does not match its path.");
    }
    if (!isOwnEvidencePath(ref.path, uid, requestId)) {
      throw invalid("Evidence path is invalid.");
    }
    return ref;
  });
}

/** Confirms each object exists and its URL's token is currently valid. */
export async function verifyEvidenceObjects(
  store: EvidenceStore, refs: EvidenceRef[],
): Promise<void> {
  const results = await Promise.all(refs.map(async (ref) => {
    try {
      return await store.downloadTokens(ref.path);
    } catch (error) {
      console.error("Evidence verification unavailable", {error});
      throw new HttpsError("unavailable", "Evidence could not be verified. Please retry.");
    }
  }));
  results.forEach((tokens, index) => {
    if (tokens == null) throw invalid("Evidence photo was not found.");
    if (!tokens.includes(refs[index].token)) {
      throw invalid("Evidence URL could not be verified.");
    }
  });
}

/** The default bucket, read through the Admin SDK. */
export function firebaseEvidenceStore(storage: Storage): EvidenceStore {
  const bucket = storage.bucket();
  return {
    bucket: bucket.name,
    async downloadTokens(path) {
      let metadata;
      try {
        [metadata] = await bucket.file(path).getMetadata();
      } catch (error) {
        if ((error as {code?: unknown}).code === 404) return null;
        throw error;
      }
      const raw = metadata.metadata?.firebaseStorageDownloadTokens;
      return typeof raw === "string" ?
        raw.split(",").map((token) => token.trim()).filter(Boolean) : [];
    },
  };
}
