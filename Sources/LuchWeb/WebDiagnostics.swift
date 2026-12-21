// What the TV's browser can do, for a page that shows only "Luch": the main page needs WebCodecs and a modern
// JavaScript engine, so this diagnostic page is kept to ES5 and reports the environment to /diag. The receiver
// logs the report, so a browser that cannot run the receiver page can still be told apart.
// SPDX-License-Identifier: GPL-3.0-or-later

enum WebDiagnostics {
    static let html = ##"""
<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Luch diagnostics</title>
<style>
html,body{background:#111;color:#e8e8e8;font-family:system-ui,sans-serif;margin:0;padding:4vmin}
h1{font-size:5vmin;margin:0 0 3vmin}
pre{white-space:pre-wrap;word-break:break-word;font:3.5vmin/1.4 ui-monospace,monospace}
</style>
<h1>Luch diagnostics</h1>
<pre id="out">Checking\u2026</pre>
<script>
(function () {
  var info = {};
  function probe(name, code) {
    try {
      info[name] = "yes: " + String(new Function(code)());
    } catch (e) {
      info[name] = "no (" + (e && e.name || "Error") + ")";
    }
  }
  info.url = location.href;
  info.userAgent = navigator.userAgent;
  info.language = navigator.language || "";
  info.secureContext = typeof window.isSecureContext === "boolean" ? window.isSecureContext : "missing";
  info.videoDecoder = typeof window.VideoDecoder;
  info.audioDecoder = typeof window.AudioDecoder;
  info.audioWorkletNode = typeof window.AudioWorkletNode;
  info.websocket = typeof window.WebSocket;
  info.fetch = typeof window.fetch;
  info.xmlhttprequest = typeof window.XMLHttpRequest;
  info.promise = typeof window.Promise;
  info.screen = screen.width + "x" + screen.height;
  info.dpr = window.devicePixelRatio;
  probe("arrow", "return (function(){return (() => 1)()})()");
  probe("class", "return (new (class X {}))() instanceof X");
  probe("template", "return `a${1}`");
  probe("nullish", "return null ?? 1");
  probe("optional", "return ({a:1})?.a");
  probe("spread", "return [...[1,2]][0]");
  probe("forOf", "for (const x of [1]) return x");
  probe("async", "return (async function(){})() instanceof Promise");
  var text = JSON.stringify(info, null, 2);
  document.getElementById("out").textContent = text;
  try {
    var x = new XMLHttpRequest();
    x.open("POST", "/diag", true);
    x.setRequestHeader("Content-Type", "application/json");
    x.send(JSON.stringify(info));
  } catch (e) {
    document.getElementById("out").textContent += "\n\nreport failed: " + e;
  }
})();
</script>

"""##
}
