import { expect, test } from "bun:test";
import { toJsonb } from "../src/json";

test("toJsonb replaces what jsonb rejects and keeps everything else", () => {
  expect(
    JSON.parse(toJsonb({ a: ["x\0y", "\ud800"], b: "ไทย 😀 \\u0000", n: 1 })),
  ).toEqual({ a: ["x\uFFFDy", "\uFFFD"], b: "ไทย 😀 \\u0000", n: 1 });
});
