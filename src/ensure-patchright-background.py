#!/usr/bin/env python3
import json
import pathlib
import re
import sys

DETACHED_PAGE_MESSAGE = (
    "- No page attached: Chrome disconnected the agent from this tab, usually because another extension "
    "(such as a password manager) showed a popup in it. The tab is still open, and your next browser call "
    "reconnects to it once the popup is gone. If it stays disconnected, close the popup (for example, press "
    "Escape in that Chrome window with peekaboo) or navigate again."
)


def patch_response_source(source, bundle):
    """Report a detached tab instead of crashing the response renderer.

    Chrome detaches chrome.debugger from a tab when another extension's frame appears in it.
    Playwright then drops the page, and the stock renderer crashes on renderTabMarkdown(undefined)
    with "TypeError: Cannot read properties of undefined (reading 'url')".
    """
    changed = False
    page_orig = (
        '          if (tabHeaders.length !== 1)\n'
        '            addSection("Open tabs", renderTabsMarkdown(tabHeaders));\n'
        '          addSection("Page", renderTabMarkdown(tabHeaders.find((h) => h.current) ?? tabHeaders[0]));'
    )
    page_new = (
        '          if (tabHeaders.length > 1)\n'
        '            addSection("Open tabs", renderTabsMarkdown(tabHeaders));\n'
        '          const pageHeader = tabHeaders.find((h) => h.current) ?? tabHeaders[0];\n'
        '          addSection("Page", pageHeader ? renderTabMarkdown(pageHeader) : [DETACHED_PAGE_MESSAGE]);'
    )
    if page_new not in source:
        if source.count(page_orig) != 1:
            raise RuntimeError(f"unexpected Patchright response layout in {bundle}")
        source = source.replace(page_orig, page_new, 1)
        changed = True

    anchor = "// packages/playwright-core/src/tools/backend/response.ts\n"
    declaration = anchor + "var DETACHED_PAGE_MESSAGE = " + json.dumps(DETACHED_PAGE_MESSAGE) + ";\n"
    if declaration not in source:
        stale = re.compile(re.escape(anchor) + r'var DETACHED_PAGE_MESSAGE = "(?:[^"\\]|\\.)*";\n')
        if stale.search(source):
            source = stale.sub(lambda _: declaration, source, count=1)
        elif source.count(anchor) == 1:
            source = source.replace(anchor, declaration, 1)
        else:
            raise RuntimeError(f"unexpected Patchright response module layout in {bundle}")
        changed = True
    return source, changed


def patch_response(path):
    bundle = pathlib.Path(path)
    source, changed = patch_response_source(bundle.read_text(), bundle)
    if changed:
        bundle.write_text(source)
    return changed


def patch_connect_link(source, bundle):
    """Point the connect link at the agent's settings: background window, no tab group."""
    token_query = """        if (this._token)
          url3.searchParams.set("token", this._token);
        const href = url3.toString();"""
    legacy_token_replacement = """        if (this._background)
          url3.searchParams.set("background", "true");
        if (this._background)
          url3.searchParams.set("tabGroup", "false");
        if (this._token)
          url3.searchParams.set("token", this._token);
        const href = url3.toString();"""
    grouped_token_replacement = """        if (this._background)
          url3.searchParams.set("background", "true");
        if (this._token)
          url3.searchParams.set("token", this._token);
        const href = url3.toString();"""
    # No tab group: Chrome saves a group whose window closes with it (an agent window closes with its
    # last tab), and extensions cannot delete saved groups, so they pile up in the user's profiles.
    token_replacement = """        if (this._background)
          url3.searchParams.set("background", "true");
        url3.searchParams.set("tabGroup", "false");
        if (this._token)
          url3.searchParams.set("token", this._token);
        const href = url3.toString();"""
    if token_replacement in source:
        return source
    for earlier in (legacy_token_replacement, grouped_token_replacement, token_query):  # most specific first
        if source.count(earlier) == 1:
            return source.replace(earlier, token_replacement, 1)
    raise RuntimeError(f"unexpected Patchright URL layout in {bundle}")


# The tools snapshot renderer consumes only download events. Network requests
# have a separate query API and console messages already have a dedicated log.
# Budget URL and POST data directly. The count also limits metadata-only traffic.
REQUEST_HISTORY = """      _rememberRequest(request2) {
        const index = ++this._requestNumber;
        const bytes = 2 * request2.url().length + (request2.postDataBuffer()?.byteLength || 0);
        if (bytes > 8388608)
          return;
        this._requests.set(index, { request: request2, bytes });
        this._requestBytes += bytes;
        while (this._requests.size > 512 || this._requestBytes > 8388608) {
          const oldest = this._requests.keys().next().value;
          this._requestBytes -= this._requests.get(oldest).bytes;
          this._requests.delete(oldest);
        }
      }
      _resetRequests() {
        this._requests.clear();
        this._requestBytes = 0;
      }"""


