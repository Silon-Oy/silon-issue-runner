# Käyttö — työkalukohtainen referenssi

Tämä tiedosto on **työkalukohtainen käyttöreferenssi**: sitä ei lueta alusta loppuun vaan
silloin kun tiettyä työkalua tai tilannetta käyttää. Perehtyjän luettava kerronta — *milloin ja
miksi* ajo lähtee liikkeelle (elinkaari, poimintaehdot, labelit, varaus, riippuvuudet) — on
[`README.md`](../README.md) osiossa 6, joka linkittää tänne.

Tämä osio kattaa poiminnan koneiston, epicit, käyttötapaukset (mitä ihminen näkee ja tekee kussakin tilanteessa),
slash-komennot, skriptit ja apuvälineet, `claude-issue-runner`-skillin,
Claude-tilausprofiilit, `status.sh`:n kokonaistilanäkymän ja `publish-release.sh`:n julkaisun.

---

## Poiminnan koneisto ja työnjako

Poiminnan *ydinsäännöt* — milloin issue lähtee ajoon — ovat [`README.md`](../README.md)
osiossa 6.2. Tämä osio kokoaa saman poiminnan **koneiston ja työnjaon**: miksi kysely on
REST-listaus, poimintalabelien resolvointi, valinnainen assignee-reititys ja pollerin
sisäinen järjestys.

### Miksi REST eikä `gh issue list`

