import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

const html = readFileSync(resolve(process.cwd(), "public/ed_master.html"), "utf8");

function escapedQuoteCount(identifier: string): number {
  const needle = 'onclick="' + identifier + "(";
  const start = html.indexOf(needle);
  expect(start).toBeGreaterThan(-1);
  let cursor = start + needle.length;
  let count = 0;
  while (html[cursor] === String.fromCharCode(92)) {
    count += 1;
    cursor += 1;
  }
  return count;
}

describe("ED-ALL certificate PDF popup", () => {
  it("escapes the popup script terminator inside the parent inline script", () => {
    const start = html.indexOf("window.printMyCertificatePdf = function");
    const end = html.indexOf("window.renderMyCertificatesPage =", start);

    expect(start).toBeGreaterThan(-1);
    expect(end).toBeGreaterThan(start);

    const pdfFunction = html.slice(start, end);
    expect(pdfFunction).toContain("<\\/script></body></html>");
    expect(pdfFunction).not.toContain("</script></body></html>");
  });

  it("escapes quote characters exactly once in both certificate download buttons", () => {
    expect(escapedQuoteCount("downloadMyCertificatePng")).toBe(1);
    expect(escapedQuoteCount("printMyCertificatePdf")).toBe(1);
  });
});
