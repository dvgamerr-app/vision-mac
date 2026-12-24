import { mkdir, readFile, rm } from "node:fs/promises";
import { join } from "node:path";
import { call } from "./native";
import { nativeAvailable, nativeError, TTS_BIN } from "./platform";

// TTS is AVSpeechSynthesizer.write → AVAudioFile in native/tts.swift, run as a child process per job: the synthesizer delivers
// its buffers on the main thread, so it needs a main run loop that Bun does not have.
export type Voice = {
  identifier: string;
  name: string;
  language: string;
  quality: string;
  gender: string;
  personal: boolean;
  novelty: boolean;
};
export type TtsOpts = {
  text: string;
  ssml?: boolean;
  voice?: string;
  language?: string;
  rate?: number;
  pitch?: number;
  volume?: number;
  markers?: boolean;
  format?: "wav" | "m4a";
};

let cache: Voice[] | null = null;
export async function voices(refresh = false): Promise<Voice[]> {
  if (cache && !refresh) return cache;
  const res = await call("voices");
  if (!res.ok) throw new Error(res.error);
  return (cache = res.result.voices as Voice[]);
}

/** null when the requested voice or language has no match on this Mac (so the route can answer 422). */
export async function checkVoice(o: {
  voice?: string;
  language?: string;
}): Promise<string | null> {
  if (!nativeAvailable) return null; // cannot validate here; the job itself fails with the reason
  const miss = (all: Voice[]) => {
    if (
      o.voice &&
      !all.some(
        (v) =>
          v.identifier === o.voice ||
          v.name.toLowerCase() === o.voice!.toLowerCase(),
      )
    )
      return `unknown voice: ${o.voice}`;
    if (
      !o.voice &&
      o.language &&
      !all.some((v) => v.language.replace("_", "-") === o.language)
    )
      return `no voice for language: ${o.language}`;
    return null;
  };
  return miss(await voices()) && miss(await voices(true)); // it may have been installed since the list was cached
}

export async function synthesize(dir: string, o: TtsOpts) {
  if (!nativeAvailable) throw new Error(nativeError!);
  await mkdir(dir, { recursive: true });
  const ext = o.format === "m4a" ? "m4a" : "wav";
  const out = join(dir, `speech.${ext}`);
  try {
    const { format: _f, ...rest } = o;
    // drain stderr too (an unread pipe that fills up blocks the child forever); the kill timeout backs up the helper's own 120 s limit
    const p = Bun.spawn([TTS_BIN, JSON.stringify(rest), out], {
      stdout: "pipe",
      stderr: "pipe",
      timeout: 130_000,
    });
    const [stdout, stderr, code] = await Promise.all([
      new Response(p.stdout).text(),
      new Response(p.stderr).text(),
      p.exited,
    ]);
    let res: any;
    try {
      res = JSON.parse(stdout.trim().split("\n").pop() ?? "");
    } catch {
      const detail = stderr.trim().slice(-500);
      res = {
        ok: false,
        error: `vision-tts exited ${code} without a result${detail ? `: ${detail}` : ""}`,
      };
    }
    if (!res.ok) throw new Error(res.error);
    return {
      bytes: new Uint8Array(await readFile(out)),
      name: `speech.${ext}`,
      mime: ext === "m4a" ? "audio/mp4" : "audio/wav",
      durationMs: res.durationMs as number,
      info: res.result as {
        durationSec: number;
        sampleRate: number;
        voice: Voice | null;
        markers?: unknown[];
      },
    };
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
}
