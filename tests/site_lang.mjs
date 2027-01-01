// Usage: node tests/site_lang.mjs
import assert from "node:assert";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import vm from "node:vm";

const root = new URL("../site/", import.meta.url);
const script = readFileSync(new URL("lang.js", root), "utf8");

function visit({ path = "/", search = "", hash = "", languages = ["en"], stored = null, blocked = false }) {
  let went = null;
  const store = { lang: stored };
  const localStorage = {
    getItem(k) { if (blocked) throw new Error("blocked"); return store[k]; },
    setItem(k, v) { if (blocked) throw new Error("blocked"); store[k] = v; },
  };
  let click = null;
  vm.runInNewContext(script, {
    localStorage,
    navigator: { languages },
    URLSearchParams,
    document: { addEventListener(_, fn) { click = fn; } },
    location: { pathname: path, search, hash, replace(to) { went = to; } },
  });
  return {
    went,
    get stored() { return store.lang; },
    click(hreflang) { click({ target: { closest: () => ({ hreflang }) } }); },
  };
}

assert.equal(visit({ languages: ["ko-KR", "en"] }).went, "/ko/");
assert.equal(visit({ languages: ["ko-KR"], hash: "#start" }).went, "/ko/#start");
assert.equal(visit({ languages: ["ja"] }).went, "/ja/");
assert.equal(visit({ languages: ["zh-TW"] }).went, "/zh/");
assert.equal(visit({ languages: ["en-US", "ko"] }).went, null);
assert.equal(visit({ languages: ["fr", "ja"] }).went, "/ja/");
assert.equal(visit({ languages: ["fr"] }).went, null);
assert.equal(visit({ languages: ["ko"], stored: "en" }).went, null);
assert.equal(visit({ languages: ["en"], stored: "ja" }).went, "/ja/");
assert.equal(visit({ path: "/ko/", languages: ["ja"] }).went, null);
assert.equal(visit({ path: "/index.html", languages: ["ko"] }).went, "/ko/");
const english = visit({ search: "?lang=en", languages: ["ko"] });
assert.equal(english.went, null);
assert.equal(english.stored, "en");
assert.equal(visit({ search: "?lang=en", languages: ["ko"], blocked: true }).went, null);
assert.equal(visit({ search: "?lang=en&utm=1", languages: ["ko"] }).stored, "en");
assert.equal(visit({ languages: ["ko"], blocked: true }).went, "/ko/");
const picked = visit({ path: "/ko/", languages: ["ko"] });
picked.click("zh");
assert.equal(picked.stored, "zh");
assert.equal(visit({ stored: "zh", languages: ["en"] }).went, "/zh/");

for (const [page, lang] of [["index.html", "en"], ["ko/index.html", "ko"], ["ja/index.html", "ja"], ["zh/index.html", "zh-Hans"]]) {
  const html = readFileSync(new URL(page, root), "utf8");
  assert.ok(html.includes(`<html lang="${lang}">`), page);
  assert.ok(html.includes('href="https://discord.gg/s4WFjHwbkB"'), `${page} Discord invite`);
  for (const file of ["base.css", "style.css", "lang.js", "icons.svg"]) {
    const hash = createHash("sha256").update(readFileSync(new URL(file, root))).digest("hex").slice(0, 8);
    const urls = [...html.matchAll(/(?:href|src)="\/([^"#?]+)([^"#]*)/g)].filter(m => m[1] === file);
    assert.ok(urls.length && urls.every(m => m[2] === `?v=${hash}`), `${page} needs /${file}?v=${hash}`);
  }
  for (const code of ["en", "ko", "ja", "zh-Hans", "x-default"]) assert.ok(html.includes(`rel="alternate" hreflang="${code}"`), `${page} ${code}`);
  for (const code of ["en", "ko", "ja", "zh"]) assert.ok(html.includes(`hreflang="${code}" lang=`), `${page} switcher ${code}`);
}
console.log("site languages ok");
