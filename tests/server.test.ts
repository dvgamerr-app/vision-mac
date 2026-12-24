import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import pg from "pg";

// Runs the real server against a throwaway Postgres. Never DATABASE_URL: bun loads .env, and that one can be the live database.
//   TEST_DATABASE_URL=postgres://vision:vision@127.0.0.1:5432/vision bun test
const url = process.env.TEST_DATABASE_URL;
const PORT = 18091;
const auth = { authorization: "Bearer test-token" };

describe.skipIf(!url)("server", () => {
  let db: pg.Pool, server: Bun.Subprocess, dir: string;
  const api = (path: string, init: RequestInit) =>
    fetch(`http://127.0.0.1:${PORT}${path}`, init);
  const get = (path: string, headers: Record<string, string> = auth) =>
    api(path, { headers });
  const tts = (body: object) =>
    api("/tts", {
      method: "POST",
      headers: { ...auth, "content-type": "application/json" },
      body: JSON.stringify(body),
    });
  const addJob = async (status: string, attempts = 0, files: string[] = []) => {
    const { rows } = await db.query(
      "insert into vision_jobs (op, status, attempts, files, started_at, finished_at) values ('barcode', $1, $2, $3, now(), case when $1 = 'done' then now() end) returning id",
      [status, attempts, files],
    );
    return rows[0].id as string;
  };

  beforeAll(async () => {
    dir = await mkdtemp(join(tmpdir(), "vision-test-"));
    db = new pg.Pool({ connectionString: url });
    server = Bun.spawn([process.execPath, "src/index.ts"], {
      cwd: fileURLToPath(new URL("..", import.meta.url)),
      stdout: "ignore",
      stderr: "inherit",
      env: {
        ...process.env,
        DATABASE_URL: url,
        PORT: String(PORT),
        API_TOKEN: "test-token",
        TRACEWAY_URL: "",
        TRACEWAY_TOKEN: "",
        JOBS_DIR: join(dir, "jobs"),
        STORAGE_DIR: join(dir, "storage"),
      },
    });
    for (
      let i = 0;
      i < 100 &&
      !(await get("/health").then(
        (r) => r.ok,
        () => false,
      ));
      i++
    )
      await Bun.sleep(200);
  }, 30_000);

  afterAll(async () => {
    server.kill();
    await server.exited;
    await db.end();
    await rm(dir, { recursive: true, force: true });
  });

  test("only /health and /docs answer without the token", async () => {
    for (const path of ["/jobs", "/", "/voices", "/docs/../jobs"])
      expect((await get(path, {})).status).toBe(401);
    expect((await get("/jobs", { authorization: "Bearer wrong" })).status).toBe(
      401,
    );
    for (const path of ["/health", "/docs", "/docs/json"])
      expect((await get(path, {})).status).toBe(200);
    expect((await get("/jobs")).status).toBe(200);
  });

  test("a job goes through the queue to an end state, and the list leaves out its result", async () => {
    const res = await tts({ text: "a\0b" }); // NUL: jsonb rejects it unless it is replaced
    expect(res.status).toBe(202);
    const { id } = (await res.json()) as { id: string };
    const job = (await (await get(`/jobs/${id}?wait=15000`)).json()) as any;
    expect(job.status).toBe(process.platform === "darwin" ? "done" : "failed"); // no Vision or speech elsewhere
    expect(job.attempts).toBe(1);
    const list = (await (await get("/jobs")).json()) as any[];
    expect(list.find((j) => j.id === id)).not.toHaveProperty("result");
  }, 20_000);

  test("a job that keeps killing the process is given up", async () => {
    const id = await addJob("running", 6); // six runs, none of which finished
    await db.query("select pgque.send('vision', 'job', $1::jsonb)", [
      JSON.stringify({ id }),
    ]);
    const job = (await (await get(`/jobs/${id}?wait=15000`)).json()) as any;
    expect(job).toMatchObject({
      status: "failed",
      error: "gave up after 6 attempts",
    });
  }, 20_000);

  test("an infra error on the last attempt keeps its reason", async () => {
    const id = await addJob("running", 5, [join(dir, "missing-input")]);
    await db.query("select pgque.send('vision', 'job', $1::jsonb)", [
      JSON.stringify({ id }),
    ]);
    const job = (await (await get(`/jobs/${id}?wait=15000`)).json()) as any;
    expect(job).toMatchObject({
      status: "failed",
      attempts: 6,
      error: expect.stringContaining("missing-input"),
    });
  }, 20_000);

  test("output files: 200, 410 once expired, 404 when unknown", async () => {
    const id = await addJob("done");
    const path = join(dir, "out.png");
    await writeFile(path, "png");
    await db.query(
      "insert into vision_files (job_id, name, mime, size, path, expires_at) values ($1, 'ok.png', 'image/png', 3, $2, now() + interval '1 hour'), ($1, 'old.png', 'image/png', 3, $2 || '.old', now() - interval '1 hour')",
      [id, path],
    );
    const ok = await get(`/jobs/${id}/files/ok.png`);
    expect([
      ok.status,
      ok.headers.get("content-type"),
      await ok.text(),
    ]).toEqual([200, "image/png", "png"]);
    expect((await get(`/jobs/${id}/files/old.png`)).status).toBe(410);
    expect((await get(`/jobs/${id}/files/none.png`)).status).toBe(404);
    expect((await get(`/jobs/${crypto.randomUUID()}`)).status).toBe(404);
  });

  test("invalid parameters answer 422", async () => {
    const send = (path: string, name: string, type: string) => {
      const body = new FormData();
      body.set("file", new File([new Uint8Array([1])], name, { type }));
      return api(path, {
        method: "POST",
        headers: auth,
        body,
      });
    };
    expect(
      (await send("/ocr/pdf?scale=9", "a.pdf", "application/pdf")).status,
    ).toBe(422);
    expect(
      (await send("/ocr/pdf?pages=0", "a.pdf", "application/pdf")).status,
    ).toBe(422);
    expect(
      (await send("/image/classify?top=-1", "a.png", "image/png")).status,
    ).toBe(422);
  });
});
