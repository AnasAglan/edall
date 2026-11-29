import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

const html = readFileSync(resolve(process.cwd(), "public/ed_master.html"), "utf8");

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

  it("keeps certificate download button quotes escaped exactly once", () => {
    const slash = String.fromCharCode(92);
    const validPng = "downloadMyCertificatePng(" + slash + "' + certificate.id + " + slash + "')";
    const validPdf = "printMyCertificatePdf(" + slash + "' + certificate.id + " + slash + "')";
    const invalidPng = "downloadMyCertificatePng(" + slash.repeat(2) + "' + certificate.id + " + slash.repeat(2) + "')";
    const invalidPdf = "printMyCertificatePdf(" + slash.repeat(2) + "' + certificate.id + " + slash.repeat(2) + "')";
    expect(html).toContain(validPng);
    expect(html).toContain(validPdf);
    expect(html).not.toContain(invalidPng);
    expect(html).not.toContain(invalidPdf);
  });
});
