# PakDM — Known issues aur aglay release ki planning

**Baseline** — [App v1.7.5](https://github.com/adrees20222/pak-download-manager/releases/tag/v1.7.5) (build 49, `dfe97b8`) aur Companion v1.7.6. Yeh `debug` branch par study aur planning ka record hai. Agli release ka version aur implementation abhi tay nahi hue.

**Is cycle ka maqsad** — Jo kaam PakDM aaj karta hai usay kam wait, kam failures aur kam CPU/RAM ke saath poora karna hai. Existing Details, Playlist Downloader, Downloads, Browser aur Scheduler hi use hon. Naya converter, preset, popup, browser engine, bundled tool ya hamesha chalne wali service is plan ka hissa nahi. DVDVideoSoft ki study se mile ideas ko PakDM ke apne results se parakhna hai.

| Priority | IDs | Kis cheez par focus hai |
|---|---|---|
| P0 · 13 | KI-01–07, KI-12, KI-15, KI-20, KI-22–23, KI-27 | Access aur recovery, Built-in Browser Windows WebView2, mukammal playlist, sahi quality, partial files aur browser ka ek hi dialog |
| P1 · 15 | KI-08–11, KI-13–14, KI-16, KI-18, KI-24–26, KI-28–31 | Speed, cache, processing, Share, social media capture, first-time Adblock guide, customizable columns, direct file drag/share aur top-first queue order |
| P2 · 3 | KI-17, KI-19, KI-21 | Windows install, Android compatibility aur release record |

**31 khule items** — KI-01 se KI-21 ki pehchan barqarar hai. KI-22 se KI-31 alag natijon aur UX improvements ki jaanch hain. Neeche har maslay ka sirf ek checkbox hai. Purane 16 numbers [pichlay plan](NEXT_RELEASE_PLAN.md) ke hain. Workflow tajweez hai aur **Check** usay band karne ke liye darkaar saboot hai. Koi naya benchmark ya fix is note mein pass qarar nahi diya gaya.

## Kaam ki tarteeb

Priority batati hai ke ghalti ka asar kitna hai. Neeche development ki tarteeb hai. [Existing safeguards](ARCHITECTURE_DECISIONS.md) aur [test guide](TESTS.md) barqarar rahenge.

1. **Abhi sirf planning** — Code review aur issue notes. Development ki ijazat abhi baqi hai.
2. **Pehli approval ke baad poori development** — Sirf `debug` par Phase 0–9 ka development aur zaroori regression cases tayyar karein. Beech mein build, automated suite, physical test ya benchmark na chalayen. Har phase ka status alag likhein. Development mukammal hone par baqi kaam aur untested cases ki report dein, phir ruk jaayen.
3. **Testing ke liye alag ijazat** — Purane baseline aur naye candidate ko alag profiles mein compare karein. Pehle automated suites, phir installed Windows, asli browsers aur connected Android. Har item par Pass, Fail, Blocked ya Pending aur wajah record karein. Baaqi manual checks ke liye steps aur expected result dein. Sirf development se checkbox band nahi hoga.
4. **Release alag faisla hai** — Is plan se `main`, public app, store submissions, signing ya publish ki ijazat nahi milti.

| Phase | Kaam | Development ka maqsad aur baad ki jaanch |
|---|---|---|
| 0 | Baseline | Purane commit, build settings, controlled samples aur comparison ke paimane tay karein. Measurements testing ki ijazat ke baad hon |
| 1 | KI-27, KI-01, KI-04 → KI-03, KI-02, KI-12, KI-13 | Windows Built-in Browser chale, error samajh aaye, session mehdood rahe, sirf mutasir kaam ruke aur sahi jagah se chale |
| 2 | KI-07, KI-22, KI-06, KI-11 | Ek hi playlist khule, poori list ka hisaab aur user ki selection sahi rahe |
| 3 | KI-23, KI-24, KI-10 | Quality, size aur saved file ka milan ho, purana result apply na ho |
| 4 | KI-20 | Pause, restart, Retry aur Delete par data ki hifazat sabit ho |
| 5 | KI-15, KI-16 | Browser transfer ka ek owner aur active video ki sahi pehchan ho |
| 6 | KI-05, KI-08, KI-09, KI-25 | Download limits alag rahen, successful files aur processing ka muqabla ho |
| 7 | KI-26, KI-28, KI-29, KI-30, KI-31 | Idle/busy CPU & RAM, first-time Adblock guide, customizable columns, direct drag/share aur top-first queue order |
| 8 | KI-18 | Android Share se pichli app par wapsi tak poora flow verify ho |
| 9 | KI-14, KI-17, KI-19, KI-21 | Installer aur profile safety ka kaam, signing ka faisla aur compatibility checklist tayyar ho. Actual checks testing mein aur public release ka milan sirf publish hone ke baad ho |

**Phase 0 ke paimane** — Windows aur Android par cold/warm start, pehli usable Details, pehli selectable playlist row, poori list ka waqt, successful files/total, retries, time to first byte, total waqt, idle aur peak RAM/CPU, scroll ke jhatkay aur temporary disk use likhein. Ek video, 55 aur 500+ entries, ek paused partial aur ek saath ZIP/PDF ka sample rakhein. Debug ki timing ko release ki timing se seedha compare na karein.

**Size aur safety** — [v1.7.5 ke published sizes](../README.md) Windows Setup 15.77 MiB aur Android ARM64 17.60 MiB hain. Inke qareeb rehna maqsad hai. Installed storage aur baad mein load hone wale tools alag naapain. Size ya speed ke liye koi working feature, file safety ya playback qurban na ho. Har result ke saath build, OS, device/browser, sample count aur automatic ya physical test ka zikr ho. Jo nahi chala usay pending rakhein.

## P0 — Pehle download aur account ka control theek rakhein

- [ ] **KI-01 · Sign-in aur verification ki wajah alag dikhana**
  - **Dekha gaya** — Ek Windows playlist mein 6 items ek hi message ke saath 0 B par failed thay. Ek alag item 73% par paused tha. [MediaFailure.parse](../lib/services/media_retry_policy.dart) sign-in, bot check aur verification ko ek hi label deta hai. Screenshot se IP block, rate limit ya har video ki asal wajah sabit nahi hoti.
  - **Workflow** — Existing status column mein asal stage dikhayen. `Fetching details → Preparing → Downloading → Merging → Finalizing → Completed` mein sirf woh steps aayen jo waqai chalein. Bytes maloom na hon to banawati `0%` ke bajaye current kaam likhein. Final file save hone ke baad hi Completed ho.
  - **Wajah** — Sign-in, explicit verification, unreadable session, 403, 429 aur unavailable ko alag samjhayen. Wajah unclear ho to andaza na lagayen. Agla action KI-12 se aaye. Usi row mein `Waiting for internet`, `Refreshing link` ya `Retrying 1/2` jaisi sahi state ho. Koi doosra progress popup na ho.
  - **Check** — Har category aur mixed error ka sample chalayen. Pehli aur aakhri wajah samajh aaye, raw logs ya private links UI mein na aayen. Direct file, separate audio/video aur failed final save ke status alag verify karein.

- [ ] **KI-02 · Verification aane par affected playlist rokna**
  - **Abhi** — [MediaBackoff](../lib/services/media_retry_policy.dart) kuch categories mein 3 failures ke baad aam tor par 15 seconds rukta hai. Waqt guzarne se zaroori verification poori nahi hoti. Agli entries bhi fail ho sakti hain.
  - **Workflow** — Saaf verification demand par us playlist ki baqi entries ko `Waiting for verification` mein rakhein. Naye jobs aur us batch ke size checks rok dein. Existing UI mein ek hi wajah dikhayen. Doosri websites, normal ZIP/PDF aur manually paused items ko na chherein. Rate limit ka wait alag rakhein.
  - **Check** — Misal ke taur par item 4 par verification aaye to 5 se aage naye attempts na chalain. User ke access confirm karne par pehle ek authorized item retry ho. Kamyabi par sirf us playlist ki eligible queue chale. Dobara challenge aaye to hold rahe. Restart par progress aur manually paused state mehfooz ho.

- [ ] **KI-03 · Playlist ke liye Built-in Browser ka optional login**
  - **Abhi** — [Browser ke kuch direct downloads](../lib/widgets/browser_tab_view.dart) website ka session le sakte hain. [Playlist fetch aur batch](../lib/widgets/playlist_downloader_page.dart) mein sirf browser login karne se woh session attach nahi hota. Purane failed items bhi naya login khud nahi lete.
  - **Workflow** — KI-04 ke baad existing supported session ka istemal sirf user ki ijazat se selected website, account aur playlist tak mehdood rakhein. Default OFF ho. Session unavailable ho to guest ya user ke aglay faislay ka ehtiram karein. Khud doosra profile na chunein. Login se access ya verification ki guarantee na dein.
  - **Check** — Guest, allow, decline, expired login, logout aur account change ko fetch, size check, download aur selected retry par alag test karein. Unsupported sign-in par saaf guidance mile.

- [ ] **KI-04 · Session cookies ki hifazat aur temporary files**
  - **Risk** — [buildNetscapeCookieFile](../lib/services/media_service.dart) header se domain dobara banata hai aur path `/` rakhta hai. Asal host aur path ki pabandi badal sakti hai. [Download worker](../lib/services/download_controller.dart) normal exit par temporary file delete karne ki koshish karta hai. Crash ka case alag check karna hai.
  - **Maqsad** — Session ka scope kabhi na barhe. Agar original pabandiyan preserve nahi ho saktin to credentials forward na karein. Cookies ko logs, history, queue export aur diagnostics se bahar rakhein. Temporary data minimum aur app-private rahe.
  - **Check** — Dummy session ke saath doosra host, redirect, restricted path, cancel, crash aur restart test karein. Sirf apni chhori hui temporary files clean hon. Active task aur doosre profiles safe rahein.

- [ ] **KI-05 · Playlist ki parallel setting ko general downloads se alag rakhna**
  - **Abhi** — [addDownloadsBatchDurable](../lib/services/download_controller.dart) mein `maxParallelOverride` global `maxParallelDownloads` ko badalta hai. Playlist mein `Parallel 1` lagane se aam files bhi mutasir ho sakti hain.
  - **Workflow** — Start ya Scheduler par playlist limit batch ke saath save ho. Har slot milne par global aur batch ki dono hadain dekhein. Pehli eligible row se neeche ki taraf kaam shuru ho. Hold, paused aur future schedule wali rows slot na rokein.
  - **Check** — General limit 3 aur playlist limit 1 rakhein. Direct Start, Add to Scheduler, failed save, do playlists aur restart par general preference 3 hi rahe. Playlist apni limit aur poori app ki overall limit dono ka khayal rakhe.

- [ ] **KI-06 · Adhoori details aur confirmed unavailable mein farq**
  - **Abhi** — [MediaService](../lib/services/media_service.dart) ke kuch playlist parsers title aur duration dono missing hon to item unavailable samajh lete hain. Fast scan ke waqt title milna bhi download access ki guarantee nahi.
  - **Workflow** — Row aate hi title aur duration jahan milen dikhayen. Adhoori entry `Checking` se `Unknown` ya `Check failed` ho sakti hai. Confirmed private, deleted aur blocked ko skip karein. Login-required, already downloaded aur temporary failure ka alag hisaab ho. Background result user ki manual selection overwrite na kare.
  - **Check** — 55 mein 1 confirmed private ho to 54 eligible dikhain. Agar source sirf 54 bheje to apni taraf se 55wein ka sabab na banayen. `Unselect Unavailable` valid ya unverified entry ko ghalti se na hataye. Windows aur Android par loaded, selected, skipped aur queue mein saved counts ka milan karein.

- [ ] **KI-07 · Playlist screen khulne ki tasdeeq ke baad popup band karna**
  - **Abhi** — [PopupWindowApp](../lib/widgets/popup_window_app.dart) mein `_sendRemoteAction` response status check nahi karta aur errors ignore karta hai. `_openInPlaylistDownloader` phir bhi popup band kar deta hai.
  - **Workflow** — Manual Add, extension ya Share se full playlist aaye to dedicated Playlist Downloader mein hi fetch ho. Video ke saath `list=` ho to pehle single video hi rahe. User ki playlist action par URL bhejein → screen khulne ki tasdeeq lein → purana dialog band karein. Puri list load hone tak dialog rokna zaroori nahi.
  - **Check** — [IPC server](../lib/services/ipc_server.dart) aur [main window](../lib/main.dart) se playlist request accept hone ki tasdeeq mile. Timeout, rejection ya app unavailable ho to URL safe rahe aur Retry nazar aaye. Late reply ya double click se do screens, do fetches ya duplicate task na bane.

- [ ] **KI-12 · Retry Failed mein wajah ke mutabiq action**
  - **Abhi** — [Retry Failed](../lib/services/download_controller.dart) aur [media retry policy](../lib/services/media_retry_policy.dart) ko ek hi faisla lena chahiye. Network aur expired link ke liye limited retries pehle se hain. Worker, queue aur UI ki alag ginti se attempts multiply na hon.
  - **Workflow** — Pehli wajah record karein → neeche ka action lein → sirf ab bhi eligible task dobara chalayein. Retry All ya selected retry mein manual pause, save folder, filename, quality, entry identity aur partial data bachayen.

  | Wajah | Agla qadam |
  |---|---|
  | Internet band ya temporary server error | Offline hon to connection ka wait. Wapsi par eligible items ko waqfay se chalayein. Temporary failure par zyada se zyada 2 automatic retries. |
  | Expired media link | Usi authorized source se ek fresh lookup. Source aur format match hon to KI-20 ke mutabiq resume. |
  | HTTP 403 | Access aur expiry ki wajah dekhein. Sirf sabit expiry par upar wala refresh. Wajah ghair wazeh ho to ruk kar samjhayen. |
  | HTTP 429 | Affected host par `Retry-After` ka ehtiram. Header na ho to limited backoff. Timer khatam hone par sab items ikatthe na chalayein. |
  | Sign-in, verification ya session read error | KI-02–04 follow karein. Usi unreadable session ko har row par dobara na azmayen. |
  | Confirmed private / deleted / blocked | KI-06 ke mutabiq skip. Automatic retries band. |
  | Quality missing | KI-23 ka lower fallback. Compatible option na ho to user ki choice ka wait. |
  | Disk full | Affected writes pause karein, partial bachayen aur storage ki wajah dikhayen. Space milne par hi resume. |

  - **Check** — Mixed queue mein All aur selected retry, double tap, Cancel, Pause All aur restart test karein. Request count aur pehli/aakhri wajah verify karein. Denied, offline aur manually paused items par repeated attempts ya doosra popup na ho.

- [ ] **KI-15 · Chrome PDF Viewer aur ZIP par Save As aur PakDM Capture dono khul jaate hain**

  **User ka confirmed scenario · P0** — Windows par PDF pehle Chrome ke apne viewer mein khuli. Upar Download icon dabane par Chrome ka `Save As` aur PakDM ka pehla `Capture / Details` dialog ek saath dikhay. Yeh Start ke baad wale progress popup se alag masla hai. Do files save hone ki tasdeeq nahi hui.

  **ZIP ki alag report** — ZIP par bhi browser ka dialog aur PakDM Capture dono aaye aur PakDM mein transfer chal raha tha. ZIP ka exact click, redirect aur Ask setting record nahi hue. Dono cases ka dikhne wala masla ek hai. PDF viewer ka `SaveFrame` ZIP ki wajah bhi tha, yeh sabit nahi hua.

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
  - **ZIP · alag repeat** — Direct ZIP aur redirect ke baad milne wali ZIP ko Ask ON/OFF, desktop ready/band, Alt bypass aur disabled type ke saath chalayen. Browser ko file milay to PakDM Details na aaye. PakDM ko milay to Start aur Cancel dono par browser ka doosra prompt na khule. App aur Companion ke purane/naye joray par Protocol v3 fallback bhi dekhein.
  - **C · Recovery** — Slow ya band desktop, queue save failure, single-use link, browser restart, late reply aur cancel ke dauran complete hone wali chhoti file test karein. Browser ke paas rehne par PakDM popup na aaye. Global settings khud na badlein.
  - **Pass** — Ek click par zyada se zyada ek dialog. Start ke baad doosra progress popup na ho. Kamyab download par ek hi transfer aur ek final file ho. [Automated handoff tests](../test/extension_handoff_test.mjs) ke saath real browser mein version, click ka rasta, Ask setting, timing, dialogs ki tarteeb, final handler aur file count record karein. Koi limitation mile to exact case khula rakhein.

- [ ] **KI-20 · Pause, Resume, restart aur partial data ki hifazat**
  - **Workflow** — [DownloadController](../lib/services/download_controller.dart) mein Pause ya Pause All → worker rukne ki tasdeeq → queue, asal source, format, saved bytes aur private staging mehfooz → Resume par partial ke saath source ka milan → supported ho to wahin se aage. Late worker nayi attempt ki file, process handle ya status na mitaye.
  - **Interruption** — Internet loss par KI-12. Restart par original order aur manual pause bachayen. Content badal gaya ho ya resume support na ho to zero se dobara shuru karne se pehle user ko batayen. Queue mein save hone aur final download ki kamyabi alag count karein.
  - **Safai** — Completed history clear karne se saved file rahe. Explicit record delete par pehle worker rokein, phir sirf us task ka temp hatayen. Delete All par confirmation aur downloaded files ki existing opt-in choice barqarar rahe. Active, paused aur queued ka temp startup cleanup se bachayen.
  - **Check** — Controlled HTTP, playlist media aur HLS par complete, queued, failed aur paused entries mix karein. 50 saved + 5 save failures, repeated positions, partial par immediate resume, app restart, Scheduler aur explicit delete test karein. Bytes, order, source, output count aur playback milayen. Windows par busy media tool ka update fail ho to purana working tool rahe.

- [ ] **KI-22 · Badi playlist ko hisson mein poora load karna**
  - **Abhi** — [MediaService](../lib/services/media_service.dart) mein mobile HTML walk 250 par rukta hai. Pehle HTML mein entries milte hi result return hota hai. Doosra rasta `.take(250)` aur Windows ka yt-dlp parser `.take(500)` lagata hai. [Playlist screen](../lib/widgets/playlist_downloader_page.dart) pehle result ka wait karti hai. Maujooda 50-item batches queue save ke hain, fetch ke nahi.
  - **Workflow** — Fetch → pehli 30–50 available rows milte hi selection → remaining pages background mein → har page par loaded count aur available duration update → source ka end confirm ho to complete. Missing page par loaded rows aur selection bachayen. Usi page se limited retry ho. Source pagination na de to adhoori list ko wazeh rakhein.
  - **Selection** — Search, range, manual deselect aur original positions naya page aane par na badlein. Start ya Scheduler par sirf us waqt ki confirmed selection queue ho. Late result pichli playlist ko dobara na khole. Cancel, doosri playlist ya page close par purane requests ke results ignore hon.
  - **Check** — 49/50/51, 249/250/251 aur 499/500/501 entries wale controlled samples, repeated page, missing continuation aur slow network chalayen. First selectable row ka waqt, aakhri entry, total count, order aur scroll verify karein. 501 accessible positions ka sample 250 ya 500 par khamoshi se complete na ho.

- [ ] **KI-23 · Estimate, actual download aur retry par ek hi quality**
  - **Abhi** — [Playlist quality selection](../lib/widgets/playlist_downloader_page.dart) mein `_ytDlpFormatFor` height ki upper limit aur item override leta hai. `_pickFormatForSession` exact label na milne par pehla format le sakta hai. `_probeKey` mein item override bhi shamil nahi. Is liye estimate aur download alag ho sakte hain.
  - **Workflow** — Item ki explicit choice ko pehle, phir batch ki quality ko dekhein. Exact compatible quality → us se neeche sab se qareeb compatible quality → koi match na mile to user ko batayen. New Download, Extension, Android Share, Playlist, Estimate, Scheduler aur Retry par yehi faisla ho. Resume par KI-20 ka format match zaroori hai.
  - **Size** — Chuni hui separate video aur audio ke bytes ek baar jorein. Combined stream mein audio dobara na ginain. Manifest ka size video size na ho. Estimate par `Approx.`, missing par `Unknown` aur incomplete total ke saath kitni entries ka size mila dikhayen. Quality badalte hi purana total hata dein.
  - **Check** — 720p maangi aur sirf 1080p/480p/360p hon to estimate aur saved file 480p ke hon. Sirf 1080p ho to khud se limit na torein. Audio-only, Best, per-item override, unknown size, delayed 720p → 480p change aur restart ke baad actual file ka resolution aur playback verify karein.

- [ ] **KI-27 · Windows Program Files install par Built-in Browser mein URL aur search dono blank hain**
  - **User ka confirmed scenario · P0 (App v1.7.4 / v1.7.5 Windows)** — Installed production PakDM (`Program Files\Pak Download Manager`) mein Built-in Browser open karke koi bhi URL enter ya search karein to page bilkul load/display nahi hota (blank screen). Debug builds mein yeh bug reproduce nahi hota tha.
  - **Read-only inspection** — Installed Windows app `1.7.5+49`, WebView2 Runtime aur loader maujood thay. Install folder mein aam Users group ke paas read/execute tha. EXE ke saath WebView2 profile nahi mili. Purani per-user installation ke paas `pak_download_manager.exe.WebView2` folder mila. Uska private data inspect nahi kiya.
  - **Sab se mumkin wajah** — [AppProfile](../lib/services/app_profile.dart#L137-L146) production ke liye `null` deta hai. [BrowserTabView](../lib/widgets/browser_tab_view.dart#L498-L529) production mein `userDataFolder` specify nahi karta. Windows plugin aisi surat mein default path maangta hai. [Microsoft ki WebView2 guide](https://learn.microsoft.com/en-us/microsoft-edge/webview2/concepts/user-data-folder) ke mutabiq Win32 default EXE ke paas hota hai aur browser ko wahan write access chahiye. Yeh permissions se milta hai. Asal failure code abhi capture nahi hua. `E_ACCESSDENIED` ko live-confirmed na likhein.
  - **Do aur risks** — Initialization ki error ignore karke `_webViewEnvReady` true ho sakta hai. [URL aur search](../lib/widgets/browser_tab_view.dart#L759-L786) ek hi raasta lete hain. Controller ready hone se pehle doosri request par `webCtrl?.loadUrl` skip ho sakta hai. Dono cases ka alag saboot chahiye.
  - **Workflow**
    1. Browser pehli baar khule → runtime check → usi Windows user ka writable app-owned folder → ek hi WebView2 environment → Shield aur controller ready → har tab ki aakhri pending URL/search ek martaba load. Production ke liye local per-user `webview2` directory tay karein. Debug/profile ke existing `webview2_debug` aur `webview2_profile` isolated rahen. Admin mode aur Program Files ki permissions badalne ki zaroorat na ho.
    2. Runtime missing, folder inaccessible, initialization timeout aur page/network error alag dikhayen. Isi tab par URL aur Retry bachayen. Folder fail ho to default EXE path par dobara na jayen. Tracking prevention default barqarar rakhein. Purane runtime ka optional setting incompatibility sabit ho tabhi usi folder mein mehdood retry consider karein. Diagnostics mein sirf stage aur error code rahein.
    3. Purana folder preserve karein. Upgrade par supported migration ki feasibility dekhein. Running profile ki copy, accounts ka mix ya purane login ki guarantee na ho. [CleanReleaseProfile](../packaging/windows/pakdm_setup.iss#L223-L270) sirf listed files hatata hai. Naya folder khud clean nahi hoga. KI-17 ke saath Standard par preserve aur explicit Clean par WebView2 band hone ke baad sirf verified, owned production directory ki safe cleanup plan karein. Doosre users, debug, profile aur downloads mehfooz rahen.
  - **Check · alag testing approval ke baad** — Isolated Windows VM mein normal user aur asal Program Files layout par purane aur naye build ka muqabla karein. Initialization result, HTTPS, plain search, slow startup par A → B, multiple tabs, Refresh, offline → Retry, video playback aur Shield dekhein. Missing runtime aur unwritable folder par blank screen na aaye. Restart, old install upgrade, Standard/Clean uninstall aur debug/profile isolation disposable data ke saath verify karein. Sirf debug folder mein khulne ko pass na samjhein.

## P1 — Performance, media processing aur user ki settings

- [ ] **KI-08 · Ek waqt mein ek video ka benchmark**
  - [Playlist settings](../lib/models/playlist_session.dart) ka default 2 hai. Ek hi authorized playlist ko 1 aur 2 simultaneous videos ke saath compare karein. Internet speed limit, video quality, network aur fragment setting same rakhein.
  - **Workflow** — KI-05 ke baad ek slot se shuru karke doosra slot compare karein. Repeated temporary errors par naye jobs dheere shuru karne aur stable transfers par user ki limit tak aahista wapas aane ka tajurba karein. Verification hold aur server wait ko priority mile. Active transfer beech mein restart na karein.
  - **Check** — Total waqt, useful throughput, pehli video ka start time, failures aur retries record karein. Results se pehle default tabdeel na karein.

- [ ] **KI-09 · Har video ke parallel fragments ka load**
  - [Desktop worker](../lib/services/download_controller.dart) `-N 8` deta hai. [yt-dlp ka fragment option](https://github.com/yt-dlp/yt-dlp#download-options) eligible fragmented streams par lagta hai. Is se har video ke actual connections ya kisi 403 ki wajah tay nahi hoti.
  - **Workflow** — Single video ke liye 2–4 aur badi playlist mein har video ke liye 1–2 fragments ko pehle azmayen. KI-08 ka job count alag variable hai. Results ke baghair in numbers ko default na banayen.
  - **Check** — Same media aur fixed job count par 1, 2, 4 aur 8 fragments compare karein. Speed, retries, CPU aur final playback dekhein. General HTTP file settings independent rahein.

- [ ] **KI-10 · Size estimation ka background load kam karna**
  - [Playlist Downloader](../lib/widgets/playlist_downloader_page.dart) mein size ke liye 3 parallel checks chal sakte hain, chahe playlist limit 1 ho. Visible aur selected items ko pehle dekhne aur 1–2 checks ka experiment karein.
  - **Workflow** — Pehle available qualities dikhayen → KI-23 ka format aur KI-24 ka valid result dekhein → sirf missing sizes ka limited lookup karein. Social HD/SD ya playlist mein kisi ek slow check ka wait baqi rows aur Start ko na rokay. Deselect par total dobara ginain.
  - **Check** — List aur quality pehle dikhein. Quality badalne, cancel, page band karne ya verification hold par purana result apply na ho. Slow network par scrolling aur Start responsive rahein. Approximate aur unknown size wazeh hon.

- [ ] **KI-11 · Playlist mein jaan boojh kar repeat ki gayi video bachana**
  - [HTML parser](../lib/services/media_service.dart) mein `seen.add(vid)` ek hi video ID ki doosri position hata sakta hai. Parser ke ek hi entry ko dobara padhne aur playlist ki do asal positions mein farq karein.
  - **Workflow** — Source playlist, position aur video ki pehchan bachayen. Dobara mili hui wohi position merge ho. Do asal positions apni numbering rakhein. Skip downloaded ki user choice alag apply ho. Same title wali doosri file overwrite na ho.
  - **Check** — A → B → A mein dono A apne original numbers par milen. Skip option ON/OFF, selected range, Scheduler, restart aur retry par user ki choice rahe. Ek hi position ka dobara submit duplicate na banaye.

- [ ] **KI-13 · Website login aur data clear karne ka control**
  - [Built-in Browser](../lib/widgets/browser_tab_view.dart) mein user ko samajh aaye ke kis site ka session use ho sakta hai, kaise disconnect karna hai aur website data kaise clear hoga. Saved login expire ho sakta hai.
  - **Workflow** — Selected site par logout ya clear data → us account ke pending checks aur cached results retire hon → agli request par guest state ya fresh consent check ho. Expired login par purana session khud se restore na ho.
  - **Check** — Windows aur Android par restart, site-specific logout, clear data aur account switch verify karein. Purana authorized cache reuse na ho. Doosri sites, downloads aur debug/release profiles alag rahein.

- [ ] **KI-14 · Windows publisher signing**
  - Review mein Windows installer ka Authenticode status `NotSigned` tha. Ed25519 update manifest aur Windows publisher identity alag checks hain. [Installer](../packaging/windows/pakdm_setup.iss) ke liye signing options, cost aur key protection evaluate karein.
  - **Workflow** — Pehle publisher signing ka faisla record karein. Agar adopt ho to installer sign aur verify hone ke baad hi us final binary ke checksums aur update manifest banayen. Warna actual unsigned status likhein.
  - **Check** — Signing adopt ho to final EXE par expected publisher, valid signature aur timestamp verify karein. Usi final file ke hashes aur update manifest milayen. Fresh Windows VM ka actual prompt record karein. SmartScreen warning hatne ki guarantee na dein.

- [ ] **KI-16 · Social feed scroll aur Reel A → B**
  - **Workflow** — Active player, post, frame aur current page match karein → sirf us video ke complete options dikhayen → Details aur final file usi selection ki hon. Ek post se doosre par purani media list reuse na ho. Chrome, Edge aur Brave MV3 aur Firefox MV2 ki existing compatibility bachayen.
  - **Check** — Chaaron browsers mein Facebook feed par A play karein, B tak scroll karein aur B ka button use karein. Separate Reel, same-page navigation, iframe aur multiple visible videos bhi dekhein.
  - **Expected** — [Player button](../extension/player_button.js), toolbar aur Details mein active post hi mile. Purani stream, homepage, partial chunks ya galat title na aaye. Ambiguous post par clear guidance mile. Authorized sample ka final playback verify karein.
  - **Media menu** — Badge aur menu ka count mile. `[undefined]`, byte ranges, `.m4s`, HLS ke `.ts` tukray aur manifest ka misleading size na aaye. Asal standalone `.ts`, signed URL aur ek path ki mukhtalif qualities barqarar rahein.

- [ ] **KI-18 · Android 12–14 par Share aur smoothness**
  - **Workflow** — WhatsApp/Facebook se Share → [existing compact Details](../lib/main.dart) mein title, quality aur save folder → size background mein → Start → queue save ki tasdeeq → pichli app aur simple notification. Notification tap se PakDM khule. Save fail ho to wahi Details retry ke liye rahe.
  - **Startup** — Intent ek martaba consume ho. Pehli usable Details ke raste mein Welcome, clipboard scan, OTA, Browser, Shield aur ghair zaroori services ka waqt naapain. Sirf ghair zaroori initialization defer karein. Active downloads aur khule tabs preserve karein.
  - **Check** — Purane physical phone par cold/warm Share, slow A → B, Back, outside tap, Cancel, Start, playlist aur Scheduler chalayen. Pehle se do tabs aur ek active download khula rakhein. Naye Android par bhi comparison karein.
  - **Expected** — Purana popup, blank screen ya second progress dialog na aaye. Sahi source app par wapsi, tabs, simple notification aur actual save folder verify karein. First usable Details ka waqt, RAM, scroll aur pehli Browser navigation par Shield readiness note karein.

- [ ] **KI-24 · Valid metadata ka dobara istemal**
  - **Abhi** — [MediaService](../lib/services/media_service.dart) ka guest cache 64 entries aur 15 minutes tak hai. Cookies wali inspection is cache se alag rehti hai. Is muddat se signed stream ki validity sabit nahi hoti.
  - **Workflow** — Ek source ki title, duration aur quality information Details, estimate aur Start mein valid ho to reuse karein. Ek jaisi pending lookups jahan safe ho share karein. Size ko actual format aur audio choice se baandhein. Expired link par KI-12 ka fresh lookup purani stream dobara na de.
  - **Check** — Repeated inspect → estimate → Start par network calls ginain. Quality change, expiry, logout, account change, Cancel aur 65+ different sources par stale result, cross-account reuse ya be-hadd RAM growth na ho. Badi playlist ka memory use bhi naapain, kyunke ek cache entry mein kai rows ho sakti hain.

- [ ] **KI-25 · File ko kam processing ke saath playable save karna**
  - **Abhi** — [Windows media worker](../lib/services/download_controller.dart) aur [HLS remux](../lib/services/hls_remux_service.dart) mein stream copy ke raste pehle se hain. Android ka native audio/video merge alag hai. Pehle record karein ke har sample par kaunsa rasta chala.
  - **Workflow** — Requested format mein ready file ho to direct final save. Compatible separate audio/video ho to bina dobara encode kiye jorein. Sirf requested output ke liye darkaar existing conversion chale. Sirf extension badal kar TS ko MP4 na banayen. Incompatible media ya missing tool par safe file bachayen aur asal format batayen.
  - **Check** — Combined MP4, separate audio/video, HLS, audio-only aur incompatible sample par output ka container, audio sync, duration, seek, subtitles/tags jahan selected hon aur playback dekhein. Ek waqt mein ek heavy merge ka experiment karein. Waqt, CPU, temporary storage aur failure cleanup ka baseline se muqabla karein.

- [ ] **KI-26 · Idle CPU, RAM aur badi list ki smoothness**
  - **Abhi** — [Controller](../lib/services/download_controller.dart) ka timer 250 ms par tick karta hai. Idle mein engine events har aathwein tick par dekhta hai. Engine ID lookup, [Browser ki lazy loading](../lib/main.dart) aur playlist ki lazy rows pehle se hain. Kam FFI calls se battery saving ka exact andaaza nahi hota.
  - **Workflow** — Idle → queue start → active rows ki progress/speed → merge ya Android final save → idle. Sirf badli hui rows aur zaroori counters refresh hon. Scheduler, Wi-Fi/battery checks aur pending saves waqt par chalte rahein. Browser pehli baar khule to navigation se pehle Shield tayyar ho.
  - **Tools** — yt-dlp, Deno aur FFmpeg ko sirf required operation ke liye istemal karein. Cancel, error aur completion ke baad apne unused workers, handles aur temporary data check karein. Doosri app, active worker ya resumable partial ko na chherein.
  - **Check** — Khali queue, 100 aur 500+ rows, fast scroll, simultaneous transfers, first Browser open aur repeated Share par rebuild count, idle wakeups, CPU, peak aur baad ki RAM compare karein. Scheduler wake-up miss, stale progress ya orphan process ko regression samjhein.

- [ ] **KI-28 · Built-in Browser first-time open par simple Adblock filter guide aur update prompt**
  - **Abhi** — [AdblockFilterUpdater](../lib/services/adblock_filter_updater.dart) naye install par remote filter lists (EasyList + uBO) khud download nahi karta jab tak user Shield menu mein ja kar manually "Update Adblock Filters" click na kare. Non-technical users ko pata hi nahi chalta ke yeh option maujood hai aur kitna helpful hai.
  - **Workflow** — Pehli baar Built-in Browser open hone par (jab remote filter cache empty ho) top par ek simple, non-technical **1–2 line banner** dikhe (e.g., *"Want fewer ads & popups? Update the free Adblock filters once for cleaner, faster browsing."*) with **`Update Now`** aur **`Later`** buttons. Background update bina UI freeze ke chale aur complete hone par existing optional *"Reload"* prompt aaye. Existing manual update button, optional ABPindo toggle, 7-day auto-refresh, atomic `.bak` rollback aur offline built-in Shield bilkul waise hi barkarar rahein.
  - **Check** — Fresh install → pehli baar Browser open → simple 1–2 line guide banner dikhe → `Update Now` bina lag ke rules download/compile kare → `Later` ya offline par built-in Shield safely chalta rahe → successful update ke baad restart par first-time banner dobara na aaye.

- [ ] **KI-29 · Desktop Downloads table mein adjustable aur selectable columns (IDM-style)**
  - **Abhi** — Desktop Downloads table (`_DesktopDownloadTable` in [main.dart](../lib/main.dart)) mein fixed columns hain (`File Name`, `Size`, `Status / Progress`, `Speed`, `ETA`, `Actions`). User column widths drag karke adjust nahi kar sakta, na hi apni marzi ke columns show/hide ya reorder kar sakta hai.
  - **Workflow** —
    1. **Drag-to-Resize:** Header mein har column ke border par mouse drag karke width adjust ho sake (safe min/max bounds ke saath taake text overflow ya layout crash na ho).
    2. **Columns Picker Dialog (Header right-click ya Columns icon):** Show/Hide checkboxes (`File Name` locked ON, `Size`, `Status / Progress`, `Speed`, `ETA`, `Date Added`, `Category`, `Save Folder`, `Host / Source`, `Connections`, `Actions`), `Move Up / Move Down` reordering, aur `Reset` button.
    3. User ke chosen columns, order aur widths settings mein persist hon aur app restart par restore hon. Sirf desktop wide table par apply ho (mobile card UI untouched rahe).
  - **Check** — Resize, show/hide, reorder, Reset, window resize aur app restart verify karein; 500+ rows par resizing/scrolling smooth rahe aur koi RenderFlex overflow na aaye.

- [ ] **KI-30 · Completed download ko direct PakDM se drag-and-drop / share karna**
  - **Abhi** — File download complete hone ke baad user ko pehle folder open karna parta hai, phir Explorer se file drag karke WhatsApp, Email, Telegram ya Desktop par bhejni parti hai.
  - **Workflow** —
    - **Windows Desktop:** Har **Completed** download row par drag handle (ya completed row drag) jo lightweight native Win32 file drag (`CF_HDROP` / `DoDragDrop`, zero heavy third-party bloat) start kare — user seedha PakDM se file drag karke WhatsApp Desktop/Web, Gmail, Outlook, Telegram ya kisi folder par drop kar sake.
    - **Safety:** Default **Copy** effect (taake original downloaded file ghalti se move/delete na ho), sirf disk par maujood completed files par active ho; missing file par clear message (*"File not found on disk"*) aaye. Active, paused ya failed rows par drag disabled rahe.
    - **Android:** Completed row par 1-tap **Share** action (native `FileProvider` `ACTION_SEND`) jo seedha WhatsApp/Gmail/Telegram share sheet open kare.
  - **Check** — Completed MP4/PDF/ZIP ko PakDM se seedha WhatsApp Web, Gmail compose aur Desktop folder par drag-drop test karein; original file safe rahe, missing file par crash na ho, aur installer size impact negligible rahe.

- [ ] **KI-31 · Top-first consistent download add aur execution order**
  - **Abhi** — Naye downloads list mein top par add hote hain, jabke queue execution/progress direction alag taraf se chalti hai — jis se add direction aur download start order aapas mein mismatch lagte hain.
  - **Workflow (Option 1 — Top-to-Top):**
    1. Naya download hamesha **top** par add ho (aur playlist batch add hone par `01, 02, 03...` top par natural sequence mein aaye).
    2. Queue scheduler aur auto-dispatch bhi hamesha **top se neeche** ki taraf pehli eligible queued entry ko pick kare — taake jo item sab se upar nazar aaye wahi sab se pehle download ho.
    3. Restart, Retry Failed, aur Scheduler ke baad bhi yahi consistent top-to-bottom order preserve rahe.
  - **Check** — Single downloads (A, B, C), 20-item playlist (`01..20`), Pause/Resume, Retry Failed aur app restart test karein: visual top order aur actual download start order 100% match hon.

## P2 — Installation, compatibility aur release record

[Pichlay test record](NEXT_RELEASE_RESULTS.md) ki baqi physical jaanch ko naye build par dobara dekhna hai. Automated result aur physical observation alag likhein.

- [ ] **KI-17 · Windows clean install, upgrade aur uninstall**
  - **Check** — Isolated VM mein fresh install aur purane per-user AppData install se Program Files upgrade karein. Standard user, doosre admin se elevation, Cancel, Standard aur Clean uninstall cover karein. UAC, license, startup entry, running processes aur chaar browser pairings dekhein.
  - **Expected** — Ek valid installation rahe. Standard settings/history bachaye. Clean sirf sahi profile ka PakDM data hataye. Dono modes mein downloaded files, custom folders, debug aur doosre users ka data safe rahe.

- [ ] **KI-19 · Android 16 KiB page-size runtime**
  - Pichla physical benchmark 4 KiB device par tha. APK aur ELF alignment checks ke saath [16 KiB environment](https://developer.android.com/guide/practices/page-sizes) mein actual run bhi baqi hai.
  - **Check** — Device ya emulator ka page size pehle confirm karein. Compressed APK ka install, upgrade, cold launch, native library load, Rust download, pause/resume, Share aur Browser test karein. Native engine ki jagah fallback chale to usay alag report karein.

- [ ] **KI-21 · Release ke baad checklist aur actual build ka milan**
  - [Pichla record](NEXT_RELEASE_RESULTS.md) compression default OFF aur release decision pending batata hai. Baseline v1.7.5 mein [Android build settings](../android/app/build.gradle.kts) compression default ON rakhti hain. Purane results ko unke tested build ke saath rakhein.
  - **Workflow** — Phase 0 ke wohi samples dobara chalayen → before/after aur regressions likhein → pending cases aur unka asar alag rakhein. Windows par Companion, HTTP, torrent, Scheduler aur Browser, Android par Share, scoped storage, notification aur resume ki asal jaanch karein. Har purani ID usi ke saboot se close ho. Release ka faisla alag hai.
  - **Check** — Agle review mein actual app build, Companion version, tag, commit, packaging default, published downloads, hashes, signature status, README aur website milayen. Har result ke saath tested platform aur evidence dein. Baqi physical checks ko pending hi rakhein.

## Mazeed issues kaise note karein

Agla ID **KI-32** hai. Naye case mein app/extension version, platform, steps, expected aur actual behavior, kitni baar hua aur repeat hua ya sirf ek dafa dekha gaya, likhein. Pehle se maujood maslay par usi ID mein observation add karein. Agar sabab abhi maloom nahi to usay hypothesis rakhein.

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