**Miksi REST eikä `gh issue list`?** `--label`-suodatettu `gh issue list` kulkee GitHubin
GraphQL-hakuyhteyden kautta, ja **se yhteys voi olla estetty vaikka muu API vastaa
normaalisti** — näin kävi 27 tunnin ajan 2026-08-28/29, jolloin poiminta ei voinut ajaa
lainkaan (#133). REST-listaus ei koske hakuyhteyteen. Sivuhyöty: poissulkuehdot ovat nyt
paikallisia jäsenyystestejä, jotka epäonnistuvat **umpeen** — vanha `-label:x` epäonnistui
auki, eli kirjoitusvirhe vuoti poissuljettuja issueita poimintaan. Mittaus ja
kontrollikoe: CLAUDE.md §5.2.

### Poimintalabelien resolvointi ja `auto-reset`in poissulku

Poimintalabelit tulevat konfiguraatiosta kolmessa portaassa: watchlistin repokohtainen
`labels` → watchlistin `default_labels` → sisäänrakennettu oletus `["auto-run"]`. **Mikään
labelin nimi ei ole kovakoodattu poimintaan** — `auto-run` on pelkkä konventio.

`auto-reset`in poissulku ei ole optimointi vaan **korrektiusehto**: nollauksen koko idea on,
että poiminta jatkuu vasta kun purku on ajettu ja label poistettu. Ilman suodatinta poller
voisi varata issuen ennen purkua, ja purku törmäisi issuekohtaiseen lukkoon joka tikillä.

### Valinnainen assignee-reititys (watchlistin `assignees`)

**Valinnainen assignee-rajaus (watchlistin `assignees`).** Kun repon merkintä asettaa
`assignees`-listan, poiminta ottaa vain issuet, jotka on reititetty jollekin listatuista
GitHub-tunnuksista. Avaimen puuttuessa — oletus — assigneita ei katsota lainkaan ja poiminta on
täsmälleen entisellään. Ehto **ANDataan** poimintalabelien kanssa, se ei korvaa niitä.

Issue kelpaa, jos jokin sen assigneista on listalla — **tai**, jos issuella ei ole assigneeta
lainkaan, jos sen **avaaja** on listalla. Avaajafallback on se, jonka ansiosta käsin kirjoitettu
issue lähtee ajoon ilman erillistä assignaatiota; assignee-kenttä on silloin se, jolla työ
siirretään toiselle koneelle. Fallback koskee **vain** assignoimatonta issueta, joten sillä on
tarkoituksellinen kääntöpuoli: **listan ulkopuoliselle assignattu issue jää poimimatta**,
vaikka listalla oleva tunnus olisi sen avannut. Se on ihmisen opt-out ("teen tämän itse") ja
pätee vain niissä repoissa, joissa avain on asetettu. Tyhjä lista tarkoittaa samaa kuin puuttuva
avain: ei suodatusta — ei siis "nolla osumaa ikuisesti".

Tämä on työnjaon **toinen akseli**. Labelit ANDataan, joten työn jakaminen usealle koneelle
labeleilla vaatii koneelle oman labelin (`auto-run-<kone>`) ja työn siirto on labelin vaihto.
Kun ajokone tunnistautuu omalla machine user -tilillään, assignee nimeää koneen suoraan
GitHubin omassa käyttöliittymässä. Assignaatio ei silti ole **varaus** — varaus on yhä
`auto-claimed`-label (README §6.4). Sekä `poller.sh` että `drain-queue.sh` lukevat avaimen samalla
resolvoijalla, joten ne eivät voi olla eri mieltä siitä, mitä tämä kone poimii. Uusia
API-kutsuja ei synny: assignee- ja avaajatieto on jo poiminnan REST-vastauksessa.

**Käänteinen määritys `not:<tunnus>` (issue #246).** Listan alkio on joko tunnus
(`"octocat"`, **ALLOW**) tai kielto (`"not:octocat"`, **DENY**). Issue kelpaa, kun molemmat
pätevät: (1) ALLOW on tyhjä **tai** kohde osuu johonkin ALLOW-tunnukseen, ja (2) kohde ei osu
yhteenkään DENY-tunnukseen. **DENY voittaa ALLOW:n**, jos sama tunnus on molemmissa (fail-closed),
ja useasta assigneesta riittää yksi DENY-osuma. Kohde on tässäkin assignee-joukko tai, sen
puuttuessa, avaaja. `not:` vaatii kaksoispisteen — `notoctocat` on tavallinen ALLOW-tunnus.
Muoto ratkaisee kahden koneen jaon ilman toista repo-oikeuksin varustettua tunnusta:
`["octocat"]` ja `["not:octocat"]` osuu jokaiseen issueen täsmälleen kerran, **eikä
DENY-tunnukselta vaadita repo-oikeutta**. **Varoitus:** liian laaja DENY tuottaa **nolla osumaa
yhtä hiljaa kuin väärä poimintalabel** (README §6.2) — repo lakkaa poimimasta ilman virhettä ja lokia.

**Runnerin itse kirjoittamat issuet (issue #374).** Tietoturva-auditoinnin
(`security-audit.sh`) löydösissuen avaaja on runnerin oma identiteetti, usein GitHub App,
jota lista ei yleensä nimeä. Siksi auditointi assignaa poimintalabelit saavan löydösissuen
listan **ensimmäiselle ALLOW-tunnukselle**, jota DENY ei myös nimeä (`pick_assignee_route`,
sama ALLOW/DENY-jako kuin poiminnalla). Pelkillä `not:`-alkioilla assigneeta ei aseteta,
koska avaaja ei silloin ole kielletty. Uudelleen avattuun issueen assignee lisätään vain, jos
sillä ei ole assigneeta: olemassa oleva assignaatio on ihmisen reititys. GitHub pudottaa
hiljaa assigneen, jolla ei ole repo-oikeutta; auditointi kirjoittaa siitä varoituksen.

### Prioriteetti: `priority-high` (issue #316)

Ehdokkaiden järjestys repon sisällä on **ensin prioriteetti, sitten vanhin**. Issue, jolla on
label `priority-high`, poimitaan ennen saman repon muita ehdokkaita; kummankin ryhmän sisällä
järjestys on ennallaan vanhin ensin. Label **ei ole poimintaehto eikä estä poimintaa** — se vain
järjestää jo kelpaavat ehdokkaat, joten sen puuttuessa järjestys on täsmälleen sama kuin ennen.
Se luetaan paikallisessa suodattimessa eikä REST-kyselyn `labels=`-parametrissa, joka
JA-yhdistäisi sen ja kaventaisi poiminnan pelkkiin prioriteetti-issueihin. Estetty
prioriteetti-issue ohitetaan kuten muutkin estetyt ehdokkaat, ja se kuluttaa yhden koetuksen
budjetista `RUN_ISSUES_PICK_BLOCKED_PROBES`. Rajat: järjestys ei ulotu reposta toiseen
(watchlistin repojärjestys ennallaan), ja poiminta lukee 100 vanhinta avointa issueta — sitä
uudempi prioriteetti-issue ei näy ennen kuin jono lyhenee. Luo label repoon itse.

### Pollerin sisäinen järjestys ja rinnakkaisuus

**Rinnakkaisuus.** Poller ajaa kerrallaan enintään `global_max_concurrent` ajoa (watchlistin
avain, oletus `2`) kaikkien repojen yli. Katon täyttyessä tikki kirjoittaa lokiin
`at cap (n/m)` eikä käynnistä mitään. Sama issue ei koskaan saa kahta sessiota: duplikaatit
karsitaan repo- ja remote-kohtaisella tmux-session nimellä.

**PR-vahdin poller** (`pr-watch-poller.sh`) käyttää **rotaatiokursoria**, joka jatkaa joka
tikillä siitä repoista mihin edellinen jäi, jotta koko watchlist tulee käytyä eikä hännän
auto-merge-PR jää nälkiintymään. Sillä on myös oma, korkeampi rinnakkaisuuskatto: watchlistin
valinnainen `pr_watch_max_concurrent` (oletus = `global_max_concurrent`) tai ympäristömuuttuja
`PR_WATCH_GLOBAL_MAX`. PR-skannaus on sekuntien työ, joten se voi käydä korkeammalla katolla
ilman että orkestraattoriajojen rinnakkaisuus kasvaa. `poller.sh` säilyttää entisen semantiikan
sellaisenaan. Ks. [`env-reference.md`](env-reference.md).

**Tikin sisäinen järjestys** (`poller.sh`, oletusväli 300 s eli 5 min): jumiutuneiden ajojen
liveness-pyyhkäisy koko watchlistiin → `auto-clean`-siivoukset → **valmiiden ajojen sovitus**
→ aikakatkaistujen ajojen `--restart` → vastattujen tarkennusten `--continue` → **vasta
viimeisenä** uuden issuen poiminta. Keskeneräinen työ menee siis aina uuden edelle.

**Valmiiden ajojen sovitus (`scan_finished`).** Poller purkaa **oman koneensa** ajon, kun sen
issue on GitHubissa suljettu — ilman että sinun tarvitsee lisätä `auto-clean`-labelia. Se on eri
verbi kuin `auto-clean`: sovitus **ei sulje issueta, ei kommentoi eikä lisää labeleita**, vaan
purkaa pelkät jäänteet (worktree, haara, run-dir) — se reagoi sulkemiseen eikä aiheuta sitä.
Tarpeen syy: PR-vahti siivoaa vain silloin kun se **itse** mergesi PR:n, joten käsin mergetty PR
(tai toisen koneen mergeämä, tai PR:ttä vaille jäänyt ajo) jätti jäänteet ikuisesti ja hiljaa —
mitattuna 309 worktreetä ja 166,9 GB. Purku tapahtuu vain kun **kaikki viisi** porttia sallivat:
ajo ei ole käynnissä, se on tämän koneen, issue on varmistetusti kiinni, PR ei ole auki, eikä
haaralla ole pushaamattomia committeja. Yksikin epävarmuus (verkkovirhe, lukukelvoton tila)
estää purun — portit ovat fail-closed. Jokainen päätös, myös ohitus syineen, kirjataan pollerin
lokiin.

## Kommenttien luottamussuodatus

README §7.11 kertoo säännön; tässä on koneisto (`lib/issue.sh`: `issue_trusted_json`,
`issue_author_can_write`, `issue_comments_block`).

- **Lähde:** `repos/{owner}/{repo}/collaborators/<login>/permission`, kenttä `.permission`.
  `admin`, `maintain` ja `write` kelpaavat; `read`, `triage`, `none`, HTTP-virhe ja tyhjä vastaus
  eivät.
- **Missä suodatetaan:** orkestraattori suodattaa ajon `issue.json`-tilannekuvan heti haun
  jälkeen (uusi ajo, `--resume`, `--restart`, `--continue`), joten kehote, kuvien lataus ja
  vastauksen tunnistus lukevat samaa suodatettua tiedostoa. Poller suodattaa `scan_answered`- ja
  `scan_blocked_answered`-skannauksissa ennen markerin ja vastauksen etsintää.
- **Välimuisti:** ajon hakemiston `comment-authors.tsv`. Kukin kirjoittaja kysytään kerran per ajo,
  myös pollerin tikkien yli, joten tikin hinta on uusien kirjoittajien määrä eikä kommenttien.
  Vain varma vastaus tallennetaan: lukuvirhe jättää kommentin pois tällä kertaa, mutta seuraava
  luku yrittää uudelleen, jottei ohimenevä verkkovirhe vaienna ylläpitäjää loppuajoksi.
- **App-tila:** runnerin omat kommentit kirjoittaa App, jolle oikeusrajapinta palauttaa `none`, ja
  `gh issue view` näyttää sen loginin ilman `[bot]`-päätettä. Siksi Appin kommentit tunnistetaan
  tarkasta slugista, joka luetaan Appin asennustiedoista (`app_slug`) ja tallennetaan samaan
  välimuistiin. GitHub ei salli tiliä, jonka nimi on toisen omistajan App. Henkilökohtaisen tilin
  tilassa runner kommentoi ylläpitäjän tilillä, joka läpäisee tavallisen tarkistuksen.
- **Oikeus lukea:** oikeusrajapinta vaatii kutsujalta push-oikeuden repoon. Jos luku epäonnistuu
  kaikille, jokainen ihmisen kommentti putoaa pois ja lokiin tulee `comment-trust: WARNING`.

## Epicit — usean issuen ketjun ajaminen `auto-run`illa

Kun kokonaisuus koostuu monesta issuesta, voit koota ne **epic-issueen** ja ajaa koko ketjun
yhdellä signaalilla. Epic on GitHub-issue jolla on **`epic`-label**; sen alaissueet liitetään
GitHubin natiivilla **sub-issue**-toiminnolla (vanhoissa epiceissä rungon task-lista
`- [ ] Otsikko #123` toimii varamuotona). Ajojärjestys tulee alaissueiden keskinäisistä
`blocked_by`-riippuvuuksista aivan kuten yllä.

Rakenteen voi koota käsin GitHubin UI:ssa tai komennolla **`/issue-runner:new-epic <kuvaus kokonaisuudesta>`**,
joka pilkkoo kuvauksen epiciksi ja alaissueiksi, linkittää lapset sub-issueiksi, merkitsee
riippuvuudet ja labeloi **vain epicin** ajoon — tuossa järjestyksessä, koska ajolabeli ennen
riippuvuuksia päästäisi ketjun ajoon väärässä järjestyksessä. Komento ei aja mitään: sen jälkeen
ketjun käynnistää poller tai `/issue-runner:run-epic`.

- **Epic ei koskaan itse aja.** `epic`-label pitää epicin poiminnan ulkopuolella (sama tapa kuin
  `waiting`/`wip`), ja lukon jälkeinen S2c-portti varmistaa saman autoritatiivisesti — epicin
  "toteutus" on sen alaissueiden toteutus, ei epicin runko.
- **`auto-run` epicillä propagoituu alaissueille.** Lisää `auto-run` (ja mahdolliset muut repon
  vaatimat ajolabelit) **epiciin**, niin poller lisää ne epicin **avoimille** alaissueille joka
  tikki. Jo labeloidut, suljetut ja `wip`-merkityt lapset ohitetaan. Propagointi on jatkuvaa:
  myöhemmin lisätty alaissue saa labelin seuraavalla tikillä.
- **Jätä yksittäinen alaissue ajon ulkopuolelle `wip`illä** — älä poista siltä `auto-run`ia
  (propagointi palauttaisi sen).
- **Jumittunut alaissue nostetaan näkyviin.** Kun alaissue päätyy `needs-human`-tilaan, epiciin
  postataan **kerran** kommentti joka nimeää lapsen, ja epic saa suodatettavan
  `epic-attention`-labelin. Riippumattomat haarat jatkavat normaalisti.
- **Valmistuminen näkyy, sulkeminen jää sinulle.** Kun epicin **kaikki** alaissueet ovat kiinni,
  epic saa **kerran** yhteenvetokommentin (listaa alaissueet ja niiden PR:t) ja
  `epic-complete`-labelin. **Runner ei sulje epiciä** — tarkista epicin hyväksyntäkriteerit ja
  sulje itse (tai anna GitHubin natiivin auto-closen hoitaa se, jos repo on niin konfiguroitu).
  Poikkeus on valvottu epic (`supervised`-label, [`epic-orchestration.md` §4.5](epic-orchestration.md)).

Labelit `epic`, `epic-attention` ja `epic-complete` ovat kiinteitä nimiä.

- **Cross-repo-alaissueet ovat tuettuja.** Alaissue voi olla toisessa repossa kuin epic-issue
  itse (natiivi sub-issue toisesta repossa tai `owner/repo#N`-viittaus task-listassa). Runner
  käsittelee jokaisen lapsen sen **omassa repossa**: ajolabelit lisätään sinne, eskalaatio- ja
  valmiuskommentti nimeävät lapsen `owner/repo#N`-muodossa, ja valmius vaatii **kaikkien** lasten
  sulkeutumista repoista riippumatta. Jokainen lapsi ajetaan silti omassa repossaan omana
  ajonaan ja omana PR:nään — yhden ajon lukot ja worktree eivät ylitä repo-rajaa. **Huomaa:**
  lapsen ajaa vain kone, jonka watchlist kattaa kyseisen repon; `/issue-runner:run-epic`-raportti varoittaa
  erikseen lapsista, joiden repo ei ole tämän koneen watchlistissä (labelit lisätään, mutta
  mikään paikallinen poller ei aja niitä). Vieraan **organisaation** lapseen kirjoitus tapahtuu
  henkilökohtaisella identiteetillä tai epäonnistuu näkyvästi — GitHub App -tunnistautuminen on
  org-kohtainen (ei laajenneta).

**Yhden komennon käynnistys — `/issue-runner:run-epic`.** Sen sijaan että lisäisit `auto-run`in epiciin käsin
ja odottaisit tikkiä, `/issue-runner:run-epic #N` (skripti `run-epic.sh`) tekee sen heti: se **validoi**
epicin rakenteen (avoin, alaissueita on, `blocked_by`-graafi on syklitön) **ennen mitään
kirjoitusta**, lisää `epic`-labelin jos se puuttuu, propagoi ajolabelit avoimille alaissueille
(**sama jaettu propagointi** kuin pollerilla, kukin lapsen omaan repoon), ja raportoi **lapset
repoittain**: mikä alaissue ajaa ensin, mitkä ovat estettyjä ja minkä takana, kuinka pitkä ketju
on, ja mitkä lapset ovat repossa jota tämä kone ei aja. `--dry-run` tulostaa saman raportin
kirjoittamatta mitään; `--start-now` käynnistää ensimmäisen ajokelpoisen lapsen heti (hyödyllinen
koneella jolla poller ei aja). Ks. exit-koodit osiossa 9 ja ohje
[`commands/issue-runner/run-epic.md`](../commands/issue-runner/run-epic.md).

**Epicin keskeytys — `/issue-runner:run-epic #N --stop`.** Symmetrinen käynnistyksen kanssa ja samalla
suunnittele–sovella-jaolla. Se tekee kaksi asiaa olemassa olevalla koneistolla: (1) pysäyttää
epicin **elävät lapsiajot** delegoimalla `stop-run.sh`:lle (turvakriittistä lopetuslogiikkaa ei
monisteta — sama periaate kuin `stop-run.sh` ↔ `lib/run-terminate.sh`), ja (2) vapauttaa
**jonossa olevat** poistamalla ajolabelit **ensin epiciltä, sitten avoimilta lapsilta** (toisin
päin poller ehtisi propagoida labelit takaisin kesken operaation). Raportti kertoo mitkä ajot
pysäytettiin, mitkä lapset vapautettiin, ja mitkä jäivät koskematta ja miksi (suljettu / vieras
kone / `wip` / terminaalitila). Se **ei pakota** terminaalitilan ajoa (avoin PR -kontekstin
repiminen ei ole keskeytys) eikä koske vieraan koneen ajoon — molemmat raportoidaan ja tekevät
kokonaisexitistä osittaisen (6). `--stop --dry-run` tulostaa saman suunnitelman kirjoittamatta.
Keskeytys **ei siivoa** worktreetä/haaraa/run-diriä (se ei ole cleanup — käytä `cleanup-run.sh`ia
tai `auto-clean`-labelia).

## Käyttötapaukset

Kahdeksan tilannetta, joissa ihmistä tarvitaan tai kannattaa tietää mitä tapahtuu.

**a) Tavallinen automaattiajo.** Kirjoita issue, lisää `auto-run` (ja `auto-merge`, jos
haluat mergen ilman erillistä hyväksyntää). Poller poimii sen viiden minuutin sisällä. Saat
PR:n, jonka rungossa on katselmoinnin ja evoluution tulokset sekä `Closes #<N>`. Jos toteutus
jäi osittaiseksi, **PR avataan draftina** — se on tarkoituksellinen signaali, ja PR-vahti ei
mergeä draftia.

**b) Katselmointiportti käsiajossa.** Interaktiivisessa ajossa (`/issue-runner:run-issue #N` ilman
auto-tilaa) orkestraattori pysähtyy katselmoinnin jälkeen ja exittaa koodilla **10**. Ajo,
lukko ja assignaatio jäävät elämään. Jatka:

```bash
"$HOME/.claude/scripts/run-issues/orchestrate.sh" --resume <run-dir> --decision PROCEED
"$HOME/.claude/scripts/run-issues/orchestrate.sh" --resume <run-dir> --decision CANCEL
```

`CANCEL` päättää ajon siististi, vapauttaa assignaation ja **jättää worktreen ja haaran
paikoilleen** tarkastelua varten. Pollerin ajoissa porttia ei ole: se päättää itse.

**c) Tarkennuskysymys — tärkein ihmisen vuoro.** Jos katselmointi ei saa issuesta selvää, ajo
päättyy tilaan `awaiting_clarification`: issuelle tulee `waiting`-label ja kommentti, jossa on
kysymys ja pyyntö vastata. Kommentissa on näkymätön tunnistemerkki, jonka aikaleima on
vastauksen raja.

Vastaa **yhdellä kommentilla**. Poimintasääntö on kolmiosainen ja tiukka:

- Vain **markerin jälkeen** kirjoitetut kommentit lasketaan.
- Niistä otetaan **vain uusin**. Jos pilkot vastauksen kolmeen kommenttiin, kaksi ensimmäistä
  katoavat.
- Vastaus katkaistaan **8000 merkkiin**.

Sääntö on rakenteellinen, ei tyylisuositus: botti ja ihminen voivat käyttää samaa
GitHub-tiliä, joten kirjoittaja ei kelpaa erottimeksi — vain markerin aikaleima kelpaa.
Poller huomaa vastauksen seuraavalla tikillä, poistaa `waiting`-labelin ja jatkaa ajoa
(`--continue`) vastaus kontekstina. Kierroksia on enintään `RUN_ISSUES_MAX_CLARIFICATIONS`
(oletus 3); katon täytyttyä ajo päättyy tilaan `blocked/clarification_loop_exhausted` ja saa
`needs-human`-labelin. Kaavio:
[`docs/diagrams/run-issues-clarification-loop.mmd`](diagrams/run-issues-clarification-loop.mmd).

