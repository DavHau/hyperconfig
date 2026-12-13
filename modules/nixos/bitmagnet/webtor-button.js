// "Play in Webtor" next to every magnet link of bitmagnet's web UI
// (injected by ./web.nix; the UI is prebuilt upstream, so no source patch).
// Each a[href^="magnet:"] gets a sibling link to
// <webtor>/ext/magnet?url=<magnet, URI-encoded>, in a new tab without
// opener or referrer. Built with DOM APIs only: the magnet (with its
// attacker-chosen dn=) only ever lands URI-encoded in an href, never in
// markup. Angular re-renders rows and may reuse anchors, so a
// MutationObserver keeps the buttons in step (href only rewritten when it
// differs, or the observer would feed itself).
(function () {
  "use strict";
  var base = "@WEBTOR_URL@";
  var mark = "data-webtor-play";
  function target(magnet) {
    return base + "/ext/magnet?url=" + encodeURIComponent(magnet);
  }
  function sync(a) {
    var magnet = a.getAttribute("href") || "";
    if (!/^magnet:\?/i.test(magnet)) return;
    var b = a.nextElementSibling;
    if (!b || !b.hasAttribute(mark)) {
      b = document.createElement("a");
      b.setAttribute(mark, "");
      b.target = "_blank";
      b.rel = "noopener noreferrer";
      b.title = "Play in Webtor";
      b.setAttribute("aria-label", "Play in Webtor");
      b.style.marginLeft = "4px";
      var icon = document.createElement("span");
      icon.className = "material-icons";
      icon.textContent = "play_circle";
      b.appendChild(icon);
      a.insertAdjacentElement("afterend", b);
    }
    var href = target(magnet);
    if (b.getAttribute("href") !== href) b.setAttribute("href", href);
  }
  var queued = false;
  function scan() {
    queued = false;
    var links = document.querySelectorAll('a[href^="magnet:" i]');
    for (var i = 0; i < links.length; i++) {
      try {
        sync(links[i]);
      } catch (e) {
        // a magnet encodeURIComponent refuses (lone surrogate): no button
      }
    }
  }
  function queue() {
    if (!queued) {
      queued = true;
      setTimeout(scan, 50);
    }
  }
  function start() {
    new MutationObserver(queue).observe(document.body, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ["href"],
    });
    scan();
  }
  if (document.body) start();
  else document.addEventListener("DOMContentLoaded", start);
})();
