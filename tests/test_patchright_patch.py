import importlib.util
import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATCHER = ROOT / "src" / "ensure-patchright-background.py"

# Minimal excerpt of the stock Patchright response renderer around the crash site.
RESPONSE_EXCERPT = """// packages/playwright-core/src/tools/backend/response.ts
function renderTabMarkdown(tab2) {
  const lines = [`- Page URL: ${tab2.url}`];
  return lines;
}
function renderTabsMarkdown(tabs) {
  if (!tabs.length)
    return ["No open tabs. Navigate to a URL to create one."];
  return tabs.map((tab2, i) => `- ${i}: [${tab2.title}](${tab2.url})`);
}
function render(tabHeaders) {
  const sections = [];
  const addSection = (name, lines) => sections.push([name, lines]);
        if (true) {
          if (tabHeaders.length !== 1)
            addSection("Open tabs", renderTabsMarkdown(tabHeaders));
          addSection("Page", renderTabMarkdown(tabHeaders.find((h) => h.current) ?? tabHeaders[0]));
        }
  return sections;
}
module.exports = { render };
"""


def load_patcher():
    spec = importlib.util.spec_from_file_location("ensure_patchright_background", PATCHER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class DetachedPageResponsePatchTest(unittest.TestCase):
    def setUp(self):
        self.node = shutil.which("node")
        if not self.node:
            self.skipTest("node not on PATH")
        self.patcher = load_patcher()
        self.dir = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.dir)
        self.bundle = self.dir / "excerpt.js"
        self.bundle.write_text(RESPONSE_EXCERPT)

    def render(self, path, headers):
        script = f"console.log(JSON.stringify(require({json.dumps(str(path))}).render({json.dumps(headers)})))"
        res = subprocess.run([self.node, "-e", script], capture_output=True, text=True, check=False)
        return res

    def test_stock_renderer_crashes_with_no_tabs(self):
        res = self.render(self.bundle, [])
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Cannot read properties of undefined (reading 'url')", res.stderr)

    def test_patched_renderer_reports_detached_page_and_is_idempotent(self):
        self.assertTrue(self.patcher.patch_response(self.bundle))
        self.assertFalse(self.patcher.patch_response(self.bundle))

        res = self.render(self.bundle, [])
        self.assertEqual(res.returncode, 0, res.stderr)
        sections = json.loads(res.stdout)
        self.assertEqual([name for name, _ in sections], ["Page"])
        self.assertEqual(sections[0][1], [self.patcher.DETACHED_PAGE_MESSAGE])

        one = self.render(self.bundle, [{"url": "https://example.com/", "title": "Example", "current": True}])
        self.assertEqual(json.loads(one.stdout), [["Page", ["- Page URL: https://example.com/"]]])

        two = self.render(self.bundle, [
            {"url": "https://a.example/", "title": "A"},
            {"url": "https://b.example/", "title": "B", "current": True},
        ])
        names = [name for name, _ in json.loads(two.stdout)]
        self.assertEqual(names, ["Open tabs", "Page"])
        self.assertIn("b.example", json.loads(two.stdout)[1][1][0])

    def test_patch_rejects_unknown_layout(self):
        self.bundle.write_text("// nothing to patch\n")
        with self.assertRaises(RuntimeError):
            self.patcher.patch_response(self.bundle)

    def test_bounded_network_history_uses_stable_numbers(self):
        script = """
const assert = require("node:assert/strict");
const tab = new class {
  _requests = new Map();
  _requestNumber = 0;
  _requestBytes = 0;
""" + self.patcher.REQUEST_HISTORY + """
};
const make = (id, size = 0) => ({ id, url: () => "url", postDataBuffer: () => ({byteLength: size}) });
for (let i = 1; i <= 50000; i++)
  tab._rememberRequest(make(i));
assert.equal(tab._requests.size, 512);
assert.equal(tab._requests.get(1), undefined);
assert.equal(tab._requests.get(50000).request.id, 50000);
tab._rememberRequest(make(50001, 9000000));
assert.equal(tab._requests.size, 512);
assert.equal(tab._requests.get(50001), undefined);
tab._rememberRequest(make(50002, 5000000));
tab._rememberRequest(make(50003, 5000000));
assert.equal(tab._requests.size, 1);
assert.equal(tab._requests.get(50003).request.id, 50003);
assert.equal(tab._requestBytes, 5000006);
tab._resetRequests();
assert.equal(tab._requestBytes, 0);
tab._rememberRequest(make(50004));
assert.equal(tab._requests.get(50004).request.id, 50004);
"""
        subprocess.run([self.node, "-e", script], check=True)

    def test_patch_bundle_applies_to_installed_core_bundle_copy(self):
        installed = Path.home() / ".local/share/mac-control-lanes/deps/node_modules/patchright-core/lib/coreBundle.js"
        if not installed.is_file():
            self.skipTest("installed patchright-core coreBundle.js not present")
        copy = self.dir / "coreBundle.js"
        shutil.copy2(installed, copy)
        self.patcher.patch_bundle(copy)
        # Second call must be a clean no-op (idempotent).
        self.assertFalse(self.patcher.patch_bundle(copy))
        text = copy.read_text()
        self.assertIn("globalThis.__mclCreateBrowser", text)
        # Without this report every blank tab counts as in use, so a silent miss would bring the leak back.
        self.assertEqual(text.count("globalThis.__mclToolCalled?.(name);"), 1)
        self.assertIn("const request2 = allRequests.get(params2.index)?.request;", text)
        self.assertIn("for (const [index, { request: request2 }] of allRequests)", text)
        self.assertEqual(text.count("this._rememberRequest(request2);"), 2)
        self.assertIn('if (entry.type !== "download-start" && entry.type !== "download-finish")', text)
        subprocess.run([self.node, "--check", str(copy)], check=True)
        self.assertIn("DETACHED_PAGE_MESSAGE", text)
        self.assertEqual(text.count('!/^(?:chrome-extension|chrome|devtools):/i.test(element.src || "")'), 1)
        self.assertEqual(text.count('frame.parentFrame() && !frame.url() ? [] : frame.webmcp.tools('), 1)
        self.assertIn('process.env.PWTEST_EXTENSION_NEW_WINDOW !== "false"', text)
        self.assertNotIn('args.push("--new-window", "--open-in-background")', text)
        # Sessions never ask the extension for a tab group (Chrome would save it when the window closes).
        self.assertEqual(text.count('url3.searchParams.set("tabGroup", "false");'), 1)

    def test_connect_link_turns_off_tab_groups_from_every_earlier_layout(self):
        stock = '''        if (this._token)
          url3.searchParams.set("token", this._token);
        const href = url3.toString();'''
        grouped = '''        if (this._background)
          url3.searchParams.set("background", "true");
''' + stock
        legacy = '''        if (this._background)
          url3.searchParams.set("background", "true");
        if (this._background)
          url3.searchParams.set("tabGroup", "false");
''' + stock
        for layout in (stock, grouped, legacy):
            source = self.patcher.patch_connect_link(layout, "excerpt")
            self.assertEqual(source.count('url3.searchParams.set("tabGroup", "false");'), 1)
            self.assertNotIn('if (this._background)\n          url3.searchParams.set("tabGroup"', source)
            self.assertEqual(self.patcher.patch_connect_link(source, "excerpt"), source)


if __name__ == "__main__":
    unittest.main()
