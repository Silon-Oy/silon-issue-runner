---
name: claude-issue-runner
description: Use when working in a repository watched by the claude-issue-runner / run-issues automation — you see an auto-run, auto-claimed, needs-human, waiting, wip, epic, auto-clean, auto-reset, auto-merge, light-run, heavy-run, priority-high, security or quality label; a branch whose name starts with auto-run/ (e.g. auto-run/<repo>-issue-<N>-<slug>); a run.json artifact or a .claude/run-issues-archive/ directory; an issue comment carrying a <!-- run-issues:… --> marker; a bot-opened PR closing an issue; or the /issue-runner:run-issue, /issue-runner:run-epic, /issue-runner:epic-review, /issue-runner:watch-epic, /issue-runner:pr-watch, /issue-runner:cleanup-run, /issue-runner:security-audit, /issue-runner:coherence-audit or /issue-runner:quality-audit commands. Covers what the system is, when it picks an issue up, what every label means and who writes it (including the auto-claimed reservation label), how to read and unstick a blocked or stalled run, and which command or script to reach for.
when_to_use: You are in a repository the run-issues automation watches — writing or labelling an issue you want it to run, or looking at something it left behind (a label, a branch, a bot PR, a question comment, a run that stopped) and deciding what to do next.
version: 2.5.0
---

# claude-issue-runner — järjestelmän käyttöohje

Tämä paketti vie GitHub-issuen valmiiseen pull requestiin ilman ihmistä silmukassa: poller
poimii labeloidun issuen noin viiden minuutin välein ja avaa siitä PR:n, ja PR-vahti odottaa
CI:n ja mergeää. Päätökset tehdään **kohderepossa**, jossa paketin oma dokumentaatio ei ole
ladattuna — tämä skill tuo ne mukaan. Koodi ja täysi dokumentaatio ovat hakemistossa
`$HOME/.claude/scripts/run-issues` (`README.md` ihmiselle, `CLAUDE.md` agentille).

Jokainen poimintaehto **epäonnistuu hiljaa**: issue jää poimimatta eikä mistään näy miksi.
Ei virhettä, ei lokiriviä. Siksi konventiot pitää tietää etukäteen, ei jälkikäteen.

## Tunnistat järjestelmän näistä

| Näet | Merkitys |
|---|---|
| `auto-run`-label issuella | Issue on merkitty automaation ajettavaksi |
| Haara `auto-run/…-issue-<N>-<slug>` | Yhden ajon feature-haara (nimi alkaa aina `auto-run/`) |
| `run.json` hakemistossa `.claude/run-issues/` | Elävän tai keskenjääneen ajon tilatiedosto |
| Hakemisto `.claude/run-issues-archive/` | Siivotun ajon arkistoidut artefaktit |
| Issue-kommentissa `<!-- run-issues:… -->` | Automaation markeri: ajo odottaa **sinun vastaustasi** |
| `auto-claimed`-label issuella | Automaation varaus: issue on käynnissä olevan tai siivoamattoman ajon hallussa |
| `needs-human`-label | Automaatio luovutti — syy on issuen viimeisimmässä tilannekommentissa |
| Botin avaama PR, jonka rungossa `Closes #N` | Ajon tulos; PR-vahti vie sen eteenpäin |

## Elinkaari yhdellä silmäyksellä

1. Kirjoitat issuen ja lisäät poimintalabelit (oletuksena `auto-run`).
2. Poller poimii vanhimman ehdot täyttävän issuen ja **varaa sen `auto-claimed`-labelilla**
   (assignaatio `@me`:lle jää kirjanpidoksi).
3. Ajo saa oman git-worktreen ja feature-haaran; toteutus tapahtuu siellä, ei työpuussasi.
4. Ajo avaa pull requestin, joka sulkee issuen (`Closes #N`).
5. PR-vahti odottaa CI:n, ratkoo tarvittaessa rebase-konfliktin ja mergeää `auto-merge`-labeloidun PR:n.
6. Siivous purkaa worktreen, haaran ja varauksen.

## Labelit — kuka kirjoittaa, mitä vaikuttaa

Tärkein tieto labelista on **kuka sen kirjoittaa**. Itse lisättävää labelia ei kannata jäädä
odottamaan, eikä automaation lisäämää labelia kannata poistaa ennen kuin syy on korjattu.

