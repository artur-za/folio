const imageMenu = "save-image-to-folio";
const pageMenu = "save-page-to-folio";
const host = "studio.folio.capture";
const protocols = ["https://*/*", "http://*/*"];
const activeCaptures = new Set();

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.create({
    id: imageMenu, title: "Сохранить изображение в Folio", contexts: ["image"],
    documentUrlPatterns: protocols, targetUrlPatterns: protocols
  });
  chrome.contextMenus.create({
    id: pageMenu, title: "Сохранить страницу в Folio", contexts: ["all"],
    documentUrlPatterns: protocols
  });
});

chrome.action.onClicked.addListener(savePage);
chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId === pageMenu) savePage(tab);
  if (info.menuItemId === imageMenu) saveImage(info, tab);
});

function webURL(value) {
  try {
    const url = new URL(value);
    if (["https:", "http:"].includes(url.protocol) && !url.username && !url.password) return url;
  } catch {
    // Embedded images can have a blob or data URL.
  }
  return null;
}

function saveImage(info, tab) {
  const image = webURL(info.srcUrl);
  if (tab?.id == null || !image) return;
  const capture = new URL("folio://save-image");
  capture.searchParams.set("image", image.href);
  const page = webURL(tab.url || info.pageUrl);
  if (page && page.href !== image.href) {
    capture.searchParams.set("page", page.href);
    if (tab.title) capture.searchParams.set("title", tab.title.slice(0, 1000));
  }
  chrome.tabs.update(tab.id, { url: capture.href.replaceAll("+", "%20") })
    .catch(() => badge(tab.id, "!", "Не удалось открыть Folio. Проверьте, что приложение установлено."));
}

// Runs in Chrome’s isolated world for the main frame only.
async function readMetadata() {
  const previousNotice = globalThis.folioCaptureNotice;
  if (previousNotice?.isConnected) {
    previousNotice.remove();
    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  }
  const clean = (text, max) => (text ?? "").replace(/\s+/gu, " ").trim().slice(0, max);
  const meta = selector => document.querySelector(selector)?.content;
  const rawKeywords = document.querySelectorAll('meta[name="keywords" i],meta[property="article:tag" i]');
  const keywords = Array.from(rawKeywords).flatMap(node => node.content.split(/[,;，]/u));
  const canonical = document.querySelector('link[rel~="canonical" i]')?.href;
  let canonicalURL = null;
  try {
    const parsed = new URL(canonical);
    if (["https:", "http:"].includes(parsed.protocol) && !parsed.username && !parsed.password) canonicalURL = parsed.href;
  } catch {
    // Canonical references are optional.
  }
  return {
    url: location.href,
    title: clean(document.title || meta('meta[property="og:title" i]'), 1000),
    description: clean(meta('meta[name="description" i]') || meta('meta[property="og:description" i]'), 4000),
    keywords: [...new Set(keywords.map(word => clean(word, 100)).filter(Boolean))].slice(0, 64),
    siteName: clean(meta('meta[property="og:site_name" i]') || location.hostname, 300),
    canonicalURL
  };
}

function watchTab(tab) {
  let changed = false;
  const activated = info => {
    if (info.windowId === tab.windowId && info.tabId !== tab.id) changed = true;
  };
  const updated = (id, info) => {
    if (id === tab.id && (info.status === "loading" || (info.url && info.url !== tab.url))) changed = true;
  };
  chrome.tabs.onActivated.addListener(activated);
  chrome.tabs.onUpdated.addListener(updated);
  return {
    async check() {
      const current = await chrome.tabs.get(tab.id).catch(() => null);
      if (changed || !current?.active || current.windowId !== tab.windowId || current.url !== tab.url ||
          (current.pendingUrl && current.pendingUrl !== tab.url)) {
        throw new Error("Вкладка изменилась во время съёмки. Откройте нужную страницу и сохраните её ещё раз.");
      }
    },
    stop() {
      chrome.tabs.onActivated.removeListener(activated);
      chrome.tabs.onUpdated.removeListener(updated);
    }
  };
}

async function offlineCopy(tabId) {
  try {
    const blob = await chrome.pageCapture.saveAsMHTML({ tabId });
    if (!blob?.size) return { reason: "Браузер не создал офлайн-копию." };
    if (blob.size > 24 * 1024 * 1024) return { reason: "Офлайн-копия больше 24 МБ." };
    const archive = await new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(reader.result.slice(reader.result.indexOf(",") + 1));
      reader.onerror = reject;
      reader.readAsDataURL(blob);
    });
    return { archive };
  } catch {
    return { reason: "Браузеру не удалось создать офлайн-копию." };
  }
}