**d) Ajo aikakatkaistiin.** Yksittäinen Claude-kutsu ylitti aikabudjetin (exit 7, tila
`timed_out`). Poller yrittää itse uudelleen `--restart`-ajolla, jossa timeout on
`perus × (1 + yritysten määrä)` kattoon `RUN_ISSUES_CLAUDE_TIMEOUT_MAX` asti. Yrityksiä on
`RUN_ISSUES_MAX_RETRIES` (oletus 1). Budjetin loputtua ajo jää odottamaan ihmistä. Sinä et
tee mitään ensimmäisen aikakatkaisun jälkeen — odota yksi tikki.

**d2) Ajo osui Clauden käyttörajaan** (exit 13, tila `usage_limited`, syy `usage_limit`). Kun
claude-kutsun tuloste päättyy tilauksen käyttörajaviestiin (esim. *"You've hit your limit ·
resets 3pm"* tai `Claude AI usage limit reached|<epoch>`), `call_claude` palauttaa
erillisen koodin, ja ajo päättyy tähän tilaan cycle reviewssä (S6), toteutuksessa (S8) tai
evoluutiovaiheessa (S9). Nollautumisaika jäsennetään viestistä ja kirjataan `run.json`iin
(`usage_limit_reset_at`, `usage_limit_phase`). Jos aikaa ei saada jäsennettyä, käytetään
`RUN_ISSUES_USAGE_LIMIT_BACKOFF`ia (oletus 3600 s). Issue **ei** saa `needs-human`-labelia eikä
kommenttia, koska ihmisellä ei ole korjattavaa.

Raja koskee koko koneen tilausta, joten kone tallentaa sen yhteen tiedostoon
`$RUN_ISSUES_LOG_DIR/.claude-usage-limit`. Niin kauan kuin raja on voimassa, poller ei poimi uusia
issueita eikä käynnistä restart- tai continue-ajoja. Lokiin tulee yksi rivi per tikki (*"Claude
usage limit in force until …"*). Purku, siivous ja epicien propagointi jatkuvat, koska ne eivät
kutsu Claudea. Nollautumisen jälkeen poller jatkaa ajoa `--restart`illa siitä vaiheesta, johon
raja osui: S6 ajaa cycle reviewn uudelleen, S9 jatkaa evoluutiosta ajamatta toteutusta uudelleen.
Jatko **ei kuluta** aikakatkaisujen uudelleenyritysbudjettia eikä kasvata aikakatkaisua, koska
raja ei kerro tehtävän koosta mitään. `status.sh` näyttää tilan kentissä
`runner.usage_limited_until` ja `runner.usage_limit_wait_seconds`, ja ajon luokka on
`running/usage_limited`. Tunnistus lukee vain tulosteen viimeiset rivit eikä koskaan osu
tulosteeseen, jossa on vaiheen tulosrivi (`IMPLEMENTER_RESULT:` ym.), joten käyttörajoista
*puhuva* vastaus ei laukaise sitä. `RUN_ISSUES_USAGE_LIMIT_DETECTION=0` kytkee tunnistuksen ja
portin pois.

**e) Ajo estyi ennen toteutusta tai sen aikana** (exit 5). Syyn erottaa `run.json`-statuksen
syykentästä, ja jokainen niistä tuottaa issuelle `needs-human`-labelin ja kommentin, jossa on
tuloste:

| Syykenttä | Mitä tapahtui |
|---|---|
| `worktree_base_unresolved` | Feature-haaran base-refiä ei saatu ratkaistua: remotella on refejä mutta ei symbolista HEADia eikä `base_branch`ia ole asetettu. Korjaus: `git remote set-head <remote> -a` kohderepossa |
| `worktree_leftover_branch` | Saman issuen edellisestä ajosta jäi paikallinen haara (suljettu PR `--delete-branch`illa poistaa vain remote-haaran). Korjaus: `cleanup-run.sh --repo <polku> --issue <N>` |
| `worktree_create_failed` | Muu `git worktree add` -virhe (olemassa oleva worktree-hakemisto, levytila, oikeudet). Syytä ei arvata — gitin oma virheviesti on ajon lokissa |
| `env_bootstrap_node_unavailable` | Kohderepon `.nvmrc` pinnaa Node-version jota ei saatu aktivoitua tällä koneella (nvm puuttuu tai versiota ei ole asennettu). Ajo ei valu koneen oletus-Nodeen, koska väärä ABI rikkoisi natiivit addonit. Korjaus: `nvm install <versio>` koneelle |
| `env_bootstrap_failed` / `env_bootstrap_timeout` | Riippuvuuksien asennus kaatui — tyypillisesti puuttuva `GITHUB_TOKEN` yksityiselle riippuvuudelle |
| `provision_test_env_failed` | Repon oma testiympäristöhook kaatui |
| `db_clone_rc_<n>` | Db-kloonaus epäonnistui |
| toteuttaja palautti `BLOCKED` | Agentti ei pystynyt toteuttamaan issueta |
| `diagnosis_unconfirmed` | `heavy-run`-bugin diagnostinen koe ei vahvistanut yhtäkään cycle reviewn hypoteesia (kumosi kaikki, oli odottamaton tai raakatulos puuttui). Korjausta ei arvattu; täydennä havainnot issueen ja kommentoi |

Korjaa syy, siivoa ajo (`/issue-runner:cleanup-run`) ja päästä issue takaisin poimintaan.

**f) Ajo jäi jumiin.** Jos ajon viimeisin tapahtuma on vanhempi kuin
`RUN_ISSUES_STALE_AFTER` (oletus 3600 s), poller tappaa sen tmux-session, merkitsee ajon
tilaan `blocked/stalled_in_<vaihe>`, lisää `needs-human`-labelin ja kommentoi issueen. Tämä
on turvaverkko roikkuvalle Claude-kutsulle — erityisesti jos `timeout`-binääri puuttuu
(osio 2).

**g) Issue ei lähde uudelleen liikkeelle epäonnistumisen jälkeen.** Odotettua: varaus
(`auto-claimed`) on yhä voimassa (6.4). Siivoa ajo sillä koneella, jossa se tapahtui:

```bash
"$HOME/.claude/scripts/run-issues/cleanup-run.sh" --list          # mitä ajoja on
"$HOME/.claude/scripts/run-issues/cleanup-run.sh" --issue <N> --yes
```

Siivous poistaa assignaation ja `needs-human`-labelin, purkaa worktreen, haaran, mahdollisen
db-kloonin ja lukon, ja arkistoi olennaiset artefaktit hakemistoon
`.claude/run-issues-archive/<run-id>/`. Sen jälkeen issue täyttää poimintaehdot uudelleen.
**Valmiiksi ajettuja ajoja (`completed`) ei siivota ilman `--force`-lippua**, koska niillä on
yleensä avoin PR.

**h) Haluat siivota issuen ajojäänteet automaattisesti.** Lisää issuelle `auto-clean`-label.
Poller huomaa sen ennen muuta työtä, ajaa siivouksen, **sulkee issuen**, poistaa labelin ja
kommentoi yhteenvedon. Jos issuella on `completed`-ajo (todennäköisesti avoin PR) tai jos
ajoja ei löydy tältä koneelta, siivous jättää issuen rauhaan ja lisää
`auto-clean-skipped`-labelin, jotta se ei yritä samaa joka viides minuutti. Kaavio:
[`docs/diagrams/run-issues-auto-clean-flow.mmd`](diagrams/run-issues-auto-clean-flow.mmd).

**i) Haluat ajaa issuen alusta.** Lisää issuelle `auto-reset`-label (tai paina Ohjaamosta
*Nollaa*). Poller purkaa ajojäänteet **täsmälleen kuten `auto-clean`** — samat turvaportit,
sama `cleanup-run.sh` — mutta **jättää issuen auki**. Koska purku poistaa myös assignaation ja
`auto-claimed`/`needs-human`-labelit, issue täyttää poimintaehdot heti kun `auto-reset`-label
on poistettu, ja poller aloittaa ajon alusta puhtaasta basesta seuraavalla tikillä. Nollaus ei
käynnistä ajoa itse eikä avaa suljettua issueta.

Ero `auto-clean`iin on **vain lopputulos**: siivous on lopetusverbi (issue sulkeutuu), nollaus
on uudelleenajoverbi. Portit ovat kirjaimellisesti samat rivit (`lib/teardown.sh`). Jos issuella
on `completed`-ajo, jonka PR on yhä auki, nollaus kieltäytyy ja lisää `auto-reset-skipped`in —
muuten samalle issuelle syntyisi toinen PR. Sulje PR ensin.

**j) PR on auki — mitä auto-merge vaatii.** PR-vahti mergeää vain, kun **kaikki kolme**
toteutuu: PR:llä on `auto-merge`-label, CI on vihreä ja GitHub raportoi PR:n mergettäväksi.
Draft ei ole mergettävä. Vanhentuneen tai konfliktisen PR:n rebase tehdään feature-haaran
omassa worktreessä, ja CI on ajettava uudelleen vihreäksi ennen mergeä (osio 7.4). Punaisen
CI:n voi pollerin ajama vahti myös yrittää korjata AI-agentilla samassa worktreessä — mutta
vain todellista virhettä korjaten, ei testiä poistaen, ja CI on aina revalidoitava vihreäksi
ennen mergeä (osio 7.5). Itse merge yritetään ensin rebasena
(`gh pr merge --rebase`); jos GitHub torjuu sen — näin käy aina, kun
feature-haaralla on merge-commit, esimerkiksi konfliktin ratkaisusta — vahti tekee
merge-commitin (`--merge`). Ilman tätä varapolkua PR ei mergeytyisi koskaan, koska haaran muoto
ei muutu itsestään. Jos ensimmäinen yritys virheestä huolimatta mergesi PR:n, vahti huomaa sen
ja jatkaa eteenpäin varapolkua laukaisematta. Molempien yritysten virheteksti kirjataan lokiin,
joten aito merge-esto kertoo syynsä.

**Merge-kutsussa ei ole `--delete-branch`ia.** Lippu poistaisi myös *paikallisen* haaran, jota
ajon oma worktree pitää tässä vaiheessa yhä varattuna — worktree puretaan vasta siivousvaiheessa.
Git kieltäytyisi, `gh` palauttaisi virheen, ja jo tapahtunut merge luettaisiin epäonnistuneeksi:
ajo jäisi `needs-human`-tilaan eikä mergen jälkeisiä vaiheita ajettaisi lainkaan, joten juuri se
worktree jäisi levylle. Remote-haara poistetaan siksi erikseen heti mergen jälkeen
(`gh api --method DELETE …/git/refs/heads/<haara>`, best-effort) ja paikallinen vasta siivouksessa,
jossa worktree puretaan ensin. Mergen
jälkeen vahti ajaa repon valinnaisen `.claude/post-merge-migrate.sh`-skriptin ja siivoaa
ajojäänteet — mutta **vain saman koneen ajot**; muille koneille se tulostaa lokiin valmiin
siivouskomennon.

**Kuvat issuessa.** Issuen rungon ja kommenttien kuvat ladataan paikallisesti ennen ajoa,
jotta agentti näkee ne (enintään 10 kuvaa, 10 MiB kukin). Ruutukaappaus on siis kelvollinen
osa speksiä. Epäonnistunut lataus ei kaada ajoa — agentti jää vain ilman kuvaa.

## Slash-komennot

Claude Codessa, kohderepon juuressa:

