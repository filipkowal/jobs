import { describe, it, expect } from "vitest";
import { NextRequest } from "next/server";
import { proxy } from "../../proxy";

// The locale a visitor opening "/" is redirected to, for a given Accept-Language header.
function localeFor(acceptLanguage?: string) {
  const headers = new Headers();
  if (acceptLanguage !== undefined) headers.set("accept-language", acceptLanguage);
  const response = proxy(new NextRequest("https://jobs.example.com/", { headers }));
  const location = response?.headers.get("location");
  return location ? new URL(location).pathname.split("/")[1] : undefined;
}

// German speakers get German; the site is in English only for visitors whose first
// language is English (any variant), and in French for French-first visitors.
describe("proxy: language redirect from /", () => {
  it.each([
    "de",
    "de-CH",
    "de-DE",
    "de-AT",
    "de-CH,de;q=0.9,en;q=0.8",
    "de-CH,en-US;q=0.9,en;q=0.8",
    "de-DE,en-GB;q=0.9",
    "de-CH,fr-CH;q=0.9,fr;q=0.8,en;q=0.7",
    "gsw",
    "gsw-CH,en;q=0.9",
    "gsw,fr;q=0.9,en;q=0.8",
  ])("German first (%s) goes to /de", (header) => {
    expect(localeFor(header)).toBe("de");
  });

  it.each([
    "en",
    "en-US",
    "en-GB",
    "en-US,en;q=0.9,de;q=0.8",
    "en-GB,de;q=0.9",
    "en-CH,de-CH;q=0.9,de;q=0.8",
    "en-AU,fr;q=0.9",
  ])("English first (%s) goes to /en", (header) => {
    expect(localeFor(header)).toBe("en");
  });

  it.each(["fr", "fr-CH,fr;q=0.9,en;q=0.8", "fr-FR,de;q=0.9"])(
    "French first (%s) goes to /fr",
    (header) => {
      expect(localeFor(header)).toBe("fr");
    }
  );

  it.each([undefined, "", "*", "it-CH", "es-ES,es;q=0.9"])(
    "no supported language (%s) falls back to /de",
    (header) => {
      expect(localeFor(header)).toBe("de");
    }
  );
});
