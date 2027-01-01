# PakDM ka agla release plan

**Review draft** · App **v1.7.5** · Companion **v1.7.6** · Kaam sirf approval ke baad `debug` par hoga.

Maujooda baseline App v1.7.4 (build 48) aur Companion v1.7.5 hai. Yeh plan [KNOWN_ISSUES.md](KNOWN_ISSUES.md) ke 16 khule points ko usi file ke order mein number deta hai. Is liye neeche kaam ki priority badalne par bhi number wohi rahega. Purane [ROADMAP.md](ROADMAP.md) ke numbers alag hain. Website aur README pehle hi update ho chuke hain.

- **P0** mein aise maslay hain jin se file, progress, queue, account choice ya download ka control mutasir ho sakta hai. In mein se koi bhi unresolved ho to mutaliqa release rokein.
- **P1** mein roz ke istemal ke fixes aur purane features ki dobara jaanch hai. Ghalat video, duplicate download ya purana feature tootna release rokega.
- **P2** mein APK size ka tajurba hai. Agar faida saabit na ho to maujooda packaging rakhein.

## Kaam kis order mein hoga

| Marhala | Priority | Is plan ke points | Faisla kab hoga |
|---|---|---|---|
| 0 | Baseline | Sab | Masla dobara dikhe ya saaf likha ho ke abhi sirf code mein risk mila hai |
| 1 | P0 | 08, 09, 01, 02 | Pause, update, Windows migration aur uninstall mein data safe ho |
| 2 | P0 | 05, 06, 07 | Playlist failures samajh aayen, retry sahi items aur quality tak rahe |
| 3 | P0 | 13, 14 | Browser aur app mein ek hi download chale, save failure ke baad recovery mumkin ho |
| 4 | P1 | 03, 04, 11 | Playlist, single video aur homepage apni sahi jagah jayen |
| 5 | P1 | 10, 12 | Extension wahi video aur saaf options dikhaye jis par click hua |
| 6 | P1 | 16 | Windows aur Android ke purane workflows dobara pass hon |
| 7 | P2 | 15 | Compressed APK sirf measurements ke baad choose karein |
| 8 | Final review | Sab | Har point ka saboot, compatibility aur pending tests ki report |

## Marhala 0 · Pehle purana result record karein

- [ ] V1.7.4 ki test copy, alag Windows VM, alag browser profiles aur Android debug package `com.madreesdigipro.pakdm.debug` use karein. User ki asli downloads, accounts, browser history aur queue ko test data na banayein.
- [ ] Controlled test files mein ek bari resumable file, 55 playlist entries, ek hi URL ke do entries, unavailable aur login-required items, do video posts aur ek expired link rakhein. 250+ items ki testing local sample data par ho. Live testing ke liye chhota authorized sample rakhein.
- [ ] Har test ke saath build, OS, browser, steps, expected result aur actual result likhein. Code mein nazar aane wala risk, simulated failure aur live device failure alag likhein. Cookies, signed URLs aur personal paths report mein na aayein.
- [ ] Har correction ke saath pehle failure dikhane wala test, phir fix aur wohi test dobara. Critical behavior ki wajah code comment mein likhein. [Architecture decisions](ARCHITECTURE_DECISIONS.md) aur [existing tests](TESTS.md) ko saath rakhein.

## Marhala 1 · Files, progress aur Windows setup

### 08 · Pause ke baad adhoori video bachana

Agar 60% download par Pause karein, purana worker band hote waqt temporary folder saaf kar sakta hai. Startup par folder bachane ka alag check is waqt madad nahi karta.

**Plan.** Har task ko permanent ID aur har attempt ko alag number dein. Pehle purana worker rukne ki tasdeeq karein. Sirf current attempt apni process entry badal sake. Pause aur recoverable error par adhoori file aur resume details bachayen. Temporary login data har attempt ke baad saaf karein. Final file safely save hone ya user ke explicit Delete par hi task ki staging saaf ho. Jahan source resume support na kare, restart ki zaroorat saaf batayein.

