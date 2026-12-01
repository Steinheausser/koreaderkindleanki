// Headless MathJax TeX -> SVG batch renderer for Kubuntu worker using official mathjax-full.
// Reads JSON array of [display_bool, tex_string] from stdin; writes JSON array of {svg}|{error} to stdout.
const fs = require("fs");
const { mathjax } = require("mathjax-full/js/mathjax.js");
const { TeX } = require("mathjax-full/js/input/tex.js");
const { SVG } = require("mathjax-full/js/output/svg.js");
const { liteAdaptor } = require("mathjax-full/js/adaptors/liteAdaptor.js");
const { RegisterHTMLHandler } = require("mathjax-full/js/handlers/html.js");
const { AllPackages } = require("mathjax-full/js/input/tex/AllPackages.js");

const adaptor = liteAdaptor();
RegisterHTMLHandler(adaptor);

const tex = new TeX({ packages: AllPackages });
const svg = new SVG({ fontCache: "local" });
const htmlDoc = mathjax.document("", { InputJax: tex, OutputJax: svg });

const input = fs.readFileSync(0, "utf8").trim();
const items = input ? JSON.parse(input) : [];
const out = items.map(([display, src]) => {
  try {
    const node = htmlDoc.convert(src, { display: !!display });
    const html = adaptor.outerHTML(node);
    if (html.includes("data-mjx-error")) {
      return { error: "TeX error" };
    }
    const m = html.match(/<svg[\s\S]*?<\/svg>/);
    return m ? { svg: m[0] } : { error: "no svg element" };
  } catch (e) {
    return { error: String(e) };
  }
});
process.stdout.write(JSON.stringify(out));
