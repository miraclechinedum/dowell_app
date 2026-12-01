import assert from "node:assert/strict";
import {describe, it} from "node:test";
import {HttpsError} from "firebase-functions/v2/https";
import {
  EvidenceStore, isOwnEvidencePath, parseEvidenceDownloadUrl,
  validateEvidenceReferences, verifyEvidenceObjects,
} from "../../src/task-evidence.js";

const bucket = "dowell-pest-control-prod.firebasestorage.app";
const uid = "HfmMVPemployeeUid01";
const requestId = "0123456789abcdef0123456789abcdef";
const path0 = `task_evidence/${uid}/${requestId}/photo_0.jpg`;
const path1 = `task_evidence/${uid}/${requestId}/photo_1.png`;

/** The URL shape returned by the Firebase Storage SDKs' getDownloadURL(). */
function url(path: string, opts: {bucket?: string; token?: string; query?: string} = {}) {
  const query = opts.query ?? `alt=media&token=${opts.token ?? "1a2b3c4d-0000-4000-8000-abcdefabcdef"}`;
  return `https://firebasestorage.googleapis.com/v0/b/${opts.bucket ?? bucket}/o/` +
    `${encodeURIComponent(path)}?${query}`;
}

function invalid(fn: () => unknown, label: string) {
  assert.throws(fn, (error: HttpsError) => error.code === "invalid-argument", label);
}

describe("parseEvidenceDownloadUrl", () => {
  it("accepts a download URL for an object in the configured bucket", () => {
    assert.deepEqual(parseEvidenceDownloadUrl(url(path0), bucket), {
      path: path0, token: "1a2b3c4d-0000-4000-8000-abcdefabcdef",
    });
  });

  it("accepts the explicit default port the iOS SDK may include", () => {
    const withPort = url(path0).replace("googleapis.com/", "googleapis.com:443/");
    assert.equal(parseEvidenceDownloadUrl(withPort, bucket).path, path0);
  });

  it("accepts lowercase percent-encoding of the same object", () => {
    const lower = url(path0).replace(/%2F/g, "%2f");
    assert.equal(parseEvidenceDownloadUrl(lower, bucket).path, path0);
  });

  it("rejects malformed and unsupported URLs", () => {
    const valid = url(path0);
    const cases: Record<string, string> = {
      "not a URL": "not a url",
      "http scheme": valid.replace("https://", "http://"),
      "other host": valid.replace("firebasestorage.googleapis.com", "storage.example"),
      "lookalike host": valid.replace("googleapis.com", "googleapis.com.evil.example"),
      "explicit port": valid.replace("googleapis.com/", "googleapis.com:8443/"),
      "user info": valid.replace("https://", "https://user@"),
      "fragment": `${valid}#x`,
      "unencoded slashes": `https://firebasestorage.googleapis.com/v0/b/${bucket}/o/${path0}?alt=media&token=t`,
      "bad percent-encoding": url(path0).replace("photo_0.jpg", "photo_0%E0%A4%A.jpg"),
      "wrong API version": valid.replace("/v0/", "/v1/"),
      "missing token": url(path0, {query: "alt=media"}),
      "missing alt": url(path0, {query: "token=abc"}),
      "alt not media": url(path0, {query: "alt=json&token=abc"}),
      "extra parameter": url(path0, {query: "alt=media&token=abc&x=1"}),
      "repeated token": url(path0, {query: "alt=media&token=abc&token=def"}),
      "bad token": url(path0, {query: "alt=media&token=a%2Fb"}),
    };
    for (const [label, candidate] of Object.entries(cases)) {
      invalid(() => parseEvidenceDownloadUrl(candidate, bucket), label);
    }
  });

  it("rejects a URL from a different bucket", () => {
    invalid(() => parseEvidenceDownloadUrl(url(path0, {bucket: "other.appspot.com"}), bucket),
      "foreign bucket");
    invalid(() => parseEvidenceDownloadUrl(
      url(path0, {bucket: encodeURIComponent(`${bucket}/x`)}), bucket), "encoded bucket");
  });
});

describe("isOwnEvidencePath", () => {
  it("accepts only task_evidence/{uid}/{requestId}/{fileName}", () => {
    assert.equal(isOwnEvidencePath(path0, uid, requestId), true);
    for (const candidate of [
      `task_evidence/other/${requestId}/photo_0.jpg`,
      `task_evidence/${uid}/another-request-id-000/photo_0.jpg`,
      `task_evidence/${uid}/${requestId}/nested/photo_0.jpg`,
      `task_evidence/${uid}/${requestId}/..`,
      `task_evidence/${uid}/${requestId}/`,
      `task_evidence/${uid}/${requestId}/.hidden`,
      `other/${uid}/${requestId}/photo_0.jpg`,
      `task_evidence/${uid}/${requestId}/photo 0.jpg`,
    ]) {
      assert.equal(isOwnEvidencePath(candidate, uid, requestId), false, candidate);
    }
  });
});

describe("validateEvidenceReferences", () => {
  const check = (urls: string[], paths: string[]) =>
    validateEvidenceReferences(urls, paths, uid, requestId, bucket);

  it("accepts corresponding URL/path pairs", () => {
    const refs = check([url(path0), url(path1)], [path0, path1]);
    assert.deepEqual(refs.map((ref) => ref.path), [path0, path1]);
  });

  it("rejects a URL that points to a different object", () => {
    invalid(() => check([url(path1)], [path0]), "different object");
    invalid(() => check([url(path1), url(path0)], [path0, path1]), "swapped order");
    // Decodes to an object literally named "task_evidence%2F…", not path0.
    invalid(() => check([url(path0).replace(/%2F/g, "%252F")], [path0]), "double encoding");
  });

  it("rejects length mismatches, empty lists and duplicates", () => {
    invalid(() => check([url(path0)], [path0, path1]), "more paths");
    invalid(() => check([url(path0), url(path1)], [path0]), "more URLs");
    invalid(() => check([], []), "empty");
    invalid(() => check([url(path0), url(path0)], [path0, path0]), "duplicate");
    invalid(() => check([url(path0), url(path0, {token: "other"})], [path0, path0]),
      "duplicate path, different tokens");
  });

  it("rejects evidence outside the caller's folder or request", () => {
    const otherUser = `task_evidence/someone-else/${requestId}/photo_0.jpg`;
    const otherRequest = `task_evidence/${uid}/fedcba9876543210fedcba9876543210/photo_0.jpg`;
    invalid(() => check([url(otherUser)], [otherUser]), "other user");
    invalid(() => check([url(otherRequest)], [otherRequest]), "other request");
  });
});

describe("verifyEvidenceObjects", () => {
  const ref = {path: path0, token: "good"};
  const store = (tokens: string[] | null): EvidenceStore =>
    ({bucket, downloadTokens: async () => tokens});

  it("accepts an existing object whose tokens include the URL's", async () => {
    await verifyEvidenceObjects(store(["old", "good"]), [ref]);
  });

  it("rejects a missing object or a token it does not have", async () => {
    for (const [label, tokens] of [["missing", null], ["revoked", []], ["other", ["x"]]] as const) {
      await assert.rejects(verifyEvidenceObjects(store(tokens as string[] | null), [ref]),
        (error: HttpsError) => error.code === "invalid-argument", label);
    }
  });

  it("reports Storage failures as unavailable", async () => {
    const failing: EvidenceStore = {bucket, downloadTokens: async () => { throw new Error("x"); }};
    await assert.rejects(verifyEvidenceObjects(failing, [ref]),
      (error: HttpsError) => error.code === "unavailable");
  });
});
