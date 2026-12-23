// Injected in the isolated world of the tab the user clicked. Never select
// a replacement node, stream a tab, change playback, or modify media URLs.
(() => {
  function visible(v) {
    const r = v.getBoundingClientRect();
    return r.width > 0 && r.height > 0 && r.right > 0 && r.bottom > 0 &&
      r.left < innerWidth && r.top < innerHeight &&
      v.checkVisibility({checkOpacity: true, checkVisibilityCSS: true});
  }

  function playing() {
    return [...document.querySelectorAll("video")].filter(v => !v.paused && !v.ended && visible(v));
  }

  function unobstructed(v, r) {
    return document.elementFromPoint(r.left + r.width/2, r.top + r.height/2) === v;
  }

  function unsupported(v) {
    return v.mediaKeys || v.webkitKeys || v.srcObject || document.pictureInPictureElement === v;
  }

  // Only well-defined in-player episode routes can retain the binding
  // across a same-document URL change. A new document always loses it.
  function playlist(url) {
    if (url.hostname === "www.youtube.com" && url.pathname === "/watch" && url.searchParams.get("v")) return "watch";
    if (url.hostname === "www.bilibili.com" && /^\/video\/(BV[\da-z]+|av\d+)\/?$/i.test(url.pathname)) return "video";
    return null;
  }

  if (!isSecureContext) return {reason:"blocked"};
  const candidates = playing();
  if (document.hidden || !candidates.length) return {reason:"missing"};
  if (candidates.length !== 1) return {reason:"ambiguous"};
  const video = candidates[0];
  if (unsupported(video)) return {reason:"blocked"};
  if (!unobstructed(video, video.getBoundingClientRect())) return {reason:"missing"};

  const page = new URL(location.href);
  const route = playlist(page);
  const token = crypto.randomUUID();
  const createScaler = globalThis.odfLanczos;

  // Wait for the worker to recheck the active tab and connect to this exact
  // document. Until then nothing is drawn or sampled.
  function expire() {
    chrome.runtime.onConnect.removeListener(connect);
    clearTimeout(deadline);
  }
  function connect(port) {
    if (port.name !== token) return;
    expire();
    bind(port);
  }
  const deadline = setTimeout(expire, 5000);
  chrome.runtime.onConnect.addListener(connect);
  return {token};

  function bind(port) {
    const abort = new AbortController();
    const listen = (target, event, fn) => target.addEventListener(event, fn, {signal: abort.signal});
    let mode, request, timer, heartbeat, verifiedSource;
    let scaler, surface, filter, gpuUnavailable = false;
    const marker = "data-odf-" + token;

    function notify(next) {
      if (mode === next) return;
      mode = next;
      try { port.postMessage(next); } catch { stop(); }
    }

    function original() {
      if (surface) surface.style.visibility = "hidden";
      if (filter) {
        filter.remove();
        filter = null;
        video.removeAttribute(marker);
        for (const clone of document.querySelectorAll("video[" + marker + "]")) clone.removeAttribute(marker);
      }
    }

    function stop(reason) {
      if (abort.signal.aborted) return;
      abort.abort();
      observer.disconnect();
      clearInterval(timer);
      clearInterval(heartbeat);
      if (request != null) video.cancelVideoFrameCallback(request);
      original();
      surface?.remove();
      scaler?.close();
      if (reason) notify(reason);
    }

    function wait() {
      original();
      notify("waiting");
    }

    // Apply detail directly to the element when there is no enlargement,
    // or when covering it would obscure native controls or captions.
    function sharpen() {
      if (surface) surface.style.visibility = "hidden";
      if (filter) return;
      const svg = name => document.createElementNS("http://www.w3.org/2000/svg", name);
      filter = svg("svg");
      filter.setAttribute("aria-hidden", "true");
      filter.style.cssText = "position:absolute;width:0;height:0;pointer-events:none";
      const def = svg("filter");
      def.id = "odf-" + token;
      def.setAttribute("color-interpolation-filters", "sRGB");
      const kernel = svg("feConvolveMatrix");
      kernel.setAttribute("order", "3");
      kernel.setAttribute("kernelMatrix", "0 -1 0 -1 14 -1 0 -1 0");
      kernel.setAttribute("divisor", "10");
      kernel.setAttribute("preserveAlpha", "true");
      def.append(kernel);
      // Mark only this node for the worker's document-scoped rule.
      filter.append(def);
      document.body.append(filter);
      video.setAttribute(marker, "");
      if (!getComputedStyle(video).filter.includes(def.id)) return stop("blocked");
      notify("detail");
    }

    // A sibling canvas cannot inherit clipping or other effects on the
    // video itself. Keep those players in the element's own rendering path.
    function rectangular(style) {
      return style.objectFit === "contain" && style.objectPosition === "50% 50%" &&
        style.transform === "none" && style.rotate === "none" && style.scale === "none" &&
        style.translate === "none" && style.opacity === "1" && style.mixBlendMode === "normal" &&
        style.clip === "auto" && style.clipPath === "none" && style.maskImage === "none" &&
        style.borderRadius === "0px" && style.padding === "0px" && style.borderWidth === "0px";
    }

    function place(rect, style) {
      if (!surface) {
        surface = document.createElement("span");
        surface.setAttribute("aria-hidden", "true");
        surface.style.cssText = "all:initial;position:absolute;display:block;visibility:hidden;pointer-events:none;contain:strict";
        const canvas = document.createElement("canvas");
        canvas.style.cssText = "display:block;width:100%;height:100%;object-fit:contain";
        surface.attachShadow({mode:"closed"}).append(canvas);
        video.after(surface);
        scaler = createScaler(canvas);
        if (!scaler) { gpuUnavailable = true; return false; }
        listen(canvas, "webglcontextlost", () => stop("blocked"));
      }
      if (!surface.isConnected || video.parentNode !== surface.parentNode) return false;
      const layout = {left:video.offsetLeft+"px", top:video.offsetTop+"px",
        width:video.offsetWidth+"px", height:video.offsetHeight+"px", zIndex:style.zIndex};
      for (const [key,value] of Object.entries(layout)) {
        if (surface.style[key] !== value) surface.style[key] = value;
      }
      const actual = surface.getBoundingClientRect();
      return ["left","top","right","bottom"].every(edge => Math.abs(actual[edge]-rect[edge]) <= 1);
    }

    function samePage() {
      if (location.href === page.href) return true;
      const now = new URL(location.href);
      return route && now.origin === page.origin && playlist(now) === route;
    }

    function update(frame) {
      if (abort.signal.aborted) return;
      if (document.hidden || !samePage()) return stop("idle");
      if (!video.isConnected || video.ownerDocument !== document) return stop("reselect");
      if (unsupported(video)) return stop("blocked");
      const active = playing();
      if (active.length > 1) return stop("ambiguous");
      if (active.length === 1 && active[0] !== video) return stop("reselect");
      if (!active.length || video.seeking || video.readyState < 2 || !video.videoWidth) return wait();
      const rect = video.getBoundingClientRect();
      if (!unobstructed(video, rect)) return wait();

      const style = getComputedStyle(video);
      if (filter ? !filter.isConnected || !style.filter.includes(token) : style.filter !== "none") return stop("blocked");
      if (verifiedSource !== video.currentSrc) {
        if (!video.currentSrc) return wait();
        // Respect the browser's origin-clean test before either effect.
        // No changes to crossOrigin, source URLs or player credentials.
        const sample = document.createElement("canvas");
        sample.width = sample.height = 1;
        const context = sample.getContext("2d");
        context.drawImage(video, 0, 0, 1, 1);
        context.getImageData(0, 0, 1, 1);
        verifiedSource = video.currentSrc;
      }

      const width = video.videoWidth, height = video.videoHeight;
      const scale = Math.min(rect.width * devicePixelRatio / width, rect.height * devicePixelRatio / height, 2);
      if (scale <= 1 || gpuUnavailable || video.controls || document.fullscreenElement === video ||
          Array.from(video.textTracks).some(track => track.mode === "showing") ||
          !rectangular(style) || !place(rect, style)) return sharpen();
      if (!frame) return;
      if (filter) original();
      if (!scaler.draw(video, Math.round(width * scale), Math.round(height * scale))) {
        gpuUnavailable = true;
        return sharpen();
      }
      if (surface.style.visibility !== "visible") surface.style.visibility = "visible";
      notify("scaling");
    }

    function refresh(frame = false) {
      try { update(frame); } catch { stop("blocked"); }
    }
    function draw() {
      refresh(true);
      if (!abort.signal.aborted) request = video.requestVideoFrameCallback(draw);
    }

    const observer = new MutationObserver(() => {
      if (!video.isConnected || video.ownerDocument !== document) return stop("reselect");
      if (filter) {
        for (const clone of document.querySelectorAll("video[" + marker + "]")) {
          if (clone !== video) clone.removeAttribute(marker);
        }
      }
    });
    port.onDisconnect.addListener(() => stop());
    port.onMessage.addListener(command => {
      if (command !== "start" || timer || abort.signal.aborted) return;
      listen(document, "visibilitychange", () => { if (document.hidden) stop("idle"); });
      listen(window, "pagehide", () => stop("idle"));
      listen(document, "freeze", () => stop("idle"));
      listen(video, "encrypted", () => stop("blocked"));
      listen(video, "enterpictureinpicture", () => stop("idle"));
      listen(video, "emptied", () => { verifiedSource = null; wait(); });
      listen(video, "pause", wait);
      listen(video, "seeking", wait);
      listen(video, "waiting", wait);
      listen(document, "fullscreenchange", () => refresh(true));
      if (window.navigation) listen(navigation, "currententrychange", () => refresh());
      observer.observe(document, {childList:true, subtree:true});
      timer = setInterval(refresh, 300);
      // Keep the MV3 worker alive only for the lifetime of this connection.
      heartbeat = setInterval(() => {
        try { port.postMessage("alive"); } catch { stop(); }
      }, 15000);
      draw();
    });
  }
})();
