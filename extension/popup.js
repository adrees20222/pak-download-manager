const statusBadge = document.getElementById("statusBadge");
const stateConnected = document.getElementById("stateConnected");
const stateClosed = document.getElementById("stateClosed");
const stateMissing = document.getElementById("stateMissing");
const sendPageBtn = document.getElementById("sendPageBtn");
const openAppBtn = document.getElementById("openAppBtn");
const startAppBtn = document.getElementById("startAppBtn");
const autoCaptureToggle = document.getElementById("autoCaptureToggle");
const streamsBox = document.getElementById("streamsBox");
const streamsTitle = document.getElementById("streamsTitle");
const streamsEl = document.getElementById("streams");
const ytControlsBox = document.getElementById("ytControlsBox");
const missingMsg = document.getElementById("missingMsg");
const pairBox = document.getElementById("pairBox");
const extIdText = document.getElementById("extIdText");
const copyExtIdBtn = document.getElementById("copyExtIdBtn");
const feedback = document.getElementById("feedback");

// Hide YouTube placement controls only if site_adapters.js is absent from all content_scripts
const allContentScripts = (chrome.runtime.getManifest()?.content_scripts || []).flatMap(
  (cs) => cs.js || []
);
if (!allContentScripts.includes("site_adapters.js") && ytControlsBox) {
  ytControlsBox.style.display = "none";
}

function showPanel(which) {
  stateConnected.classList.toggle("active", which === "connected");
  stateClosed.classList.toggle("active", which === "closed");
  stateMissing.classList.toggle("active", which === "missing");
}

function setFeedback(text, isError = false) {
  feedback.textContent = text || "";
  feedback.classList.toggle("error", Boolean(isError));
}

function formatBytes(bytes) {
  if (!bytes || bytes <= 0) return "";
  if (bytes >= 1048576) return ` • ${(bytes / 1048576).toFixed(1)} MB`;
  if (bytes >= 1024) return ` • ${(bytes / 1024).toFixed(0)} KB`;
  return "";
}

function loadDetectedStreams() {
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    const tab = tabs?.[0];
    if (!tab?.id) return;
    chrome.runtime.sendMessage(
      { action: "getSniffedMedia", tabId: tab.id, pageUrl:tab.url || "" },
      (res) => {
        const items = res?.items || [];
        if (items.length === 0) {
          streamsBox.style.display = "none";
          return;
        }
        streamsBox.style.display = "block";
        streamsTitle.textContent = `Detected Media (${items.length})`;
        streamsEl.textContent = "";
        items.slice(0, 12).forEach((it) => {
          const row = document.createElement("div");
          row.className = "stream-row";
          const name = document.createElement("span");
          name.className = "stream-name";
          const kind = it.kindLabel || "Media";
          const qual = it.qualityLabel ? `${it.qualityLabel} • ` : "";
          const rawName =
            (it.url || "").split("/").pop().split("?")[0] || kind;
          const displayName = it.title ? it.title.slice(0, 48) : rawName;
          name.textContent = `[${qual}${kind}${formatBytes(it.size)}] ${displayName}`;
          name.title = it.url;
          const btn = document.createElement("button");
          btn.className = "dl-btn";
          btn.textContent = "Get";
          btn.onclick = () => {
            btn.disabled = true;
            btn.textContent = "...";
            chrome.runtime.sendMessage(
              {
                action: "downloadSniffed",
                item: it,
                pageTitle: it.title || tab.title || "",
                tabUrl: tab.url || "",
                source: "toolbar"
              },
              (r) => {
                btn.textContent = r?.ok ? "Sent" : "Retry";
                if (!r?.ok) {
                  btn.disabled = false;
                  setFeedback(r?.message || "Failed to send stream.", true);
                }
              }
            );
          };
          row.appendChild(name);
          row.appendChild(btn);
          streamsEl.appendChild(row);
        });
      }
    );
  });
}