def patch_tab_history(source, bundle):
    if REQUEST_HISTORY in source:
        return source
    replacements = [
        ("        this._requests = [];", """        this._requests = new Map();
        this._requestNumber = 0;
        this._requestBytes = 0;""", 1),
        ("      _handleRequest(request2) {", REQUEST_HISTORY + "\n      _handleRequest(request2) {", 1),
        ("this._requests.push(request2);", "this._rememberRequest(request2);", 2),
        ("        this._requests.length = 0;", "        this._resetRequests();", 2),
        ("""        for (let i = 0; i < allRequests.length; i++) {
          const request2 = allRequests[i];""",
         """        if (tab2._requestNumber > allRequests.size)
          lines.push("History limited to recent requests. Older or oversized entries may be unavailable.");
        for (const [index, { request: request2 }] of allRequests) {""", 1),
        ("lines.push(`${i + 1}. ${renderRequestLine(request2)}`);",
         "lines.push(`${index}. ${renderRequestLine(request2)}`);", 1),
        ("const request2 = allRequests[params2.index - 1];",
         "const request2 = allRequests.get(params2.index)?.request;", 1),
        ("        this._recentEventEntries.push(entry);", """        if (entry.type !== "download-start" && entry.type !== "download-finish")
          return;
        this._recentEventEntries.push(entry);
        if (this._recentEventEntries.length > 128)
          this._recentEventEntries.shift();""", 1),
        ("        this._downloads.push(entry);", """        this._downloads.push(entry);
        if (this._downloads.length > 64)
          this._downloads.shift();""", 1),
    ]
    for original, replacement, count in replacements:
        if source.count(original) != count:
            raise RuntimeError(f"unexpected Patchright tab history layout in {bundle}: {original[:50]}")
        source = source.replace(original, replacement)
    return source


CONNECT_HOOK = "globalThis.__mclConnects?.abandon("


def patch_connect_cleanup(source, bundle):
    """Close the tab of a failed connection through the extension, not by its URL.

    The connect page becomes about:blank before its handshake finishes, so _closeConnectPage cannot
    find it by URL any more (and AppleScript is often denied to background agents). The janitor keeps
    the relay listening instead and closes the tab once the extension reports it.
    Applies on top of the connection patches in patch_bundle, so engines patched by an earlier release upgrade.
    """
    if CONNECT_HOOK in source:
        return source
    replacements = [
        ("""        this._connectMarker = encodeURIComponent(mcpRelayEndpoint);
""", """        this._connectMarker = encodeURIComponent(mcpRelayEndpoint);
        globalThis.__mclConnects?.opened(this._extensionPath);
"""),
        ("""          this._connectMarker = void 0;
          debugLogger2("Extension connection established");
        } catch (error) {
          await this._closeConnectPage();
          throw error;
""", """          this._connectMarker = void 0;
          globalThis.__mclConnects?.established(this._extensionPath);
          debugLogger2("Extension connection established");
        } catch (error) {
          this._abandoned = globalThis.__mclConnects?.abandon(this._extensionPath);
          const closing = this._closeConnectPage();
          if (!this._abandoned)
            await closing;
          throw error;
"""),
        ("""      stop() {
        this._closeConnections("Server stopped");
""", """      stop() {
        if (this._abandoned) {
          const abandoned = this._abandoned;
          this._abandoned = void 0;
          void abandoned.then(() => this.stop());
          return;
        }
        this._closeConnections("Server stopped");
"""),
    ]
    for original, replacement in replacements:
        if source.count(original) != 1:
            raise RuntimeError(f"unexpected Patchright connection layout in {bundle}: {original.strip()[:50]}")
        source = source.replace(original, replacement)
    return source


def patch_tab_list(source, bundle):
    """List tabs without opening one: the stock action leaves a blank tab after the last one was closed."""
    original = """          case "list": {
            await context.ensureTab();
"""
    replacement = """          case "list": {
            await context.ensureBrowserContext();
            if (context.currentTab())
              await context.ensureTab();
"""
    if replacement in source:
        return source
    if source.count(original) != 1:
        raise RuntimeError(f"unexpected Patchright tab list layout in {bundle}")
    return source.replace(original, replacement)


