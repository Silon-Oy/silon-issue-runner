# Vianetsintä — skriptikohtainen hakuteos

Tämä tiedosto on **hakuteos**: sitä ei lueta alusta loppuun vaan hakusanalla — skriptin
nimellä tai exit-koodilla. Ensimmäisen tunnin lukijalle kuuluva aineisto — oirekartta, ajon
tilat (`run.json`), lokien sijainnit, siivous ja hätävarat — on [`README.md`](../README.md)
osiossa 9.

**Lähde on koodi, tämä on peilaus.** Jokaisen exit-koodin autoritatiivinen määritelmä asuu
kyseisen skriptin omassa `# Exit codes:` -otsikkokommentissa. `tests/test-readme.sh` johtaa
odotuksensa suoraan niistä ja vaatii jokaiselle koodille rivin tästä tiedostosta: uusi
exit-koodi ilman dokumentaatioriviä on punainen testi.

---

## Exit-koodit

Useita skriptejä, **kukin oma erillinen exit-koodiavaruutensa**. Sama numero ei tarkoita samaa
asiaa eri skripteissä — tarkista aina, kumpi prosessi exittasi.

### Orkestraattori (`orchestrate.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Onnistui — PR avattu, tai resume peruttiin siististi |
| 1 | Fataali — virheellinen käyttö tai puuttuva `run.json` resumessa. **Myös `poll`-argumentti** (issue #99): automaattinen poiminta on pollerin tehtävä, ei orkestraattorin. Koodi 2 (ei ehdokasta) poistui käytöstä |
| 3 | Lukko-/claim-kilpajuoksu hävitty |
| 4 | Katselmointi esti ajon (vain auto-tila) |
| 5 | Estynyt ennen implementeriä tai implementerissä — worktreen luonti (S4), db-clone, riippuvuusasennus (S7b), testiympäristön provisiointi (S7c) tai implementer palautti BLOCKED. Tarkan syyn ja sen korjauksen kertoo `run.json`-statuksen syykenttä, ks. [`usage-reference.md`](usage-reference.md#käyttötapaukset) käyttötapaus (e) |
| 6 | PR:n avaus epäonnistui |
| 7 | Implementer (S8) aikakatkaistiin tai tapettiin signaalilla — ajo on `--restart`-kelpoinen |
| 8 | **Puuttuva pakollinen riippuvuus tai riittämätön repo-kirjoitusoikeus** — S0-portti kieltäytyi käynnistämästä ajoa; mitään ei lukittu, claimattu eikä luotu. Virheilmoitus nimeää työkalun ja korjauskomennon, tai (#256) puuttuvan Write-roolin — GitHub App -tilassa puuttuvan asennuksen tai oikeuden — ja sen myöntäjän. Ohitus: `RUN_ISSUES_SKIP_REPO_WRITE_CHECK=1` (vain oikeustarkistus) |
| 9 | **Issue on estetty avoimella `blocked_by`-riippuvuudella** — S2b-portti kieltäytyi lukon ja claimin välissä ennen assignaatiota; ajo viimeisteltiin `blocked`-tilaan ja lukko vapautettiin. Portti lukee riippuvuusgraafin suoraan (hakuindeksin sijaan) ja on fail-closed. Issue **ei** saa `needs-human`-labelia: se on odotustila, joka jatkuu itsestään kun estäjä sulkeutuu. Nimetyn ajon voi pakottaa `--force`-lipulla |
| 10 | Odottaa ihmisen katselmointia — jatka komennolla `--resume` |
| 11 | Odottaa tarkennusta — vastaa issuelle, poller jatkaa `--continue`-ajolla |
| 12 | **Issue kantaa `epic`-labelia** — S2c-portti kieltäytyi lukon ja claimin välissä ennen assignaatiota (issue #81). Epic kokoaa ajettavat alaissueet mutta ei ole itse ajettava; ajo viimeisteltiin `blocked`-tilaan (`is_epic_not_runnable`, tai `epic_check_failed` jos labelit lukukelvottomat) ja lukko vapautettiin. Portti lukee labelin suoraan (hakuindeksin sijaan) ja on fail-closed. Issue **ei** saa `needs-human`-labelia (claimia edeltävä portti kuten S2b). Nimetyn ajon voi pakottaa `--force`-lipulla |
| 13 | **Claude-kutsu osui tilauksen käyttörajaan** (S6, S8 tai S9, issue #294). Ajo viimeisteltiin tilaan `usage_limited` (syy `usage_limit`), nollautumisaika kirjattiin `run.json`iin (`usage_limit_reset_at`) ja koneen yhteiseen tiedostoon `$RUN_ISSUES_LOG_DIR/.claude-usage-limit`. Issue **ei** saa `needs-human`-labelia eikä kommenttia. Poller ei aloita tällä koneella Claude-työtä ennen nollautumista, minkä jälkeen se jatkaa ajoa `--restart`illa keskeytyneestä vaiheesta kuluttamatta aikakatkaisubudjettia. Ohitus: `RUN_ISSUES_USAGE_LIMIT_DETECTION=0` |
| 14 | **Ajo sarjoitettiin vanhemman sisarajon perään** (S7, vain auto-tila, issue #338). Cycle review palautti `SERIALIZE #N`, ja `#N` oli S6:ssa listattu saman repon sisarajo, joka aloitettiin ennen tätä ajoa. Runner lisäsi issuelle riippuvuuden "blocked by #N", postasi perustelukommentin, vapautti varauksen ja purki paikalliset artefaktit (`cleanup-run.sh`); ajo viimeisteltiin tilaan `blocked/serialized_behind_sibling`. Issue **ei** saa `needs-human`-labelia: se on odotustila kuten exit 9, ja S2b päästää issuen ajoon, kun `#N` sulkeutuu. Jos `auto-claimed`-labelin poistoa ei voitu varmistaa, ajo päättyy koodiin 15. Hylätty `SERIALIZE` (ei listattu sisarajo, ei vanhempi, jäsentymätön) tai epäonnistunut kaaren kirjoitus ei koskaan päädy tähän eikä koodiin 15: ajo jatkuu `PROCEED`ina ja `state.jsonl` kirjaa `serialize_rejected`- tai `serialize_edge_failed`-tapahtuman |
| 15 | **Ajo sarjoitettiin, mutta varaus jäi voimaan** (S7, vain auto-tila, issue #355). Kuten exit 14, mutta `auto-claimed`-labelin poistoa ei voitu varmistaa, joten odotus ei enää pääty itsestään. Ajo viimeisteltiin tilaan `blocked/serialize_unclaim_failed`, artefaktit jäävät, ja issue saa `needs-human`-labelin ja vastattavan kommentin. Vastaus kommenttiin siivoaa ajon (`scan_blocked_answered`), minkä jälkeen issue odottaa `#N`:n sulkeutumista. `drain-queue.sh` raportoi tämän ihmistä vaativana |
| 16 | **Cycle review totesi löydösissuen vääräksi hälytykseksi** (S7, vain auto-tila, issue #481). Cycle review palautti `DISMISS`, ja issuen runko kantoi auditoinnin `run-issues:finding`-merkinnän. Runner sulki issuen tilaan *not planned* cycle reviewn perustelun kanssa (auditointi ei avaa sitä uudelleen), vapautti varauksen ja purki paikalliset artefaktit (`cleanup-run.sh`); ajo viimeisteltiin tilaan `cancelled/finding_dismissed`. Issue **ei** saa `needs-human`-labelia. `DISMISS` issuella ilman merkintää tai epäonnistunut sulku ei koskaan päädy tähän: `state.jsonl` kirjaa `dismiss_rejected`- tai `dismiss_close_failed`-tapahtuman, ja ajo päättyy BLOCKERina koodiin 4 |

### Asennin (`install.sh`)

Oma avaruus. **Älä sekoita** orkestraattorin tai PR-vahdin koodeihin.

| Koodi | Merkitys |
|---|---|
| 0 | Onnistui (tai `--dry-run` valmis) |
| 1 | Käyttövirhe (tuntematon lippu) |
| 2 | **Kieltäydytty — mitään ei muutettu.** Kohdepolku on jonkun muun omistama, tai `ln -s` ei tuota tällä koneella aitoa symlinkkiä |
| 3 | Apply epäonnistui kesken (odottamaton tiedostojärjestelmävirhe); uusi ajo konvergoi |
| 4 | Valmis, mutta vieras tiedosto varjostaa paketin toimittamaa nimeä — mitään ei ylikirjoitettu |

Miksi exit 2 on haluttu turvakäyttäytyminen, mitä `~/.claude/commands`-hakemistosymlinkki
tarkoittaa ja miten symlink-koetus toimii Windowsissa: [`README.md`](../README.md) osio 3.

### PR-vahti (`pr-watch.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Merge + siivous OK, tai ei tekemistä |
| 1 | Käyttövirhe |
| 2 | Skannaus ei löytänyt ehdokasta |
| 3 | Lukkokilpailu hävitty (toinen vahti tai orkestraattori pitää issueta) |
| 4 | Ei vielä mergettävissä (turvallista yrittää seuraavalla kierroksella). Myös silloin, kun valvojan pushin jälkeinen CI-odotus aikakatkesi ilman tulosta tai PR:n head vaihtui odotuksen aikana (#525): ei pidätystä, vaan seuraava kierros tarkistaa uudelleen |
| 5 | Merge epäonnistui — yritetään seuraavalla kierroksella. Kun GitHub on torjunut mergen samalla headilla `PR_WATCH_MERGE_FAIL_MAX` kertaa (oletus 3), PR pidätetään ihmiselle: `needs-human`-label, kommentti GitHubin syyllä ja ajo `blocked/merge_failed_pr_<n>`. Korjaa syy tai pushaa uusi commit ja poista label. Luonnos-PR:ää ei yritetä mergetä lainkaan (`SKIP_DRAFT`, exit 4), vaan se mergetään, kun se merkitään valmiiksi |
| 6 | Konflikti vaatii ihmisen — AI ei ratkaissut tai CI punainen (`needs-human`-label + kommentti). Myös: ajon worktreetä ei voitu synkata PR:n etäheadiin ennen rebasea (`blocked/worktree_diverged_pr_<n>`); mitään ei rebasettu eikä pushattu |
| 7 | Merge-jälkeinen migraatio epäonnistui |
| 8 | Punainen CI vaatii ihmisen — AI ei korjannut, CI jäi punaiseksi tai yrityskatto täyttyi (`needs-human`-label + kommentti). Myös: valvojan pushaaman headin CI ei raportoinut tulosta `PR_WATCH_CI_NO_REPORT_MAX` kierroksen aikana (`blocked/ci_not_reported_pr_<n>`); kommentti kertoo, ettei CI raportoinut, eikä väitä sitä punaiseksi. Tarkista CI:n ajojono ja poista label. Myös: ajon worktreetä ei voitu synkata PR:n etäheadiin ennen korjausta (`blocked/worktree_diverged_pr_<n>`); mitään ei korjattu eikä pushattu |
| 9 | **`gh` puuttuu tai on autentikoimatta** — P0-portti tarkisti `gh`:n saatavuuden (olemassaolo PATHissa + `gh auth token`) kerran ennen ensimmäistä PR-kutsua, samalla `lib/preflight.sh`-mekanismilla kuin orkestraattorin S0-portti, eikä `gh` ollut käytettävissä. **Pysyvä puute, ei ohimenevä (koodi 4):** korjaa asentamalla `gh` (`brew install gh`) tai autentikoimalla (`gh auth login`). GitHub App -tilassa henkilökohtaisen loginin puute on vain varoitus, ei este |
| 10 | **Merge-portti pidätti PR:n** (#334) — tietoturvakatselmus löysi pidätysrajan ylittäviä löydöksiä, eikä agentti korjannut niitä yrityskaton (`PR_WATCH_MAX_SECURITY_FIXES`) puitteissa, tai katselmus ei käynnistynyt tai tuottanut jäsennettävää tulosta. Katselmus ei toteudu myöskään, jos katselmointiagentti muutti työkopiota (#453): head siirtyi tai seurattu tiedosto muuttui, poistui tai lisättiin indeksiin. Uusi **seuraamaton** tiedosto, jonka katselmuksen aikana ajettu testityökalu jätti (esim. `uv.lock`), ei pidätä: valvoja poistaa täsmälleen katselmuksen aikana syntyneet seuraamattomat polut, kirjaa ne lokiinsa (`removed N untracked file(s)`) ja PR-kommentin tekniseen osaan, eikä koske ennen katselmusta olleisiin. Uusi polku, jota ei voi poistaa tavallisena tiedostona (esim. sisäkkäinen repo), pidättää. PR saa `needs-human`-labelin ja kommentin, joka listaa jäljelle jääneet löydökset; ajo finalisoituu `blocked/security_gate_failed_pr_<n>`. Semanttisen konfliktin portti (#341) pidättää samalla tavalla (`blocked/semantic_gate_failed_pr_<n>`), ja kommentti nimeää konfliktin ja sisar-PR:n. `heavy-run`-PR:n koodikatselmus pidättää niin ikään (`blocked/review_gate_failed_pr_<n>`). Korjaa ja pushaa, sitten poista label: uusi head katselmoidaan. Samaa headia ei katselmoida uudelleen (semanttinen portti katselmoi sen uudelleen, jos base on sillä välin liikkunut), joten hyväksytyt löydökset mergetään käsin. Datamigraation pidätys (#409, `PR_WATCH_ENABLE_DATA_MIGRATION_GATE`) ajetaan ennen portteja ilman agenttia: datan tuhoava lause migraatiotiedostossa tai epäonnistunut skannaus ⇒ `manual-merge`-label ja yksi markerikommentti osumineen; PR mergetään käsin |
| 11 | Vain `--supervise-fix` (valvotun epicin korjauskierros, #541): ei korjattavaa. PR ei ole auki, siltä puuttuu `needs-human`, sen uusin pidätysmerkki puuttuu (label on lisätty käsin), merkin syy ei ole korjattavien listalla (`pr_supervise_fixable_reason`) tai merkin head ei ole PR:n nykyinen head, head on jo yritetty, tai ajolla ei ole käytettävää worktreetä. Mitään ei kirjoitettu. Koodit 3 ja 4 tarkoittavat tässä moodissa lukkokilpailua ja ohimenevää virhettä (luku, fetch, claude-CLI), jotka valvonta yrittää uudelleen seuraavalla tikillä |
| 12 | Vain `--supervise-fix`: kierros kului ilman korjausta (agentti ei committannut, jätti työpuun likaiseksi, kumosi toteutuksen tuotantorivejä CI-korjauksessa, push epäonnistui tai PR mergettiin tai suljettiin kesken). Mitään ei pushattu, haara palautettiin synkattuun headiin (hylätty commit talteen viitteeseen `refs/run-issues/ci-repair-rejected/…`), `needs-human` jää paikalleen ja PR:ään tulee kommentti |
| 13 | Vain `--supervise-fix`: ajon worktreetä ei voitu synkata PR:n etäheadiin. PR pidätetään (`blocked/worktree_diverged_pr_<n>`), mitään ei korjattu eikä pushattu |

### Kokonaistila (`status.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Luenta onnistui |
| 1 | Käyttövirhe (tuntematon lippu tai kelvoton arvo) |
| 2 | Ei watchlistiä, ei yhtään levyllä olevaa repoa, tai `jq` puuttuu |
| 3 | Vajaa luenta — yksi tai useampi `run.json` oli lukukelvoton/virheellinen; dokumentti on silti validi ja täydellinen muun osan osalta (`degraded: true`), ja rikkinäiset polut on listattu `read_errors`-kentässä |

### Statussivun renderöinti (`status-render.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Renderöity — `index.html` ja `status.json` kirjoitettu atomisesti |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva arvo) |
| 2 | Syöte kelvoton — `status.sh` ei tuottanut validia JSONia tai `schema_version` on tuntematon; vanha sivu jää paikoilleen |
| 3 | Kirjoitus epäonnistui (levy täynnä / oikeudet); temp-tiedostot siivotaan, vanha sivu jää ehjäksi |

### Label-vetoinen siivous (`auto-clean.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Siivottu, issue suljettu, `auto-clean`-label poistettu |
| 1 | Käyttövirhe tai remotea ei voitu selvittää |
| 3 | Issuen lukko on toisella ajolla — turvallista yrittää seuraavalla tikillä |
| 4 | Issuen `completed`-ajolla on **avoin** (tai selvittämätön) PR — ei siivottu, `auto-clean-skipped` lisätty. Mergetyn/suljetun PR:n ajo siivotaan normaalisti |
| 5 | Tältä koneelta ei löydy ajoja tälle issuelle — `auto-clean-skipped` lisätty ja kommenttiin kirjattu konekohtainen ohje |
| 6 | Purku (`cleanup-run.sh`) epäonnistui |

Koodit 4 ja 5 eivät ole virheitä vaan **kieltäytymisiä**: siivous ei koske avoimen PR:n ajoon
eikä arvaile toisen koneen tilaa. `completed`-ajon PR-tila luetaan run.jsonin `pr_url`ista
(`gh pr view --json state`): vain aidosti `OPEN` — tai selvittämätön tila (fail-closed) —
kieltäytyy, `MERGED`/`CLOSED` siivotaan ja issue suljetaan. `auto-clean-skipped` on
silmukkasuoja — poista se käsin, kun olet hoitanut asian, jos haluat siivouksen yrittävän
uudelleen.

### Label-vetoinen nollaus (`auto-reset.sh`)

Oma avaruutensa, ei siivouksen jatke — numerot sattuvat osumaan yhteen, mutta niitä ei ole
yhtenäistetty eikä pidä yhtenäistää.

| Koodi | Merkitys |
|---|---|
| 0 | Purettu, **issue jätetty auki**, `auto-reset`-label poistettu — issue palaa poimintaan |
| 1 | Käyttövirhe tai remotea ei voitu selvittää |
| 3 | Issuen lukko on toisella ajolla — turvallista yrittää seuraavalla tikillä |
| 4 | Issuen `completed`-ajolla on **avoin** (tai selvittämätön) PR, tai ajon haaralla on avoin PR tai sen PR:ien tilaa ei saatu luettua — ei purettu, `auto-reset-skipped` lisätty. Nollaus tuottaisi samalle issuelle toisen PR:n (tai uuden ajon push hylättäisiin avoimen PR:n haaraan), joten sulje PR ensin |
| 5 | Tältä koneelta ei löydy ajoja tälle issuelle — `auto-reset-skipped` lisätty ja kommenttiin kirjattu konekohtainen ohje |
| 6 | Purku (`cleanup-run.sh`) epäonnistui |

Portit ovat kirjaimellisesti samat rivit kuin siivouksessa (`lib/teardown.sh`), joten myös
kieltäytymiset osuvat samoihin kohtiin. Ero on lopputuloksessa: **issueta ei suljeta eikä avata
uudelleen**, ja onnistuneen purun jälkeen issue täyttää poimintaehdot heti. Lisäksi nollaus
poistaa ajon remote-haaran, kun sen kaikki PR:t on suljettu tai mergetty (tai PR:ää ei ole ja
haara on runnerin oma `auto-run/…`), koska uusi ajo saa saman haaranimen ja jäänne hylkäisi sen
pushin (`blocked/git_push_failed`). Poisto kirjataan pollerin lokiin ja nollauskommenttiin.

### Yksittäisen ajon pysäytys (`stop-run.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Pysäytetty (tai `--dry-run` tulosti suunnitelman) |
| 1 | Käyttövirhe (tuntematon lippu, puuttuva tai ristiriitainen kohde) |
| 2 | Kohdetta ei löytynyt (myös arkistoon osoittava `--run-dir`) |
| 3 | `--issue` osui useampaan ajoon — tarkenna `--run-dir`illä |
| 4 | Vieras host — ajo kuuluu toiselle koneelle; mihinkään ei koskettu |
| 5 | Terminaalitilassa oleva ajo — käytä `--force`ia; mihinkään ei koskettu |

`stop-run.sh` pysäyttää **yhden** elävän ajon hallitusti: tappaa tmux-session, viimeistelee ajon
`blocked/stopped_by_operator`-tilaan, lisää `needs-human`-labelin ja tilannekommentin. Se **ei
ole siivous** — worktree, haara ja run-dir jäävät koskematta (purku jää `cleanup-run.sh`ille tai
`auto-clean`-labelille). Ei `--all`-lippua eikä oletuskohdetta: massapysäytys on koko
orkestraattorin pysäyttäminen (`launchctl`), ei tämän skriptin asia.

### Epicin käynnistys ja keskeytys (`run-epic.sh`)

Koodit 1/2/3/5 ovat yhteisiä molemmille moodeille; 4 on vain käynnistys, 6 vain `--stop`.

| Koodi | Merkitys |
|---|---|
| 0 | Käynnistys: validoitu + propagoitu. `--stop`: epic kokonaan pysäytetty (kaikki elävät lapsiajot pysäytetty, ajolabelit poistettu). Tai `--dry-run` tulosti suunnitelman |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva tai epäkelpo epic-numero / `--stop` yhdessä `--start-now`n kanssa) |
| 2 | Epic-issueta ei löytynyt tai se ei ole avoin |
| 3 | Epic ilman alaissueita — ei propagoitavaa/pysäytettävää |
| 4 | Käynnistys: syklinen `blocked_by`-graafi alaissueiden välillä — sykli nimetään, mitään ei kirjoiteta |
| 5 | Lukuvirhe — lapsijoukkoa tai `blocked_by`-graafia ei saatu luettua (fail-closed) |
| 6 | `--stop`: osittainen — epic vapautettiin poiminnasta mutta ≥1 elävää lapsiajoa ei voitu pysäyttää (vieras kone / terminaalitila ilman `--force`ia / moniselitteinen / delegoitu `stop-run.sh` epäonnistui). Muu käsiteltiin; täysi pysäytys on 0 |

`run-epic.sh` validoi epicin rakenteen **ennen mitään kirjoitusta** (suunnittele–sovella kuten
`install.sh`) ja propagoi sitten ajolabelit alaissueille **samalla jaetulla funktiolla** kuin
pollerin epic-skannaus. `--dry-run` tulostaa raportin kirjoittamatta; `--start-now` käynnistää
ensimmäisen ajokelpoisen alaissueen heti. `--stop` **keskeyttää** epicin: se pysäyttää elävät
lapsiajot delegoimalla `stop-run.sh`:lle ja vapauttaa jonossa olevat poistamalla ajolabelit
**ensin epiciltä, sitten avoimilta lapsilta** (järjestys estää pollerin re-propagoinnin).

### Lapsen lisäys käynnissä olevaan epiciin (`epic-add-child.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Lapsi lisätty (kaikki kirjoitukset onnistuivat), tai `--dry-run` tulosti suunnitelman |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva tai epäkelpo epic-numero / puuttuva otsikko tai lukukelvoton runkotiedosto / väärä `--run-path` / `--repo` tai `--remote` ei resolvoidu) |
| 2 | Epiciä ei löytynyt, se ei ole avoin tai siltä puuttuu `epic`-label — mitään ei kirjoitettu |
| 3 | Kieltäytyminen: automaation katto (`RUN_ISSUES_EPIC_ADD_CHILD_MAX`) on täynnä tai samanniminen avoin lapsi on jo olemassa — mitään ei kirjoitettu |
| 4 | Lukuvirhe (epic, alaissuet tai estäjä) — fail-closed, mitään ei kirjoitettu |
| 5 | Lapsi-issuen luonti epäonnistui — mitään ei kirjoitettu |
| 6 | Osittainen: lapsi luotiin, mutta sub-issue-linkki, riippuvuus tai `wip`-poisto epäonnistui. Lapsi jää `wip`iin (ei poimita), ja epicin kommentti nimeää epäonnistuneen kirjoituksen |

Lapsi luodaan `wip`-labelin kanssa ja `wip` poistetaan viimeisenä, koska pollerin epic-skannaus
propagoi ajolabelit jokaiselle avoimelle alaissuelle: linkitetty lapsi ilman riippuvuuttaan
poimittaisiin muuten ennen estäjäänsä. Automaation lisäykset lasketaan lasten rungon markerista
GitHubista; ihmisen lisäys ei kuulu kattoon.

### Epicin katselmus (`epic-review.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Kriteerit täyttyvät (kirjattu, tai `--dry-run`), tai uutta katselmuskierrosta ei ole aiheellista ajaa: viimeisin kierros täytti kriteerit, tai löysi puutteita eikä yksikään laukaisin ole täyttynyt sen jälkeen, tai kierroskatto on jo kirjattu, tai jokin alaissue on taas auki (agenttia ei kutsuttu, mitään ei kirjoitettu) |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva tai epäkelpo epic-numero / `--repo` ei ole git-repo / `--remote` ei resolvoidu) |
| 2 | Epic-issueta ei löytynyt, se ei ole avoin tai siltä puuttuu `epic`-label — mitään ei kirjoitettu |
| 3 | Epic ilman alaissueita — ei katselmoitavaa, mitään ei kirjoitettu |
| 4 | Lukuvirhe — lapsijoukkoa tai katselmusaineistoa ei saatu luettua (fail-closed: osittaista aineistoa ei katselmoida) |
| 5 | Ei tuomiota — katselmusagentti ei käynnistynyt, aikakatkesi tai ei tuottanut jäsennettävää tulosta. Mitään ei kirjoitettu, joten uusi ajo yrittää uudelleen |
| 6 | Löydöksiä — kommentti ja `epic-attention` kirjattu, tai kirjattaisiin (`--dry-run`) |
| 7 | Tuomio saatiin tai kierroskatto täyttyi, mutta GitHub-kirjoitus epäonnistui (label ja/tai kommentti). Jos kommentti ehti perille, sen marker kuluttaa kierroksen — lisää puuttuva label käsin. Puuttuva `epic-attention` laukaisee löydöksiin päättyneen kierroksen jälkeen uusintakierroksen, jota kierroskatto rajaa |
| 8 | Epic piti sulkea (`--close-on-met`), mutta sitä ei suljettu: kriteerit täyttyvät ja tulos kirjattiin, mutta sulkusääntö kieltäytyi (`epic-attention` on yhä epicillä, uudelleenluettu epic ei vahvista kierrosta, tai automaattinen sulku on pois: `RUN_ISSUES_EPIC_AUTO_CLOSE=0` tai `epic-keep-open`), tai kierroskaton jatkoissueen tai sulun kirjoitus epäonnistui. Epic jää auki, eikä marker päästä arviota toistumaan — sulje epic käsin; kattotapauksessa poller yrittää uudelleen luomatta toista jatkoissueta |
| 9 | Kierroskatto (`RUN_ISSUES_EPIC_REVIEW_ROUNDS`, oletus 3) täyttyi — kertaluonteinen huomio (kommentti ja `epic-attention`) kirjattu, tai kirjattaisiin (`--dry-run`). Agenttia ei kutsuttu, ja löydökset jäävät ihmiselle. Lipulla `--close-on-met` (automaattinen sulku, #546) huomion sijaan löydökset siirtyvät yhteen jatkoissueen ilman ajolabeleita, ja epic suljetaan |

`epic-review.sh` on oletuksena ihmisen käynnistämä. Poller käynnistää sen vain, kun
`poller.env` asettaa `RUN_ISSUES_EPIC_AUTO_REVIEW=1` (#446). Epiciä se sulkee vain lipulla
`--close-on-met` (poller antaa sen, kun `RUN_ISSUES_EPIC_AUTO_CLOSE` ei ole `0`) ja vain
automaattisen sulun säännöllä (#546); lapsiin se ei koske eikä mergeä. Rakenne ja katselmuskierrokset: [`epic-orchestration.md`](epic-orchestration.md) §4.4.

### Epicin tapahtumaloki (`epic-log.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Luku onnistui (myös silloin, kun `--since`-numeron jälkeen ei ole tapahtumia) |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva tai epäkelpo `--owner-repo`, `--epic` tai `--since`) |
| 2 | Epicillä ei ole lokia: kirjaus ei ole päällä (`RUN_ISSUES_EPIC_LOG`), tai poller ei ole vielä nähnyt epicissä muutosta |

Lokin kirjoittaa poller (`RUN_ISSUES_EPIC_LOG=1`); ensimmäinen tilakuva on lähtötaso eikä
tuota rivejä, joten loki syntyy vasta ensimmäisestä muutoksesta.

### Epicin valvontaikkuna (`watch-epic.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Luettu (myös silloin, kun lokia ei vielä ole — siitä tulostetaan ilmoitus), tai `--mark` tallensi lukukohdan |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva tai epäkelpo `--epic`, `--owner-repo` tai `--mark`) |
| 2 | `--enable`: issue ei ole avoin epic (puuttuu, suljettu tai ei `epic`-labelia). Mitään ei kirjoitettu |
| 3 | `--enable`: epicin labelien luku tai `supervised`-labelin lisäys GitHubiin epäonnistui |
| 4 | Lukukohtatiedoston kirjoitus epäonnistui (`$XDG_STATE_HOME/run-issues/watch-epic/`) |

`watch-epic.sh` on komennon `/issue-runner:watch-epic` lukupuoli. Se ei kirjoita lokihakemistoon
eikä tee valvontatoimia; ainoat kirjoitukset ovat `supervised`-label (`--enable`, käyttäjän oma
`gh`-tunnus) ja session lukukohta.

### Julkaisu julkiseen peiliin (`publish-release.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Julkaistu tai ajan tasalla, tai `--dry-run` tulosti suunnitelman, tai vahvistus peruttiin |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva `--target`) |
| 2 | Lähdepuu ei ole julkaistavissa: ei git-repo, likainen työpuu, puuttuva `origin/main`, `HEAD != origin/main` tai `LICENSE` puuttuu. Mitään ei kirjoitettu |
| 3 | Vuotoportti kieltäytyi: kielletty termi löytyi työpuusta (osumat `tiedosto:rivi`-muodossa), denylist oli tyhjä/lukukelvoton tai korvaus sisältää kielletyn termin. Mitään ei kirjoitettu |
| 4 | Historiaportti kieltäytyi: uudelleenkirjoitettu historia sisältää yhä kielletyn termin viestissä, polussa tai blobissa. Mitään ei kirjoitettu |
| 5 | Julkaisu epäonnistui: kohteeseen ei saatu yhteyttä, tai push ei ollut fast-forward eikä `--force` annettu. Paikallinen repo on silti muuttumaton |
| 6 | `git filter-repo` puuttuu tai uudelleenkirjoitus kaatui — työkaluvirhe, ei sisällön kieltäytyminen |

`publish-release.sh` julkaisee paketin julkiseen peiliin **historia uudelleenkirjoitettuna**
([`usage-reference.md`](usage-reference.md#julkaisu-julkiseen-peiliin-publish-releasesh)). Viisi fail-closed-porttia ajetaan ennen mitään
kirjoitusta; kaksi niistä on vuotoportteja, joista toinen tarkistaa työpuun ja toinen
uudelleenkirjoitetun historian jokaisen viestin, polun ja blobin.

### Self-update (`self-update.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Tikki valmis, tai siististi ohitettu (idle-portti / kill-switch / pull-vartio). Pull on aina fail-soft: verkkovirhe tai jäljessä oleva `main` on NOTE, ei virhe — seuraava tikki yrittää uudelleen |
| 1 | Käyttövirhe (tuntematon lippu) |
| 2 | Asennusvaihe epäonnistui odottamatta (asentajan exit ei ∈ {0,2,4}); lokitettu, seuraava tikki yrittää uudelleen. Asentajan oma refuse (2) / conflict (4) on NOTE eikä yllä tänne |

`self-update.sh` pitää asennetun paketin ajan tasalla ([`README.md`](../README.md) §7.10): kehittäjäkoneella vartioitu
`git pull --ff-only` + `install.sh`, ylläpitäjän submodule-koneella vain `install.sh` (pull
ohitetaan aina). Idle-portti ohittaa koko tikin, jos koneella on elävä ajo. Kill-switch:
`RUN_ISSUES_SELF_UPDATE=0`.

### Ohjaamon toimintopalvelu (`action-server.sh`)

Kääre omistaa elinkaaren ja delegoi socketin `lib/action-service.py`:lle `exec`illä, joten
**Pythonin exit-koodi on prosessin exit-koodi** — siksi koodit jakautuvat siihen, mitä kääre
päättää ennen `exec`iä (1/2) ja mitä palvelu päättää (0/3/4).

| Koodi | Merkitys |
|---|---|
| 0 | Puhdas exit — host-portti no-op, `--check` OK, tai palvelu pysähtyi SIGTERMiin |
| 1 | Käyttövirhe (tuntematon lippu) |
| 2 | Puuttuva pakollinen riippuvuus (`python3` / `jq` / Tailscale-CLI) — ennen `exec`iä |
| 3 | Bind epäonnistui — ei Tailscale-osoitetta johon sitoa (ei koskaan wildcard), tai portti varattu. launchd `KeepAlive` yrittää uudelleen — tämä on boot-ennen-tailnetiä-toipuminen |
| 4 | Konfiguraatio kieltäytyy — ei sallittua identiteettiä, tokenia eikä originia (fail-closed) |

### Ohjaamon toiminnon delegointi (`action-dispatch.sh`)

Ohut kuori: jokainen neljästä toiminnosta delegoi olemassa olevalle skriptille tai labelille
eikä toteuta purku-, merge- tai restart-logiikkaa itse.

| Koodi | Merkitys |
|---|---|
| 0 | Delegoitu komento onnistui |
| 1 | Käyttövirhe (tuntematon toiminto / puuttuva tai virheellinen selektori) |
| 2 | Delegoitu komento **epäonnistui** — sen tuloste on stdout/stderrissä sellaisenaan (turvamalli [`README.md`](../README.md) §7.9: näytä virhe, älä yritä itse) |
| 3 | Delegoitava puuttuu (skripti ei suoritettavissa, tmux puuttuu restartista) |

### Kooste (`status-digest.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Lähetetty, tai ei lähetystarvetta (muuttumaton tilanne ilman `--force`) |
| 1 | Käyttö- tai syötevirhe |
| 2 | Tuntematon `schema_version` — ei lähetystä |
| 3 | Lähetys epäonnistui; runko on silti stdoutissa |

### Tietoturva-auditointi (`security-audit.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Auditointi valmis ja issuet kirjoitettu (myös silloin kun löydöksiä ei ole), tai `--dry-run` tai pelkkä `--group` valmis |
| 1 | Käyttövirhe (myös `--write` ilman `--group`ia tai yhdessä `--dry-run`in kanssa) |
| 2 | Repo, remote tai sen oletushaara ei resolvoidu (`<remote>/HEAD` puuttuu ⇒ `git remote set-head <remote> -a`), tai `git`/`jq`/`gh` puuttuu |
| 3 | Auditointia ei tapahtunut: agentti ei käynnistynyt, tulos oli tyhjä tai jäsentymätön, tai agentti muutti worktreetä. `--group`: myös ryhmittelyagentin epäonnistuminen tai hylätty suunnitelma (löydös puuttuu tai on kahdessa ryhmässä, tuntematon riippuvuus, kehä). Mitään ei kirjoitettu, eikä tämä ole "ei löydöksiä". Työhakemisto jätetään tarkasteltavaksi (polku stderrissä) |
| 4 | GitHub-luku tai -kirjoitus epäonnistui. Issueita voi olla luotu osittain; uusi ajo ei monista niitä |
| 5 | Auditointi valmis, mutta vähintään yksi skanneri epäonnistui: sen luokka jäi tarkistamatta deterministisesti. Epäonnistumisesta ei luoda issueta |
| 6 | Koodi muuttumaton edellisen onnistuneen auditoinnin jälkeen: agenttikierros ohitettiin ja vain skannerit ajettiin. Ajastus kirjaa tämän onnistumiseksi (`unchanged`). Vain ajastetussa ajossa; käsiajo ja `--dry-run` auditoivat aina kokonaan |
| 7 | Vain skannerit oli määrä ajaa (`--scanners-only` tai muuttumaton koodi), eikä yhtään skanneria ole asennettu: mitään ei tarkistettu, joten tulos ei ole puhdas. Ajastus kirjaa epäonnistumisen (`no_scanner`) ja yrittää uudelleen `RUN_ISSUES_AUDIT_RETRY_HOURS`-ajan päästä |

### Riippuvuusskannaus (`dependency-scan.sh`)

`security-audit.sh --scanners-only`: samat skannerit ja sama issue-politiikka ilman agenttikutsua.

| Koodi | Merkitys |
|---|---|
| 0 | Skannaus valmis ja issuet kirjoitettu (myös silloin kun löydöksiä ei ole), tai `--dry-run` valmis |
| 1 | Käyttövirhe |
| 2 | Repo, remote tai sen oletushaara ei resolvoidu, tai `git`/`jq`/`gh` puuttuu |
| 4 | GitHub-luku tai -kirjoitus epäonnistui. Issueita voi olla luotu osittain; uusi ajo ei monista niitä |
| 5 | Skannaus valmis, mutta vähintään yksi skanneri epäonnistui. Epäonnistumisesta ei luoda issueta |
| 7 | Yhtään skanneria (`gitleaks`, `osv-scanner`) ei ole asennettu: mitään ei tarkistettu. Ajastus kirjaa epäonnistumisen ja yrittää uudelleen |

### Koherenssiauditointi (`coherence-audit.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Auditointi valmis ja issuet kirjoitettu (myös silloin kun löydöksiä ei ole tai uusia runnerin PR:iä ei ole mergetty), tai `--dry-run` tai pelkkä `--group` valmis. Kursori siirtyy vain tällä koodilla, eikä `--dry-run`illa tai pelkällä `--group`illa |
| 1 | Käyttövirhe (myös `--write` ilman `--group`ia tai yhdessä `--dry-run`in kanssa) |
| 2 | Repo, remote tai sen oletushaara ei resolvoidu (`<remote>/HEAD` puuttuu ⇒ `git remote set-head <remote> -a`), tai `git`/`jq`/`gh` puuttuu |
| 3 | Auditointia ei tapahtunut: agentti ei käynnistynyt, tulos oli tyhjä tai jäsentymätön, tai agentti muutti worktreetä. `--group`: myös ryhmittelyagentin epäonnistuminen tai hylätty suunnitelma. Mitään ei kirjoitettu, kursori ei siirry, eikä tämä ole "ei löydöksiä" |
| 4 | GitHub-luku tai -kirjoitus epäonnistui: PR-joukko, muutospinta, issue-indeksi tai issuen kirjoitus. Kursori ei siirry, joten seuraava ajo katselmoi samat PR:t; dedup estää duplikaatit |

### Laatuauditointi (`quality-audit.sh`)

Koodit 0–4 tarkoittavat samaa kuin tietoturva-auditoinnissa. Skannerikoodeja 5–7 ei ole, koska laatuauditointi ei aja skannereita.

| Koodi | Merkitys |
|---|---|
| 0 | Auditointi valmis ja issuet kirjoitettu (myös silloin kun löydöksiä ei ole), tai `--dry-run` tai pelkkä `--group` valmis |
| 1 | Käyttövirhe (myös `--write` ilman `--group`ia tai yhdessä `--dry-run`in kanssa) |
| 2 | Repo, remote tai sen oletushaara ei resolvoidu (`<remote>/HEAD` puuttuu ⇒ `git remote set-head <remote> -a`), tai `git`/`jq`/`gh` puuttuu |
| 3 | Auditointia ei tapahtunut: agentti ei käynnistynyt, tulos oli tyhjä tai jäsentymätön, tai agentti muutti worktreetä. `--group`: myös ryhmittelyagentin epäonnistuminen tai hylätty suunnitelma. Mitään ei kirjoitettu, eikä tämä ole "ei löydöksiä" |
| 4 | GitHub-luku tai -kirjoitus epäonnistui. Issueita voi olla luotu osittain; uusi ajo ei monista niitä |

### Katselmointiohjeen ehdotus (`review-guide-audit.sh`)

Koodit 0–4 tarkoittavat samaa kuin laatuauditoinnissa.

| Koodi | Merkitys |
|---|---|
| 0 | Valmis: ehdotus kirjoitettiin tai oli jo olemassa, agentti ei löytänyt ohjeesta aukkoa, tai repo on kieltäytynyt ehdotuksista (väli `0`); tai `--dry-run` valmis |
| 1 | Käyttövirhe |
| 2 | Repo, remote tai sen oletushaara ei resolvoidu (`<remote>/HEAD` puuttuu ⇒ `git remote set-head <remote> -a`), tai `git`/`jq`/`gh` puuttuu |
| 3 | Päivitysarviota ei tapahtunut: agentti ei käynnistynyt, tulos oli tyhjä tai jäsentymätön, tai agentti muutti worktreetä. Mitään ei kirjoitettu |
| 4 | GitHub-luku tai -kirjoitus epäonnistui (avointen PR:ien listaus, issue-indeksi tai issuen kirjoitus). Mitään tai vain osa kirjoitettiin; uusi ajo ei monista ehdotusta |
| 6 | Ei ehdotettavaa: `REVIEW.md` on olemassa eikä päivityskynnys täyty, tai auki oleva PR muuttaa jo tiedostoa. Ajastus lukee tämän onnistumiseksi (`unchanged`) |

PR, joka muuttaa kohderepon `REVIEW.md`:tä, ei mergeydy automaattisesti: PR-vahti luokittelee sen `SKIP_REVIEW_GUIDE`, kirjaa sen ja kommentoi kerran headia kohti, vaikka PR:llä olisi merge-label. Mergeä PR käsin tarkistuksen jälkeen.

### Evolutionin havaintojen kooste (`evolution-digest.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Raportti tuotettu, myös silloin kun havaintoja ei ole |
| 1 | Käyttövirhe (tuntematon lippu, virheellinen arvo, `--json` ja `--claude` yhdessä), `--escapes`-tiedosto puuttuu tai ei ole `escape-trace.sh --json` -dokumentti, tai `--out`-tiedostoa ei voi kirjoittaa |
| 2 | Watchlist puuttuu, yksikään repo ei ole levyllä tai `jq` puuttuu |
| 3 | `--claude`-ryhmittely epäonnistui. Mekaaninen raportti tuotettiin sen tilalle |

### Löydösten jäljitys (`escape-trace.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | Raportti tuotettu, myös silloin kun issueissa ei ole yhtään `tiedosto:rivi`-viittausta. Yksittäisen viittauksen epäonnistunut blame tai GitHub-luku ei muuta koodia: rivi luokitellaan `tuntematon` ja syy näkyy `note`-sarakkeessa |
| 1 | Käyttövirhe (tuntematon lippu, puuttuva arvo, `--issues` ja `--label` yhdessä tai kumpikin puuttuu, `--at` ei ole commit) |
| 2 | `--repo` ei ole git-työpuu, remote ei ole github.com-remote, `<remote>/HEAD` ei resolvoidu ilman `--at`-lippua (⇒ `git remote set-head <remote> -a`), tai `git`/`gh`/`jq` puuttuu |
| 3 | Issueiden luku GitHubista epäonnistui |

### Katselmoijan regressioaineisto (`review-eval.sh`)

| Koodi | Merkitys |
|---|---|
| 0 | `add`/`list` onnistui; `run`: jokaisen tapauksen vika löytyi |
| 1 | Käyttövirhe (tuntematon alikomento tai lippu, puuttuva tai virheellinen arvo, virheellinen tapaustunniste, `--gate semantic`) |
| 2 | `git`/`gh`/`jq` puuttuu, aineistossa ei ole tapauksia, nimettyä tapausta ei ole tai se ei ole validi, tai (`run`) claude-CLI ei käynnisty |
| 3 | GitHubin luku epäonnistui, tai `add` ei voinut johtaa tunnettua vikaa: PR:ää ei ole mergetty, peruutusta tai jälkikorjausta ei löytynyt (⇒ `--fix`), korjaus ei jaa yhtään tiedostoa PR:n kanssa tai peruutetulta PR:ltä puuttuu `--location` |
| 4 | `add`: tapaus on jo olemassa (⇒ `--force` korvaa) |
| 5 | `run`: vähintään yksi tapaus `missed` — katselmoija ei osoittanut tunnettuun vikaan |
| 6 | `run`: vähintään yksi tapaus `launch_failed` eikä yhtään `missed`iä. Syy näkyy tapauksen rivillä |

---

## PR-pidätyksen merkki (rajapinta)

Kun PR-vahti pidättää PR:n ihmiselle `needs-human`-labelilla (exit 5 kattorajalla, 6, 8 ja 10
yllä), se kirjoittaa pidätyksen yhdellä funktiolla (`pr-watch.sh`:n `_pr_hold`). Pidätyksessä
syntyy kolme koneluettavaa jälkeä. Niiden muoto on **rajapinta**: muut työkalut saavat lukea
niitä, ja muutos niihin on rikkova muutos.

**1. PR-kommentin ensimmäinen rivi** on täsmälleen

```
<!-- run-issues:pr-held reason=<syy> head=<sha> -->
```

Sen jälkeen tulee tyhjä rivi ja ihmiselle kirjoitettu selitys. `<sha>` on pidätetyn headin
täysi tai lyhyt heksamuotoinen commit-tunniste, tai `unknown`, jos headia ei saatu luettua.
`<syy>` on yksi seuraavista:

| Syy | Milloin | Ajon `blocked_reason` |
|---|---|---|
| `merge_failed` | GitHub torjui mergen `PR_WATCH_MERGE_FAIL_MAX` kertaa samalla headilla | `merge_failed_pr_<n>` |
| `ci_red_after_resolution` | Rebase pushattiin, mutta CI oli punainen | `ci_red_after_resolution_pr_<n>` |
| `ci_not_reported` | Valvojan pushaaman headin CI ei raportoinut tulosta `PR_WATCH_CI_NO_REPORT_MAX` kierroksen aikana | `ci_not_reported_pr_<n>` |
| `rebase_conflict` | AI ei ratkaissut rebase-konfliktia; rebase peruttiin | `rebase_conflict_pr_<n>` |
| `ci_repair_failed` | CI-korjausagentti ei saanut CI:tä vihreäksi, ei käynnistynyt tai yrityskatto täyttyi | `ci_repair_failed_pr_<n>` |
| `worktree_diverged` | Ajon worktreetä ei voitu synkata PR:n etäheadiin ennen rebasea tai CI-korjausta (erkaantunut, etähaaraa edellä, likainen tai etähaara puuttuu); mitään ei rebasettu, korjattu eikä pushattu | `worktree_diverged_pr_<n>` |
| `<portti>_gate_failed` | Merge-portti pidätti PR:n, esim. `security_gate_failed`, `semantic_gate_failed`, `review_gate_failed` | `<portti>_gate_failed_pr_<n>` |

Syy on aina muotoa `[a-z0-9_]+`. Jos PR pidätetään uudelleen, uusin merkillinen kommentti on
voimassa. Datamigraation pidätys (`manual-merge`, merkki `<!-- run-issues:data-migration-gate -->`)
ei ole `needs-human`-pidätys eikä käytä tätä merkkiä.

Merge-portti ja CI-korjaus lukevat PR:n tilan GitHubista uudelleen juuri ennen pidätystä ja
korjauksen pushia. Jos PR on jo mergetty tai suljettu, mitään ei kirjoiteta eikä pushata, ajoa
ei finalisoida, ja `state.jsonl`:ään kirjataan `merge_gate_aborted` (portti) tai
`pr_ci_repair_aborted` (CI-korjaus, kenttä `stage=handover|push`) syyllä `pr_merged` tai
`pr_closed`. Jos tilaa ei saada luettua, pidätys tehdään kuten ennenkin.

**2. `state.jsonl`-tapahtuma `pr_held`** kentillä `pr`, `reason` ja `head`, joiden arvot ovat
samat kuin merkissä. Tapahtuma kirjoitetaan vain, jos ajolla on run-dir. Polkukohtaiset vanhat
tapahtumat (`pr_merge_held`, `pr_conflicted`, `pr_ci_repair_handover`, `merge_gate_held`)
kirjoitetaan edelleen sen rinnalla.

**3. `status.sh --json --github`:** `human_queue.prs[]`-rivi saa kentän
`held: {reason, head}`, kun PR:llä on `needs-human`-label ja sen uusimman merkillisen
kommentin merkki jäsentyy. Muuten kenttää ei ole. Kommentit luetaan vain `needs-human`-PR:iltä
välimuistin ohittuessa, yksi paginoitu REST-luku per PR. Jos luku epäonnistuu tai katkeaa
sivukattoon (`RUN_ISSUES_STATUS_HUMAN_QUEUE_PAGES`), vain `held` jää pois: repo ei päädy
`repos_failed`-listaan.
