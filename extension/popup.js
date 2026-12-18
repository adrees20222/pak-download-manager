const toggle = document.getElementById("toggle");
const grab = document.getElementById("grab");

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
