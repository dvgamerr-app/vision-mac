/** JSON for a Postgres jsonb column, which rejects NUL characters and lone surrogates (e.g. in a binary barcode payload). */
export const toJsonb = (v: unknown) =>
  JSON.stringify(v, (_key, x) =>
    typeof x === "string" ? x.toWellFormed().replaceAll("\0", "\uFFFD") : x,
  );