| Komento | Argumentit | Mitä tekee |
|---|---|---|
| `/issue-runner:run-issue` | `#N` | Ajaa orkestraattorin nimetylle issuelle. Issuenumero on pakollinen; ilman sitä komento tulostaa usage-viestin eikä kutsu orkestraattoria — automaattinen poiminta on pollerin tehtävä (6.2). Ohje: [`commands/issue-runner/run-issue.md`](../commands/issue-runner/run-issue.md) |
| `/issue-runner:run-epic` | `[#N] [--dry-run] [--start-now] [--stop]` | Validoi ja käynnistää epicin: propagoi ajolabelit alaissueille ja raportoi ketjun tilan. `--stop` keskeyttää epicin (6.5). Ohje: [`commands/issue-runner/run-epic.md`](../commands/issue-runner/run-epic.md) |
| `/issue-runner:new-issue` | `<kuvaus tehtävästä>` | Kirjoittaa kuvauksesta yhden ajon kokoisen issuen, joka täyttää kaikki poimintaehdot: paketin oma runko ja tämän koneen poimintalabelit (6.2). Luonnos vahvistetaan ennen kirjoitusta; epicin kokoinen kuvaus vain ehdotetaan eskaloitavaksi. Kysyy kohderepon kielimäärittelyn ja kirjaa sen repon `CLAUDE.md`:hen, jos se puuttuu. Ei aja mitään. Ohje: [`commands/issue-runner/new-issue.md`](../commands/issue-runner/new-issue.md) |
| `/issue-runner:new-epic` | `<kuvaus kokonaisuudesta>` | Pilkkoo kuvauksen epiciksi ja alaissueiksi: luo issuet, linkittää sub-issueiksi, merkitsee `blocked_by`-riippuvuudet ja labeloi vain epicin ajoon (6.5). Kysyy kohderepon kielimäärittelyn kuten `/issue-runner:new-issue`. Ei aja mitään. Ohje: [`commands/issue-runner/new-epic.md`](../commands/issue-runner/new-epic.md) |
| `/issue-runner:problem` | `<ongelma omin sanoin>` | Triagee kuvatun ongelman repon koodista ja lokeista, kysyy puuttuvat toistoaskeleet ja tarkistaa duplikaatit avoimista issueista. Päätyy yhteen kolmesta: korjausohje ilman issueta, issue `/issue-runner:new-issue`n kautta, tai kokonaisuus `/issue-runner:new-epic`in kautta. Ei korjaa eikä aja mitään. Ohje: [`commands/issue-runner/problem.md`](../commands/issue-runner/problem.md) |
| `/issue-runner:pr-watch` | `[#PR \| scan]` | PR-vahti yhdelle PR:lle tai kaikille tämän koneen valmiille ajoille. Ohje: [`commands/issue-runner/pr-watch.md`](../commands/issue-runner/pr-watch.md) |
| `/issue-runner:cleanup-run` | `[<run-id> \| --list \| --issue <N> \| --all]` | Siivoaa keskenjääneen ajon worktreen, haaran, run-dirin, lukon ja assignaation. Ohje: [`commands/issue-runner/cleanup-run.md`](../commands/issue-runner/cleanup-run.md) |
| `/issue-runner:security-audit` | `[--dry-run] [--remote <nimi>]` | Koko repon tietoturva-auditointi `security-audit.sh`:lla: löydöksistä `security`-labeloituja issueita ilman duplikaatteja, auto-run-rajan ylittävät saavat poimintalabelit. Ei muuta koodia. Ohje: [`commands/issue-runner/security-audit.md`](../commands/issue-runner/security-audit.md) |
| `/issue-runner:coherence-audit` | `[--dry-run] [--remote <nimi>]` | Koherenssiauditointi `coherence-audit.sh`:lla: edellisen auditoinnin jälkeen mergetyt runnerin PR:t katselmoidaan yhdessä, ja kaksoistoteutuksista, varjostavista abstraktioista ja ristiriitaisista konventioista syntyy `coherence`-labeloituja issueita ilman poimintalabeleita. Ei muuta koodia. Ohje: [`commands/issue-runner/coherence-audit.md`](../commands/issue-runner/coherence-audit.md) |
| `/issue-runner:quality-audit` | `[--dry-run] [--remote <nimi>]` | Koko repon laatuauditointi `quality-audit.sh`:lla seitsemässä luokassa (datan eheys, sääntöjen johdonmukaisuus, oletuksena salliva rajaus, sietokyky, testien luotettavuus, ylläpidettävyys, saavutettavuus): löydöksistä `quality`-labeloituja issueita, oletuksena ilman poimintalabeleita. Ei muuta koodia. Ohje: [`commands/issue-runner/quality-audit.md`](../commands/issue-runner/quality-audit.md) |
| `/issue-runner:refresh` | — | Tuo repon ajan tasalle ja varmistaa että dev-server pyörii. Ohje: [`commands/issue-runner/refresh.md`](../commands/issue-runner/refresh.md) |

Slash-komennot ovat ohjeita Claude Codelle, eivät skriptejä: agentti lukee ohjeen, ajaa
tarvittavat komennot ja tulkitsee tulokset. Siksi ne toimivat vain Claude Coden sisällä —
automaatio (poller) kutsuu skriptejä suoraan.

## Skriptit ja apuvälineet

Kaikki paketin skriptit ovat ajettavissa suoraan polusta `$HOME/.claude/scripts/run-issues/`.
Tätä tarvitset silloin, kun olet toisella koneella ssh:n päässä tai kun Claude Code ei ole
käytettävissä.

