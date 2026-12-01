import assert from "node:assert/strict";
import {after, beforeEach, describe, it} from "node:test";
import {deleteApp, initializeApp} from "firebase-admin/app";
import {getFirestore} from "firebase-admin/firestore";
import {HttpsError} from "firebase-functions/v2/https";
import {submitEmployeeTaskForUser} from "../src/employee-tasks.js";
import {EvidenceStore} from "../src/task-evidence.js";

const app = initializeApp({projectId: "demo-dowell"}, "task-tests");
const db = getFirestore(app);
const auth = {uid: "employee-1", token: {employee: true, email: "employee@example.com"}};
const bucket = "demo-dowell.firebasestorage.app";
const evidencePath = "task_evidence/employee-1/task_request_123456/photo_0.jpg";

function downloadUrl(path: string, token = "token-1", forBucket = bucket): string {
  return `https://firebasestorage.googleapis.com/v0/b/${forBucket}/o/` +
    `${encodeURIComponent(path)}?alt=media&token=${token}`;
}

/** Fake Storage: object path -> current download tokens. */
const objects = new Map<string, string[]>();
let storageLookups = 0;
const store: EvidenceStore = {
  bucket,
  async downloadTokens(path) {
    storageLookups++;
    return objects.get(path) ?? null;
  },
};

const input = {
  requestId: "task_request_123456",
  title: "Site inspection", description: "Inspect the reported infestation",
  customerName: "Customer", customerEmail: "customer@example.com",
  customerPhone: "5551234567", customerAddress: "123 Example Street",
  notes: "Evidence attached", imageUrls: [downloadUrl(evidencePath)],
  imagePaths: [evidencePath],
  amount: 25, type: "site_inspection", category: "service", priority: "medium",
};

async function clear() {
  for (const name of ["users", "employee_tasks"]) {
    const snapshot = await db.collection(name).get();
    await Promise.all(snapshot.docs.map((doc) => doc.ref.delete()));
  }
}

