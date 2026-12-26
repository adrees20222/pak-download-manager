const statusBadge = document.getElementById("statusBadge");
const stateConnected = document.getElementById("stateConnected");
const stateClosed = document.getElementById("stateClosed");
const stateMissing = document.getElementById("stateMissing");
const sendPageBtn = document.getElementById("sendPageBtn");
const openAppBtn = document.getElementById("openAppBtn");
const startAppBtn = document.getElementById("startAppBtn");
const autoCaptureToggle = document.getElementById("autoCaptureToggle");
const missingMsg = document.getElementById("missingMsg");
const pairBox = document.getElementById("pairBox");
const extIdText = document.getElementById("extIdText");
const copyExtIdBtn = document.getElementById("copyExtIdBtn");
const feedback = document.getElementById("feedback");

function showPanel(which) {
  stateConnected.classList.toggle("active", which === "connected");
  stateClosed.classList.toggle("active", which === "closed");
  stateMissing.classList.toggle("active", which === "missing");
}

function setFeedback(text, isError = false) {
  feedback.textContent = text || "";
  feedback.classList.toggle("error", Boolean(isError));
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
      "Unpacked extension detected. Copy your Extension ID below and paste it in PakDM → Extension Setup → Pair Extension ID.";
    extIdText.textContent = resp.extensionId || chrome.runtime.id || "";
    pairBox.style.display = "block";
    showPanel("missing");
    return;
  }

  statusBadge.textContent = "Not Installed";
  statusBadge.className = "badge err";
  pairBox.style.display = "none";
  missingMsg.textContent =
    "PakDM Desktop was not found on this PC. Install Pak Download Manager to connect this browser bridge.";
  showPanel("missing");
}

function refreshStatus() {
  statusBadge.textContent = "Checking...";
  statusBadge.className = "badge";
  chrome.runtime.sendMessage({ action: "getStatus" }, (resp) => {
    applyStatus(resp);
  });
}

sendPageBtn.addEventListener("click", () => {
  setFeedback("Sending active page link...");
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    const tab = tabs?.[0];
    if (!tab?.url) {
      setFeedback("No active page URL available on this tab.", true);
      return;
    }
    chrome.runtime.sendMessage({ action: "sendPageUrl", url: tab.url }, (resp) => {
      if (resp?.ok) {
        const idNote = resp.taskId ? ` (#${resp.taskId})` : "";
        setFeedback(`Sent to PakDM${idNote}.`);
      } else {
        setFeedback(resp?.message || "Failed to send link to PakDM.", true);
      }
    });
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

autoCaptureToggle.addEventListener("change", async () => {
  const wantEnabled = autoCaptureToggle.checked;
  setFeedback("");

  if (wantEnabled) {
    try {
      const granted = await chrome.permissions.request({
        permissions: ["downloads"]
      });
      if (!granted) {
        autoCaptureToggle.checked = false;
        setFeedback("Downloads permission is required for auto-capture.", true);
        return;
      }
    } catch (err) {
      autoCaptureToggle.checked = false;
      setFeedback("Could not request downloads permission.", true);
      return;
    }
  } else {
    try {
      await chrome.permissions.remove({ permissions: ["downloads"] });
    } catch (_) {}
  }

  chrome.runtime.sendMessage(
    { action: "setAutoCapture", enabled: wantEnabled },
    (resp) => {
      autoCaptureToggle.checked = Boolean(resp?.autoCaptureEnabled);
      setFeedback(
        autoCaptureToggle.checked
          ? "Auto-capture enabled."
          : "Auto-capture turned off (manual mode)."
      );
    }
  );
});

copyExtIdBtn.addEventListener("click", async () => {
  const id = extIdText.textContent.trim();
  if (!id) return;
  try {
    await navigator.clipboard.writeText(id);
    copyExtIdBtn.textContent = "Copied Extension ID!";
    setTimeout(() => {
      copyExtIdBtn.textContent = "Copy Extension ID for PakDM Setup";
    }, 1800);
  } catch (_) {}
});

refreshStatus();
