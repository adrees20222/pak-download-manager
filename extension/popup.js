const toggle = document.getElementById("toggle");
const grab = document.getElementById("grab");
const grabLinks = document.getElementById("grabLinks");
const statusEl = document.getElementById("status");

fetch("http://127.0.0.1:41788/capture", { method: "OPTIONS" })
  .then(() => {
    statusEl.textContent = "Connected";
    statusEl.classList.remove("off");
  })
  .catch(() => {
    statusEl.textContent = "App Closed";
    statusEl.classList.add("off");
  });

chrome.storage.local.get({ captureEnabled: true }, (res) => {
  toggle.checked = res.captureEnabled;
});

toggle.addEventListener("change", () => {
  chrome.storage.local.set({ captureEnabled: toggle.checked });
});

grab.addEventListener("click", () => {
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    const tab = tabs[0];
    if (!tab?.url) return;
    chrome.runtime.sendMessage({ action: "downloadMedia", url: tab.url }, () => {
      window.close();
    });
  });
});

grabLinks.addEventListener("click", () => {
  chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
    const tab = tabs[0];
    if (!tab?.url) return;
    chrome.runtime.sendMessage({ action: "downloadMedia", url: tab.url }, () => {
      window.close();
    });
  });
});
