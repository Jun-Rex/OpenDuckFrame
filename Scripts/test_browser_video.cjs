/* Test the unpacked extension in a disposable profile with a real toolbar gesture.
 * Requires Node, Playwright, pngjs, FFmpeg and Chrome for Testing or Edge.
 * Run from the repository root. No sites, installed extensions or user data needed. */
const assert = require("node:assert/strict");
const {execFileSync} = require("node:child_process");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const {chromium} = require("playwright");
const {PNG} = require("pngjs");

const extension = path.resolve(process.env.ODF_EXTENSION || "Apps/Browser");
const manifest = JSON.parse(fs.readFileSync(path.join(extension, "manifest.json")));
assert.deepEqual(manifest.permissions.sort(), ["activeTab","scripting"]);
assert(!manifest.host_permissions && !manifest.content_scripts && !manifest.optional_permissions);
const title = "<!doctype html><title>Same title</title>";
const player = title + `
<style>
body {margin:0;background:#762637}
#stage {position:relative;margin:20px;width:640px;height:360px;background:black}
#stage:fullscreen {margin:0;width:100%;height:100%}
video {display:block;width:100%;height:100%;object-fit:contain}
#caption {position:absolute;left:10px;bottom:10px;z-index:3;background:white;width:65px;height:12px}
</style>
<div id="stage"><video muted autoplay loop playsinline src="/one.mp4"></video><div id="caption"></div></div>
<button onclick="document.querySelector('#stage').requestFullscreen()">Player</button>
<button onclick="document.querySelector('video').requestFullscreen()">Video</button>`;

function movies(dir) {
  const media = {};
  for (const [key, color] of [["one","green"],["two","blue"]]) {
    const out = path.join(dir, key + ".mp4");
    execFileSync("ffmpeg", ["-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
      "color=c=" + color + ":s=320x180:r=24:d=8", "-vf",
      "drawbox=x=30:y=28:w=80:h=38:color=gray:t=fill,drawbox=x=45:y=28:w=2:h=38:color=white:t=fill",
      "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart", out]);
    media["/" + key + ".mp4"] = fs.readFileSync(out);
  }
  return media;
}