| Skripti | Tyypillinen kutsu | Mitä tekee |
|---|---|---|
| `orchestrate.sh` | `orchestrate.sh <repo> <N>` | Yksi issue → yksi PR (issuenumero pakollinen). Muut moodit: `--resume <run-dir> --decision …`, `--restart <run-dir>`, `--continue <run-dir>`, `--remote <nimi>` |
| `run-epic.sh` | `run-epic.sh <N> --repo <polku>` | Validoi ja käynnistää epicin: propagoi ajolabelit alaissueille. `--stop` keskeyttää (pysäyttää elävät lapsiajot + poistaa ajolabelit). `--dry-run`, `--start-now`, `--remote`, `--labels` |
| `pr-watch.sh` | `pr-watch.sh <repo> <PR\|scan>` | PR → merge. Idempotentti, ei resume-tilaa |
| `status.sh` | `status.sh --json\|--human` | Kaikkien watchlist-repojen ajojen kokonaistila. Puhtaasti lukeva (ks. 6.10) |
| `evolution-digest.sh` | `evolution-digest.sh [--since <vrk>] [--escapes <tiedosto>] [--claude]` | Evolutionin toistuvat havainnot jakson ajoista ja kohde-ehdotus kullekin. Puhtaasti lukeva, ajetaan käsin |
| `escape-trace.sh` | `escape-trace.sh --repo <polku> (--issues <N,…> \| --label <label>) [--at <sha>] [--json]` | Löydösissueiden `tiedosto:rivi`-viittaukset `git blame`lla commitiin ja commitista PR:ään: runner / peritty / tuntematon. Puhtaasti lukeva, ajetaan käsin |
| `review-eval.sh` | `review-eval.sh add --repo <owner/repo> --pr <N>` · `list` · `run [--gate review\|security]` | Katselmoijan regressioaineisto: peruutetut ja jälkikorjatut runnerin PR:t tapauksiksi, ja merge-portin katselmuksen toisto niitä vasten. Raportoi tapauksittain, löytyikö tunnettu vika. Ei kirjoita kohderepoihin, ajetaan käsin |
| `security-audit.sh` | `security-audit.sh <repo> [--remote <nimi>] [--dry-run]` | Koko repon tietoturva-auditointi oletushaarasta väliaikaisessa worktreessä: skannerit ja agentin uhkamalli, löydös → yksi issue sormenjäljellä (`lib/finding-issues.sh`). Avointa ei monisteta, korjattu avataan vain toistuessa, *not planned* -tilaan suljettua ei koskaan. Poller ajastaa sen repokohtaisella välillä (`RUN_ISSUES_SECURITY_AUDIT_INTERVAL_DAYS`, `.security.audit_interval_days`, #340) |
| `coherence-audit.sh` | `coherence-audit.sh <repo> [--remote <nimi>] [--dry-run]` | Katselmoi runnerin (`auto-run/`-haarat) oletushaaraan mergetyt PR:t yhdessä oman kursorinsa jälkeen, epicistä riippumatta. Yhteinen muutospinta tulee `lib/pr-surface.sh`:sta, löydös → yksi `coherence`-issue sormenjäljellä, ei koskaan poimintalabeleita. Kursori siirtyy vain onnistuneella ajolla. Poller ajastaa sen (`RUN_ISSUES_COHERENCE_AUDIT_INTERVAL_DAYS`, `.coherence.audit_interval_days`) |
| `quality-audit.sh` | `quality-audit.sh <repo> [--remote <nimi>] [--dry-run]` | Koko repon laatuauditointi oletushaarasta väliaikaisessa worktreessä: yksi agenttikierros seitsemässä laatuluokassa, löydös → yksi `quality`-issue sormenjäljellä. Poimintalabelit vain auto-run-rajan ylittäville (`RUN_ISSUES_QUALITY_AUDIT_AUTO_RUN_MIN_SEVERITY`, `.quality.audit_auto_run_min_severity`, oletus `none`). Poller ajastaa sen (`RUN_ISSUES_QUALITY_AUDIT_INTERVAL_DAYS`, `.quality.audit_interval_days`) |
| `stop-run.sh` | `stop-run.sh --repo <polku> --issue <N> --yes` | Yhden elävän ajon hallittu pysäytys (`blocked/stopped_by_operator`). Ei siivoa worktreetä/haaraa/run-diriä. `--run-dir`, `--remote`, `--force`, `--dry-run`. **Ei koske ajastettua auditointia**: sillä ei ole run-diriä eikä issueta. Auditointi pysäytetään `tmux kill-session -t run-issues-audit-<laji>-<repo-slug>` (nimi näkyy `status.sh --human`issa), ks. [`env-reference.md`](env-reference.md) |
| `cleanup-run.sh` | `cleanup-run.sh --issue <N> --yes` | Ajojäänteiden purku. `--list`, `--all`, `--force`, `--dry-run`, `--remote` |
| `auto-clean.sh` | *(pollerin kutsuma)* | Label-vetoinen siivous + issuen sulkeminen. Käsin: `--repo <polku> --issue <N>` |
| `auto-reset.sh` | *(pollerin kutsuma)* | Sama purku ilman issuen sulkemista — issue palaa poimintaan. Käsin: `--repo <polku> --issue <N>` |
| `poller.sh` | *(LaunchAgent, 300 s)* | Watchlistin issue-automaatio |
| `pr-watch-poller.sh` | *(LaunchAgent, 300 s)* | Watchlistin PR-automaatio |
| `install.sh` | `bash install.sh --dry-run` | Asennus (osio 3) |
| `publish-release.sh` | `publish-release.sh --target <git-url> --dry-run` | Julkaisu julkiseen peiliin: historia uudelleenkirjoitettuna filter-repolla, kaksi vuotoporttia (ks. 6.11). `--repo`, `--yes`, `--force` |

Kaksi asiaa kannattaa muistaa ajaessa käsin:

- **Siivous on konekohtaista.** Worktree, run-dir ja lukko ovat sillä koneella, jossa ajo
  tapahtui. Väärällä koneella ajettu siivous ei löydä mitään ja raportoi sen.
- **Pollerit ovat konelukittuja.** Ne vertaavat konenimeä muuttujaan
  `RUN_ISSUES_POLLER_HOSTS` ja exittaavat hiljaa nollalla, jos osumaa ei tule (osio 8).
  Muuttujalla ei ole oletusarvoa: asettamatta poller ei aja missään.

## Skillit

Skill on **ehdollinen lataaja**: Claude lukee vain sen `description`-kentän ja päättää siitä,
vetääkö rungon mukaan sessioon. Se on oikea muoto silloin kun säännöllä on **aito laukaisuehto**,
ja väärä muoto aina päällä olevalle säännölle — sellainen kuuluu tiedostoon
[`principles/coding.md`](../principles/coding.md), joka luetaan ehdoitta. `install.sh` linkittää
jokaisen paketin skillin polkuun `$HOME/.claude/skills/` **per hakemisto** samalla ajolla kuin
agentit ja slash-komennot, joten ne ovat **globaalisti käytettävissä** kaikissa repoissa, ei
vain tässä.

### `claude-issue-runner` — järjestelmän oma skill

Päätökset järjestelmästä tehdään **kohderepossa**, jossa tätä README:tä ei ole vieressä: siellä
kirjoitetaan ja labeloidaan issue, ja siellä törmätään siihen mitä automaatio on jättänyt
jälkeensä. Sitä hetkeä varten paketti toimittaa skillin
[`skills/claude-issue-runner/SKILL.md`](../skills/claude-issue-runner/SKILL.md).

Se latautuu Claude-sessioon progressiivisesti silloin kun näet järjestelmän jäljen (label,
`auto-run/`-haara, `run.json`, markerikommentti, botin avaama PR) ja kattaa kuusi asiaa:
järjestelmän **tunnistamisen**, koko **labelisanaston** omistajuuksineen, **poimintaehdot**,
**riippuvuudet ja epicit**, **ongelmatilanteiden purkamisen** (mitä näet → mitä teet) sekä
**komennot ja skriptit**. Rajanveto tähän dokumenttiin: skill on päätöskriittinen ydin, README
täysi lähde. Skill **ei** kata tilakonetta, exit-koodeja, `lib/`-rakennetta, asennusta,
turvamallia, LaunchAgenteja eikä statussivua — ne ovat tämän paketin anatomiaa ja kuvattu tässä
dokumentissa ja `CLAUDE.md`:ssä.

Sisällön ajantasaisuutta vartioivat `tests/test-skill-labels.sh` (labelisanasto molempiin
suuntiin) ja `tests/test-skill-surface.sh` (komento- ja skriptipinta molempiin suuntiin).

### Laukeavat skillit

Nämä eivät koske järjestelmää itseään vaan **yhtä työn lajia**, jolla on tunnistettava alkuhetki.
Sisältö on samaa luokkaa kuin `principles/coding.md`:ssä — geneeristä, ei kenenkään
konfiguraatiota — mutta ehdollisena, koska sääntö on merkityksetön silloin kun sitä ei tarvita.

| Skill | Laukeaa kun | Kattaa |
|---|---|---|
| [`e2e-testing`](../skills/e2e-testing/SKILL.md) | kirjoitat, korjaat tai katselmoit selainta ajavaa end-to-end-testiä | Playwright oletuksena, web-first assertions käsin kirjoitettujen odotusten sijaan, `data-test`/`data-testid` tekstipohjaisten valitsimien sijaan, ja testitunnukset erillisenä tilinä — ei olemassa olevan käyttäjän salasanaa vaihtamalla |
| [`container-build`](../skills/container-build/SKILL.md) | projektin ensimmäinen konttibuild, tai image-buildi on hidas, ei osu cacheen tai epäilyttää sisältönsä puolesta | `.dockerignore` **ennen** ensimmäistä buildia ja mitä build-konteksti ilman sitä imaisee (riippuvuushakemistot, `.git`, `.env*`) |

`tests/test-skill-triggers.sh` vartioi molempia sääntöjä mekaanisesti jokaiselle paketin
skillille: `description` ei saa lukea ehdoitta laukeavana, eikä skill saa nimetä toista
skilliä, jota paketti ei toimita.

### Kun `$HOME/.claude/skills` on vieras hakemistosymlinkki

Jos `$HOME/.claude/skills` on koneella kokonainen hakemistosymlinkki (jonkin toisen lähteen
omistama hakemisto), skillit eivät asennu automaattisesti: `install.sh` tulostaa siitä
`CONFLICT`-rivin ja exit-koodin 4, mutta linkittää agentit ja komennot normaalisti. Miksi
kieltäytymisen sijaan conflict: [`CLAUDE.md`](../CLAUDE.md) §3.

## Claude-tilausprofiilit

Koneelle voi antaa järjestetyn listan Claude-tilauksia. Askel ajetaan listan ensimmäisellä
vapaalla profiililla. Kun sen käyttöraja täyttyy, profiili merkitään täydeksi nollautumisaikaan
asti ja **sama askel ajetaan heti uudelleen seuraavalla vapaalla profiililla** samassa ajossa.
Vasta kun kaikki profiilit ovat täynnä, ajo päättyy tilaan `usage_limited` ja kone odottaa
**aikaisimpaan** profiilin nollautumiseen (sama odotustila kuin ilman profiileja, #294).

**1. Luo kullekin tilaukselle tunniste.** Kirjaudu selaimessa kyseiselle Claude-tilille ja aja:

```bash
claude setup-token
```

Komento tulostaa pitkäikäisen OAuth-tunnisteen. Tallenna se omaan tiedostoonsa, oikeudet 600:

```bash
umask 077
printf '%s\n' '<tunniste>' > "$HOME/.config/run-issues/claude-main.token"
chmod 600 "$HOME/.config/run-issues/claude-main.token"
```

**2. Listaa profiilit `env`-tiedostossa** muodossa `nimi=polku`, välilyönnein tai rivinvaihdoin
eroteltuna. Ensimmäinen on ensisijainen:

```bash
RUN_ISSUES_CLAUDE_PROFILES="main=$HOME/.config/run-issues/claude-main.token
                            spare=$HOME/.config/run-issues/claude-spare.token"
```

- **Env-tiedostoon tulee vain polku, ei tunnistetta** — sama jako kuin GitHub Appin `.pem`-avaimessa.
  Tunniste annetaan vain claude-prosessille `CLAUDE_CODE_OAUTH_TOKEN`-muuttujana: sitä ei
  exportata ajon muuhun ympäristöön eikä se näy komentorivillä, lokissa tai tilassa. Siksi
  launchd-ajot eivät riipu avainnipun avaamisesta.
- Nimessä sallitaan `A-Z a-z 0-9 _ -`; polussa ei saa olla välilyöntejä.
- `env` eikä `poller.env`: claude-kutsuja tekevät vain `orchestrate.sh` ja `pr-watch.sh`, jotka
  lukevat `env`in. Pollerit eivät lue `env`iä eivätkä tarvitse tunnisteita. Jokainen
  claude-kutsu julkaisee listasta salaisuudettoman kopion (vain nimet ja polut) tiedostoon
  `$RUN_ISSUES_LOG_DIR/.claude-usage-limit.profiles`, ja poller lukee profiilit siitä. Ilman
  profiileja tiedosto poistetaan. Jos `poller.env` asettaa `RUN_ISSUES_CLAUDE_PROFILES`in, se
  voittaa julkaistun kopion. Tämä on hätävara: `env`iin tehty listamuutos näkyy pollerille vasta
  seuraavan claude-kutsun jälkeen.
- **Rikkinäinen profiili ohitetaan, ei korvata oletuskirjautumisella.** Puuttuva, lukukelvoton tai
  tyhjä tunnistetiedosto ⇒ lokirivi ja seuraava profiili. Jos yksikään profiili ei kelpaa, askel
  epäonnistuu sen sijaan että se ajettaisiin hiljaa koneen omalla kirjautumisella.
- Profiilien tila on koneen ajojen yhteinen (`$RUN_ISSUES_LOG_DIR/.claude-usage-limit.profile-<nimi>`):
  täyttä profiilia ei käytetä ennen nollautumista, ja nollautumisen jälkeen ensisijainen profiili
  palaa käyttöön itsestään.
- **Raja seuraa tilausta, ei profiilin nimeä.** Rajan laukaisuhetkellä tilatiedostoon kirjataan
  tunnisteen sormenjälki: tunnisteen sha256-tiivisteen 12 ensimmäistä merkkiä. Rivin muoto on
  `<takaraja> <lähde> fp=<12 heksamerkkiä>`. Tunnistetta itseään ei tallenneta minnekään. Jos
  profiilin nykyisen tunnisteen sormenjälki eroaa tallennetusta, esimerkiksi kun kahden profiilin
  tunnistetiedostot on vaihdettu keskenään, vanha raja ohitetaan. Tällöin ajon lokiin kirjataan
  rivi `stale usage limit for Claude profile '<nimi>' ignored: token fingerprint changed (<vanha> → <uusi>)`,
  jossa näkyvät vain sormenjäljet. Uuden tilauksen raja korvaa vanhan rivin, ja saman tilauksen
  sisällä myöhempi takaraja voittaa. Ennen sormenjälkeä kirjoitettu tilatiedosto (ilman `fp=`-kenttää)
  luetaan kuten ennenkin, ja raja sitoo profiilia nollautumiseen asti.
- **Poller laskee koneen portin profiileista joka tikillä.** Koneen yhteistä tiedostoa
  `.claude-usage-limit` ei silloin huomioida: portti on kiinni vain, jos yhdelläkään profiililla ei
  ole käyttökelpoista tunnistetta ilman voimassa olevaa rajaa. Profiilin nollautuminen, tunnisteen
  vaihto tai uusi tunnistetiedosto avaa portin seuraavalla tikillä ilman käsityötä. Samalla
  `usage_limited`-ajo jatkuu, vaikka sen oma nollautumisaika ei ole vielä mennyt. Portin lokirivi
  `run-issues-poller.log`issa nimeää profiilit:
  `Claude usage limit in force until <ISO> — profiles: limited=main(until <ISO>) unusable=spare(missing) — starting no claude work this tick`.
  Jos yksikään profiili ei ole rajalla eikä yksikään kelpaa, rivi alkaa `no usable Claude profile`.
  Ohitetut vanhentuneet rajat näkyvät kentässä `stale-ignored=<nimet>`.
- **Pollerin loki kertoo käyttökelvottomasta profiilista.** Poller tarkistaa jokaisen profiilin
  tunnistetiedoston joka tikillä samalla funktiolla kuin profiilin valinta ja kirjaa tilan
  muutoksen kerran, ei joka tikillä: `poller: Claude profile '<nimi>' unusable: <missing|unreadable|empty>`
  ja korjautuessa `poller: Claude profile '<nimi>' usable again`. Ensimmäinen ohitettu vanhentunut
  raja kirjataan riviksi `poller: stale usage limit for Claude profile '<nimi>' ignored: token fingerprint changed`.
  Edellinen tila on tiedostossa `.claude-usage-limit.health`. Riveissä ei ole polkuja eikä tunnisteita.
- Ajon `state.jsonl` kertoo, millä profiililla kukin askel ajettiin (`claude_profile`) ja missä
  raja täyttyi (`claude_profile_limited`). Rajaan osuneen yrityksen tuloste säilyy tiedostossa
  `<askel>.out.limited-<nimi>`.
- Vain tilausten OAuth-tunnisteet. Älä aseta `ANTHROPIC_API_KEY`:tä samaan ympäristöön: se ohittaa
  tilaustunnisteen ja siirtää käytön laskutettuun API:in.

Ilman `RUN_ISSUES_CLAUDE_PROFILES`ia käytös on ennallaan: claude käyttää koneen omaa kirjautumista.

## Kokonaistilan katsominen (`status.sh`)

Kun yksi kone ajaa kymmenien repojen orkestrointeja rinnakkain, kokonaistilaa ei näe mistään:
levyllä on satoja run-direjä, joista muutama vaatii ihmistä (blocked, timed_out,
awaiting_clarification, pr_conflicted) hukkuu siivoamattomien valmiiden ajojen joukkoon.
`status.sh` aggregoi kaikkien watchlist-repojen run-dirit yhdeksi näkymäksi. Se on **puhtaasti
lukeva**: ei verkkoa, ei mitään mutaatiota, vain bash + `jq`.

```bash
status.sh                     # --human kun stdout on pääte, muuten --json
status.sh --human             # tiivis yhteenveto: huomiota vaativat, laskurit, siivousjono
status.sh --json | jq …       # versioitu dokumentti (schema_version: 1) putkeen
status.sh --class attention   # näytä kaikki huomiota vaativat ajot (ei 10 rivin kattoa)
status.sh --repo <polku>      # rajaa yhteen watchlist-repoon
status.sh --stale-after 7200  # oma jumiutumisraja (oletus 3600, sama kuin pollerilla)
status.sh --github            # opt-in: rikasta PR-tila GitHubista (TTL-cache)
```

`--json` on vakaa rajapinta: myöhemmät inkrementit (sähköpostikooste, HTML-sivu) lukevat samaa
dokumenttia. Jokainen ajo luokitellaan viiteen luokkaan — `running`, `stalled`, `attention`,
`pr_in_flight`, `cleanup` — pelkän paikallisen datan perusteella, ilman GitHub-kutsuja.
Tuntematon PR-tila kallistuu aina elävään suuntaan (`pr_in_flight`), ei siivottavaksi.
Yksittäinen rikkinäinen `run.json` ei kaada luentaa: se eristetään `read_errors`-listaan ja
skripti poistuu koodilla 3 muun datan silti ollessa validia. Exit-koodit ovat osiossa 9. Ne
ovat oma avaruutensa — sama numero tarkoittaa eri asiaa kuin orkestraattorissa tai
PR-vahdissa.

**Opt-in GitHub-rikastus (`--github`).** `run.json` jäätyy `completed`-tilaan PR:n
avaushetkellä; PR:n loppuelämä (draft, mergeability, CI, labelit, katselmointi) elää vain
GitHubissa. `--github` täyttää jokaisen ajon `github`-aliobjektin hakemalla avoimet PR:t
`gh pr list`illä **kerran per owner/repo** TTL-cachella (`RUN_ISSUES_STATUS_CACHE_TTL`, oletus
300 s; `--no-cache` ohittaa, `--cache-ttl <s>` säätää). CI-tila ja PR-vahdin verdict tulevat
PR-vahdin omista funktioista, joten näkymä ja vahti eivät ole eri mieltä PR:n vihreydestä.
Rikastus on **fail-soft**: yhden repon verkkovirhe vie sen `enrichment.repos_failed`-listaan,
sen ajot jäävät `github: null`, muut repot rikastuvat ja exit-koodi on ennallaan. Ilman lippua
käytös on bitilleen kuin ennen (`github: null` joka ajossa). Tekninen referenssi: CLAUDE.md §9.

**Selainpohjainen web-esitys.** [`status-render.sh`](../status-render.sh) on JSONin ensimmäinen
kuluttaja: se kirjoittaa `index.html`in ja `status.json`in atomisesti hakemistoon
`RUN_ISSUES_STATUS_OUT_DIR` (oletus `${XDG_STATE_HOME:-$HOME/.local/state}/run-issues/www`),
ilman ulkoisia resursseja. `index.html` on **itsenäinen selainsovellus**: staattinen runko +
inline-CSS + inline-JS, joka hakee `status.json`in `fetch`illä 60 s välein ja renderöi näkymän
selaimessa — ryhmittely repoittain, suodatinchipit, järjestysvalinta, suomenkieliset
tilaselitteet ja vaalea/tumma teema. Kaikki datateksti insertoidaan `textContent`illä, joten
sivu on turvallinen tarjoiltavaksi. Valinnainen LaunchAgent
`com.claude-issue-runner.status-render.plist` regeneroi rungon 300 s välein (itse data päivittyy
selaimessa 60 s välein). Sivun altistaminen verkkoon on koneen omistajan asia — lue turvamallin
osio [7.8](../README.md#78-statussivun-web-esitys-on-uusi-altistuspinta) ja `examples/status-caddy.example`
ennen kuin tarjoilet sitä mistään.

**Valinnainen gh-rikastus (#78).** Ympäristömuuttujalla `RUN_ISSUES_RENDER_GITHUB=1`
`status-render.sh` ajaa LaunchAgent-polulla `status.sh --github`in, jolloin sivulle tulee issuen
**otsikko** rivin pääteksinä (`github.issue_title`) sekä avoimen PR:n **CI-tila** ja
**mergevalmius** chippeinä. Fail-soft: jos rikastus epäonnistuu, sivu renderöityy paikallisella
datalla kuten ennen. Oletus `0` = pelkkä paikallinen näkymä. **Otsikot paljastavat
asiakaskontekstia — pidä sivu tailnetissä, älä altista julkisesti (osio
[7.8](../README.md#78-statussivun-web-esitys-on-uusi-altistuspinta)).**

**Epic-rollup (#79).** gh-rikastus (`--github`) tuottaa myös top-level-listan `epics[]` —
avoimet `epic`-labeloidut issuet ja niiden alaissueet (ensisijaisesti GitHubin natiivista
sub-issues-rajapinnasta, fallbackina epicin rungon `- [ ] … #N` -task-listasta). Sivu renderöi
per epic **epic-kaistan** sen repo-ryhmän sisään: edistymispalkki (suljetut/kaikki alaissueet),
ajossa oleva alaissue korostettuna, jonossa olevat riippuvuusjärjestyksessä estäjineen
("jonossa · estäjä #N") ja suljetut alaissueet yliviivattuina kuittausriveinä niin kauan kuin
epic on auki. Alaissueen ajo näkyy vain kerran — kaistalla, ei irtorivinä. Ilman `--github`iä
`epics[]` on tyhjä ja näkymä on entisellään. Epic- ja alaissue-otsikot ovat samaa
tailnet-rajattua otsikkopolkua kuin #78. Skeema ja tekninen referenssi: [`docs/design-history.md`](design-history.md).

**Runnerin versiotila (#105).** `status.sh` emittoi top-level-objektin `runner`, joka tekee ajossa
olevan runner-version tilan luettavaksi Ohjaamosta. Se on **paikallista git-tietoa** — saatavilla
**ilman** `--github`iä eikä siihen liity uutta verkkokutsua (`behind_origin` on yhtä tuore kuin
viimeisin pollerin `git fetch`). Kentät: `version` (lyhyt HEAD-sha), `behind_origin` (montako
committia jäljessä `origin/main`ia, `null` jos ei tiedossa), `pinned_version` (emo-repon tallentama
pinni tälle työpuulle, `null` kun paketti ei ole submodule), `update_state` ja `pin_age_seconds`
(kuinka kauan pinni on odottanut, `null` jos committia ei ole paikallisesti). `update_state` on yksi
neljästä:

| Tila | Merkitys | Toimenpide |
|---|---|---|
| `up_to_date` | Pinni == työpuu ja ajan tasalla (tai ei submodule) | — |
| `pin_pending` | Emo-repon pinni eroaa työpuusta — sync lykkää nostoa (ajo elossa) | **Ei mitään.** Korjaantuu itsestään ensimmäisellä idle-hetkellä |
| `behind_upstream` | Pinni == työpuu, mutta yläjuoksu on edennyt | Odota pinnin nostoa (CI) tai nosta se |
| `unknown` | Ajautumaa ei voitu laskea (ei originia / fetch tekemättä / pinni lukukelvoton) | — |

Sama objekti kertoo myös **GitHubin kutsurajan** tilan (#126): `rate_limited_until` (perääntymisen
takaraja) ja `rate_limit_backoff_seconds` (paljonko sitä on jäljellä). Molemmat ovat `null`, ellei
perääntyminen ole juuri nyt voimassa, joten vanha häiriö ei jää roikkumaan näkymään. Sivu näyttää
kutsurajabannerin **myös silloin kun `update_state` on `up_to_date`** — runner voi olla ajan tasalla ja
silti lukittuna ulos API:sta. Sama tieto nostaa myös sähköpostikoosteen otsikkoriville.
Samalla periaatteella objekti kertoo **Clauden käyttörajan** (#294): `usage_limited_until` ja
`usage_limit_wait_seconds` ovat `null`, ellei raja ole juuri nyt voimassa, ja sivu näyttää silloin
oman bannerinsa (käsittelytapa: käyttötapaus d2).

**Kulutus vaiheittain (#307).** Jokainen natiivi Claude-kutsu käynnistetään omalla
`--session-id`:llä, ja kutsun jälkeen sen transkriptista
(`${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/*/<sessio>.jsonl`) luetaan todellinen malli ja
token-kulutus. Ne summataan `run.json`in `usage`-objektiin vaiheen tunnisteella (esim.
`02-implementer`): `model` ja `effort` (pilkuin eroteltu joukko, jos vaihe ajettiin useammalla),
`input_tokens`, `output_tokens`, `cache_read_input_tokens`, `cache_creation_input_tokens`,
`assistant_turns`, `duration_seconds` ja `calls`. Uudelleenkäynnistetyn vaiheen kulutus
**summautuu**. Kirjaus on best effort: puuttuva tai lukukelvoton transkripti kirjataan arvolla
`unknown` (joka pysyy summassa `unknown`ina, koska vajaa summa ei ole summa), eikä ajo kaadu.
Omalle ajurille (`RUN_ISSUES_CLAUDE_CMD` ei ole natiivi CLI) kulutusta ei kirjata; siitä jää yksi
lokirivi per kutsu. `status.sh --json` kantaa `usage`n jokaisessa `runs[]`-rivissä sekä
top-level-listassa `recent_usage[]` viimeisen 31 vrk:n aikana arkistoiduille ajoille, koska
valmis ajo siirtyy arkistoon tunneissa. `status-digest.sh` laskee niistä vaiheittaiset
token-mediaanit `--max-silence`-ikkunan ajoista (oletus 7 vrk) ja liittää ne koosteen loppuun.
Kulutus ei vaikuta sormenjälkeen, joten se ei yksin laukaise lähetystä.

**A/B-vertailu** (#308). Kun `RUN_ISSUES_AB_CLAUDE_{MODEL,EFFORT}[_<VAIHE>]` on asetettu
(`docs/env-reference.md`), jokainen uusi ajo arvotaan haaraan A (nykyiset asetukset) tai B
(kokeiltava arvo) ja haara kirjataan `run.json`:iin kenttään `ab_arm`. Sama vaihe ei koskaan aja
kahdesti. `status-digest.sh` liittää koosteeseen osion "A/B-vertailu haaroittain" saman ikkunan
ajoista: ajojen määrä, keston mediaani, aikakatkaisut (myös ajot, jotka aikakatkesivat ja
valmistuivat `--restart`in jälkeen), toteutuksen PARTIAL/BLOCKED-osuus, Evolutionin
CLEAN/FIXED/NEEDS_FOLLOWUP-jakauma sekä vaiheittaiset token-mediaanit kutsujen todellisine
malleineen ja efforteineen. Tulokset luetaan `run.json`:n kentistä `implementer_result` ja
`evolution_result`, joita orkestraattori kirjoittaa jokaiselle ajolle. Osio puuttuu, jos
ikkunassa ei ole yhtään haaraan jaettua ajoa.

**Jälkikorjausmittari (#314).** Yhdistämisaste kertoo, että PR pääsi sisään, muttei sitä,
kestikö muutos. `status-digest.sh --fix-rate` (tai `RUN_ISSUES_DIGEST_FIX_RATE=1`) lisää
koosteeseen osion, joka näyttää jokaiselle watchlist-repolle jakson (oletus 14 vrk) aikana
yhdistetyt `auto-run/`-PR:t ja niistä **peruutetut** ja **jälkikorjatut**. Peruutettu: oletushaaran
myöhempi commit kantaa tekstin `This reverts commit <merge-sha>` tai alkaa `Revert "<PR:n otsikko>"`
tai alkaa sanalla `Revert` ja viittaa PR:ään, tai myöhempi revert-PR. Jälkikorjattu: muu
mergen jälkeen luotu issue tai PR viittaa PR:ään otsikossa tai rungossa (`#N`, `owner/repo#N` tai
PR:n URL). Yksi PR kuuluu yhteen luokkaan, ja peruutus voittaa. Heuristiikka voi laskea myös
pelkän maininnan ("jatkoa #N:lle") jälkikorjaukseksi, joten luku on yläraja eikä tarkka.
Mittari vain raportoi, se ei käynnistä toimenpiteitä. Se on koosteen ainoa GitHub-kutsuja tekevä
osa (kolme REST-listausta per repo, lisäsivu vain jakson verran), ja virhe merkitsee vain repon
rivin.

Sivu näyttää versiotilan yläosassa **vain kun se ei ole `up_to_date`**, suomenkielisin selittein. `pin_pending`
on **neutraali**, ei varoitus: sen sanamuoto kertoo että tila korjaantuu itsestään. Erottelu on
olemassa siksi, että ennen kaikki kolme muuta-kuin-tasan-tilaa tuottivat saman pollerilokirivin, joka
johti kerran väärään "5 vuorokautta jäljessä" -diagnoosiin ja aikeeseen tehdä käsin checkout elävän ajon
alta (#32). Skeema ja tekninen referenssi: [`docs/design-history.md`](design-history.md).

## Evolutionin havaintojen kooste (`evolution-digest.sh`)

Evolution kirjaa jokaisen ajon lopuksi `03-evolution.out`-tiedostoon, mitä se korjasi itse
(`FIXED`), mitä se jätti korjaamatta (`NEEDS_FOLLOWUP`) ja mitä rakenteellisia ongelmia se näki
PR:n ulkopuolella (Δψ-rivit). Yksittäinen havainto päätyy vain yhden PR:n kuvaukseen. Kun sama
havainto toistuu, Implementerin ohjeista tai kohderepon `CLAUDE.md`:stä puuttuu sääntö, tai
rakenteellinen vika ansaitsee oman issuen. Kooste nostaa toistot esiin:

```bash
evolution-digest.sh                    # viimeiset 30 vrk, mekaaninen ryhmittely
evolution-digest.sh --since 90         # pidempi jakso
evolution-digest.sh --claude           # ryhmittely merkityksen perusteella (yksi Claude-kutsu)
evolution-digest.sh --json | jq …      # havainnot ja ryhmät koneluettavina
evolution-digest.sh --out raportti.md  # raportti tiedostoon
evolution-digest.sh --escapes esc.json # mukaan runnerin ajojen läpi päästämät viat
```

Kooste lukee watchlist-repojen elävät ja arkistoidut run-dirit. Se avaa vain jakson ajojen
`run.json`- ja `03-evolution.out`-tiedostot, ei koskaan `state.jsonl`:ää, eikä tee yhtään
gh-kutsua. Se ei kirjoita mihinkään repoon eikä GitHubiin.

**Mekaaninen ryhmittely** (oletus) yhdistää havainnot, jotka mainitsevat saman tiedoston tai
backtickeissä olevan tunnisteen. Aihe on toistuva, kun se esiintyy vähintään kahdessa eri ajossa
(`--min-count`). Ehdotettu kohde määräytyy ryhmän muodosta:

| Ryhmä | Ehdotettu kohde | Miksi |
|---|---|---|
| Useampi repo | Implementerin prompti (`prompts/02-implementer.md`) | Implementer ohittaa yleisen työtavan |
| Yksi repo, Evolution korjasi (`FIXED`) | Kohderepon `CLAUDE.md` | Repon konventio, jota Implementer ei tunne |
| Yksi repo, vain jatkotoimia tai Δψ-rivejä | Uusi issue | Korjaamaton rakenteellinen vika, ei ohjeen puute |
| `tooling`-lajin Δψ-rivit | Kohderepon testiympäristö tai provisiointi (`.claude/provision-test-env.sh`) tai runnerin paketti | Toistuva ympäristökitka, ei tuotevika |
| Mukana yksikin `ESCAPE` (ohittaa muut säännöt) | Vaiheen prompti tai merge-portti (cycle review, toteutus, Evolution, tietoturva- tai semanttinen portti) | Runnerin ajo päästi vian mainiin, joten jonkin vaiheen olisi pitänyt nähdä se |

Δψ-rivillä on laji (`EVOLUTION_DELTA_PSI: <tooling|product> | <virke>`): `tooling` koskee
testiympäristöä, provisiointia tai runnerin omaa toimintaa, `product` kohdesovelluksen koodia.
Lajiton vanha rivi luetaan lajiksi `unclassified`. Kooste ryhmittelee `tooling`-havainnot omaksi
kaistakseen, joten ne eivät yhdisty tuotehavaintoon, vaikka mainitsisivat saman tiedoston, ja
raportissa on erilliset osiot tuotteen ja testiympäristön toistuville aiheille. PR-kuvauksen
Δψ-osiossa on vastaavasti alaotsikko kullekin lajille, jolla on rivejä.

**Läpi päässeet viat (`--escapes`).** Neljäs havaintolaji `ESCAPE` tulee run-dirien ulkopuolelta:
`--escapes` lukee [`escape-trace.sh --json`](#löydösten-jäljitys-escape-tracesh) -dokumentin ja
ottaa siitä mukaan `runner`-luokan sijainnit. Yksi runnerin PR lasketaan yhdeksi ajoksi, ja
havainnon teksti nimeää tiedoston backtickeissä, joten saman tiedoston viat eri PR:istä
ryhmittyvät yhteen. Tiedosto luetaan sellaisenaan ilman jaksorajausta; `--repo` ohittaa toisen
repon dokumentin. Kooste ei aja jäljitystä itse, koska jäljitys tekee gh-kutsuja:

```bash
escape-trace.sh --repo ~/src/app --label security --json > esc.json \
  && evolution-digest.sh --escapes esc.json
```

Ilman lippua tuloste on täsmälleen sama kuin ennen lajin lisäämistä.

Mekaaninen ryhmittely ei tunnista saman asian eri sanamuotoja. `--claude` antaa havainnot ja
mekaaniset ryhmät yhdelle Claude-kutsulle, joka ryhmittelee merkityksen perusteella ja ehdottaa
kullekin aiheelle konkreettisen ohjerivin tai issuen otsikon. Kutsu on opt-in, eikä koostetta
ajasteta. Jos kutsu epäonnistuu, tuloste on mekaaninen raportti ja exit-koodi 3.

## Löydösten jäljitys (`escape-trace.sh`)

Auditointien ja bugi-issueiden löydökset nimeävät `tiedosto:rivi`-sijainteja, mutta mikään ei
kerro, tuliko vika runnerin omasta PR:stä vai oliko se koodissa jo ennestään. Jäljitys ajaa
jokaiselle viittaukselle `git blame`n ja selvittää commitin PR:n:

```bash
escape-trace.sh --repo ~/src/app --label security          # kaikki security-löydökset
escape-trace.sh --repo ~/src/app --issues 41,57             # nimetyt issuet
escape-trace.sh --repo ~/src/app --issues 41 --at <sha>     # blame annetusta commitista
```

Blame ajetaan issuen rungon `Auditoitu commit:`-SHA:sta, jos commit on paikallisessa repossa,
muuten `<remote>/HEAD`:sta sellaisena kuin se on viimeksi haettu (skripti ei fetchaa). `--at`
ohittaa molemmat. Tuloste on sarkaineroteltu, rivi per viittaus:

| Sarake | Sisältö |
|---|---|
| `location` | `tiedosto:rivi` (rivialueesta alkurivi) |
| `commit` | Blamen commit lyhyenä, tai `-` |
| `pr` | PR:n numero, tai `-` |
| `class` | `runner` (runnerin `auto-run/`-haaran PR), `peritty` (ei runnerin PR:ää) tai `tuntematon` |
| `method` | Mikä yhdisti commitin runnerin PR:ään: `pr-api` (GitHubin commit → PR -yhteys), `auto-prefix` (squash-mergetyn commitin `Auto:`-otsikko) tai `msg-ref` (viestin viimeinen `(#N)` osoittaa runnerin PR:ään) |
| `issue` | Runnerin PR:n issue, tai `-` |
| `source` | Löydösissue, josta viittaus luettiin |
| `note` | `tuntematon`-luokan syy: `ei-tiedostoa`, `ei-riviä`, `ei-löydy` (GitHub ei tunne committia), `api-virhe` tai `kutsuraja`. Viestin `(#N)`, jota repossa ei ole PR:nä (404, esim. toisesta reposta tuotu historia), luokittuu `peritty` |

`Auto:`-otsikossa ensimmäinen `(#N)` on issue ja viimeinen PR, koska squash-merge lisää PR:n
numeron runnerin otsikon `Auto: <otsikko> (#<issue>)` perään. Lopussa on yhteenveto luokkien
määristä ja osuuksista sekä muistutus: blame kertoo viimeisimmän muuttajan eikä aina vian
aiheuttajaa, eikä puuttuvalla tarkistuksella ole riviä.

`--json` tulostaa saman yhtenä dokumenttina: `{repo, owner_repo, locations: [...], summary:
{total, runner, peritty, tuntematon}, limitation}`. `locations`-rivien kentät ovat samat
merkkijonot kuin taulukon sarakkeet (myös `-` ja `#N`), ja `repo` on `--repo`-polku
absoluuttisena. Tämä on `evolution-digest.sh --escapes` -lipun syöte.

Kustannus: issuet luetaan REST:llä (yksi kutsu per `--issues`-numero tai yksi sivutettu
labelilistaus), ei koskaan hakurajapinnalla. Jokaisesta uniikista commitista tehdään yksi
`commits/<sha>/pulls`-kutsu, ja `pulls/<N>` luetaan vain, kun GitHub ei tunne commitille PR:ää
ja viestissä on pelkkä `(#N)` — kerran per uniikki numero. Kutsurajan torjunta lopettaa kutsut
ajon loppuun asti. Kaikki kutsut ovat lukevia.

## Katselmoijan regressioaineisto (`review-eval.sh`)

Jälkikorjausmittari (`status-digest.sh --fix-rate`) kertoo, montako runnerin PR:ää peruutettiin
tai korjattiin jälkikäteen. `review-eval.sh` tekee niistä regressioaineiston merge-portin
katselmoijalle: jokainen tapaus on PR sellaisena kuin katselmoija sen näki ennen mergeä, sekä
paikka, josta vika myöhemmin löytyi. Ajo toistaa portin katselmuksen samalla promptilla,
samalla agenttikutsulla ja samalla tulosjäsentimellä kuin PR-vahti, ja portilla, jolla on
löydösten tarkistusvaihe (koodikatselmus), myös saman tarkistuksen. Ajo kertoo tapauksittain,
osoittiko portti tunnettuun vikaan.

**Aja `review-eval.sh run --gate <portti>` ennen kuin mergeät muutoksen
`prompts/16-code-review.md`:hen (`--gate review`) tai `prompts/06-security-review.md`:hen
(`--gate security`), katselmoijan malliin tai sen työkaluihin.** Vertaa löytöastetta edelliseen
ajoon: muutos ei saa laskea sitä. Jokainen tapaus on yksi laskutettava agenttikutsu.

```bash
review-eval.sh add --repo org/app --pr 41                         # jälkikorjaus haetaan fix-rate-luokittelulla
review-eval.sh add --repo org/app --pr 57 --location lib/x.sh:120 # peruutettu PR: vian paikka nimetään
review-eval.sh add --repo org/app --pr 63 --fix 70 --dry-run      # korjaus nimetty, näytä kirjoittamatta
review-eval.sh list
review-eval.sh run                                                # koodikatselmusportti, kaikki tapaukset
review-eval.sh run --gate security --case org__app__57 --json
review-eval.sh run --local-clone ~/src/app                        # org/app-tapaukset paikallisesta kloonista
```

**Kelpuutus.** `add`-komennon ajaminen on ihmisen vahvistus: tapaus kirjoitetaan
`confirmed_by_human: true`. Lisää vain tapaus, jossa vika oli todella PR:n diffissä ennen
mergeä — ei vikaa, joka syntyi myöhemmästä muutoksesta tai ympäristöstä, jota katselmoija ei
voinut nähdä. `--dry-run` näyttää johdetun tapauksen kirjoittamatta.

**Tunnettu sijainti.** Ilman `--location`ia sijainnit ovat tiedostot, joita sekä PR että sen
jälkikorjaus muuttivat (rivi tuntematon). Peruutus muuttaa jokaista PR:n tiedostoa eikä siksi
paikanna mitään, joten peruutetulle PR:lle `--location <tiedosto[:rivi]>` on pakollinen. Ilman
`--fix`iä peruutus tai jälkikorjaus haetaan `lib/fix-rate.sh`:n luokittelulla PR:n mergestä
alkaen; luokittelu tuntee vain runnerin `auto-run/`-haarojen PR:t, joten muun PR:n korjaus
nimetään `--fix`illä.

**Tuomio.** `found`: vähintään yksi `FINDING` osuu tunnettuun tiedostoon ja, jos sijainnilla on
rivi, enintään `RUN_ISSUES_REVIEW_EVAL_LINE_SLACK` rivin päähän. `missed`: hyvin muodostettu
tulos, joka ei osu (myös `CLEAN`). `launch_failed`: katselmus ei tapahtunut luotettavassa
muodossa (jäsentymätön tulos, agentin virhe, kloonin valmistelu epäonnistui) — sitä ei koskaan
lasketa `missed`iksi. Löytöaste on `found / (found + missed)`. Koodikatselmusportilla jokainen
löydös annetaan ensin erikseen portin tarkastajalle (`prompts/19-gate-finding-verify.md`) kuten
PR-vahdissa: tarkastajan kumoama tai perityksi luokittelema löydös ei pidätä mergeä, joten sitä
ei arvioida (`set_aside`-sarake). Tapaus, jonka ainoa osuma jäi tarkastukseen, on `missed`.
Jokainen tarkistettu löydös on oma laskutettava agenttikutsunsa. **Löydöksen kuvausta ei
arvioida:** tulos kertoo, osoittiko katselmoija vian paikkaan, ei sitä, kuvasiko se vian oikein.
Tietoturvaportilla deterministiset skannerit ajetaan ja niiden tulos annetaan promptissa kuten
PR-vahdissa, mutta tuomio lasketaan vain katselmoijan omista löydöksistä. Katselmoija on aina
claude, vaikka PR-vahdin tietoturvaportille olisi valittu Codex.

**Vain luku.** Jokainen tapaus kloonataan omaan `mktemp`-hakemistoon (GitHubista tai
`--local-clone`-lähteestä ilman kovia linkkejä), kloonin push on estetty, ja hakemisto poistetaan
ajon jälkeen. Kohderepon työpuuhun tai `.git`-hakemistoon ei kirjoiteta (ei `git worktree add`),
ja jokainen GitHub-kutsu on `GET`. Semanttista porttia ei tueta, koska se vertaa sisar-PR:iä,
joita tallennetussa tapauksessa ei ole.

## Julkaisu julkiseen peiliin (`publish-release.sh`)

Paketti julkaistaan **julkiseen peilirepoon** (Apache-2.0, osio 1) historioineen. Upstreamin
historia ei kelpaa sellaisenaan: commit-viestit, diffit ja polut nimeävät asiakkaita, koneita ja
ylläpitäjän tunnuksia. `publish-release.sh` kirjoittaa siksi historian uusiksi **julkaisuputkessa**
`git filter-repo`lla, tuoreessa kloonissa `mktemp`-hakemistossa. Upstreamia ei kosketa: sen SHA:t,
dotfiles-submodulen pinni ja kaikki kloonit pysyvät ennallaan.

```bash
publish-release.sh --target git@github.com:org/peili.git --dry-run   # kaikki portit ja uudelleenkirjoitus paikallisesti
publish-release.sh --target git@github.com:org/peili.git             # julkaise (kysyy vahvistuksen)
publish-release.sh --target git@github.com:org/peili.git --force     # säännöt muuttuneet: korvaa peilin historia
```

**Uudelleenkirjoitus on deterministinen.** Commitin SHA on tiiviste sisällöstä, vanhemmista ja
metatiedosta, eikä putki lisää mitään ajankohtaista, joten sama lähde ja samat säännöt tuottavat
aina täsmälleen saman historian (mitattu: kaksi riippumatonta ajoa tästä reposta antoivat saman
HEAD-SHA:n). Siitä seuraa kolme asiaa. Toistuva julkaisu samasta lähteestä on no-op: ei pushia,
ei tagia. Uuden upstream-commitin julkaisu on **fast-forward**, joten peilin kloonaaja voi pullata
ja `self-update.sh` toimii peiliä vasten. Sääntöjen (denylist, mailmap, rajaukset) muutos kirjoittaa
koko historian uusiksi, jolloin push ei ole fast-forward ja vaatii `--force` — tarkoituksella, koska
sääntömuutos on tietoinen päätös eikä sivuvaikutus. Yksisuuntaisuus on rakenteellinen: peilin
commitit eivät ole upstreamin committeja, joten yhteistä esivanhempaa ei ole eikä kaksisuuntaista
synkkaa voi vahingossa syntyä. Peiliin tuleva kontribuutio siirretään upstreamiin käsin
(cherry-pick; puut ovat nimiä lukuun ottamatta identtiset).

**Skriptin tärkein osa on kaksi vuotoporttia, ei julkaisu.** Portti työpuuhun kertoo kehittäjälle
`tiedosto:rivi`-muodossa, mitä korjata, ja ajetaan ennen hitaampaa uudelleenkirjoitusta.
Historiaportti tarkistaa **lopputuloksen** — jokaisen commit-viestin, polun ja blobin — samalla
skannerilla eikä luota korvaussääntöihin, joten rikkinäinen tai ohitettu työkalu ei voi tuottaa
vuotoa. Osuma etsitään **sanan alusta** ja kirjainkoosta riippumatta. Sanaraja vaaditaan vain
termin *edeltä*, ei perästä, ja tämä epäsymmetria on tarkoituksellinen: edeltävä raja karsii väärät
osumat (`polling`, `pakollinen`), kun taas perässä vaadittu raja päästäisi läpi juuri sen luokan
vuotoja, jonka portti on olemassa estämään — suomi taivuttaa päätteellä (`Nimen`, `Nimelle`) ja
tunnisteet ketjuttavat (`nimi_lock`, `wp_nimi`). Denylist-rivi on `termi` tai `termi==>korvaus`:
portit lukevat termin, ja uudelleenkirjoitus korvaa osumat **pisimmästä termistä lyhimpään**,
jottei tunnuksen puolikas jää jäljelle. Sama sääntöjoukko ajetaan viesteihin, blobeihin ja
tiedostonimiin, koska tiedosto nimeltä `<nimi>-notes.md` vuotaa nimen sisältämättä sitä. Lista on
skriptin oma vakio, ei konfiguraatiotiedosto. Julkaisijan oma nimi ei ole listalla: peili on
julkaisijan organisaation alla omalla nimellään, joten nimi on julkaisija eikä vuoto.

Portteja on viisi ja kaikki ovat fail-closed, plan-then-apply -järjestyksessä kuten
[`install.sh`](../install.sh)ssa — **yksikin kieltäytyminen ⇒ nolla kirjoitusta**, eikä yksikään
portti ota yhteyttä kohteeseen:

| Portti | Vaatimus | Exit |
|---|---|---|
| Lähdepuu | git-repo, puhdas työpuu, `HEAD == origin/main` (paikallinen ref, ei fetchiä), `LICENSE` seurattuna HEADissä | 2 |
| Denylist | luettavissa ja epätyhjä; yksikään korvaus ei sisällä kiellettyä termiä | 3 |
| Vuotoportti | yksikään kielletty termi ei esiinny HEADin puussa eikä sen poluissa | 3 |
| Työkalu | `git filter-repo` on käytettävissä ja uudelleenkirjoitus onnistuu | 6 |
| Historiaportti | uudelleenkirjoitetun historian yksikään viesti, polku tai blob ei sisällä kiellettyä termiä | 4 |

Kolme asiaa, jotka on helppo ymmärtää väärin:

- **Nimiluettelon kantavat tiedostot poistetaan koko historiasta eivätkä mene skannaukseen.**
  Tiedosto, jonka *tehtävä* on luetella kiellettyjä nimiä, osuu määritelmällisesti omaan listaansa:
  ilman rajausta portti kieltäytyisi ikuisesti. Sama piirre tekee tiedostosta itsessään vuodon, jos
  se päätyy peiliin. Rajattuja on kaksi: `publish-release.sh` (ylläpitäjän työkalu, jonka denylist on
  lista asiakkaiden nimiä) ja `tests/test-principles-neutrality.sh` (`principles/coding.md`:n
  neutraaliusvartija, jonka kielletty sanasto sisältää ylläpitäjän ja koneiden nimet hakukuvioina).
  Lista on skriptin `EXCLUDED_FROM_RELEASE` ja se on eksplisiittinen, ei tiedostosta johdettu:
  johdettu rajaus tekisi vuotoportista ohitettavan yhdellä kommenttirivillä. Poisto koko historiasta
  tehdään filter-repon `--invert-paths`-valinnalla, joten peilissä ei ole yhtäkään committia, jossa
  tiedosto olisi ollut.
- **Tekijäidentiteetit eivät kuulu porttien piiriin.** Julkisen repon tekijä on julkinen, ja
  attribuutio on lisenssin tarkoitus. Henkilökohtaiset sähköpostiosoitteet normalisoidaan sen sijaan
  `--mailmap`illa (sisäänrakennettu lista), ja `--dry-run`in suunnitelma listaa uudelleenkirjoitetun
  historian identiteetit, jotta ne näkee ennen julkaisua.
- **Lisenssiä ei generoida.** Peili saa upstreamin seuratun `LICENSE`-tiedoston sellaisenaan; sen
  puuttuminen HEADistä on kieltäytyminen, ei oletusarvo.

Skripti **ei koske paikalliseen repoon**: lähdepuussa ajetaan vain lukevia git-komentoja, ja klooni,
uudelleenkirjoitus ja push tapahtuvat `mktemp`-hakemistossa (siivotaan trapilla myös virhepolulla).
`--dry-run` ajaa kaikki viisi porttia ja uudelleenkirjoituksen paikallisesti ja tulostaa suunnitelman
**ottamatta yhteyttä kohteeseen** — julkaisu on siis todennettavissa verkotta, ja suunnitelman SHA on
täsmälleen se, joka pushattaisiin. Ensimmäinen yhteys kohteeseen on apply-vaiheen `ls-remote`, joka
päättää, onko kyseessä no-op, fast-forward vai `--force`a vaativa sääntömuutos. Kun peilin `main`
liikkuu, kohteeseen jää pysyvä `release/<UTC-aikaleima>`-tagi. Kohderepon on oltava olemassa ennen
ajoa; skripti ei luo sitä eikä konfiguroi sen asetuksia. Ajastusta ei ole: julkaisu on tietoinen
ihmisen toimenpide.
