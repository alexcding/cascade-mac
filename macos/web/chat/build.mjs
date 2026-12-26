// Builds the chat page into macos/Resources/ChatPage.
//
// The page is Synara's web client (vendor/synara, copied verbatim by
// scripts/vendor-synara.mjs) behind Cascade's native bridge (src/). The build resolves imports
// exactly as the vendor script does (scripts/synara-paths.mjs): Synara's `~/` and
// `@synara/*` aliases, and a module that src/shims replaces is swapped for its shim wherever
// it is imported. Tailwind v4 compiles Synara's index.css against the vendored sources, with
// Cascade's overrides (src/styles.css) on top. The npm packages Synara patches are bundled as it
// patches them (vendor/synara/patches), from a copy: node_modules is left as npm installed it.
//
// The app serves only flat html/css/js files from this folder, on its own scheme, with no
// network: icons are inlined, KaTeX's fonts are data: URLs, and a worker Synara loads with
// `new URL("./x.worker.ts", import.meta.url)` is emitted as its own x.worker.js beside the page.
import { build } from "esbuild";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { cpSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join, relative, resolve, sep } from "node:path";

import { here, loadShims, resolveSpec, vendorRoot } from "./scripts/synara-paths.mjs";

const out = resolve(here, "../../Resources/ChatPage");
const temp = join(here, ".build");
const srcRoot = join(here, "src");
const manifest = JSON.parse(readFileSync(join(vendorRoot, "MANIFEST.json"), "utf8"));
const shims = loadShims();

// Vendored files are Synara's, byte for byte (MANIFEST.json holds their hashes). A change
// belongs in a shim, so an edited file stops the build.
const edited = Object.entries(manifest.files).filter(([rel, hash]) => {
  const path = join(vendorRoot, rel);
  return !existsSync(path) || createHash("sha256").update(readFileSync(path)).digest("hex") !== hash;
});
if (edited.length) {
  console.error(`vendor/synara differs from MANIFEST.json (edit a shim in src/shims instead):\n  ${edited.map(([rel]) => rel).join("\n  ")}`);
  process.exit(1);
}
// Nor may a file be added beside them: the build resolves imports into vendor/synara, so an
// unlisted module would be bundled unchecked. Synara modules come in through the vendor script.
const unlisted = [];
(function walk(dir) {
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    if (statSync(path).isDirectory()) walk(path);
    else {
      const rel = relative(vendorRoot, path).split(sep).join("/");
      if (rel !== "MANIFEST.json" && !Object.hasOwn(manifest.files, rel)) unlisted.push(rel);
    }
  }
})(vendorRoot);
if (unlisted.length) {
  console.error(`vendor/synara holds files MANIFEST.json does not list (run scripts/vendor-synara.mjs):\n  ${unlisted.join("\n  ")}`);
  process.exit(1);
}

rmSync(out, { recursive: true, force: true });
rmSync(temp, { recursive: true, force: true });
mkdirSync(out, { recursive: true });
mkdirSync(temp, { recursive: true });

// Synara's patched packages: installed directory → its patched copy. A patch that does not fit the
// installed version exactly stops the build, rather than shipping a list or a diff Synara does not.
const patched = new Map();
for (const [pkg, { version, file }] of Object.entries(manifest.patches ?? {})) {
  const installed = join(here, "node_modules", pkg);
  const found = JSON.parse(readFileSync(join(installed, "package.json"), "utf8")).version;
  if (found !== version) {
    console.error(`Synara patches ${pkg}@${version}, but ${found} is installed.`);
    process.exit(1);
  }
  const copy = join(temp, "patched", pkg);
  cpSync(installed, copy, { recursive: true });
  execFileSync("patch", ["-p1", "-s", "-F0", "-d", copy, "-i", join(vendorRoot, file)], { stdio: ["ignore", "inherit", "inherit"] });
  patched.set(installed, copy);
}

const inside = (path, root) => path === root || path.startsWith(root + sep);

// Workers Synara constructs from `new URL(..., import.meta.url)`, found while loading.
const workers = new Map(); // absolute source → output name

