// Wave 2 (agent I) JSCompat additions, checked against V8 itself:
//   JSON.parse   V8 names four inputs whole ("undefined", "NaN", "Infinity", "[object Object]": `"<input>" is not
//                valid JSON`); anything around them gets the usual "Unexpected token" wording
//   toFixed      Number.prototype.toFixed (jsToFixed): exact decimal of the double, ties away from zero, -0 → "0",
//                a negative that rounds to zero keeps its sign, |x| ≥ 1e21 → String(x)
// Public run only; no TS module is imported.
import type { Json, ParityContext } from "../export-parity.ts";

export default async (v: ParityContext): Promise<void> => {
  if (v.mode !== "public") return;

  for (const text of [
    "undefined", "NaN", "Infinity", "[object Object]", "-Infinity", "undefinedx", " undefined", "undefined ", "nan", "Undefined",
    "infinity", "[object Objects]", "[object Object] ", "[object Object]x", "\"undefined\"", "NaN1", "Infinity\n",
  ]) {
    v.add("jscompat", "JSON.parse", { text }, v.attempt(() => JSON.parse(text) as Json));
  }

  const repr = (x: number) => (Object.is(x, -0) ? "-0" : String(x));
  const fixed: number[] = [
    0, -0, 0.5, 1.5, 2.5, -0.5, -1.5, -2.5, 1.005, 1.045, 6.25, 0.125, 0.375, 0.625, -0.125, -0.375, 1e-7, 123.456, 99.995, -99.995,
    0.1 + 0.2, 1.23e-10, 33.333333333333336, 66.66666666666667, 12.5, 37.5, 62.5, 87.5, -0.001, -0.0049, -0.005, 0.005, 5e-324,
    2 ** 53, 2 ** 53 + 2, 1e20, 123456789012345680000, 1e21, -1e21, 1.7976931348623157e308, NaN, Infinity, -Infinity, 0.0001234,
    0.000001, 1234.5678, -1234.5678, 4.35, 1.45, 8.345, 1.0005, 0.045, 10.235, 1.255,
  ];
  // Deterministic extras: halves, quarters and eighths at several scales (exact binary ties), and spread magnitudes.
  let seed = 20261215;
  const rnd = () => ((seed = (seed * 48271) % 2147483647) / 2147483647);
  for (let i = 0; i < 60; i++) fixed.push(Math.floor(rnd() * 4000) / 8 * (rnd() < 0.3 ? -1 : 1));
  for (let i = 0; i < 60; i++) fixed.push((rnd() - 0.5) * 10 ** Math.floor(rnd() * 14 - 6));
  for (const x of fixed) {
    for (const d of [0, 1, 2, 3, 4, 6, 10, 20]) v.add("jscompat", "toFixed", { x: repr(x), d }, x.toFixed(d));
  }
};
