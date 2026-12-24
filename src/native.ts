import { fileURLToPath } from "node:url";
import { nativeAvailable, nativeError } from "./platform";

// Small pool of child processes that dlopen the dylib, so a blocking Vision call never stalls the HTTP event loop, a crash in
// native code takes down only its own process, and a call that hangs can be killed for real (a thread inside native code cannot).
// A call takes an idle process when there is one: jobs run one at a time, so GET /voices and the like never wait behind a long job.
// Not macOS (or dylib not built): nothing is started and every call answers ok:false with the reason.
// A call that outlives NATIVE_TIMEOUT_MS, or a process that exits, answers ok:false and the process is retired;
// the next call on that slot starts a fresh one (lazily, so a dylib that fails to load cannot spin a respawn loop).
const SIZE = Math.max(1, Math.floor(Number(process.env.WORKERS)) || 2);
const TIMEOUT_MS = Math.max(
  1000,
  Number(process.env.NATIVE_TIMEOUT_MS) || 300_000,
);
const WORKER = fileURLToPath(new URL("./worker.ts", import.meta.url));
type Child = Bun.Subprocess<"ignore", "inherit", "inherit">;
const workers: (Child | undefined)[] = [];
const pending = new Map<
  number,
  { resolve: (r: any) => void; slot: number; timer: Timer }
>();
let seq = 0;

function settle(id: number, result: unknown) {
  const p = pending.get(id);
  if (!p) return;
  clearTimeout(p.timer);
  pending.delete(id);
  p.resolve(result);
}

function spawn(slot: number) {
  const w: Child = Bun.spawn([process.execPath, WORKER], {
    stdio: ["ignore", "inherit", "inherit"],
    serialization: "advanced", // structured clone, so image bytes go across as they are
    ipc: ({ id, result }) => settle(id, result),
    onExit: (p, code, signal) =>
      retire(
        slot,
        p as Child,
        `native process exited (${p.signalCode ?? signal ?? code})`,
      ),
  });
  return (workers[slot] = w);
}

// fail every call in flight on this process and drop it (no-op once it was already replaced)
function retire(slot: number, w: Child, error: string) {
  if (workers[slot] !== w) return;
  workers[slot] = undefined;
  w.kill("SIGKILL");
  for (const [id, p] of pending)
    if (p.slot === slot) settle(id, { ok: false, error });
}

if (nativeAvailable) for (let i = 0; i < SIZE; i++) spawn(i);

export function call(
  op: string,
  bytes?: Uint8Array,
  opts?: unknown,
  bytes2?: Uint8Array,
): Promise<any> {
  if (!nativeAvailable)
    return Promise.resolve({ ok: false, error: nativeError });
  const id = seq++;
  const busy = new Set([...pending.values()].map((p) => p.slot));
  let slot = 0;
  while (slot < SIZE && busy.has(slot)) slot++;
  if (slot === SIZE) slot = id % SIZE; // all busy: queue on one of them
  const w = workers[slot] ?? spawn(slot);
  return new Promise((resolve) => {
    const timer = setTimeout(
      () =>
        retire(slot, w, `native call timed out after ${TIMEOUT_MS} ms (${op})`),
      TIMEOUT_MS,
    );
    pending.set(id, { resolve, slot, timer });
    w.send({ id, op, bytes, bytes2, opts });
  });
}