def patch_tool_report(source, bundle):
    """Tell the janitor which tools ran: once one can have left script behind, no tab is closed as unused."""
    original = """        context.setRunningTool(name);
        let responseObject;
"""
    replacement = """        context.setRunningTool(name);
        globalThis.__mclToolCalled?.(name);
        let responseObject;
"""
    if replacement in source:
        return source
    if source.count(original) != 1:
        raise RuntimeError(f"unexpected Patchright tool dispatch layout in {bundle}")
    return source.replace(original, replacement)


def patch_bundle(path):
    bundle = pathlib.Path(path)
    original_source = bundle.read_text()
    source = patch_tab_history(original_source, bundle)
    changed = source != original_source

    constructor = """        this._profileDirectory = profileDirectory;
        this._protocolVersion = parseInt(process.env.PWTEST_EXTENSION_PROTOCOL ?? VERSION.toString(), 10);"""
    replacement = """        this._profileDirectory = profileDirectory;
        this._background = process.env.PWTEST_EXTENSION_BACKGROUND === "true";
        this._protocolVersion = parseInt(process.env.PWTEST_EXTENSION_PROTOCOL ?? VERSION.toString(), 10);"""
    if replacement not in source:
        if source.count(constructor) != 1:
            raise RuntimeError(f"unexpected Patchright constructor layout in {bundle}")
        source = source.replace(constructor, replacement, 1)
        changed = True

    patched = patch_connect_link(source, bundle)
    if patched != source:
        source = patched
        changed = True

    open_arg = """        if (import_os27.default.platform() === "linux" && channel === "chromium")
          args.push("--no-sandbox");
        args.push(href);"""
    legacy_open_replacement_bg = """        if (import_os27.default.platform() === "linux" && channel === "chromium")
          args.push("--no-sandbox");
        if (this._background && this._token)
          args.push("--open-in-background");
        args.push(href);"""
    legacy_open_replacement_newwin = """        if (import_os27.default.platform() === "linux" && channel === "chromium")
          args.push("--no-sandbox");
        if (this._background && this._token)
          args.push("--new-window", "--open-in-background");
        args.push(href);"""
    open_replacement = """        if (import_os27.default.platform() === "linux" && channel === "chromium")
          args.push("--no-sandbox");
        if (this._background && this._token) {
          if (process.env.PWTEST_EXTENSION_NEW_WINDOW !== "false")
            args.push("--new-window");
          args.push("--open-in-background");
        }
        args.push(href);"""
    if open_replacement not in source:
        if source.count(legacy_open_replacement_newwin) == 1:
            source = source.replace(legacy_open_replacement_newwin, open_replacement, 1)
            changed = True
        elif source.count(legacy_open_replacement_bg) == 1:
            source = source.replace(legacy_open_replacement_bg, open_replacement, 1)
            changed = True
        elif source.count(open_arg) == 1:
            source = source.replace(open_arg, open_replacement, 1)
            changed = True
        else:
            raise RuntimeError(f"unexpected Patchright launch layout in {bundle}")

    token_field = "        this._token = process.env.PLAYWRIGHT_MCP_EXTENSION_TOKEN;"
    token_field_replacement = token_field + "\n        this._connectMarker = void 0;"
    if token_field_replacement not in source:
        if source.count(token_field) != 1:
            raise RuntimeError(f"unexpected Patchright token layout in {bundle}")
        source = source.replace(token_field, token_field_replacement, 1)
        changed = True

    establish = """      async establishExtensionConnection(clientName) {
        debugLogger2("Establishing extension connection");
        await this._openConnectPageInBrowser(clientName);
        debugLogger2("Waiting for incoming extension connection");
        const deadline = this._token ? monotonicTime() + extensionConnectionTimeout : 0;
        const { timedOut } = await raceAgainstDeadline(async () => {
          await this._extensionConnectionPromise;
          await this._handler.ready();
        }, deadline);
        if (timedOut) {
          const profile = this._profileDirectory ? ` "${this._profileDirectory}"` : "";
          throw new Error(`Playwright extension did not connect within ${extensionConnectionTimeout / 1e3}s after opening the connect page. Make sure the extension is installed in the Chrome profile${profile} and PLAYWRIGHT_MCP_EXTENSION_TOKEN matches its token.`);
        }
        debugLogger2("Extension connection established");
      }"""
    establish_replacement = """      async establishExtensionConnection(clientName) {
        debugLogger2("Establishing extension connection");
        try {
          await this._openConnectPageInBrowser(clientName);
          debugLogger2("Waiting for incoming extension connection");
          const deadline = this._token ? monotonicTime() + extensionConnectionTimeout : 0;
          const { timedOut } = await raceAgainstDeadline(async () => {
            await this._extensionConnectionPromise;
            await this._handler.ready();
          }, deadline);
          if (timedOut) {
            const profile = this._profileDirectory ? ` "${this._profileDirectory}"` : "";
            throw new Error(`Playwright extension did not connect within ${extensionConnectionTimeout / 1e3}s after opening the connect page. Make sure the extension is installed in the Chrome profile${profile} and PLAYWRIGHT_MCP_EXTENSION_TOKEN matches its token.`);
          }
          this._connectMarker = void 0;
          debugLogger2("Extension connection established");
        } catch (error) {
          await this._closeConnectPage();
          throw error;
        }
      }"""
    if establish_replacement not in source and CONNECT_HOOK not in source:
        if source.count(establish) != 1:
            raise RuntimeError(f"unexpected Patchright connection layout in {bundle}")
        source = source.replace(establish, establish_replacement, 1)
        changed = True

    href_context = """        const href = url3.toString();
        const channel = registry.isChromiumAlias(this._browserChannel) ? "chromium" : this._browserChannel;"""
    href_replacement = """        const href = url3.toString();
        this._connectMarker = encodeURIComponent(mcpRelayEndpoint);
        const channel = registry.isChromiumAlias(this._browserChannel) ? "chromium" : this._browserChannel;"""
    if href_replacement not in source and CONNECT_HOOK not in source:
        if source.count(href_context) != 1:
            raise RuntimeError(f"unexpected Patchright connect URL layout in {bundle}")
        source = source.replace(href_context, href_replacement, 1)
        changed = True

    stop_context = """      stop() {
        this._closeConnections("Server stopped");
        void this._wsServer.close().catch(logUnhandledError);
      }"""
    stop_replacement = """      async _closeConnectPage() {
        const marker = this._connectMarker;
        if (!marker || import_os27.default.platform() !== "darwin")
          return;
        this._connectMarker = void 0;
        const app = this._browserChannel === "msedge" ? "Microsoft Edge" : this._browserChannel === "chromium" ? "Chromium" : "Google Chrome";
        const script = `on run argv
  set marker to item 1 of argv
  tell application "${app}"
    repeat with w in windows
      repeat with t in tabs of w
        try
          set tabUrl to URL of t as text
          if tabUrl contains marker then close t
        end try
      end repeat
    end repeat
  end tell
end run`;
        await new Promise((resolve) => {
          let settled = false;
          const finish = () => {
            if (settled)
              return;
            settled = true;
            resolve();
          };
          const child = (0, import_child_process5.spawn)("/usr/bin/osascript", ["-", marker], {
            stdio: ["pipe", "ignore", "ignore"]
          });
          child.once("error", finish);
          child.once("close", finish);
          child.stdin.end(script);
          setTimeout(() => {
            try {
              child.kill();
            } catch {}
            finish();
          }, 2e3);
        });
      }
      stop() {
        this._closeConnections("Server stopped");
        void this._wsServer.close().catch(logUnhandledError);
      }"""
    if stop_replacement not in source and CONNECT_HOOK not in source:
        if source.count(stop_context) != 1:
            raise RuntimeError(f"unexpected Patchright stop layout in {bundle}")
        source = source.replace(stop_context, stop_replacement, 1)
        changed = True

    for step in (patch_connect_cleanup, patch_tab_list, patch_tool_report):
        patched = step(source, bundle)
        if patched != source:
            source = patched
            changed = True

    # Phase 4: Create new tabs inactive in background mode
    create_orig = 'const tab2 = await this._sendToExtension("chrome.tabs.create", [{ url: url3 }]);'
    create_new = 'const tab2 = await this._sendToExtension("chrome.tabs.create", [{ url: url3, active: process.env.PWTEST_EXTENSION_BACKGROUND !== "true" }]);'
    if create_new not in source:
        if source.count(create_orig) != 1:
            raise RuntimeError(f"unexpected Patchright createTarget layout in {bundle}")
        source = source.replace(create_orig, create_new, 1)
        changed = True

    # Phase 4: Suppress Page.bringToFront and Target.activateTarget in background mode
    send_orig = (
        '      async sendCommand(sessionId, method2, params2) {\n'
        '        let tabSession = this._findTabSession((s) => s.sessionId === sessionId);'
    )
    send_new = (
        '      async sendCommand(sessionId, method2, params2) {\n'
        '        if (process.env.PWTEST_EXTENSION_BACKGROUND === "true" && (method2 === "Page.bringToFront" || method2 === "Target.activateTarget"))\n'
        '          return {};\n'
        '        let tabSession = this._findTabSession((s) => s.sessionId === sessionId);'
    )
    if send_new not in source:
        if source.count(send_orig) != 1:
            raise RuntimeError(f"unexpected Patchright sendCommand layout in {bundle}")
        source = source.replace(send_orig, send_new, 1)
        changed = True

    bsend_orig = (
        '      async sendBrowserCommand(method2, params2) {\n'
        '        const tabSession = this._tabSessions.values().next().value;'
    )
    bsend_new = (
        '      async sendBrowserCommand(method2, params2) {\n'
        '        if (process.env.PWTEST_EXTENSION_BACKGROUND === "true" && (method2 === "Page.bringToFront" || method2 === "Target.activateTarget"))\n'
        '          return {};\n'
        '        const tabSession = this._tabSessions.values().next().value;'
    )
    if bsend_new not in source:
        if source.count(bsend_orig) != 1:
            raise RuntimeError(f"unexpected Patchright sendBrowserCommand layout in {bundle}")
        source = source.replace(bsend_orig, bsend_new, 1)
        changed = True

    source, response_changed = patch_response_source(source, bundle)
    changed = changed or response_changed

    # Keep the iframe node in the snapshot, but never wait for the contents of
    # a browser-owned frame. The relay deliberately withholds these sessions.
    push_ref = r'\n          snapshot.iframeRefs.push(childAriaNode.ref);'
    iframe_orig = 'if (childAriaNode.role === "iframe")' + push_ref
    iframe_new = ('if (childAriaNode.role === "iframe" && '
                  '!/^(?:chrome-extension|chrome|devtools):/i.test(element.src || ""))' + push_ref)

    # WebMCP discovery also runs on each snapshot. A child with no committed
    # URL has no document to query. Leave its slot empty to preserve frame
    # indexes, then include it normally on the next snapshot after it commits.
    lookup = 'frame.webmcp.tools({ timeout: kListTimeout }).catch(() => [])'
    tools_orig = f'frames.map((frame) => {lookup})'
    tools_new = f'frames.map((frame) => frame.parentFrame() && !frame.url() ? [] : {lookup})'
    for original, patched in ((iframe_orig, iframe_new), (tools_orig, tools_new)):
        if patched not in source:
            if source.count(original) != 1:
                raise RuntimeError(f"unexpected Patchright snapshot iframe layout in {bundle}")
            source = source.replace(original, patched, 1)
            changed = True

    # Allow chrome-tab-janitor.cjs to supply a native CDP broker browser
    # (immune to chrome.debugger cross-extension detaches) before falling back
    # to the Playwright Extension relay.
    broker_orig = (
        'async function createExtensionBrowser(channel, executablePath, customUserDataDir, profileDirName, clientName) {\n'
        '  customUserDataDir ??= process.env.PWTEST_EXTENSION_USER_DATA_DIR;\n'
        '  const userDataDir = customUserDataDir ?? (executablePath ? void 0 : defaultUserDataDirForChannel(channel));\n'
        '  const profileDirectory = profileDirName ?? (userDataDir ? await findPlaywrightExtensionProfile(userDataDir) : void 0);'
    )
    broker_new = (
        'async function createExtensionBrowser(channel, executablePath, customUserDataDir, profileDirName, clientName) {\n'
        '  customUserDataDir ??= process.env.PWTEST_EXTENSION_USER_DATA_DIR;\n'
        '  const userDataDir = customUserDataDir ?? (executablePath ? void 0 : defaultUserDataDirForChannel(channel));\n'
        '  const profileDirectory = profileDirName ?? (userDataDir ? await findPlaywrightExtensionProfile(userDataDir) : void 0);\n'
        '  if (typeof globalThis.__mclCreateBrowser === "function") {\n'
        '    const brokerBrowser = await globalThis.__mclCreateBrowser({ playwright, channel, executablePath, customUserDataDir, userDataDir, profileDirectory, clientName });\n'
        '    if (brokerBrowser)\n'
        '      return brokerBrowser;\n'
        '  }\n'
        '  if (String(process.env.AGENT_CHROME_TRANSPORT || "").trim().toLowerCase() === "cdp") {\n'
        '    throw new Error("chrome_transport=cdp requires the native CDP broker hook (re-run ./install.sh to refresh engines)");\n'
        '  }'
    )
    if broker_new not in source:
        if source.count(broker_orig) != 1:
            raise RuntimeError(f"unexpected Patchright createExtensionBrowser layout in {bundle}")
        source = source.replace(broker_orig, broker_new, 1)
        changed = True
    if changed:
        bundle.write_text(source)
    return changed


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: ensure-patchright-background.py BUNDLE")
    patch_bundle(sys.argv[1])
