# PakDM Companion — Browser Extension Privacy Policy & Permission Disclosure

**Last Updated:** December 2026  
**Extension Name:** PakDM Companion — Pak Download Manager Bridge  
**Purpose:** Single-purpose browser companion that connects browser file downloads and active HTML5 media handoffs to the locally installed Pak Download Manager (PakDM) desktop application.

---

## 1. Zero Remote Data Collection & Zero Tracking
- **No analytics, no telemetry, no remote servers:** PakDM Companion never transmits browsing history, visited URLs, cookies, or download metadata to any external or third-party server.
- **100% local communication only:** The extension communicates exclusively over Chrome/Edge/Firefox's authenticated **Native Messaging** channel (`com.pakdm.host`) to the PakDM Desktop application installed on the user's own computer.
- **Zero ad-blocking in the extension:** PakDM Companion does not bundle ad-blocking engines or remote executable scripts.

## 2. How Each Permission Is Used (Minimum Required Scope)

| Permission | Why It Is Needed | Data Handling |
|---|---|---|
| `nativeMessaging` | Connects silently to the locally installed PakDM Desktop host (`com.pakdm.host`) for download handoff and status checks. | Strictly local loopback/stdio IPC; zero external network access. |
| `downloads` | Intercepts supported browser file downloads when Auto-Capture is enabled, pauses them cleanly while awaiting durable desktop acceptance, and resumes them automatically if PakDM Desktop is closed or dismissed. | Only non-sensitive pending metadata (`downloadId`, `createdAt`, `requestId`) is stored briefly in `chrome.storage.local` for crash/restart recovery — URLs and cookies are NEVER persisted. |
| `contextMenus` | Adds "Download with PakDM" and "Download page media with PakDM" right-click actions. | Fires only on explicit user click. |
| `activeTab` & `tabs` | Reads the active tab URL when the user clicks the extension toolbar action or media button, and clears per-tab detected media entries when tabs navigate or close. | In-memory per-tab state only; never stored or transmitted remotely. |
| `webRequest` | Passively observes response headers (`Content-Type`, `Content-Disposition`, `Content-Length`) to list downloadable HTML5/HLS/DASH streams on the current tab. | Passive read-only listener; never modifies or blocks network traffic. |
| `cookies` | Reads scoped session cookies **strictly on demand at download handoff time** so authenticated user-authorized downloads (such as course portals or signed file hosts) succeed inside PakDM Desktop. | Passed locally over Native Messaging only for the specific download URL; never logged, never persisted by the extension, and never sent to third parties. |
| `storage` | Saves user preferences (`autoCaptureEnabled`, floating button position) and minimal non-sensitive pending capture recovery IDs. | Stored locally in `chrome.storage.local` only. |
| `alarms` | Runs lightweight watchdog recovery for pending captures and automatic reconnect after system sleep/wake or desktop restart. | Zero background polling of browsing activity. |

## 3. Store Edition vs. Desktop Scope Disclosure
- **Chrome/Edge Web Store (MV3)** and **Firefox AMO (MV2)** editions (`PakDM Companion`) contain **zero ad-blocking** and **zero remote executable code**; all extension scripts are bundled inside the signed store package, and the desktop app syncs only validated JSON capture settings.
- The extension operates strictly on user-initiated or user-enabled downloads and hands transfer execution to the locally installed PakDM Desktop application.

## 4. Contact & Source Transparency
- **Repository:** `https://github.com/adrees20222/pak-download-manager`
- **Maintainer:** Muhammad Adrees (`madreesdigipro`)