function applyStatus(resp) {
  if (!resp) {
    statusBadge.textContent = "Unavailable";
    statusBadge.className = "badge err";
    showPanel("missing");
    return;
  }

  if (resp.ok && resp.status === "APP_RUNNING") {
    const ver = resp.appVersion ? ` v${resp.appVersion}` : "";
    statusBadge.textContent = `Connected${ver}`;
    statusBadge.className = "badge";
    autoCaptureToggle.checked = Boolean(resp.autoCaptureEnabled);
    showPanel("connected");
    loadDetectedStreams();
    return;
  }

  if (resp.status === "APP_NOT_RUNNING" || resp.errorCode === "APP_NOT_READY") {
    statusBadge.textContent = "Not Running";
    statusBadge.className = "badge warn";
    showPanel("closed");
    return;
  }

  if (resp.status === "HOST_FORBIDDEN" || resp.errorCode === "HOST_FORBIDDEN") {
    statusBadge.textContent = "Pair Needed";
    statusBadge.className = "badge warn";
    missingMsg.textContent =
      "Extension ID needs pairing. Copy ID below and paste into PakDM → Extension Setup → Pair.";
    extIdText.textContent = resp.extensionId || chrome.runtime.id || "";
    pairBox.style.display = "block";
    showPanel("missing");
    return;
  }

  statusBadge.textContent = "Not Installed";
  statusBadge.className = "badge err";
  pairBox.style.display = "none";
  missingMsg.textContent =
    "PakDM Desktop was not detected on this PC. Install Pak Download Manager to connect automatically.";
  showPanel("missing");
}

function refreshStatus() {
  statusBadge.textContent = "Checking...";
  statusBadge.className = "badge";
  chrome.runtime.sendMessage({ action: "getStatus" }, (resp) => {
    applyStatus(resp);
  });
}

chrome.storage.local.get({ ytButtonMode: "player" }, (res) => {
  const radio = document.querySelector(
    `input[name="ytMode"][value="${res.ytButtonMode || "player"}"]`
  );
  if (radio) radio.checked = true;
});

document.querySelectorAll('input[name="ytMode"]').forEach((el) => {
  el.addEventListener("change", () => {
    if (el.checked) {
      chrome.storage.local.set({ ytButtonMode: el.value });
    }
  });
});

sendPageBtn.addEventListener("click", () => {
  setFeedback("Opening PakDM Capture Popup...");
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    const tab = tabs?.[0];
    if (!tab?.url) {
      setFeedback("No active page URL available.", true);
      return;
    }
    chrome.runtime.sendMessage(
      { action: "downloadMedia", url: tab.url, tabUrl: tab.url, source: "toolbar" },
      (resp) => {
        if (resp?.ok) {
          window.close();
        } else {
          setFeedback(resp?.message || "Failed to send link to PakDM.", true);
        }
      }
    );
  });
});

openAppBtn.addEventListener("click", () => {
  chrome.runtime.sendMessage({ action: "openMain" }, (resp) => {
    if (resp?.ok) {
      window.close();
    } else {
      setFeedback(resp?.message || "Could not focus PakDM.", true);
    }
  });
});

startAppBtn.addEventListener("click", () => {
  startAppBtn.disabled = true;
  startAppBtn.textContent = "Starting PakDM...";
  setFeedback("");
  chrome.runtime.sendMessage({ action: "startApp" }, (resp) => {
    startAppBtn.disabled = false;
    startAppBtn.textContent = "Start PakDM Desktop";
    if (resp?.ok && (resp.status === "APP_STARTED" || resp.status === "APP_RUNNING")) {
      refreshStatus();
    } else {
      setFeedback(resp?.message || "Failed to start PakDM Desktop.", true);
    }
  });
});

autoCaptureToggle.addEventListener("change", () => {
  chrome.runtime.sendMessage(
    { action: "setAutoCapture", enabled: autoCaptureToggle.checked },
    (resp) => {
      autoCaptureToggle.checked = Boolean(resp?.autoCaptureEnabled);
      setFeedback(
        autoCaptureToggle.checked
          ? "Instant download capture enabled."
          : "Auto-capture paused."
      );
    }
  );
});

copyExtIdBtn.addEventListener("click", async () => {
  const id = extIdText.textContent.trim();
  if (!id) return;
  try {
    await navigator.clipboard.writeText(id);
    copyExtIdBtn.textContent = "Copied!";
    setTimeout(() => {
      copyExtIdBtn.textContent = "Copy Extension ID";
    }, 1800);
  } catch (_) {}
});

refreshStatus();