async function serve(media) {
  const server = http.createServer((req, res) => {
    const bytes = media[req.url];
    if (Buffer.isBuffer(bytes)) {
      res.writeHead(200, {"Content-Type":"video/mp4", "Content-Length":bytes.length});
      res.end(bytes);
    } else {
      res.writeHead(200, {"Content-Type":"text/html"});
      res.end(req.url === "/plain" ? title + "Plain" : player);
    }
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  return {server, url:"http://127.0.0.1:" + server.address().port};
}

function compare(a, b, width = 640, height = 360) {
  let edge = 0, outside = 0;
  for (let y = 0; y < a.height; ++y) {
    for (let x = 0; x < a.width; ++x) {
      const i = 4 * (y*a.width + x);
      const delta = Math.max(...[0,1,2].map(c => Math.abs(a.data[i+c] - b.data[i+c])));
      if (delta < 3) continue;
      if (x >= 40 && x < 250 && y >= 40 && y < 162) edge++;
      if (x < 20 || x >= 20+width || y < 20 || y >= 20+height ||
          (x >= 30 && x < 95 && y >= height-2 && y < height+10)) outside++;
    }
  }
  assert.equal(outside, 0, "Pixels outside video or in caption changed");
  return edge;
}

async function test(context, local, other) {
  const p = context.pages()[0] || await context.newPage();
  p.setDefaultTimeout(6000);
  p.on("pageerror", error => console.error("Test page", error.message));
  const worker = context.serviceWorkers()[0] || await context.waitForEvent("serviceworker", {timeout:8000});
  const id = new URL(worker.url()).hostname;
  assert.equal(await worker.evaluate(() => chrome.runtime.getManifest().version), manifest.version);
  const devtools = await context.browser().newBrowserCDPSession();
  const tabId = await worker.evaluate(async () => (await chrome.tabs.query({active:true,currentWindow:true}))[0].id);
  const badge = () => worker.evaluate(tabId => chrome.action.getBadgeText({tabId}), tabId);
  const ready = () => p.waitForFunction(() => {
    const v = document.querySelector("video");
    return v && !v.paused && v.readyState >= 2 && v.currentTime > 0;
  }, null, {timeout:5000});
  const clean = () => p.waitForFunction(() =>
    !document.querySelector("span[aria-hidden],filter[id^=odf-]") &&
    [...document.querySelectorAll("video")].every(v => !getComputedStyle(v).filter.includes("odf-")), null, {timeout:3000});
  const shot = async label => {
    const name = process.env.ODF_TEST_OUTPUT;
    return PNG.sync.read(await p.screenshot({path:name && name + "-" + label + ".png"}));
  };
  async function click() {
    const {targetInfos} = await devtools.send("Target.getTargets", {filter:[{type:"tab"}]});
    const target = targetInfos.find(t => t.url === p.url());
    assert(target, "Missing foreground test tab");
    await devtools.send("Extensions.triggerAction", {id, targetId:target.targetId});
  }
  async function expect(label, expected) {
    const until = Date.now()+4500;
    let actual;
    do {
      actual = await badge();
      if (actual === expected) break;
      await p.waitForTimeout(40);
    } while (Date.now() < until);
    assert.equal(actual, expected, label);
    if (!["HD","ON","…"].includes(expected)) await clean();
    console.log("PASS", label);
  }
  async function open() {
    await p.goto(local + "/watch");
    await ready();
    await clean();
  }

  const cover = () => p.evaluate(() => {
    const shield = document.createElement("div");
    shield.id = "cover";
    shield.style.cssText = "position:fixed;inset:0;z-index:5;background:red";
    document.body.append(shield);
  });
  const uncover = () => p.evaluate(() => document.querySelector("#cover").remove());

  await open();
  await expect("opt-in only", "");
  await cover();
  await click();
  await expect("no initial selection through a cover", "?");
  await uncover();
  await p.waitForTimeout(350);
  await expect("uncovering cannot grant selection", "?");
  const before = await shot("original");
  await click();
  await expect("upscale", "HD");
  const enhanced = await shot("enhanced");
  const changed = compare(before, enhanced);
  assert(changed > 100, "Upscaling did not change the test edges");
  console.log("Edge pixels changed", changed, "outside and caption", 0);
  await click();
  await expect("explicit stop", "");
  assert.equal(compare(before, await shot("restored")), 0);
  await click();
  await expect("restart", "HD");
  await cover();
  await expect("covered player suspends", "…");
  await uncover();
  await expect("uncovered player", "HD");
  await p.evaluate(() => document.querySelector("video").pause());
  await expect("pause", "…");
  await p.evaluate(() => document.querySelector("video").play());
  await expect("resume", "HD");
  await p.evaluate(() => {
    const video = document.querySelector("video");
    video.src = "/two.mp4";
    return video.play();
  });
  await ready();
  await expect("same element, new episode", "HD");
  const blue = await shot("episode");
  assert(blue.data[(blue.width*200+320)*4+2] > 200, "Stale previous episode");
  await p.evaluate(() => document.querySelector("#stage").style.cssText = "width:480px;height:270px");
  await p.waitForFunction(() => document.querySelector("span")?.offsetWidth === 480);
  await expect("resize", "HD");
  await p.bringToFront();
  // Edge can reject fullscreen with "not granted" just after a toolbar action.
  await p.waitForTimeout(4300);
  await p.getByText("Player", {exact:true}).click();
  await p.waitForFunction(() => document.fullscreenElement?.id === "stage" &&
    document.querySelector("span")?.offsetWidth === innerWidth);
  await expect("player fullscreen", "HD");
  await p.evaluate(() => document.exitFullscreen());
  await p.waitForTimeout(1300);
  await p.getByText("Video", {exact:true}).click();
  await p.waitForFunction(() => document.fullscreenElement?.tagName === "VIDEO");
  await expect("video fullscreen", "ON");
  await p.evaluate(() => document.exitFullscreen());
  await expect("exit fullscreen", "HD");
  await p.evaluate(() => { document.querySelector("video").controls = true; });
  await expect("native controls", "ON");
  assert(await p.locator("video").evaluate(v => v.controls && v.muted && !v.paused));
  await p.evaluate(() => { document.querySelector("video").controls = false; });
  await expect("return to player controls", "HD");
  await p.evaluate(() => document.querySelector("video").replaceWith(document.querySelector("video").cloneNode(true)));
  await ready();
  await expect("new player requires confirmation", "?");
  await click();
  await expect("reselect", "HD");
  await p.evaluate(() => history.pushState(null, "", "/plain"));
  await expect("same-document departure", "");

  await open();
  await click();
  await expect("start before switching tabs", "HD");
  const second = await context.newPage();
  await second.goto(local + "/plain");
  await second.bringToFront();
  assert.equal(await second.title(), await p.title());
  await expect("switch to same-title tab", "");
  assert.equal(await second.locator("video,canvas,span,filter").count(), 0);
  await second.close();
  await p.bringToFront();
  await expect("no auto-restart on return", "");
  await click();
  await expect("reselect after returning", "HD");
  await p.reload();
  await ready();
  await expect("same URL, different document", "");
  await click();
  await expect("before leaving page", "HD");
  await p.goto(local + "/plain");
  await expect("new document", "");
  await p.goBack();
  await ready();
  await expect("history return stays off", "");

  const addPlayer = () => p.evaluate(() => {
    const other = document.querySelector("video").cloneNode(true);
    other.style.cssText = "width:120px;height:72px";
    document.body.append(other);
    return other.play();
  });
  await click();
  await expect("one player", "HD");
  await addPlayer();
  await expect("second player starts", "2+");
  await click();
  await expect("ambiguous at selection", "2+");
  assert.match(await worker.evaluate(tabId => chrome.action.getTitle({tabId}), tabId), /pause|暂停/i);
  await open();
  await click();
  await expect("before player handoff", "HD");
  await p.evaluate(() => document.querySelector("video").pause());
  await addPlayer();
  await expect("one new player, old node retained", "?");
  assert.match(await worker.evaluate(tabId => chrome.action.getTitle({tabId}), tabId), /changed|更换/);
  await open();
  await click();
  await expect("before encrypted event", "HD");
  await p.evaluate(() => document.querySelector("video").dispatchEvent(new Event("encrypted")));
  await expect("encrypted event stops", "!");
  await open();
  await click();
  await expect("before cross-origin change", "HD");
  await p.evaluate(src => {
    const v = document.querySelector("video");
    v.src = src;
    return v.play();
  }, other + "/two.mp4");
  await ready();
  await expect("origin change without CORS grant", "!");
  await open();
  await p.evaluate(() => document.querySelector("#stage").style.cssText = "width:320px;height:180px");
  const unscaled = await shot("native-size");
  await click();
  await expect("native-size detail", "ON");
  const detail = compare(unscaled, await shot("detail"), 320, 180);
  assert(detail > 30, "Detail filter has no visible effect");
  console.log("Detail pixels changed", detail);
  await click();
  await expect("restore detail", "");
  assert.equal(compare(unscaled, await shot("detail-off"), 320, 180), 0);
  await click();
  await expect("detail before node replacement", "ON");
  await p.evaluate(() => {
    const old = document.querySelector("video");
    old.replaceWith(old.cloneNode(true));
  });
  await ready();
  await expect("replacement never inherits filter", "?");
  assert(!(await p.locator("video").evaluate(v => v.getAttributeNames().some(s => s.startsWith("data-odf-")))));
  await open();
  await p.locator("video").evaluate(v => { v.style.clipPath = "inset(0 20%)"; });
  const clipped = await shot("clipped");
  await click();
  await expect("clipped player stays in element", "ON");
  const clippedActive = await shot("clipped-active");
  const pixel = (png,x,y) => png.data.subarray(4*(png.width*y+x), 4*(png.width*y+x+1));
  assert.deepEqual(pixel(clippedActive,40,200), pixel(clipped,40,200), "Leaked clipped video");
  await p.locator("video").evaluate(v => { v.style.filter = "blur(10px)"; });
  await expect("site filter added during playback", "!");
  assert.equal(await p.locator("video").evaluate(v => getComputedStyle(v).filter), "blur(10px)");
  await open();
  await p.addStyleTag({content:"@layer site { video.blurred { filter:blur(10px) } }"});
  await p.locator("video").evaluate(v => { v.style.borderRadius = "20px"; });
  await click();
  await expect("rounded player stays in element", "ON");
  await p.locator("video").evaluate(v => v.classList.add("blurred"));
  await expect("existing CSS layer can enable blur", "!");
  assert.equal(await p.locator("video").evaluate(v => getComputedStyle(v).filter), "blur(10px)");
  await open();
  await p.evaluate(() => {
    document.querySelector("video").controls = true;
    window.siteSheet = document.styleSheets[0];
  });
  await click();
  await expect("before CSSOM edit", "ON");
  assert(await p.evaluate(() => {
    const first = document.styleSheets[0];
    first.insertRule("video.blurred { filter: blur(10px) }");
    document.querySelector("video").classList.add("blurred");
    return first === window.siteSheet;
  }));
  await expect("site retains its own stylesheet", "!");
  assert.equal(await p.locator("video").evaluate(v => getComputedStyle(v).filter), "blur(10px)");
  await open();
  await p.evaluate(() => {
    const v = document.querySelector("video");
    v.style.filter = "brightness(0.65)";
  });
  await click();
  await expect("existing site filter preserved", "!");
  assert.equal(await p.locator("video").evaluate(v => v.style.filter), "brightness(0.65)");
  await open();
  await click();
  await click();
  await expect("cancel during activation", "");
  await p.waitForTimeout(350);
  await expect("late messages cannot restart", "");
  await p.evaluate(() => {
    const canvas = document.createElement("canvas");
    const video = document.querySelector("video");
    video.srcObject = canvas.captureStream(1);
    canvas.getContext("2d").fillRect(0,0,100,100);
    return video.play();
  });
  await click();
  await expect("live MediaStream refused", "!");
  await p.goto(local + "/plain");
  await click();
  await expect("plain page", "?");
  await p.evaluate(src => {
    const iframe = document.createElement("iframe");
    iframe.src = src;
    document.body.append(iframe);
  }, other + "/watch");
  await p.frameLocator("iframe").locator("video").waitFor();
  await click();
  await expect("no descent into embedded frames", "?");
}

async function main() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "odf-browser-"));
  let local, other, context;
  try {
    const media = movies(dir);
    local = await serve(media);
    other = await serve(media);
    context = await chromium.launchPersistentContext("", {
      executablePath:process.env.ODF_TEST_BROWSER || chromium.executablePath(),
      headless:process.env.ODF_HEADED !== "1", viewport:{width:960,height:540},
      args:["--load-extension="+extension, "--disable-extensions-except="+extension,
        "--no-first-run", "--mute-audio", "--disable-background-networking", "--disable-sync",
        "--disable-features=msEdgeFirstRunExperience,msEdgeFirstRunExperienceEnabled,msEdgeWelcomePage"]
    });
    console.log("Browser", context.browser().version(), "extension", manifest.version);
    await test(context, local.url, other.url);
  } finally {
    await context?.close();
    local?.server.close();
    other?.server.close();
    fs.rmSync(dir, {recursive:true,force:true});
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