- [ ] **Pass jab** resumable test file Pause → foran Resume aur Pause → app restart → Resume dono par pichle bytes se aage chale. Final file ka hash original se mile. 10 dafa pause/resume ke baad bhi ek hi worker chale. Delete par sirf us task ki temp files jayen.

**Code** · [download_controller.dart](../lib/services/download_controller.dart#L4595) · [download_launch_policy.dart](../lib/services/download_launch_policy.dart#L101) · [pause tests](../test/p1_durable_pause_media_refresh_test.dart)

### 09 · Video download tool ka safe update

PakDM ka apna updater aur `yt-dlp` ka updater alag hain. Abhi tool update ke waqt nayi file save hone ke baad purani executable delete hoti hai, phir nayi file us naam par rakhi jati hai. Is darmiyan failure aaye to working tool bhi ja sakta hai.

**Plan.** Ek hi upstream version ki executable, checksum list aur signature lein. [yt-dlp ke signed checksums](https://github.com/yt-dlp/yt-dlp#release-files) ko trusted signing key se verify karein, phir exact executable ka hash milayein. Saath chalne wali do updates rokein. Verified file ko test karke switch karein. Naya version fail ho to purana wapas aa sake.

- [ ] **Pass jab** ghalat file, missing signature, download cut, disk full, locked file aur failed launch mein purana tool chalta rahe. Pehli install fail ho to unverified file kabhi na chale.

**Code** · [media_service.dart](../lib/services/media_service.dart#L954) · [media tests](../test/media_service_test.dart)

### 01 · Windows upgrade par purani copy ka hisaab

Pichle audit mein Program Files wali nayi copy aur AppData wali purani executable dono mili thin. Purani uninstall entry hatne se yeh sabit nahi hota ke purani installation retire ho gayi.

**Plan.** Purana install path, version, shortcuts, startup aur browser host ka record lein. Pehle nayi copy ki launch aur browser pairing verify karein. Phir sirf pehchani hui purani program files retire karein. Folder ka malik ya content clear na ho to usay chhor kar report dein. Upgrade fail ho to purani working setup recover ho sake.

- [ ] **Pass jab** fresh install, v1.7.3 se upgrade aur v1.7.4 par pehle se bachi hui purani copy ke cases mein correct startup, ek valid uninstall entry aur chaaron browsers ki pairing mile. Purani downloads aur queue khul sakein.

**Code** · [pakdm_setup.iss](../packaging/windows/pakdm_setup.iss#L191) · [native_host_service.dart](../lib/services/native_host_service.dart)

### 02 · Clean Uninstall sahi user ka sahi data saaf kare

App ki queue `com.pakdm\pak_download_manager` ke andar mili, jabke installer ki cleanup list doosre paths bhi use karti hai. Folder ke naam ka sirf shuru wala hissa milane se milte-julte folder ka process bhi ruk sakta hai.

**Plan.** App se actual profile paths aur owned files ki list milayein. **Cancel** kuch na badle. **Standard** settings aur queue bachaye. **Clean** confirmation par usi user ki release settings, history, cache aur owned partials saaf kare. Completed files, custom download folders, debug data aur doosre user ka profile har mode mein safe rahein. Agar owning account clear na ho to per-user deletion skip ho. Process band karne se pehle exact executable path check ho.

- [ ] **Pass jab** VM mein Cancel, Standard, Clean, doosre admin se elevation aur milte-julte folder ke tests pass hon. Test files ke pehle aur baad ke hashes milen. Reinstall ke baad Standard ki history wapas aaye aur Clean ki na aaye.

**Code** · [uninstall logic](../packaging/windows/pakdm_setup.iss#L239) · [AppProfile](../lib/services/app_profile.dart) · [Windows identity](../windows/runner/Runner.rc#L92)

## Marhala 2 · Bari playlist ka reliable download

### 05 · Chrome cookies ki error aur asal failure alag dikhana

Video ki request pehle fail ho sakti hai. Agar uske baad Chrome ki session file bhi read na ho to screen par sirf aakhri error aati hai. Is se tamam 41 failures ki ek hi wajah saabit nahi hoti.

**Plan.** Pehle failure aur baad ki koshish ka result alag rakhein. Sirf user ka chuna hua authorized session use karein. Database file maujood hone se uska readable hona saabit nahi hota. Agar woh source locked hai to usi batch mein usay har video par dobara na azmaayein. Doosre browser ya account par khud se switch na karein.

- [ ] **Pass jab** missing, locked aur readable profiles par sahi message aaye. Ek locked profile se 20 items par 20 identical copy attempts na hon. Session badalne ya user retry par dobara check mumkin ho. Logs mein login data na ho.

**Code** · [browser selection](../lib/services/download_launch_policy.dart#L35) · [download errors](../lib/services/download_controller.dart#L4791)

### 06 · Retry ka faisla error dekh kar ho

`403` mein server ne request refuse ki. `429` mein requests ki limit lagi. Internet timeout aur private video ki wajah phir alag hai. Har case ko dobara chalana lambi playlist ko aur slow kar sakta hai.

**Plan.** Temporary network failure par proposed maximum do automatic retries rakhein. Purana authorized link expire hone ka signal mile to details ek baar refresh karein. `429` par server ka wait time follow karein. Explicit verification par user ko guide karein. Ek host par lagataar failures hon to uski queue ko waqti break dein. Baqi hosts chalte rahein. Manual Retry Failed mein eligible files alag select ho sakein.

- [ ] **Pass jab** Pause ya Delete se pending retries bhi ruk jayen. Controlled runs mein 1 aur 2 videos ke saath 2, 4 aur 8 fragments compare karein. Error count aur total time record karein. Maujooda `-N 8` ko baghair saboot 403 ka sabab na likhein.

**Code** · [retry decisions](../lib/services/download_controller.dart#L4809) · [download options](https://github.com/yt-dlp/yt-dlp#download-options)

### 07 · 720p ki limit aur aadhi save hui playlist

Agar 720p na mile to generic fallback zyada bari video chun sakta hai. Doosra masla tab hai jab ek hi URL playlist mein do martaba aaye aur sirf ek entry save ho.

**Plan.** 720p ko maximum samjhein. 720p → 480p → 360p mein sab se achi available quality lein. Agar sirf 1080p mile to user se poochein. Best aur audio-only ka apna rule barqarar rahe. Preview, actual download, Scheduler aur Retry mein ek hi quality rule lage. Playlist session, entry aur selected format ki stable pehchan save karein. Queue mein save aur actual video download ki failure alag dikhayein.

- [ ] **Pass jab** 55 mein se 50 queue mein save hon aur 5 fail, to restart ke baad bhi sirf wohi 5 dobara add hon. Do same-URL entries mein ek ki success doosri ko clear na kare. Retry se duplicate task na bane. Final file ki resolution aur audio check ho.

**Code** · [playlist selection](../lib/widgets/playlist_downloader_page.dart#L448) · [session](../lib/models/playlist_session.dart) · [format fallback](../lib/services/download_controller.dart#L4809)

## Marhala 3 · Ek click, ek download

### 13 · Browser aur PakDM ka control

Cancel ki request ke baad browser download complete bhi ho sakta hai. Abhi agar dobara status padhne mein error aaye to helper history hatane tak ja sakta hai. [Chrome downloads API](https://developer.chrome.com/docs/extensions/reference/api/downloads#method-cancel) ke mutabiq cancel ki call poori hone par download ki ek se zyada possible states hain.

**Plan.** Ek request ki pehchan browser se desktop tak same rahe. Pehle se complete file aur history bachayein. Status maloom na ho to history na hatayein aur pehle state dobara milayein. Sirf PakDM ki confirmed cancellation par cleanup consider karein. Jis flow mein safe handoff confirm na ho, browser ko control dein. Browser ki global Save As setting na badlein.

- [ ] **Pass jab** Chrome, Brave, Edge aur Firefox mein Save As ON/OFF, browser restart, desktop band, 89 aur 91 second par Start, Alt bypass, single-use link aur doosre download manager ke saath test hon. Har case mein ek hi transfer, ek usable prompt aur complete file ki history safe ho. Browser ka apna prompt suppress na ho sake to us case mein PakDM ka doosra prompt rokna verify ho.

**Code** · [cancel and recovery](../extension/background.js#L645) · [capture status](../lib/main.dart#L272) · [handoff tests](../test/extension_handoff_test.mjs)

### 14 · Queue save fail ho to Retry waqai kaam kare

Disk full par app error state mein ja sakti hai, lekin Details window khuli rehti hai. Is dauran browser bhi resume ho sakta hai. Phir purana Start button expired request dobara bhejta hai.

**Plan.** Agar control PakDM ke paas hai to Details mein Retry valid rahe. Agar browser ko control wapas mil gaya to purana Start band ho aur clear message aaye. Der se aane wali confirmation ko existing task se milayein. Queue disk par save hone ke baad hi success dikhayein. Doosra progress popup na khule.

- [ ] **Pass jab** disk full, write permission missing, double-click, delayed reply aur restart ke har case mein na task gum ho na do dafa chale. Space milne par valid Retry se ek hi entry save ho.

**Code** · [confirmation](../lib/main.dart#L919) · [Details window](../lib/widgets/popup_window_app.dart#L472) · [reliability tests](../test/phase_b_reliability_test.dart)

## Marhala 4 · Sahi link ko sahi screen par bhejna

### 03 · Unselect Unavailable ka sahi matlab

Fast scan se naam mil jana har video ke access ki guarantee nahi. Ek video ko sign-in chahiye ho sakta hai. Kisi ki details network issue ki wajah se missing ho sakti hain.

**Plan.** Available, private/deleted, sign-in required, unavailable aur check failed ko alag rakhein. Confirmed blocked videos skip hon. Sign-in wale items user action ka wait karein. Jinki details nahi aayin unhein dobara check karne ka option mile. Sirf naam ya duration missing hone par private ka label na lagayein.

- [ ] **Pass jab** 55 entries mein ek confirmed private ho to 54 select hon. Agar source khud 54 entries de to 54 hi dikhayein. Missing row invent na karein. Select All, range, invert, search, restart aur Scheduler blocked item ko dobara select na karein.

**Code** · [source states](../lib/services/media_service.dart#L66) · [stored states](../lib/models/playlist_session.dart#L4) · [mapping](../lib/widgets/playlist_downloader_page.dart#L211)

### 04 · Playlist sirf Playlist Downloader mein

Standalone Windows popup abhi poori playlist ke names aur URLs seedha queue ko bhej sakta hai. Is raste mein selection aur quality miss ho sakti hai.

**Plan.** Playlist link par pehle “Open in Playlist Downloader” dikhayein. User ke click par wahin fetch ho. Video ke link mein `watch?v=…&list=…` ho to default sirf woh video rahe. Manual Add, Android Share, built-in browser aur extension sab mein same rule ho.

- [ ] **Pass jab** playlist ek dafa fetch ho, user ki chuni hui videos aur quality hi queue mein jayen, Cancel par kuch add na ho. Start aur Scheduler dono par poori save ke baad hi playlist clear ho.

**Code** · [standalone popup](../lib/widgets/popup_window_app.dart#L408) · [desktop route](../lib/main.dart#L937) · [media dialog](../lib/widgets/media_download_dialog.dart)

### 11 · Homepage aaye to seedhi guidance

Agar app ko sirf social website ka home link mile to usay pata nahi hota kis video par click hua tha.

**Plan.** Download screen par message aaye “Video ya Reel alag khol kar uska link share karein.” Normal browsing chalti rahe. Yeh correction purani extension ke saath bhi useful hai.

- [ ] **Pass jab** bare homepage par misleading login error na aaye. Direct Reel, watch link, valid playlist aur actual login-required video apne sahi flow mein jayen.

**Code** · [media service](../lib/services/media_service.dart) · [manual add](../lib/widgets/add_download_dialog.dart) · [standalone popup](../lib/widgets/popup_window_app.dart)

## Marhala 5 · Companion ka ek combined update

### 10 · Feed mein isi post ki video

Test feed mein direct stream na mili to homepage gaya. Purani stream bach gayi thi to pichli video ja sakti thi. Alag Reel par address bar mein specific link hota hai.

**Plan.** Click ko current video, uske post card, frame aur page se match karein. Scroll, page change ya player reuse par purani video ki entries alag karein. Wazeh post link mile to woh bhejein. Do links ka faisla na ho sake to direct post kholne ko kahein. Signed stream URL ko jaisa mila waisa rakhein.

- [ ] **Pass jab** A → B → A scroll, autoplay, do visible players, iframe aur delayed response mein sirf clicked video aaye. Facebook, X aur Reddit alag check hon. Instagram, TikTok, YouTube watch aur Shorts ki pehle se chalti detection bhi dobara test ho.

**Code** · [player button](../extension/player_button.js#L210) · [site adapters](../extension/site_adapters.js) · [media storage](../extension/background.js#L248)

### 12 · Saaf video options aur playable result

Ek hi naam ke 720p aur 1080p links alag bach sakte hain lekin label same nazar aa sakta hai. Ek chhota fragment bhi doosre detection raste se menu mein wapas aa sakta hai.

**Plan.** Network response aur page se aayi information mila kar ek list banayein. Known fragment ko sirf URL dekh kar wapas na laayein. Valid direct video ki range support ko akela rejection ka sabab na banayein. Quality ka saboot na ho to jhoota 1080p label na dikhayein. Pehle 1–4 meaningful choices, extra valid qualities zaroorat par accessible hon. Badge, floating list aur toolbar ka count ek hi source se ho.

- [ ] **Pass jab** signed MP4, same path ki do qualities, HLS, DASH aur standalone TS sahi dikhte hon. Chhote segments, `undefined` aur manifest ka 2 KB size video ke taur par na dikhein. Download ke baad title, duration, seek, audio aur video verify hon.

**Code** · [page hook](../extension/page_hook.js) · [classification](../extension/background.js#L268) · [popup](../extension/popup.js) · [media tests](../test/extension_media_contract_test.mjs)

**Store strategy.** Points 10, 12 aur 13, aur 14 ka browser wala hissa ek hi Companion candidate mein test karein. Firefox MV2 aur Chromium MV3 barqarar rakhein. Protocol v3 par purani app + purani extension, nayi app + purani extension, purani app + nayi extension, nayi app + nayi extension chaaron combinations check hon. New behavior ko supported capabilities tak rakhein. Exact upload ZIPs mein version, host ID, permissions, privacy text, debug files ki absence aur hashes verify hon. Store approvals alag track hon.

## Marhala 6 · 16 · Purane features aur speed ki dobara jaanch

| Test | Pass ki shart |
|---|---|
| Android Share | Slow link A ke foran baad B bhejein. Sirf B nazar aaye. Back, bahar tap, Cancel aur successful Start par pichli app dikhe. Launcher se purana link replay na ho. |
| Android navigation | Do browser tabs aur ek download khula ho. Share ke baad tabs, scroll aur active download bachay rahen. Playlist par jane se app khuli rahe. Landscape aur portrait mein buttons accessible hon. |
| Social video | Quality milte hi dikhayein. Size ke liye max 2 parallel requests hon. Size late ya unknown ho to Start na ruke. Naya link khulne par purane size ka result apply na ho. |
| Windows aur Android folders | Details ka folder final location se mile. Flat, custom, playlist, purani file aur Android resume URI alag check hon. |
| Built-in browser | Pehli navigation se Shield ready ho. Login, player, seek, download button aur tabs kaam karein. 10 reload ke baad memory aur UI compare hon. |
| CPU aur scrolling | Same device par idle 5 min, phir 0, 300 aur 1,000 items par CPU, RAM, slow frames aur refresh hone wali rows measure karein. Scheduler aur network guards waqt par chalain. |
| Baaqi app | Windows minimize, tray, restore, resize, Android notifications, HTTP resume, torrents, import/export, wildcard, speed limit, settings, history-only clear aur Delete All confirmation ka smoke test ho. |

- [ ] **Pass jab** Windows aur physical Android par results likhe hon. Android 15 se purana phone aur 15+ device alag cover karein. `CPH2711` ka Android version aur page size pehle check ho. Kisi unavailable device ko pass na likhein.

**Code** · [Share lifecycle](../lib/main.dart#L859) · [Android entry](../android/app/src/main/kotlin/com/madreesdigipro/pakdm/MainActivity.kt) · [social size](../lib/services/media_service.dart#L2312) · [folder rules](../lib/services/category_router.dart) · [browser](../lib/widgets/browser_tab_view.dart) · [performance tests](../test/state_perf_test.dart)

## Marhala 7 · 15 · Android APK chhoti karne ka tajurba

| APK | v1.7.4 ka size | Sirf native libraries compress karne ka purana andaza |
|---|---:|---:|
| ARM64 | 34.73 MiB | 18.34 MiB |
| Universal | 94.36 MiB | 46.31 MiB |

Yeh numbers final APK ki guarantee nahi dete. [Android ki guidance](https://developer.android.com/guide/practices/page-sizes) ke mutabiq compressed libraries install ke waqt disk par extract hone se installed storage barh sakti hai.

**Plan.** Ek hi source, same ABI aur same optimization ke do private builds compare karein. Sirf `useLegacyPackaging` badlein. Debug par functionality check karein. Size aur speed ka faisla release jaisi optimized test builds par karein. Kisi public upload ki zaroorat nahi.

- [ ] **Pass jab** APK bytes, installed storage, fresh install, upgrade, cold/warm Share ki 10 runs ka median aur slowest result, RAM, startup aur active transfer record hon. Har ABI ki native libraries check hon. 16 KiB environment mein install, launch aur transfer verify hon. Agar noticeable slowdown, stability issue ya incomplete evidence ho to current packaging rakhein. Is experiment ke liye doosre fixes delay na karein.

**Code** · [Android packaging](../android/app/build.gradle.kts) · [native profile](../rust/Cargo.toml)

## Marhala 8 · Release ka faisla

1. Har marhale par relevant automated tests ke saath kam az kam ek real user workflow check ho. Final candidate par Flutter analyze aur full tests, Rust tests aur Clippy, extension JS suites, native host E2E aur packaging checks chalain. CI ka result exact candidate commit ke saath record ho.
2. Test result mein **Pass**, **Fail** ya **Test nahi hua** likhein. Agar per-user data loss, ghalat video, duplicate transfer, session ka ghalat istemal ya update verification fail ho to mutaliqa candidate rok dein.
3. App ki independent fixes purani Companion ke saath verify kar ke app pehle dena behtar hai. Companion ke saare browser fixes ek reviewed submission per store mein jayen. Store approvals ke baad usi public package se pairing aur download dobara verify karein.
4. Har release ke liye previous working installer, APK aur extension source ki reference, recovery steps aur version compatibility note rakhein. Rollback mein queue aur settings preserve hon. Website, README, checksums aur signed manifest ko actual published assets se milayein.
5. Review ke liye final report mein har point ka result, file changes, pehle aur baad ka farq aur jo test baqi ho woh dein. Implementation, commit, push, store upload aur public release is draft ka hissa nahi hain.