const synaraPlugin = {
  name: "synara",
  setup(pluginBuild) {
    pluginBuild.onResolve({ filter: /.*/ }, (args) => {
      if (args.kind === "entry-point" || !args.importer) return undefined;
      if (args.path.endsWith("?worker")) return undefined;
      if (args.importer.includes(`${sep}node_modules${sep}`)) return undefined;
      const fromVendor = inside(args.importer, vendorRoot);
      if (!fromVendor && !inside(args.importer, srcRoot)) return undefined;
      const from = fromVendor ? relative(vendorRoot, args.importer).split(sep).join("/") : args.importer;
      const target = resolveSpec(vendorRoot, from, args.path, shims);
      switch (target.kind) {
        case "shim":
          return { path: target.path };
        case "file":
          return { path: join(vendorRoot, target.rel) };
        case "virtual":
          return { path: target.spec, namespace: "cascade-virtual" };
        case "missing":
          return { errors: [{ text: `Synara module not vendored: ${args.path} (${target.rel}). Run scripts/vendor-synara.mjs.` }] };
        default:
          return undefined;
      }
    });

    // `import X from "<package>/worker.js?worker"` is Vite's: the default export starts that module
    // as a worker, emitted as its own file as the ones above are.
    pluginBuild.onResolve({ filter: /^[^.].*\/[^/]+\.js\?worker$/ }, async (args) => {
      const found = await pluginBuild.resolve(args.path.replace(/\?worker$/, ""), { kind: "import-statement", resolveDir: here });
      if (found.errors.length) return { errors: found.errors };
      return { path: found.path, namespace: "cascade-worker" };
    });
    pluginBuild.onLoad({ filter: /.*/, namespace: "cascade-worker" }, (args) => {
      const owner = args.path.match(/node_modules[\\/](?:@[^\\/]+[\\/])?([^\\/]+)[\\/]/)[1];
      const name = `${owner}.worker.js`;
      workers.set(args.path, name);
      return {
        contents: `export default class extends Worker { constructor(options) { super(new URL("./${name}", import.meta.url), { type: "module", ...options }); } }`,
        loader: "js",
      };
    });

    pluginBuild.onLoad({ filter: /^cascade:central-icons$/, namespace: "cascade-virtual" }, () => {
      const icons = {};
      for (const variant of ["reversed", "fill"]) {
        icons[variant] = {};
        const dir = join(vendorRoot, "apps/web/public", `central-icons-${variant}`);
        if (!existsSync(dir)) continue;
        for (const name of readdirSync(dir).sort()) {
          if (name.endsWith(".svg")) icons[variant][basename(name, ".svg")] = readFileSync(join(dir, name), "utf8").trim();
        }
      }
      return { contents: `export const CENTRAL_ICONS = ${JSON.stringify(icons)};`, loader: "js" };
    });

    // A patched package keeps its own path, so its imports still resolve from node_modules.
    pluginBuild.onLoad({ filter: /[\\/]node_modules[\\/].*\.m?js$/ }, (args) => {
      for (const [installed, copy] of patched) {
        if (inside(args.path, installed)) return { contents: readFileSync(join(copy, relative(installed, args.path)), "utf8"), loader: "js" };
      }
      return undefined;
    });

    // `new URL("./x.worker.ts", import.meta.url)` names a module Vite emits as its own file.
    // Point it at the file this build emits; the source itself is read as it is.
    pluginBuild.onLoad({ filter: /\.(ts|tsx)$/ }, (args) => {
      if (!inside(args.path, vendorRoot)) return undefined;
      const source = readFileSync(args.path, "utf8");
      if (!source.includes("import.meta.url")) return undefined;
      const contents = source.replace(
        /new URL\(\s*(["'])(\.[^"']+?)\.(ts|tsx|js)\1\s*,\s*import\.meta\.url\s*\)/g,
        (_match, quote, path) => {
          const absolute = resolve(dirname(args.path), `${path}.ts`);
          const name = `${basename(path)}.js`;
          workers.set(absolute, name);
          return `new URL(${quote}./${name}${quote}, import.meta.url)`;
        },
      );
      return { contents, loader: args.path.endsWith(".tsx") ? "tsx" : "ts" };
    });
  },
};

const common = {
  bundle: true,
  minify: true,
  target: "safari17",
  jsx: "automatic",
  logLevel: "warning",
  tsconfig: join(here, "tsconfig.json"),
  plugins: [synaraPlugin],
  define: {
    "process.env.NODE_ENV": '"production"',
    "import.meta.env.DEV": "false",
    "import.meta.env.PROD": "true",
    "import.meta.env.MODE": '"production"',
    "import.meta.env.VITE_WS_URL": '""',
    "import.meta.env.APP_VERSION": JSON.stringify(`synara-${manifest.commit.slice(0, 7)}`),
    "import.meta.hot": "undefined",
  },
  loader: { ".woff2": "dataurl", ".woff": "empty", ".ttf": "empty", ".svg": "dataurl", ".png": "dataurl" },
};

const result = await build({
  ...common,
  entryPoints: { ChatPage: join(here, "src/main.tsx"), DevicePage: join(here, "src/device/main.tsx"), PullRequestsPage: join(here, "src/pullRequests/main.tsx"), DiffPage: join(here, "src/diff/main.tsx") },
  outdir: out,
  splitting: true,
  format: "esm",
  chunkNames: "chunk-[hash]",
  metafile: true,
});

// KaTeX's class names change between versions, so markup from one is drawn wrong by another's
// stylesheet (package.json's `overrides` keep the Markdown plugins on the page's, as Synara's do).
const katex = new Set(Object.keys(result.metafile.inputs).flatMap((path) => path.match(/^.*node_modules\/katex(?=\/)/) ?? []));
if (katex.size > 1) {
  console.error(`More than one KaTeX is bundled:\n  ${[...katex].join("\n  ")}`);
  process.exit(1);
}

for (const [source, name] of workers) {
  await build({ ...common, entryPoints: [source], outfile: join(out, name), format: "esm" });
}

// The page's model catalogue and merge as one script the app runs in JavaScriptCore
// (ChatModelCatalog in the app; src/modelCatalog.ts): no page loads it.
await build({ ...common, entryPoints: [join(here, "src/modelCatalog.ts")], outfile: join(out, "ChatModelCatalog.js"), format: "iife" });

// A chat as the items the GPUI chat view draws, run in JavaScriptCore as well (TranscriptRows in the app; src/transcriptRows.ts).
// A line's words and icon are in the files that also draw it, so what those draw with is left out: nothing is drawn here.
const undrawn = {
  name: "undrawn",
  setup(pluginBuild) {
    pluginBuild.onResolve({ filter: /.*/ }, async (args) => {
      if (args.pluginData?.asked) return undefined;
      // Nor is there an app to ask from here: the script is handed all it reads.
      if (/(^|\/)bridge$/.test(args.path)) return { path: args.path, namespace: "undrawn" };
      if (!/[\\/]components[\\/]chat[\\/](TimelineWorkEntryRow|ToolCallGroupSummaryRow)\.tsx$/.test(args.importer)) return undefined;
      const found = await pluginBuild.resolve(args.path, { importer: args.importer, resolveDir: args.resolveDir, kind: args.kind, pluginData: { asked: true } });
      return /\.tsx$/.test(found.path) && !/[\\/](TimelineWorkEntryRow|icons)\.tsx$/.test(found.path) ? { path: found.path, namespace: "undrawn" } : undefined;
    });
    // As the prototype: esbuild copies a module's own names for an import, and a proxy has none to copy.
    pluginBuild.onLoad({ filter: /.*/, namespace: "undrawn" }, () => ({ contents: "module.exports = Object.create(new Proxy({}, { get: () => () => null }));", loader: "js" }));
  },
};
const rowsBuild = await build({ ...common, plugins: [undrawn, ...common.plugins], entryPoints: [join(here, "src/transcriptRows.ts")], outfile: join(out, "TranscriptRows.js"), format: "iife", metafile: true });
rmSync(join(out, "TranscriptRows.css"), { force: true });
if (process.env.CHAT_METAFILE) writeFileSync(`${process.env.CHAT_METAFILE}.rows`, JSON.stringify(rowsBuild.metafile));

// Tailwind compiles Synara's theme and utilities; the CSS the bundle imports (KaTeX) follows.
const tailwindOut = join(temp, "tailwind.css");
execFileSync(join(here, "node_modules/.bin/tailwindcss"), ["-i", join(here, "src/styles.css"), "-o", tailwindOut, "--minify"], {
  cwd: here,
  stdio: ["ignore", "ignore", "inherit"],
});
const tailwindCss = readFileSync(tailwindOut, "utf8");
for (const page of ["ChatPage", "DevicePage", "PullRequestsPage", "DiffPage"]) {
  const bundledCss = existsSync(join(out, `${page}.css`)) ? readFileSync(join(out, `${page}.css`), "utf8") : "";
  writeFileSync(join(out, `${page}.css`), `${tailwindCss}\n${bundledCss}`);
}

// No network (connect-src 'none'). The one frame the page may load is an inline visual's document,
// which the app serves at cascade-chat://visual/<id>.html (shims/web/components/chat/InlineVisualFrame).
// The device page differs: it may open Synara's frame socket on the backend's loopback port
// (ws://127.0.0.1:<port>/ws/device-frames, admitted by a token for the launch), and loads no frame.
// The Pull Requests page may load one thing more: people's pictures, from GitHub's avatar host.
const pageHtml = ({ title, script, css, connect, frame, images = "" }) => `<!doctype html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self'; worker-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:${images}; font-src data:; media-src 'self' data: blob:; frame-src ${frame}; connect-src ${connect}; base-uri 'none'; form-action 'none'">
  <title>${title}</title>
  <link rel="stylesheet" href="${css}">
  <script type="module" src="${script}"></script>
</head>
<body><div id="chat"></div></body>
</html>
`;
writeFileSync(join(out, "ChatPage.html"), pageHtml({ title: "Conversation", script: "ChatPage.js", css: "ChatPage.css", connect: "'none'", frame: "cascade-chat://visual" }));
writeFileSync(join(out, "DevicePage.html"), pageHtml({ title: "Simulator", script: "DevicePage.js", css: "DevicePage.css", connect: "ws://127.0.0.1:*", frame: "'none'" }));
writeFileSync(join(out, "PullRequestsPage.html"), pageHtml({ title: "Pull Requests", script: "PullRequestsPage.js", css: "PullRequestsPage.css", connect: "'none'", frame: "'none'", images: " https://avatars.githubusercontent.com" }));
writeFileSync(join(out, "DiffPage.html"), pageHtml({ title: "Changes", script: "DiffPage.js", css: "DiffPage.css", connect: "'none'", frame: "'none'" }));
rmSync(temp, { recursive: true, force: true });

const files = readdirSync(out).sort();
const size = (name) => statSync(join(out, name)).size;
const total = files.reduce((sum, name) => sum + size(name), 0);
const kb = (bytes) => `${(bytes / 1024).toFixed(0)} KB`;
console.log(`${files.length} files, ${kb(total)} in ${relative(process.cwd(), out) || out}`);
for (const name of ["ChatPage.js", "ChatPage.css", "DevicePage.js", "DevicePage.css", "PullRequestsPage.js", "PullRequestsPage.css", "DiffPage.js", "DiffPage.css", ...files.filter((f) => f.endsWith(".worker.js"))]) {
  if (files.includes(name)) console.log(`  ${name} ${kb(size(name))}`);
}
const chunks = files.filter((name) => name.startsWith("chunk-"));
if (chunks.length) console.log(`  ${chunks.length} chunks, ${kb(chunks.reduce((sum, name) => sum + size(name), 0))}`);
if (process.env.CHAT_METAFILE) writeFileSync(process.env.CHAT_METAFILE, JSON.stringify(result.metafile));