describe("submitEmployeeTask backend", () => {
  beforeEach(async () => {
    await clear();
    objects.clear();
    objects.set(evidencePath, ["token-1"]);
    storageLookups = 0;
    await db.collection("users").doc(auth.uid).set({
      status: "active", displayName: "Employee", pendingTasks: 0, totalTasks: 4,
    });
  });
  after(async () => { await clear(); await deleteApp(app); });

  it("requires an authenticated employee claim and rejects trusted fields", async () => {
    await assert.rejects(() => submitEmployeeTaskForUser(db, undefined, input, store),
      (error: HttpsError) => error.code === "unauthenticated");
    await assert.rejects(
      () => submitEmployeeTaskForUser(db, {uid: "employee-1", token: {}}, input, store),
      (error: HttpsError) => error.code === "permission-denied");
    await assert.rejects(
      () => submitEmployeeTaskForUser(db, auth, {...input, status: "approved"}, store),
      (error: HttpsError) => error.code === "invalid-argument");
  });

  it("makes simultaneous first submissions exactly once", async () => {
    const results = await Promise.all(Array.from({length: 6},
      () => submitEmployeeTaskForUser(db, auth, input, store)));
    assert.equal(new Set(results.map((result) => result.taskId)).size, 1);
    assert.equal((await db.collection("employee_tasks").get()).size, 1);
    const user = await db.collection("users").doc(auth.uid).get();
    assert.equal(user.get("pendingTasks"), 1);
    assert.equal(user.get("totalTasks"), 5);
    const task = await db.collection("employee_tasks").doc(results[0].taskId).get();
    assert.equal(task.get("employeeId"), auth.uid);
    assert.equal(task.get("status"), "pending");
    assert.equal(task.get("amountAuthority"), "employee_estimate_only");
  });

  it("returns an archived task without incrementing counters again", async () => {
    const first = await submitEmployeeTaskForUser(db, auth, input, store);
    await db.collection("employee_tasks").doc(first.taskId).update({isDeleted: true});
    const retry = await submitEmployeeTaskForUser(db, auth, input, store);
    assert.equal(retry.taskId, first.taskId);
    assert.equal((await db.collection("employee_tasks").get()).size, 1);
    assert.equal((await db.collection("users").doc(auth.uid).get()).get("totalTasks"), 5);
  });

  it("rejects request ID reuse with another payload", async () => {
    await submitEmployeeTaskForUser(db, auth, input, store);
    await assert.rejects(
      () => submitEmployeeTaskForUser(db, auth, {...input, title: "Different task"}, store),
      (error: HttpsError) => error.code === "already-exists");
    assert.equal((await db.collection("employee_tasks").get()).size, 1);
  });

  it("rolls back task creation when counters are malformed", async () => {
    await db.collection("users").doc(auth.uid).update({pendingTasks: "bad"});
    await assert.rejects(() => submitEmployeeTaskForUser(db, auth, input, store),
      (error: HttpsError) => error.code === "failed-precondition");
    assert.equal((await db.collection("employee_tasks").get()).empty, true);
  });

  it("rejects evidence that cannot be verified without writing anything", async () => {
    const otherRequest = "task_evidence/employee-1/task_request_999999/photo_0.jpg";
    const cases: Array<[string, Record<string, unknown>]> = [
      ["arbitrary https URL", {imageUrls: ["https://storage.example/evidence.jpg"]}],
      ["different object", {imageUrls: [downloadUrl(evidencePath.replace("photo_0", "photo_1"))]}],
      ["foreign bucket", {imageUrls: [downloadUrl(evidencePath, "token-1", "other.appspot.com")]}],
      ["another employee", {
        imageUrls: [downloadUrl("task_evidence/employee-2/task_request_123456/photo_0.jpg")],
        imagePaths: ["task_evidence/employee-2/task_request_123456/photo_0.jpg"],
      }],
      ["another request", {imageUrls: [downloadUrl(otherRequest)], imagePaths: [otherRequest]}],
      ["length mismatch", {imagePaths: [evidencePath, evidencePath.replace("photo_0", "photo_1")]}],
      ["wrong token", {imageUrls: [downloadUrl(evidencePath, "stale-token")]}],
    ];
    for (const [label, change] of cases) {
      await assert.rejects(
        () => submitEmployeeTaskForUser(db, auth, {...input, ...change}, store),
        (error: HttpsError) => error.code === "invalid-argument", label);
    }
    objects.delete(evidencePath);
    await assert.rejects(() => submitEmployeeTaskForUser(db, auth, input, store),
      (error: HttpsError) => error.code === "invalid-argument", "missing object");

    assert.equal((await db.collection("employee_tasks").get()).empty, true);
    assert.equal((await db.collection("users").doc(auth.uid).get()).get("totalTasks"), 4);
  });

  it("reports unavailable Storage as retryable without writing", async () => {
    const failing: EvidenceStore = {
      bucket, downloadTokens: async () => { throw new Error("storage outage"); },
    };
    await assert.rejects(() => submitEmployeeTaskForUser(db, auth, input, failing),
      (error: HttpsError) => error.code === "unavailable");
    assert.equal((await db.collection("employee_tasks").get()).empty, true);
  });

  it("replays an existing task without re-verifying Storage", async () => {
    const first = await submitEmployeeTaskForUser(db, auth, input, store);
    assert.equal(storageLookups, 1);
    // Archival revokes download tokens; the original request still replays.
    objects.set(evidencePath, []);
    const retry = await submitEmployeeTaskForUser(db, auth, input, store);
    assert.equal(retry.taskId, first.taskId);
    assert.equal(storageLookups, 1);
    // A replay still cannot smuggle in a foreign URL.
    await assert.rejects(() => submitEmployeeTaskForUser(
      db, auth, {...input, imageUrls: ["https://storage.example/evidence.jpg"]}, store),
    (error: HttpsError) => error.code === "invalid-argument");
  });
});