| Label | Kuka lisää | Kuka poistaa | Vaikutus |
|---|---|---|---|
| `auto-run` | sinä (tai epic-propagointi) | sinä | Poimintaehto. Nimi tulee watchlistin konfiguraatiosta (`default_labels` tai repon `labels`), ei koodista |
| `wip` | **vain sinä** | sinä | Estää poiminnan. "Teen tämän itse" — ja epicin lapsella opt-out propagoinnista |
| `waiting` | automaatio, kun ajo odottaa vastaustasi | automaatio, kun jatkat | Estää poiminnan tarkennuksen ajaksi |
| `epic` | sinä tai `/issue-runner:run-epic` | sinä | Estää poiminnan: epic kokoaa alaissueet muttei ole itse ajettava |
| `auto-clean` (`RUN_ISSUES_CLEAN_LABEL`) | sinä | automaatio siivouksen jälkeen | Pyytää siivoamaan ajojäänteet ja **sulkemaan** issuen. **Ei koskaan poimintalabeliksi** |
| `auto-clean-skipped` | automaatio, kun se ei voi siivota | **sinä**, kun olet hoitanut asian | Estää siivouksen loputtoman uudelleenyrityksen |
| `auto-reset` (`RUN_ISSUES_RESET_LABEL`) | sinä (tai Ohjaamon *Nollaa*) | automaatio purun jälkeen | Pyytää purkamaan ajojäänteet **sulkematta** issueta: ajo alkaa alusta puhtaasta basesta. **Ei koskaan poimintalabeliksi** |
| `auto-reset-skipped` | automaatio, kun se ei voi purkaa | **sinä**, kun olet hoitanut asian | Estää nollauksen loputtoman uudelleenyrityksen. Oma labelinsa, ei jaettu siivouksen kanssa |
| `auto-merge` (`PR_WATCH_MERGE_LABEL`) | sinä issuelle, automaatio PR:lle; **epicin lapsille propagoituu oletuksena** | sinä | PR-vahti mergeää **vain** labeloidun PR:n |
| `manual-merge` | sinä epicille tai sen lapselle | sinä | Opt-out `auto-merge`-propagoinnista: epicillä estää koko ketjulta, lapsella vain siltä lapselta. Lapsi ajetaan silti — vain automerge jää pois |
| `light-run` | sinä, issuen kirjoitushetkellä (`/issue-runner:new-issue`, `/issue-runner:new-epic`) | sinä | Ajopolun luokitus: kevyt polku. Ei poimintaehto eikä estä poimintaa. Kriteerit: [Ajopolku](#ajopolku--light-run-ei-labelia-vai-heavy-run) |
| `heavy-run` | sinä, issuen kirjoitushetkellä (`/issue-runner:new-issue`, `/issue-runner:new-epic`) | sinä | Ajopolun luokitus: raskas polku. Ei poimintaehto eikä estä poimintaa. PR yhdistyy automaattisesti vasta PR-vahdin koodikatselmuksen jälkeen. Kriteerit: [Ajopolku](#ajopolku--light-run-ei-labelia-vai-heavy-run) |
| `priority-high` | sinä | sinä | Järjestys, ei ehto: poimitaan ennen saman repon muita ehdokkaita, ryhmän sisällä vanhin ensin. Estetty prioriteetti-issue ohitetaan kuten muutkin estetyt. Luo label repoon itse |
| `auto-claimed` | automaatio, kun ajo varaa issuen (S3) | automaatio, kun ajo perääntyy tai siivotaan | **Varaus**: estää poiminnan käynnissä olevan tai siivoamattoman ajon ajaksi. Kiinteä nimi. **Älä lisää tai poista käsin** |
| `needs-human` | automaatio, kun ajo luovuttaa | siivous, tai sinä PR:llä | Signaali sinulle. Issuella ei estä poimintaa; PR:llä pidättää vahdin CI-korjauksen luovutuksen jälkeen |
| `epic-attention` | automaatio, kun epicin lapsi tarvitsee ihmistä tai epicin katselmus löytää puutteen | sinä | Suodatettava merkintä epic-issuella |
| `epic-complete` | automaatio, kun kaikki alaissueet ovat kiinni | sinä | Merkintä epicillä. Runner sulkee valmiin epicin automaattisesti (#546), ellei sulkua ole kytketty pois |
| `epic-keep-open` | **sinä** epicille | sinä | Kytkee epicin automaattisen sulun pois: runner ei sulje epiciä, ei tee katselmuksen löydöksistä alaissueita eikä luo jatkoissueta. Koko koneelle sama: `RUN_ISSUES_EPIC_AUTO_CLOSE=0` |
| `epic-followup` | automaatio, kun se sulkee epicin, jonka katselmuksen löydökset jäivät auki (kierroskatto täynnä tai löydökset ajalta ennen automaattista käsittelyä) | sinä | Jatkoissue "Epicin #N avoimet löydökset". **Ei koskaan poimintalabeleita:** jatko on sinun päätöksesi. Lisää poimintalabel itse tai sulje issue tilaan *not planned* |
| `runner-anomaly` | automaatio runnerin omaan repoon (`RUN_ISSUES_RUNNER_DEFECT_REPO`), kun valvotun epicin raportissa on `runnerin_poikkeama` | sinä tai ajo, joka korjaa poikkeaman | Merkitsee runnerin oman poikkeaman, joka havaittiin valvotun epicin tapahtumalokista. Sama poikkeamatyyppi on yksi issue. **Ei koskaan poimintalabeleita:** lisää poimintalabel itse, jos haluat runnerin korjaavan sen. Sulje väärä havainto tilaan *not planned* |
| välittömän viennin label (repon watchlist-merkinnän `deploy_immediate_label`, ei oletusnimeä) | **vain ihminen**, kriittisen bugikorjauksen issuelle | ihminen | Kun repon watchlist-merkinnässä on `deploy_*`-asetukset, PR-vahti vie tämän labelin issuen mergetyn korjauksen tuotantoon heti, repon tavallisen vientikäytännön ohi, kun tuotannon ja oletushaaran välissä on vain tällaisia korjauksia (`lib/critical-deploy.sh`). Nimi on koneen konfiguraatiota: lue se watchlististä. Claude ei lisää labelia eikä kirjoita sitä luomaansa issueen ilman ihmisen päätöstä, koska label päättää tuotantoon viennistä |
| `supervised` | **vain sinä** epicille | sinä | Kytkee epicin valvonnan päälle (vaatii `RUN_ISSUES_EPIC_LOG=1`): poller sulkee lapsen, jonka runner-PR on mergetty mutta issue jäi auki, käynnistää pysähtyneen ajon uudelleen ja sulkee epicin, kun kaikki lapset ovat olleet kiinni kahdella peräkkäisellä kierroksella. Lisäksi PR-vahti katselmoi jokaisen lapsen PR:n ennen mergeä myös epicin tavoitetta vasten. Lisääjän on oltava ihminen, jolla on kirjoitusoikeus; runner ei kirjoita labelia koskaan |
| `security` | automaatio, kun tietoturva-auditointi (`security-audit.sh`) tai riippuvuusskannaus (`dependency-scan.sh`) luo löydösissuen | sinä tai ajo, joka korjaa löydöksen | Merkitsee auditoinnin löydöksen. Ei poimintaehto: vakavimmat löydökset saavat lisäksi poimintalabelit. Sulje väärä löydös tilaan *not planned*, niin auditointi ei avaa sitä uudelleen |
| `observed` | automaatio, kun ajon cycle review havaitsee rajauksen ulkopuolisen perityn vian (`CYCLE_REVIEW_OBSERVED_DEFECT`) | sinä tai ajo, joka korjaa vian | Merkitsee olemassa olevan vian, jonka jokin ajo näki mutta jota se ei saanut korjata. Rungossa linkki ajon issueen. **Ei koskaan poimintalabeleita:** lisää poimintalabel itse, jos haluat runnerin korjaavan sen. Sulje väärä havainto tilaan *not planned*, niin seuraava ajo ei avaa sitä uudelleen |
| `coherence` | automaatio, kun koherenssiauditointi (`coherence-audit.sh`) luo löydösissuen | sinä tai ajo, joka refaktoroi | Merkitsee rinnakkaisten ajojen tuottaman epäkoherenssin (kaksoistoteutus, varjostava abstraktio, ristiriitainen konventio). **Ei koskaan poimintalabeleita:** refaktorointi on sinun valintasi, joten lisää poimintalabel itse, jos haluat runnerin tekevän sen. Sulje väärä löydös tilaan *not planned* |
| `quality` | automaatio, kun laatuauditointi (`quality-audit.sh`) luo löydösissuen | sinä tai ajo, joka korjaa löydöksen | Merkitsee koko repon laatuvian (datan eheys, sääntöjen johdonmukaisuus, oletuksena salliva rajaus, sietokyky, testien luotettavuus, ylläpidettävyys, saavutettavuus). Ei poimintaehto. **Oletuksena ei poimintalabeleita:** raja on `RUN_ISSUES_QUALITY_AUDIT_AUTO_RUN_MIN_SEVERITY` tai repon `.quality.audit_auto_run_min_severity` (oletus `none`). Sulje väärä löydös tilaan *not planned*, niin auditointi ei avaa sitä uudelleen |
| `review-guide` | automaatio, kun `review-guide-audit.sh` ehdottaa repolle katselmointiohjetta `REVIEW.md` tai sen päivitystä | sinä, tai ajo, jonka PR sinä mergeät | Merkitsee ehdotuksen. Issue saa poimintalabelit ja `manual-merge`n mutta **ei koskaan merge-labelia**, ja PR-vahti pidättää jokaisen `REVIEW.md`:tä muuttavan PR:n: ohje ohjaa jokaista myöhempää katselmointia, joten sinä mergeät sen. Sulje ehdotus tilaan *not planned*, niin sitä ei avata uudelleen, tai kieltäydy kokonaan (`review_guide_interval_days: 0` watchlistissä tai `"review-guide": {"audit_interval_days": 0}` repon `.claude/run-issues.json`:ssa) |

Luo `auto-run`, `wip`, `auto-clean` ja `auto-reset` repoon itse: GitHub ei salli tuntemattoman labelin
liittämistä, ja automaatio luo vain omat labelinsa. Kolme kallista sekaannusta:

- **Esto ei ole label.** Riippuvuudet merkitään GitHubin omalla "blocked by" -toiminnolla.
- **`needs-human` ei estä poimintaa issuella** — varaus (`auto-claimed`) estää. PR:llä se
  pidättää vahdin, mutta vain kun vahti itse lisäsi sen CI-korjauksen luovutuksessa; käsin
  lisättynä muulle PR:lle se ei jarruta mergeä.
- **`auto-merge` luetaan issuelta ajon alkaessa ja siirretään PR:lle sen avaushetkellä.**
  Kesken ajon tai sen jälkeen issuelle lisätty label ei siirry — lisää se silloin suoraan PR:lle.
  Sama koskee epicin lasta: `auto-merge` propagoituu oletuksena, mutta jo ennen tätä ominaisuutta
  käynnistynyt lapsi (jolla on `auto-claimed`) luki `issue.json`:n ajon alussa, joten sen PR
  labeloidaan käsin.

## Milloin issue lähtee ajoon

Poiminta on **yksi REST-listaus GitHubista** ja sen päälle paikallinen suodatus (#133:
suodatettu `gh issue list` kulkee hakuyhteyden kautta, joka voi olla estetty muun API:n
vastatessa). Issue lähtee ajoon täsmälleen kun **kaikki kuusi** pätevät (ja, jos repo on
ottanut käyttöön valinnaisen assignee-rajauksen, myös seitsemäs):

1. Issue on **avoin**.
2. Issuella **ei ole `auto-claimed`-labelia** — se on automaation oma varausmerkintä käynnissä
   olevalle tai siivoamattomalle ajolle. **Käsin assignattu issue lähtee ajoon normaalisti**:
   assignaatio ei ole varaus (poikkeus kohdassa 7).
3. Issue **ei ole estetty** GitHubin natiivissa riippuvuusgraafissa ("Mark as blocked by").
   Graafi luetaan suoraan riippuvuusrajapinnasta ehdokas kerrallaan, vanhimmasta alkaen.
4. Issuella **ei ole** labelia `waiting`, `wip`, `epic`, `auto-clean` eikä `auto-reset`.
5. Issuella on **kaikki** konfiguroidut poimintalabelit (oletus: yksi label, `auto-run`).
6. Se on vanhin ehdot täyttävä issue — yksi issue per tikki per remote. Poikkeus: `priority-high`-labeloidut
   ehdokkaat ohittavat jonon saman repon sisällä (keskenään vanhin ensin).
7. **Vain jos repolla on watchlistin valinnainen `assignees`-lista:** issue on assignattu
   jollekin listatuista tunnuksista — tai sillä ei ole assigneeta lainkaan ja sen **avaaja** on
   listalla. Ilman avainta assigneita ei katsota lainkaan.

Viides kohta yllättää useimmin: **poimintalabelit yhdistyvät JA-ehdolla, eivät TAI-ehdolla.**
Jos poimintalabeleita on kaksi, issue tarvitsee molemmat.

> **Ansa:** `auto-clean` ja `auto-reset` ovat aina poissuljettuja (kohta 4). Jos listaat
> kumman tahansa poimintalabeliksi, listaus pyytää palvelimelta juuri ne issuet ja paikallinen
> suodatin pudottaa ne kaikki → **nolla ehdokasta, ei virhettä, ei lokiriviä.** Repo jää
> pysyvästi tyhjäksi ajoista. Älä koskaan käytä purkulabelia poimintalabelina.

## Ajopolku — `light-run`, ei labelia vai `heavy-run`

Issuen kirjoittaja luokittelee issuen yhteen kolmesta ajopolusta. Luokitus tehdään
kirjoitushetkellä, koska silloin ihminen on varmasti paikalla; ajon aikana kysymykseen ei
vastaisi kukaan. Tämä osio on kriteerien **ainoa** kirjattu muoto — `/issue-runner:new-issue`,
`/issue-runner:new-epic` ja `/issue-runner:problem` viittaavat tänne eivätkä toista niitä.

| Polku | Label | Kriteerit |
|---|---|---|
| Kevyt | `light-run` | Syy on tiedossa, muutos on enintään noin 3 tiedostoa tai 50 riviä, ja se on helppo perua |
| Tavallinen | ei labelia | Tavallinen ominaisuus tai bugikorjaus |
| Raskas | `heavy-run` | Syy on epäselvä, muutos ylittää tila-, rinnakkaisuus- tai integraatiorajan, sitä on vaikea perua tai se muuttaa arkkitehtuuria |

**Mitä label muuttaa ajossa:** `light-run` vaihtaa S6:n täyden cycle reviewin lyhyeen tarkistukseen (koodi vastaa issueta, muutos on rajattu). Jos tarkistus ei pidä, sama ajo jatkaa täyteen cycle reviewiin ilman ihmistä. Evolution ajetaan aina. `run.json`:n `run_path` kertoo kuljetun polun (`standard`, `light`, `light_escalated` tai `heavy`).

**Labelia ei vaadita.** Issue ilman ajopolkulabelia kulkee tavallista polkua — puuttuva label
on luokitus, ei puute. Kumpikaan label ei ole poimintaehto eikä estä poimintaa, joten niitä ei
koskaan lisätä watchlistin poimintalabeleihin.

**`heavy-run` muuttaa ajoa kahdella tavalla:**

- **PR katselmoidaan ennen automaattista yhdistämistä.** `auto-merge` siirtyy PR:lle kuten
  muillakin issueilla, mutta PR-vahti ajaa ennen mergeä koodikatselmuksen (merge-portti
  `review`). Katselmus koskee PR:n lopullista headia ja vertaa sitä issueen. Pidätysrajan
  ylittävän löydöksen agentti korjaa, tai PR jää ihmiselle `needs-human`-labelilla ja
  kommentilla, joka listaa löydökset. Portilla ei ole kytkintä: se ajetaan `heavy-run`-issuelle
  ja valvotun (`supervised`) epicin lapselle, jolloin katselmus arvioi myös epicin tavoitteen.
  Raja ja muut asetukset: `docs/env-reference.md`, `PR_WATCH_REVIEW_*`. Jos haluat yhdistää
  raskaan PR:n itse, jätä issuelta `auto-merge` pois. Epicin lapselle lisää `manual-merge`,
  koska poller propagoi `auto-merge`n lapsille.
- **Bugia ei korjata ennen kuin syy on vahvistettu.** Cycle review luokittelee, onko issue bugi
  (`HEAVY_RUN_KIND`-rivi; puuttuva rivi = bugi), ja kirjaa vähintään kolme kilpailevaa
  hypoteesia sekä niitä erottelevan diagnostisen kokeen. Toteutus ajaa kokeen ensin. Jos koe
  ei vahvista täsmälleen yhtä hypoteesia, ajo pysähtyy syyllä `diagnosis_unconfirmed`:
  issuelle tulee `needs-human` ja vastattava kommentti. Täydennä havainnot tai hypoteesit
  issueen ja kommentoi — ajo alkaa alusta. Vahvistettu hypoteesi ja kokeen raakatulos näkyvät
  PR-kuvauksessa.

## Varaus on `auto-claimed`-label, assignaatio on kirjanpitoa

Varaus — käynnissä olevan tai siivoamattoman ajon poistaminen poiminnasta — on automaation oma
`auto-claimed`-label, jonka **vain automaatio kirjoittaa**. Ajo lisää sen varatessaan issuen ja
poistaa sen perääntyessään tai siivouksessa; assignaatio jää pelkäksi kirjanpidoksi. Kaksi
seurausta:

- **Käsin assignattu issue lähtee ajoon normaalisti.** Jos haluat tehdä issuen itse, käytä
  **`wip`-labelia** — se on "teen tämän itse" -opt-out kaikkialla. Repossa, jolla on
  `assignees`-rajaus (kohta 7), myös listan ulkopuoliselle assignaaminen pitää issuen poissa
  ajosta; siellä assignee on samalla se kenttä, jolla työ reititetään koneiden välillä.
- **Epäonnistunut ajo jättää issuen varatuksi `auto-claimed`illa**, ja issue palaa automaatioon
  vasta siivouksen jälkeen: poller ei poimi samaa issueta yhä uudelleen samaan seinään. **Älä
  poista `auto-claimed`ia käsin** — se palauttaisi keskeneräisen ajon poimintaan.

## Mitä automaattiajo saa tehdä — ja mitä ei

Ajon agentti toimii **ilman lupakyselyä**: ihmistä ei ole silmukassa, joten kysymys jäisi
vastaamatta ja ajo roikkumaan. Se ei ole ero kontrollissa vaan ero siinä, missä kontrolli on:
ajo tapahtuu omassa worktreessään omalla feature-haarallaan, ja **pull request on
katselmoitavissa ennen mergeä** — siinä portti on.

Rajat ovat ajon aikana neljä: ei committia eikä pushia oletushaaraan, ei salaisuuksia mihinkään
mitä ajo kirjoittaa, ei destruktiivisia komentoja tuotantoon, eikä arvaamista epäselvästä
speksistä — epäselvä speksi päätyy draft-PR:ksi ja kysymykseksi, ei arvaukseksi.

**Tämä on ihmiselle luettava kuvaus, ei sopimuksen toimituskanava.** Kanoninen sanamuoto on
paketin tiedostossa `principles/auto-run-contract.md`, ja se liitetään jokaiseen agenttikutsuun
järjestelmäkehotteena. Sopimus ei siis ole kiinni siitä, latautuuko tämä skill.

Käytännön seuraus sinulle: **et voi estää muutosta ohjeella, joka vaatii kysymään luvan.** Jos
haluat tehdä issuen itse, käytä `wip`-labelia.

## Riippuvuudet ja epicit

Kun issuen pitää odottaa toista, merkitse riippuvuus GitHubin **"Mark as blocked by"**
-toiminnolla. Työjärjestys ketjua rakentaessa:

1. **Luo issuet.**
2. **Merkitse riippuvuudet** GitHubin omalla toiminnolla (ei labelia).
3. **Lisää `auto-run` vasta sitten.**

Riippuvuus kuvaa sisällöllistä järjestystä (issue käyttää toisen tuottamaa koodia, skeemaa,
rajapintaa tai päätöstä), ei sitä että kaksi issueta muuttaa samaa tiedostoa — sen hoitavat
ajonaikainen sarjoitus ja semanttinen portti; ks. `/issue-runner:new-epic`, kohta *Riippuvuudet*.

Automaatio etenee ketjussa yksi lenkki kerrallaan itsestään: kun viimeinen estäjä sulkeutuu,
issue vapautuu poimintaan seuraavalla tikillä. Yksi avoin estäjä riittää pitämään issuen
poiminnan ulkopuolella, eikä estoa voi vahingossa poistaa labelia poistamalla.

**Runner voi lisätä kaaren itse.** Jos cycle review toteaa, että aiemmin aloitettu saman repon
ajo tekee olennaisesti saman muutoksen, runner sarjoittaa ajon (`SERIALIZE #N`): issuelle
ilmestyy "blocked by #N" ja perustelukommentti, varaus vapautuu, eikä `needs-human`-labelia
lisätä. Odotus jatkuu itsestään, kun `#N` sulkeutuu. Jos sarjoitus on mielestäsi väärä,
poista kaari issuen näkymästä — issue lähtee ajoon seuraavalla tikillä.

**Epic** on kokoava issue, jolla on alaissueita (GitHubin sub-issues tai rungon task-lista):

- `epic`-label **estää poiminnan** — epic ei ole itse ajettava tehtävä.
- `auto-run` epicillä on **propagointisignaali**, ei ajosignaali: automaatio lisää ajolabelit
  epicin avoimille alaissueille ja poller ajaa ketjun riippuvuusjärjestyksessä.
- **`auto-merge` propagoituu lapsille oletuksena**, joten ketju ajetaan kerralla läpi ilman
  ihmisen mergejä. Estä se koko ketjulta lisäämällä `manual-merge` epicille, tai yhdeltä
  lapselta lisäämällä `manual-merge` sille lapselle — opt-out on label, ei labelin poisto,
  koska propagointi palauttaisi poistetun labelin.
- Jätä yksittäinen alaissue ajon ulkopuolelle `wip`illä, älä `auto-run`ia poistamalla —
  propagointi palauttaisi sen.
- `epic-attention` epicillä tarkoittaa, että jokin lapsi tarvitsee ihmistä (riippumattomat
  haarat jatkavat silti itsestään) **tai** että epicin katselmus (`/issue-runner:epic-review`)
  löysi kriteerin, jota lapset eivät yhdessä täytä. Kommentti kertoo kumpi. Katselmuksen
  löydöksistä runner tekee itse epicin alaissueet (yksi löydöstä kohden) ja poistaa labelin;
  kun ne ovat valmiita, epic katselmoidaan uudelleen (enintään `RUN_ISSUES_EPIC_REVIEW_ROUNDS`
  kierrosta, oletus 3). Saman uusintakierroksen laukaisee myös labelin poisto käsin.
- `epic-complete` tarkoittaa, että kaikki alaissueet ovat kiinni. **Runner sulkee valmiin epicin
  automaattisesti** (#546): kun katselmus totesi kriteerit täyttyneiksi (ehto a), kun
  kierroskatto täyttyi löydösten kanssa (ehto b: löydökset siirtyvät ensin jatkoissueen
  `epic-followup`), tai ilman automaattista katselmusta, kun lapset ovat olleet kiinni kahdella
  peräkkäisellä tarkistuksella (ehto c). Sulkukommentti nimeää ehdon. Valvotun epicin
  (`supervised`) sulkee valvonta samalla säännöllä. Estä sulku labelilla `epic-keep-open`, ja avaa
  epic uudelleen, jos sulku oli ennenaikainen.

## Kun jokin on pysähtynyt — mitä teet

| Mitä näet | Merkitys | Mitä teet |
|---|---|---|
| `waiting` + kysymyskommentti | Ajo pyytää tarkennusta ja odottaa | **Vastaa kommentilla.** Ajo jatkuu itsestään |
| `needs-human` issuella | Ajo pysähtyi terminaalisesti; syy on tilannekommentissa | Lue kommentti: jos se pyytää kommentoimaan esteen poistuttua, tee niin — ajo siivotaan ja yritetään uudelleen. Jos ei pyydä (esim. restart-budjetti paloi loppuun), kommentointi ei auta: jatka `--restart`illa tai siivoa |
| `needs-human` PR:llä | Vahti luovutti CI-korjauksen eikä koske PR:ään | Korjaa kommentissa nimetty syy, **poista label** — vahti mergeää jos CI on vihreä |
| PR auki, ei mergeydy | Puuttuva `auto-merge`-label, punainen CI tai konflikti | Tarkista label ja CI; loput vahti hoitaa itse |
| Ajo näyttää jumittuneen | Ei rakenteellista edistymää | **Odota ensin**: poller finalisoi jumiutuneen ajon itse noin tunnin rajalla. Kiireessä `stop-run.sh` |
| Issueen ilmestyi "blocked by" -kaari ja sarjoituskommentti, ei `needs-human`-labelia | Ajo sarjoitettiin aiemman sisarajon perään (exit 14) | Ei mitään: ajo jatkuu itsestään, kun estäjä sulkeutuu. Väärän sarjoituksen kumoat poistamalla kaaren |
| Auditoinnin löydösissue suljettiin tilaan *not planned* ajon kommentilla, ei PR:ää | Cycle review totesi löydöksen vääräksi hälytykseksi (`DISMISS`, exit 16) | Ei mitään. Jos luokittelu on väärä, avaa issue uudelleen ja lisää kommenttiin tieto, joka puuttui |
| Issue ei lähde ajoon lainkaan | Jokin poimintaehto ei täyty | Ks. triage alla |

**Yhden kommentin vastaussääntö.** Automaatio ei lue koko keskusteluketjua, vaan **vain
uusimman `<!-- run-issues:… -->` -markerin jälkeen kirjoitetun kommentin**. Siitä seuraa kaksi
asiaa: markeria vanhempi kommentti ei koskaan kelpaa vastaukseksi, ja **yksi kommentti = yksi
yritys** (uusi epäonnistuminen postaa uuden markerin, joka taas odottaa uutta kommenttia).
Kirjoittajan nimi ei kelpaa erottimeksi, koska botti ja ihminen voivat jakaa saman GitHub-tilin
— vain markerin aikaleima erottaa ne luotettavasti.

## Triage — miksi issueni ei lähde ajoon

Käy ehdot läpi **halvimmasta ja yleisimmästä syystä alkaen**. Ensimmäinen osuma on syy; älä
jatka listaa pidemmälle kuin on pakko.

1. **Varaus (`auto-claimed`).** Onko issuella `auto-claimed`-label? Se tarkoittaa käynnissä
   olevaa tai siivoamatonta ajoa, joka on varannut issuen — ylivoimaisesti yleisin syy. Siivoa
   vanha ajo, mikä poistaa varauslabelin. **Assignaatio ei estä poimintaa.**
2. **Riippuvuudet.** Onko issue merkitty "blocked by" johonkin avoimeen issueen? Katso issuen
   omasta näkymästä — **esto ei näy labeleissa.** Yksikin avoin estäjä riittää. Kaaren voi
   olla lisännyt myös runner itse sarjoittaessaan ajon (sarjoituskommentti issuella).
3. **Estolabelit.** Onko issuella `waiting`, `wip`, `epic`, `auto-clean` tai `auto-reset`?
   Kaikki viisi estävät poiminnan. Huom: `needs-human` **ei** estä poimintaa — varaus
   (`auto-claimed`) estää. `auto-reset` on odotustila, ei vika: se poistuu itsestään, kun
   purku on ajettu, ja issue lähtee sitten ajoon alusta.
4. **Poimintalabelien JA-ehto.** Onko issuella **kaikki** konfiguroidut poimintalabelit? Jos
   niitä on kaksi, yksi ei riitä. Ja jos `auto-clean` tai `auto-reset` on vahingossa listattu
   poimintalabeliksi, haku on itsensä kanssa ristiriidassa → nolla osumaa aina.

Jos mikään näistä ei ole syy, ongelma on ajoympäristössä (poller ei aja tällä koneella,
watchlist ei kata repoa, rinnakkaisuuskatto täynnä) — ks. paketin README osio 9.

## Komennot ja skriptit

Slash-komennot toimivat **vain Claude Coden sisällä** (ne ovat ohjeita agentille, eivät
skriptejä):

- `/issue-runner:run-issue` — aja orkestraattori **nimetylle** issuelle (`#N`); issuenumero on
  pakollinen, automaattinen poiminta on pollerin tehtävä.
- `/issue-runner:new-issue` — kirjoittaa vapaamuotoisesta kuvauksesta yhden ajon kokoisen issuen,
  joka täyttää kaikki poimintaehdot: paketin oma runko ja tämän koneen poimintalabelit. Luonnos
  vahvistetaan ennen kirjoitusta. Ei aja mitään.
- `/issue-runner:new-epic` — pilkkoo vapaamuotoisen kuvauksen epiciksi ja alaissueiksi: luo
  issuet, linkittää ne sub-issueiksi, merkitsee riippuvuudet ja labeloi **vain epicin** ajoon.
  Ei aja mitään.
- `/issue-runner:problem` — triagee kuvatun ongelman repon koodista ja lokeista ja päätyy yhteen
  kolmesta: korjausohje **ilman issueta** (käyttövirhe tai konfiguraatio), issue
  `/issue-runner:new-issue`n kautta, tai kokonaisuus `/issue-runner:new-epic`in kautta.
  Tarkistaa duplikaatit; ei korjaa eikä aja mitään.
- `/issue-runner:run-epic` — validoi epicin rakenne ja propagoi ajolabelit sen alaissueille;
  `--stop` keskeyttää.
- `/issue-runner:epic-review` — katselmoi epicin hyväksyntäkriteereitään vasten ja kirjaa
  tuloksen epicille kierroksittain; löydöksistä `epic-attention`. Sulkee epicin vain lipulla
  `--close-on-met` (poller antaa sen oletuksena) ja vain automaattisen sulun säännöllä.
  `--dry-run` ei kirjoita.
- `/issue-runner:watch-epic` — ikkuna valvottuun epiciin: kytkee valvonnan (`supervised`) päälle
  ihmisen nimissä, näyttää tilannekuvan ja tapahtumat session lukukohdasta ja herää uuteen
  tapahtumaan. Ei tee valvontatoimia itse.
- `/issue-runner:pr-watch` — aja PR-vahti yhdelle PR:lle tai skannaa tämän koneen valmiit ajot.
- `/issue-runner:cleanup-run` — siivoa keskenjääneen ajon jäänteet.
- `/issue-runner:security-audit` — koko repon tietoturva-auditointi: löydöksistä
  `security`-labeloituja issueita, vakavimmista poimittavia. `--dry-run` ei kirjoita mitään.
- `/issue-runner:coherence-audit` — katselmoi edellisen koherenssiauditoinnin jälkeen mergetyt
  runnerin PR:t yhdessä: kaksoistoteutuksista, varjostavista abstraktioista ja ristiriitaisista
  konventioista `coherence`-labeloituja refaktorointi-issueita ilman poimintalabeleita.
  `--dry-run` ei kirjoita mitään.
- `/issue-runner:quality-audit` — koko repon laatuauditointi seitsemässä luokassa:
  löydöksistä `quality`-labeloituja issueita, oletuksena ilman poimintalabeleita.
  `--dry-run` ei kirjoita mitään.

Skriptit ovat hakemistossa `$HOME/.claude/scripts/run-issues` ja ajettavissa suoraan:

- `orchestrate.sh` — orkestraattori: yksi issue → yksi ajo → yksi PR.
- `run-epic.sh` — epicin käynnistys ja keskeytys.
- `epic-add-child.sh` — yhden alaissuen lisäys käynnissä olevaan epiciin (automaation
  lisäyksillä katto epiciä kohden).
- `epic-review.sh` — epicin katselmus hyväksyntäkriteereitä vasten.
- `epic-log.sh` — epicin tapahtumaloki annetusta numerosta eteenpäin (`--since`), JSONina tai
  tekstinä; pollerin kirjoittama, kun `RUN_ISSUES_EPIC_LOG=1`. Lokin `huomio`-tapahtumista ja
  epicin päättymisestä ilmoitetaan heti, kun koneen `poller.env` nimeää komennon
  `RUN_ISSUES_EPIC_NOTIFY_CMD` (#509); vastaus annetaan GitHubissa kuten ennenkin.
- `pr-watch.sh` — PR-vahti: CI-odotus, konfliktin ratkaisu, auto-merge.
- `status.sh` — puhtaasti lukeva kokonaistila kaikista ajoista.
- `stop-run.sh` — pysäytä yksi elävä ajo (ei siivoa jäänteitä).
- `cleanup-run.sh` — pura yhden ajon worktree, haara, run-dir, varaus ja lukko.
- `auto-clean.sh` — sama siivous labelin laukaisemana, ja issuen sulkeminen.
- `security-audit.sh` — koko repon tietoturva-auditointi (skannerit ja agentin
  uhkamalli); ei muuta koodia. Ajastettuna se ohittaa agenttikierroksen, jos oletushaara on
  yhä edellisen onnistuneen auditoinnin commitissa, ja ajaa vain skannerit (exit 6).
- `dependency-scan.sh` — pelkät skannerit ilman agenttikutsua (`security-audit.sh
  --scanners-only`): samat `security`-issuet ilman Claude-kulua, omalla tiheämmällä välillä.
  Ilman yhtään asennettua skanneria exit 7, ei puhdas tulos.
- `coherence-audit.sh` — runnerin mergettyjen PR:ien koherenssiauditointi; ei muuta koodia.
- `quality-audit.sh` — koko repon laatuauditointi (agentti, ei skannereita); ei muuta koodia.
- `review-guide-audit.sh` — ehdottaa repolle katselmointiohjetta `REVIEW.md` issuena, kun se
  puuttuu, ja päivitystä, kun löydökset toistuvat tai revertti paljastaa aukon. Päällä
  oletuksena; ei muuta koodia eikä mergeä ehdotusta.
- `auto-reset.sh` — sama purku labelin laukaisemana **ilman** issuen sulkemista: issue palaa
  poimintaan ja ajo alkaa alusta puhtaasta basesta. Turvaportit ovat kirjaimellisesti samat
  rivit kuin siivouksessa (`lib/teardown.sh`); ero on vain lopputulos.

**Siivous on konekohtaista:** worktree, run-dir ja lukko ovat sillä koneella, jolla ajo
tapahtui, eikä väärällä koneella ajettu siivous löydä mitään. Liput ja exit-koodit ovat paketin
README:n osioissa 6.7–6.8 (komennot ja skriptit) ja 9 (vianetsintä).

## Rajaus ja mistä löydät loput

Tämä skill kattaa **päätöskriittisen ytimen**: mikä saa issuen ajoon, mitä labelit tarkoittavat
ja mitä teet kun jokin pysähtyy. Se **ei** kata tilakonetta, `lib/`-rakennetta, exit-koodien
avaruuksia, asennusta, turvamallia, LaunchAgent-konfiguraatiota, statussivua eikä PR-vahdin
sisuskaluja — ne ovat paketin anatomiaa hakemistossa `$HOME/.claude/scripts/run-issues`
(`README.md` ihmiselle, `CLAUDE.md` agentille).

Paketin `commands/issue-runner/`-hakemiston `/issue-runner:refresh` on geneerinen apuri eikä
osa tätä järjestelmää.
Tämän runnerin "agentit" ovat `prompts/`-hakemiston promptipohjia — paketti ei toimita
yhtään Claude Code -alaagenttia.