async function sendToFolio(payload) {
  let response;
  try {
    response = await chrome.runtime.sendNativeMessage(host, payload);
  } catch {
    throw new Error("Не удалось связаться с Folio. Откройте Folio → Настройки → «Показать расширение», затем повторите сохранение.");
  }
  if (!response?.ok) throw new Error(response?.error || "Folio не подтвердила приём страницы.");
  return response;
}

async function savePage(tab) {
  if (tab?.id == null || activeCaptures.has(tab.id)) return;
  activeCaptures.add(tab.id);
  const guard = watchTab(tab);
  let documentId;
  let message;
  let status = "!";
  try {
    if (!webURL(tab.url)) throw new Error("Откройте веб-страницу по адресу HTTP или HTTPS.");
    await guard.check();
    await badge(tab.id, "…", "Сохраняем страницу в Folio…");
    const [frame] = await chrome.scripting.executeScript({ target: { tabId: tab.id }, func: readMetadata });
    if (frame?.result?.url !== tab.url) throw new Error("Адрес страницы изменился. Повторите сохранение.");
    documentId = frame.documentId;

    await guard.check();
    const screenshot = await chrome.tabs.captureVisibleTab(tab.windowId, { format: "jpeg", quality: 85 });
    await guard.check();
    if (!screenshot?.startsWith("data:image/jpeg;base64,") || screenshot.length > 16 * 1024 * 1024 + 23) {
      throw new Error("Не удалось сохранить снимок видимой области страницы в JPEG.");
    }

    const { archive, reason } = await offlineCopy(tab.id);
    // Also detects a reload to the same URL with a different document.
    const [verified] = await chrome.scripting.executeScript({
      target: { tabId: tab.id }, func: () => location.href
    });
    await guard.check();
    if (verified?.documentId !== documentId || verified?.result !== tab.url) {
      throw new Error("Документ изменился во время съёмки. Повторите сохранение.");
    }
    const result = await sendToFolio({ ...frame.result, version: 1, url: tab.url, screenshot, ...(archive && { archive }) });
    if (archive && result.archiveSaved) {
      status = "✓";
      message = "Folio приняла страницу, снимок и офлайн-копию.";
    } else {
      status = "JPG";
      message = "Folio приняла страницу и снимок. " + (reason || "Офлайн-копия не сохранена.");
    }
  } catch (error) {
    message = captureErrorMessage(error);
  } finally {
    guard.stop();
    activeCaptures.delete(tab.id);
  }
  await badge(tab.id, status, message);
  if (documentId) {
    await chrome.scripting.executeScript({
      target: { tabId: tab.id, documentIds: [documentId] },
      func: showNotice, args: [message, status === "!"]
    }).catch(() => {});
  }
}

function captureErrorMessage(error) {
  const text = error?.message || "";
  if (/MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND/i.test(text)) return "Браузер временно ограничил съёмку. Повторите через секунду.";
  if (/cannot access|permission|extensions gallery/i.test(text)) return "Браузер закрыл доступ к этой странице. Откройте обычную вкладку с сайтом.";
  return text || "Не удалось сохранить страницу в Folio.";
}

async function badge(tabId, text, title) {
  const color = text === "!" ? "#9c382b" : text === "JPG" ? "#855d16" : "#31614d";
  await Promise.all([
    chrome.action.setBadgeBackgroundColor({ tabId, color }),
    chrome.action.setBadgeText({ tabId, text }),
    chrome.action.setTitle({ tabId, title })
  ]).catch(() => {});
}

function showNotice(message, failed) {
  globalThis.folioCaptureNotice?.remove();
  const notice = document.createElement("div");
  globalThis.folioCaptureNotice = notice;
  notice.style.cssText = "all:initial!important;position:fixed!important;bottom:18px!important;right:18px!important;z-index:2147483647!important;pointer-events:none!important;";
  const bubble = document.createElement("div");
  bubble.style.cssText = "max-width:330px;padding:12px 16px;border-radius:12px;background:#232426;color:white;box-shadow:0 3px 16px #0005;font:14px/1.4 system-ui;text-align:start;";
  bubble.setAttribute("role", failed ? "alert" : "status");
  bubble.textContent = message;
  notice.attachShadow({ mode: "closed" }).append(bubble);
  document.documentElement.append(notice);
  setTimeout(() => notice.remove(), failed ? 12000 : 4500);
}
