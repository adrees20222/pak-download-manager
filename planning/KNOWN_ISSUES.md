# PakDM — Known issues aur aglay release ki planning

**Baseline** — [App v1.7.5](https://github.com/adrees20222/pak-download-manager/releases/tag/v1.7.5) (build 49, `dfe97b8`) aur Companion v1.7.6. Yeh `debug` branch par study aur planning ka record hai. Agli release ka version aur implementation abhi tay nahi hue.

| Priority | IDs | Kis cheez par focus hai |
|---|---|---|
| P0 | KI-01–07, KI-15 | Playlist failures, login ki hifazat, queue aur Chrome PDF ke do popups |
| P1 | KI-08–14 | Speed aur load ke experiments, retry, website data aur Windows signing |
| P2 | KI-16–21 | Asal browsers aur devices par tasdeeq, release record |

Har khula box ek masla, tajurba ya baqi jaanch hai. Har item ka **Check** batata hai ke usay band karne ke liye kya evidence chahiye. Naya observation aglay khaali ID se uski priority mein add karein. Purani IDs barqarar rakhein. [Pichlay plan](NEXT_RELEASE_PLAN.md) ke 16 numbers neeche archive mein hain.

## P0 — Pehle download aur account ka control theek rakhein

- [ ] **KI-01 · Sign-in aur verification ki wajah alag dikhana**
  - **Dekha gaya** — Ek Windows playlist mein 6 items ek hi message ke saath 0 B par failed thay. Ek alag item 73% par paused tha. [MediaFailure.parse](../lib/services/media_retry_policy.dart) sign-in, bot check aur verification ko ek hi label deta hai. Screenshot se IP block, rate limit ya har video ki asal wajah sabit nahi hoti.
  - **Maqsad** — Jahan evidence mile wahan sign-in, verification, session read error, 403, 429 aur unavailable ko alag samjhayen. Agar wajah unclear ho to andaza na lagayen.
  - **Check** — Har category aur mixed error ka sample chalayen. Pehli aur aakhri wajah samajh aaye, raw logs ya private links UI mein na aayen.

- [ ] **KI-02 · Verification aane par affected playlist rokna**
  - **Abhi** — [MediaBackoff](../lib/services/media_retry_policy.dart) kuch categories mein 3 failures ke baad aam tor par 15 seconds rukta hai. Waqt guzarne se zaroori verification poori nahi hoti. Agli entries bhi fail ho sakti hain.
  - **Maqsad** — Saaf verification demand par us playlist ki baqi entries ko `Waiting for verification` mein rakhein. Doosri websites aur user ke manually paused items ko na chherein. Rate limit ka wait alag rakhein.
  - **Check** — Verification ke baad user ki marzi se pehle ek authorized item retry ho. Kamyabi par baqi queue chale. Dobara challenge aaye to queue ruki rahe. Restart par progress aur manually paused state mehfooz ho.

- [ ] **KI-03 · Playlist ke liye Built-in Browser ka optional login**
  - **Abhi** — [Browser ke kuch direct downloads](../lib/widgets/browser_tab_view.dart) website ka session le sakte hain. [Playlist fetch aur batch](../lib/widgets/playlist_downloader_page.dart) mein sirf browser login karne se woh session attach nahi hota. Purane failed items bhi naya login khud nahi lete.
  - **Maqsad** — KI-04 ke baad sirf user ki ijazat se selected website, account aur playlist ke liye supported session use karne ka option study karein. Default OFF ho. Khud doosra profile na chunein. Login se access ya verification ki guarantee na dein.
  - **Check** — Guest, allow, decline, expired login, logout aur account change ko fetch, size check, download aur selected retry par alag test karein. Unsupported sign-in par saaf guidance mile.

- [ ] **KI-04 · Session cookies ki hifazat aur temporary files**
  - **Risk** — [buildNetscapeCookieFile](../lib/services/media_service.dart) header se domain dobara banata hai aur path `/` rakhta hai. Asal host aur path ki pabandi badal sakti hai. [Download worker](../lib/services/download_controller.dart) normal exit par temporary file delete karne ki koshish karta hai. Crash ka case alag check karna hai.
  - **Maqsad** — Session ka scope kabhi na barhe. Agar original pabandiyan preserve nahi ho saktin to credentials forward na karein. Cookies ko logs, history, queue export aur diagnostics se bahar rakhein. Temporary data minimum aur app-private rahe.
  - **Check** — Dummy session ke saath doosra host, redirect, restricted path, cancel, crash aur restart test karein. Sirf apni chhori hui temporary files clean hon. Active task aur doosre profiles safe rahein.

- [ ] **KI-05 · Playlist ki parallel setting ko general downloads se alag rakhna**
  - **Abhi** — [addDownloadsBatchDurable](../lib/services/download_controller.dart) mein `maxParallelOverride` global `maxParallelDownloads` ko badalta hai. Playlist mein `Parallel 1` lagane se aam files bhi mutasir ho sakti hain.
  - **Check** — General limit 3 aur playlist limit 1 rakhein. Direct Start, Add to Scheduler, failed save, do playlists aur restart par general preference 3 hi rahe. Playlist apni limit aur poori app ki overall limit dono ka khayal rakhe.

- [ ] **KI-06 · Adhoori details aur confirmed unavailable mein farq**
  - **Abhi** — [MediaService](../lib/services/media_service.dart) ke kuch playlist parsers title aur duration dono missing hon to item unavailable samajh lete hain. Fast scan ke waqt title milna bhi download access ki guarantee nahi.
  - **Check** — Missing metadata ko `Unknown` ya `Check failed` rakh kar dobara check karne dein. Private, deleted, blocked aur login-required ki asal state bachayen. `Unselect Unavailable` valid ya sirf unverified entry ko ghalti se na hataye. Windows aur Android par selection count verify karein.

- [ ] **KI-07 · Playlist screen khulne ki tasdeeq ke baad popup band karna**
  - **Abhi** — [PopupWindowApp](../lib/widgets/popup_window_app.dart) mein `_sendRemoteAction` response status check nahi karta aur errors ignore karta hai. `_openInPlaylistDownloader` phir bhi popup band kar deta hai.
  - **Check** — [IPC server](../lib/services/ipc_server.dart) aur [main window](../lib/main.dart) se playlist request accept hone ki tasdeeq mile. Timeout, rejection ya app unavailable ho to URL safe rahe aur Retry nazar aaye. Late reply ya double click se do screens, do fetches ya duplicate task na bane.

- [ ] **KI-15 · Chrome PDF Viewer ke Download icon par Save As aur PakDM Capture dono khul jaate hain**

  **User ka confirmed scenario · P0** — Windows par PDF pehle Chrome ke apne viewer mein khuli. Upar Download icon dabane par Chrome ka `Save As` aur PakDM ka pehla `Capture / Details` dialog ek saath dikhay. Yeh Start ke baad wale progress popup se alag masla hai. Do files save hone ki tasdeeq nahi hui.

  **Mahaul** — Chrome 159.0.8154.113, installed Companion 1.7.6 (MV3), app baseline 1.7.5. Last-used profile mein `Ask where to save each file` explicitly set nahi mila. Us click ke waqt setting ki value aur events ki exact tarteeb abhi maloom nahi. Controlled live test baqi hai.

  **Chrome aur PakDM ke code mein kya mila**

  - Original PDF save karte waqt Chromium ka [PDF viewer](https://github.com/chromium/chromium/blob/main/components/pdf/browser/pdf_document_helper.cc#L587-L599) `SaveFrame` use karta hai. [SaveFrameWithHeaders](https://github.com/chromium/chromium/blob/main/content/browser/web_contents/web_contents_impl.cc#L7339) khud prompt maangta hai. Is liye Ask OFF par bhi Save As aa sakta hai.
  - [Chromium ka download flow](https://github.com/chromium/chromium/blob/main/chrome/browser/download/download_target_determiner.cc#L539-L552) eligible downloads par save location poochne se pehle extension ko filename ka jawab dene ka mauqa deta hai. [Chrome Downloads API](https://developer.chrome.com/docs/extensions/reference/api/downloads#event-onDeterminingFilename) mein asynchronous jawab ke liye listener `true` return karta hai aur `suggest()` ek martaba call karna hota hai.
  - [PakDM Companion](../extension/background.js#L934-L950) naam cache karke foran `suggest()` kar deta hai. [onCreated](../extension/background.js#L1017-L1079) transfer pause karta hai, magar is se Chrome ka Save As rukne ki tasdeeq nahi hoti. [Desktop](../lib/main.dart#L475-L511) Details kholta hai. Start aur queue save confirm hone par [extension](../extension/background.js#L794-L828) Chrome transfer cancel karti hai. Is darmiyan dono dialogs khul sakte hain.
  - **15 aur 90 seconds ka farq** — Inspected Chromium source mein [filename jawab ka default timeout 15 seconds](https://github.com/chromium/chromium/blob/main/chrome/browser/extensions/api/downloads/downloads_api.cc#L965-L966) hai. PakDM user ko Details par 90 seconds tak deta hai. Sirf `suggest()` ko Start tak rokne se Chrome pehle hi aage barh sakta hai.

  **IDM aur Mister Download Manager ka muqabla**

  Installed Chrome MV3 extensions ke `background.js` ka static review hua. Isi PDF par dono products ke live popups abhi verify nahi hue.

  - **IDM Integration Module 6.43.18** (lines 30, 52–55, 77) — Eligible transfer ko `onCreated` par pause karta hai. Filename callback ko pending rakh kar file type, URL, exclusions aur desktop ka faisla dekhta hai. Takeover par Chrome transfer cancel hota hai. Doosri surat mein filename ka jawab de kar browser ko resume karwata hai. [IDM ki integration aur bypass guide](https://www.internetdownloadmanager.com/support/starting.html)
  - **Mister Download Manager 0.6.1** (lines 3276–3344, 3503–3533) — Aam Chromium download par `onDeterminingFilename` mein rules check karke desktop ko file offer karta hai. App accept kare to browser transfer cancel karta hai. Refusal ya error par Chrome ko aage barhne deta hai. Iske native host ka apna 30-second timeout Chrome ki 15-second limit ko extend nahi karta.
  - **MDM ke do alag faislay** — [Also take files the browser would open](https://misterdownloadmanager.com/help/browser-integration.html) se eligible PDF preview se pehle hi capture ho sakti hai. PakDM mein preview barqarar rakhein. MDM ka `drop()` (lines 3422–3436) cancel ke dauran complete hui file ko bhi remove karne ki koshish kar sakta hai. PakDM ki [completed file aur history protection](../extension/background.js#L712-L737) barqarar rahe.

  **PakDM ke liye tajweez · pehle faisla karein ke file kaun sambhalega, phir user se Start poochein**

  1. Companion aur desktop dono ki support check karein. Filename ke waqt chhoti, limited wait mein PakDM se readiness poochein. Abhi Details na kholein. Browser bypass, excluded site, single-use link, aisi form jo dobara submit nahi honi chahiye, ya uncertain request browser ke paas rahe.
  2. Sirf safely repeat hone wali request par PakDM unique ID ke saath pending request ko restart ke liye mehfooz karne ki tasdeeq de. Yeh user ki download permission se alag hai. App unavailable, save failure, purana unsupported version ya deadline tak jawab na mile to browser ko foran continue karne dein. Late reply se PakDM popup na khule.
  3. Chrome ki deadline se pehle cancellation confirm hone par hi PakDM Details dikhaye. Filename callback har raste par ek hi baar resolve ho. Cancellation fail ho, browser complete kar chuka ho ya state unclear ho to doosra transfer na chalayein. Pending ID se status dobara check karein. Completed file aur history kabhi na mitayen.
  4. PakDM ke zimma lene ke baad Start par ek hi task queue mein save ho. Cancel par koi download shuru na ho. Chrome cancel hone ke baad app crash ya Details failure aaye to saved request se safe recovery dein. Browser ka cancelled transfer resume ho sakne ka andaza na lagayen.

  **Check · physical test aur pass hone ki shartein**

  - **A · Viewer pehle** — Chrome mein PDF khol kar toolbar Download icon dabayen. Ask OFF aur ON dono par foran Start, 15 seconds se zyada wait, Cancel aur 90-second expiry check karein. PakDM, IDM aur MDM ko alag alag enable karke isi test PDF par results likhein. Phir doosre manager ke saath coexistence check karein.
  - **B · Doosre raste** — Wohi PDF direct link, `Save link as`, `Download with PakDM`, bypass aur excluded site se check karein. PDF preview, ZIP aur EXE capture bhi verify karein. Chrome, Edge, Brave aur Firefox ke results alag likhein. Firefox ka download flow alag test karein.
  - **C · Recovery** — Slow ya band desktop, queue save failure, single-use link, browser restart, late reply aur cancel ke dauran complete hone wali chhoti file test karein. Browser ke paas rehne par PakDM popup na aaye. Global settings khud na badlein.
  - **Pass** — Ek click par zyada se zyada ek dialog. Start ke baad doosra progress popup na ho. Kamyab download par ek hi transfer aur ek final file ho. [Automated handoff tests](../test/extension_handoff_test.mjs) ke saath real browser mein version, click ka rasta, Ask setting, timing, dialogs ki tarteeb, final handler aur file count record karein. Koi limitation mile to exact case khula rakhein.

## P1 — Performance, recovery aur user ki settings

- [ ] **KI-08 · Ek waqt mein ek video ka benchmark**
  - [Playlist settings](../lib/models/playlist_session.dart) ka default 2 hai. Ek hi authorized playlist ko 1 aur 2 simultaneous videos ke saath compare karein. Internet speed limit, video quality, network aur fragment setting same rakhein.
  - **Check** — Total waqt, useful throughput, pehli video ka start time, failures aur retries record karein. Results se pehle default tabdeel na karein.

- [ ] **KI-09 · Har video ke parallel fragments ka load**
  - [Desktop worker](../lib/services/download_controller.dart) `-N 8` deta hai. [yt-dlp ka fragment option](https://github.com/yt-dlp/yt-dlp#download-options) eligible fragmented streams par lagta hai. Is se har video ke actual connections ya kisi 403 ki wajah tay nahi hoti.
  - **Check** — Same media aur fixed job count par 1, 2, 4 aur 8 fragments compare karein. Speed, retries, CPU aur final playback dekhein. General HTTP file settings independent rahein.

- [ ] **KI-10 · Size estimation ka background load kam karna**
  - [Playlist Downloader](../lib/widgets/playlist_downloader_page.dart) mein size ke liye 3 parallel checks chal sakte hain, chahe playlist limit 1 ho. Visible aur selected items ko pehle dekhne aur 1–2 checks ka experiment karein.
  - **Check** — List aur quality pehle dikhein. Quality badalne, cancel, page band karne ya verification hold par purana result apply na ho. Slow network par scrolling aur Start responsive rahein. Approximate aur unknown size wazeh hon.

- [ ] **KI-11 · Playlist mein jaan boojh kar repeat ki gayi video bachana**
  - [HTML parser](../lib/services/media_service.dart) mein `seen.add(vid)` ek hi video ID ki doosri position hata sakta hai. Parser ke ek hi entry ko dobara padhne aur playlist ki do asal positions mein farq karein.
  - **Check** — A → B → A mein dono A apne original numbers par milen. Skip option ON/OFF, selected range, Scheduler, restart aur retry par user ki choice rahe. Ek hi position ka dobara submit duplicate na banaye.

- [ ] **KI-12 · Retry Failed mein wajah ke mutabiq action**
  - [retryFailedItems](../lib/services/download_controller.dart) aur [retry policy](../lib/services/media_retry_policy.dart) ka behavior milayen. Temporary network failure par limited retry, expired link par ek authorized refresh, 429 par server ke wait ka ehtiram aur verification par KI-02 follow karein.
  - **Check** — Mixed queue mein All aur selected retry dono chalayen. Private/deleted videos automatic loop mein na jayen. User ke paused items, quality ceiling, saved progress aur first error safe rahein. Doosra progress popup na aaye.

- [ ] **KI-13 · Website login aur data clear karne ka control**
  - [Built-in Browser](../lib/widgets/browser_tab_view.dart) mein user ko samajh aaye ke kis site ka session use ho sakta hai, kaise disconnect karna hai aur website data kaise clear hoga. Saved login expire ho sakta hai.
  - **Check** — Windows aur Android par restart, site-specific logout, clear data aur account switch verify karein. Purana authorized cache reuse na ho. Doosri sites, downloads aur debug/release profiles alag rahein.

- [ ] **KI-14 · Windows publisher signing**
  - Review mein Windows installer ka Authenticode status `NotSigned` tha. Ed25519 update manifest aur Windows publisher identity alag checks hain. [Installer](../packaging/windows/pakdm_setup.iss) ke liye signing options, cost aur key protection evaluate karein.
  - **Check** — Signing adopt ho to final EXE par expected publisher, valid signature aur timestamp verify karein. Usi final file ke hashes aur update manifest milayen. Fresh Windows VM ka actual prompt record karein. SmartScreen warning hatne ki guarantee na dein.

## P2 — Asal istemal ki jaanch aur release record

Yeh checks [pichlay test record](NEXT_RELEASE_RESULTS.md) mein pending thay. Inhein current build par dobara dekhna hai. Automated test ka result aur physical observation alag likhein.

- [ ] **KI-16 · Social feed scroll aur Reel A → B**
  - **Check** — Chaaron browsers mein Facebook feed par A play karein, B tak scroll karein aur B ka button use karein. Separate Reel, same-page navigation, iframe aur multiple visible videos bhi dekhein.
  - **Expected** — [Player button](../extension/player_button.js), toolbar aur Details mein active post hi mile. Purani stream, homepage, partial chunks ya galat title na aaye. Ambiguous post par clear guidance mile. Authorized sample ka final playback verify karein.

- [ ] **KI-17 · Windows clean install, upgrade aur uninstall**
  - **Check** — Isolated VM mein fresh install aur purane per-user AppData install se Program Files upgrade karein. Standard user, doosre admin se elevation, Cancel, Standard aur Clean uninstall cover karein. UAC, license, startup entry, running processes aur chaar browser pairings dekhein.
  - **Expected** — Ek valid installation rahe. Standard settings/history bachaye. Clean sirf sahi profile ka PakDM data hataye. Dono modes mein downloaded files, custom folders, debug aur doosre users ka data safe rahe.

- [ ] **KI-18 · Android 12–14 par Share aur smoothness**
  - **Check** — Purane physical phone par cold/warm Share, slow A → B, Back, outside tap, Cancel, Start, playlist aur Scheduler chalayen. Pehle se do tabs aur ek active download khula rakhein.
  - **Expected** — Purana popup, blank screen ya second progress dialog na aaye. Sahi source app par wapsi, tabs, simple notification aur actual save folder verify karein. First usable Details ka waqt, RAM, scroll aur pehli Browser navigation par Shield readiness note karein.

- [ ] **KI-19 · Android 16 KiB page-size runtime**
  - Pichla physical benchmark 4 KiB device par tha. APK aur ELF alignment checks ke saath [16 KiB environment](https://developer.android.com/guide/practices/page-sizes) mein actual run bhi baqi hai.
  - **Check** — Device ya emulator ka page size pehle confirm karein. Compressed APK ka install, upgrade, cold launch, native library load, Rust download, pause/resume, Share aur Browser test karein. Native engine ki jagah fallback chale to usay alag report karein.

- [ ] **KI-20 · Bari playlist, interruption aur partial resume**
  - **Check** — Controlled media par complete, queued, failed aur paused entries mix karein. 50-item batch boundary, duplicate positions, selected quality, network loss, Pause All, immediate resume, restart, Scheduler aur explicit delete test karein. Windows par busy media tool update ka failure bhi check karein.
  - **Expected** — Resumable partial aur queue order safe rahein. Stale worker naya task na mitaye. Resume unsupported ho to restart se pehle wazeh batayen. 720p limit, source identity, output count aur playback verify karein. Failed tool update par purana working tool rahe.

- [ ] **KI-21 · Release ke baad checklist aur actual build ka milan**
  - [Pichla record](NEXT_RELEASE_RESULTS.md) compression default OFF aur release decision pending batata hai. Baseline v1.7.5 mein [Android build settings](../android/app/build.gradle.kts) compression default ON rakhti hain. Purane results ko unke tested build ke saath rakhein.
  - **Check** — Agle review mein actual app build, Companion version, tag, commit, packaging default, published downloads, hashes, signature status, README aur website milayen. Har result ke saath tested platform aur evidence dein. Baqi physical checks ko pending hi rakhein.

## Mazeed issues kaise note karein

Agla ID **KI-22** hai. Naye case mein app/extension version, platform, steps, expected aur actual behavior, kitni baar hua aur repeat hua ya sirf ek dafa dekha gaya, likhein. Pehle se maujood maslay par usi ID mein observation add karein. Agar sabab abhi maloom nahi to usay hypothesis rakhein.

Public repo mein private URLs, titles, account details, user paths, screenshots, cookies, tokens, raw logs ya signing keys shamil na karein. Redacted categories aur aggregate counts kaafi hain.

## Pichlay cycle ka archive

[Original v1.7.4 audit aur 16 points](https://github.com/adrees20222/pak-download-manager/blob/dfe97b8957512f6b8950fbe72d7d209d4edd24b3/planning/KNOWN_ISSUES.md) · [Implementation plan](NEXT_RELEASE_PLAN.md) · [Test record](NEXT_RELEASE_RESULTS.md)

<details>
<summary>v1.7.4 audit — purani numbering aur us waqt ke findings</summary>

Neeche ke 16 numbers purane plan ke liye hain. Unka baad ka status test record mein hai. Naye KI numbers upar wali list mein hain.

### PakDM — Release review and known issues

**Baseline** — [App v1.7.4](https://github.com/adrees20222/pak-download-manager/releases/tag/v1.7.4) (`f2351e1`, build 48) and Companion v1.7.5. The next app and extension targets are v1.7.5 and v1.7.6 respectively.

The [previous checklist](https://github.com/adrees20222/pak-download-manager/blob/85a69ab83745ec4800b5ed2182a4848ab066114a/planning/KNOWN_ISSUES.md) records the original roadmap items #01–#15 and early hypotheses.

#### What the release audit established

- All eight published SHA-256 digests matched the local release files. The Ed25519 manifest verified with the embedded public key. The five binaries matched their listed sizes and SHA-256 values. [Tag verification](https://github.com/adrees20222/pak-download-manager/actions/runs/53115366072) passed.
- All four APKs passed signature verification and 16 KiB ZIP alignment checks. The ARM64 signer matched v1.7.3. The three ABI sets in the universal APK each exported 25/25 expected FFI symbols and matched the split libraries. Both 64-bit ABIs passed the ELF alignment check. Runtime testing on a 16 KiB device remains open.
- The Windows installer is 15.45 MiB, down from 16.64 MiB. Its Authenticode status is `NotSigned`. The signed update manifest authenticates the download for the updater. Windows publisher signing is a separate decision.
- Chromium MV3 and Firefox MV2 ZIP hashes matched the submitted candidates. The four existing extension suites passed. The YouTube watch and Shorts adapters are present. Live playback and a correct handoff on every store/browser have not been established.
- The release includes the delayed Share sequence check, the Firefox debug ID fix, durable single-add handling, partial playlist save handling, cancellation rejection handling and the six-item media cap. The open work below covers cases outside those checks.

- **Public downloads for v1.7.4** — [7a0e26d](https://github.com/adrees20222/pak-download-manager/commit/7a0e26dc283e25f74966f1428f7c20b1597b9d3c) updated the [website](https://adrees20222.github.io/pak-download-manager/) and README, download sizes, structured data and sitemap. Verified all five download links on the live site and in the published README. The recorded walkthrough still uses its v1.7.3 asset. Repeat the link check for each release.

#### Fix first

- **01** · **Windows migration and uninstall** — Both the old per-user v1.7.3 executable and running Program Files v1.7.4 were present after upgrade. Browser host entries pointed to the new binaries. `CleanupLegacyAppDataUninstallEntry` removes a registration without verifying removal of old binaries. Retire only confirmed legacy install files after a successful migration. Preserve custom downloads, other profiles and rollback.
- **02** · **Windows cleanup scope** — `windows/runner/Runner.rc` and the live support directory use `com.pakdm\pak_download_manager`. The clean uninstall paths in `packaging/windows/pakdm_setup.iss` miss this queue directory. Never recursively wipe a shared support root containing debug/profile folders. Use owned paths and an exact executable allowlist. The current prefix match can include a sibling directory. Test Cancel, Standard, Clean, old autostart and elevation by a different account in a VM. `UsedUserAreasWarning=no` suppresses the warning while HKCU changes remain.

#### Playlist reliability · app v1.7.5

- **03** · **Unavailable selection** — `Unselect Unavailable` acts on scan results. A successful flat scan does not guarantee transfer access. `lib/widgets/playlist_downloader_page.dart` maps non-blocked states, including login-required, to available. Preserve restricted, unknown and check-failed states separately. Keep private/deleted items out of automatic retries. A generic unavailable response cannot establish a country or copyright restriction.
- **04** · **One playlist route** — The standalone Windows media popup can still inspect a full playlist and build a `media_playlist` payload with every entry's title and URL. This path omits availability and quality. Route full playlist requests to Playlist Downloader for selection. Keep single videos from watch links with a list parameter as single videos. Compare extension, manual add and Share with the same fixture.
- **05** · **Cookie copy and HTTP 403** — In `download_launch_policy.dart`, the first existing browser DB wins. Existence does not establish readability, the intended profile or permission to use a session. `download_controller.dart` keeps the final stderr line and may hide the original failure. Separate the first error from the fallback result. Use only a user-selected authorized session. Skip an unreadable source for the batch and avoid silently switching accounts. See [yt-dlp issue 7271](https://github.com/yt-dlp/yt-dlp/issues/7271).
- **06** · **Bounded retries** — Without a JS runtime the first attempt and retry can choose the same client. Treat 403, 429, transient network failure, explicit verification and unavailable content separately. Refresh stale authorized metadata once where appropriate. Respect server backoff, require user action for verification, and pause repeated failures from the same host. Compare 2/4/8 fragments with one and two jobs on controlled media. [yt-dlp -N](https://github.com/yt-dlp/yt-dlp#download-options) controls eligible fragmented streams. It does not prove the cause of a 403.
- **07** · **Quality and partial saves** — The generic format fallback in `_startYtDlpDownload` can discard a selected height ceiling. Keep 720p at or below 720p unless the user explicitly changes it. Replace timestamp-only batch keys and URL-only success tracking with stable session, entry and format identities. Test 50 saved + 5 failed, repeated URLs, restart, Retry Failed and Scheduler. Distinguish save failures from later transfer failures.
- **08** · **Pause and resume** — The worker's unconditional staging cleanup in `finally` can remove paused partials, even though startup cleanup protects live tasks. An old worker must not remove a newer worker's process handle or staging folder. Test pause, immediate resume, restart and explicit delete with a controlled large transfer.
- **09** · **Media tool update** — `MediaService.installOrUpdateYtDlp` replaces the existing executable after an HTTP 200 without verifying the artifact. Verify an authenticated upstream release and preserve the last working binary on interruption, failed validation or replacement failure.

#### Social capture · Companion v1.7.6 and app v1.7.5

- **10** · **Active post** — A simulated Facebook feed with a blob player sent the homepage with zero candidates and an earlier frame's stream with one stale candidate. A separate Reel sent its own URL. Bind candidates to the active video, frame, document and post before choosing one. Resolve the enclosing card's permalink only when unambiguous. Keep meaningful identifiers and preserve original signed stream URLs. Verify Facebook, X and Reddit separately. Regression-test existing Instagram and TikTok adapters.
- **11** · **App-only fallback** — Reject a bare feed as a video in standalone `PopupWindowApp`, manual add and Share. Explain how to open the specific post. Keep ordinary web browsing and dedicated playlist links working.
- **12** · **Media choices** — Same-path quality query variants survive deduplication but can render with identical blank quality labels. A URL-only page hook can reintroduce an MP4 rejected by response range checks. Reconcile response metadata before showing candidates. Prefer 1–4 meaningful choices for the active video. Test direct, signed, ranged, HLS and genuine standalone TS playback.
- **13** · **Handoff and recovery** — Rejected cancellation now preserves history. If the post-cancel lookup fails, the helper can still report success and request erase. Require a confirmed terminal state before cleanup. Verify one owner per transfer with Save As on/off, browser restart, 89/91-second decisions, other download managers, user bypass and non-replayable transfers. Test actual Firefox debug pairing and Chrome, Edge and Brave independently.
- **14** · **Recovery after a save error** — In `main.dart`, a storage failure sets the capture to `ERROR`, while the popup remains open and the extension can resume the browser. A repeated submit requires `PENDING_CAPTURE`. Offer a valid retry while PakDM retains ownership or disable the stale action once ownership returns to the browser. Test with an unwritable queue and a delayed response.

#### Size and performance experiments

- **15** · **Android compression** — ARM64 fell from 40.93 to 34.73 MiB and universal from 110.69 to 94.36 MiB. Recompressing only the current native payloads in memory suggests about 18.34 and 46.31 MiB respectively. These are estimates. Compare identical optimized builds with and without `useLegacyPackaging`. Measure install/update, storage, cold and warm Share, RAM, smoothness and [16 KiB compatibility](https://developer.android.com/guide/practices/page-sizes) on older and modern devices before changing defaults.
- **16** · **Follow-up checks** — Retest delayed Share A → B, open tabs, flat folder preview vs actual destination, custom and playlist paths, and first navigation with Shield. Display quality before slow social size probes finish. Measure idle CPU and list rebuilds instead of equating fewer FFI calls with battery savings.

#### Guardrails

- Keep Firefox MV2 and Chromium MV3 separate. Sync validated Protocol v3 settings only. Keep executable extension code bundled.
- Preserve Rust unwind behavior across FFI. Prefer stability and smoothness over a smaller APK.
- Never publish private URLs, local user paths, screenshots, cookies, tokens or signing keys. Record only redacted failure categories and aggregate counts.

</details>
