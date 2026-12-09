# CLAUDE.md — claude-issue-runner

## 0. Mitä tässä tiedostossa on

**Invariantit, mitatut rajoitteet ja tietoiset ei-päätökset.** Ne eivät ole johdettavissa
koodista, ja ne rikkoutuisivat uudelleen ilman kirjausta.

**Mitä tässä ei ole, ja mistä se löytyy:**

| Tieto | Lähde |
|---|---|
| Exit-koodit | Skriptin otsikkokommentti `# Exit codes:` — `docs/troubleshooting.md` on `tests/test-readme.sh`:n vartioima peilaus |
| Ympäristömuuttujien nimet ja oletukset | Koodin `${VAR:-oletus}` + skriptin `# Env:` — `docs/env-reference.md` on täysi peilaus |
| Miksi yksittäinen muutos tehtiin | Kyseisen issuen PR-kuvaus ja `git log` |
| Kertynyt perusteluaineisto ennen 2026-09-01 | `docs/design-history.md` (historiallinen, ei ylläpidetty) |
| Epic-arkkitehtuuri kokonaisuutena | `docs/epic-orchestration.md` |
| `lib/`-moduulien vastuut | Moduulin oma koodi — `docs/lib-reference.md` on yksi rivi per moduuli |
| Asennus, turvamalli, perehdytys ihmiselle | `README.md` |

**Tämä tiedosto ei kasva issue kerrallaan.** Uuden muutoksen perustelu kuuluu sen PR-kuvaukseen.
Tänne lisätään vain, jos muutos synnyttää *uuden invariantin* tai *mitatun rajoitteen* — ja
silloin se **korvaa** vanhan rivin, ei kasaannu sen viereen. Kokokatto on `tests/test-claude-md-size.sh`.

## 1. Mikä tämä repo on

Itsenäisesti asennettava paketti `/run-issues`-orkestraattorille: GitHub-issuesta valmiiseen
pull requestiin ilman ihmistä silmukassa, sekä PR-vahti (`pr-watch.sh`), joka vie PR:n
merge-tilaan asti. Osat: **orkestraattori** (`orchestrate.sh` + `lib/` + `prompts/`),
**pollerit** (`poller.sh`, `pr-watch-poller.sh`), **PR-vahti**, **apuvälineet**
(`cleanup-run.sh`, `auto-clean.sh`, `auto-reset.sh`, `stop-run.sh`, `status*.sh`,
`run-epic.sh`, `self-update.sh`) ja **Claude-integraatio** (`commands/`, `skills/`,
`prompts/`, `principles/`).

Paketti irrotettiin dotfiles-reposta (#2), koska se on yleiskäyttöinen työkalu eikä yhden
ihmisen ympäristökonfiguraatiota. **Konfiguraatio on yhä kielletty, sisältö ei:** repossa ei
ole watchlistiä (vain skeemaesimerkki `examples/`-hakemistossa), koneistokohtaisia
env-tiedostoja eikä salaisuuksia (poikkeus §13) — mutta operaattorin omista ohjeista siirretty
geneerinen *sisältö* kuuluu tänne, kun se läpäisee **omistajuuspredikaatin**:

> Nimeääkö teksti yhtäkään henkilöä, konetta, organisaatiota, asiakasta, credentialia tai
> paketin ulkopuolista polkua? Jos kyllä, se on konfiguraatiota eikä kuulu tänne.

`principles/` on tämän kanoninen toteutus: aina päällä olevat tekstit, joihin muut kanavat
viittaavat sen sijaan että tiivistäisivät tai kopioisivat ne. Sivuja on kaksi ja niiden ero on
**korvattavuudessa**, ei aiheessa: `principles/coding.md` (koodausstandardi) on kohderepon
korvattavissa ja opt-outattavissa, `principles/auto-run-contract.md` (orkestroidun ajon
toimintasopimus: lupa toimia ilman lupakyselyä ja sen neljä rajaa) **ei kumpaakaan** — kohderepo ei saa pystyä poistamaan
runnerin omia toimintarajoja. Siksi kaksi tiedostoa yhden sijaan; `lib/claude-call.sh`
yhdistää ne yhdeksi järjestelmäkehotteeksi, koska CLI:n lippu ottaa yhden tiedoston.
`tests/test-principles-neutrality.sh` vartioi predikaattia mekaanisesti koko hakemistossa
(kielletty sanasto, nolla osumaa, fail-closed derivaatio ja fail-closed tiedostojoukko).

## 2. Repo-juuri on mount-piste

**Invariantti: juuressa ei saa olla `claude/`-hakemistoa, eikä skriptejä saa siirtää
alihakemistoon.**

Kummassakin asennusmallissa polkuun `~/.claude/scripts/run-issues` päätyy paketin **juuri**,
joten juuren sisällön on oltava täsmälleen se, mitä tuossa hakemistossa pitää näkyä. Issue #3
mittasi vaihtoehdot kertakäyttöisellä `git submodule add` -kokeella:

| Vaihtoehto | Paketin juuri | Lopputulos mountin jälkeen |
|---|---|---|
| A — säilytä dotfiles-polut | `claude/scripts/run-issues/orchestrate.sh` | kaksinkertainen sisäkkäisyys |
| B — `scripts/` juureen | `scripts/orchestrate.sh` | yksi taso liikaa |
| **C — valittu** | `orchestrate.sh` | osuu |

A ja B rikkoisivat jokaisen viittauksen polkuun `…/run-issues/<skripti>`: kolme slash-komentoa,
`prompts/02-implementer.md` ja LaunchAgent-plistit. Rikkoutuminen olisi **hiljainen** — paketti
näyttäisi ehjältä, mutta ulkoiset viittaukset osoittaisivat väärään paikkaan. Siksi
`tests/test-package-layout.sh` vartioi tätä.

Siirto onnistui ilman koodimuutoksia, koska jokainen skripti ja testi resolvoi riippuvuutensa
oman sijaintinsa suhteen (`SCRIPT_DIR` / `HERE`) eikä yksikään nouse `../..`-tasolle. **Pidä
tämä voimassa.**

## 3. Asennusmalli ja INV-OWN

Malleja on kaksi, ja ne eroavat vain siinä **kuka tuottaa polun `~/.claude/scripts/run-issues`**:

- **Oletus** — klooni mihin tahansa + `install.sh` luo symlinkin paketin juureen.
- **Ylläpitäjän kone** — dotfiles-submodule (#1) tuottaa polun jo ennen asennusta. Submodule on
  pinnattu committiin: päivitys on eksplisiittinen, mutta ajossa oleva koodi voi ajautua hiljaa
  `main`in taakse (siksi `lib/version.sh` tekee ajautuman näkyväksi).

**Seuraus:** asentajan `scripts`-sidonta ei voi olla ehdoton eikä puuttua — submodule-mallissa
polun tuottaa vieras puu johon ei saa kirjoittaa, oletusmallissa mikään muu ei tuota sitä.
Sidonta on siis **ehdollinen**: toimiva polku jätetään rauhaan riippumatta kuka sen tarjoaa.

`commands/` ja `skills/` päätyvät kummassakin ketjussa polkuun
`~/.claude/scripts/run-issues/…`, mikä ei riitä: Claude Code lukee ne hakemistoista
`~/.claude/{commands,skills}/`. `install.sh` symlinkkaa komennot sinne **per tiedosto** ja
skillit **per hakemisto**, jotta muiden lähteiden tiedostot eivät korvaudu.

**Komennot asuvat nimiavaruudessa, koska `~/.claude/commands` on jaettu.** Claude Code johtaa
sen alihakemistosta — `commands/issue-runner/<nimi>.md` → `/issue-runner:<nimi>` — joten
INV-OWNin omistajuusraja näkyy myös kutsumuodossa: yleisnimi ei kerro alkuperäänsä eikä kestä
valtausta. Tiedoston nimeäminen muotoon `issue-runner:<nimi>.md` **ei** tuota nimiavaruutta;
vain hakemisto tuottaa. `LINKED_DIRS` pitää siksi **kaksi** merkintää: `commands/issue-runner`
linkittää, ja paljas `commands` on migraatio — sen `*.md`-globi ei osu enää mihinkään, joten
sen prune poistaa vanhat litteät paketin omistamat linkit eikä kone kanna kumpaakin nimeä.

### INV-OWN

> Asentaja saa luoda, korvata tai poistaa vain polun, joka **puuttuu** tai on **symlink, jonka
> kohde resolvoituu paketin juuren sisään**. Kaikki muu on vierasta ja koskematonta.

Kolme johdannaista, luettavina kieltoina:

1. **Omistajuus luetaan levyltä, ei manifestista.** Manifest voi vanhentua ja antaisi silloin
   poisto-oikeuden tiedostoon, jota paketti ei enää toimita. Symlinkin kohde ei voi valehdella.
2. **Suunnittelu ja soveltaminen ovat eri vaiheet.** Kaikki tarkistukset ensin, mitään ei
   kirjoiteta; yksikin kieltäytyminen ⇒ nolla muutosta. Tarkista-ja-kirjoita samassa silmukassa
   jättäisi puun puoliksi asennetuksi — juuri se hiljainen osittaisvirhe, jonka takia asentaja
   on olemassa. Sama plan-then-apply on `run-epic.sh`:ssa ja `stop-run.sh`:ssa.
3. **Asentaja ei kutsu `launchctl`ia.** Ks. §10.

**Skills on tarkoituksella lievempi:** vieras hakemistosymlinkki tuottaa `conflict`in (exit 4),
ei `refuse`a (exit 2). Kieltäytyminen on koko ajon laajuinen, ja skill on lisätietoa, joten
refuse siellä kaataisi myös ydinasennuksen. `commands`-kohdalla se sen sijaan suojaa **paketin
ainoaa ihmiselle näkyvää pintaa** `~/.claude`-puussa: ajo joka ohitti ne on asentanut jotain,
mihin kukaan ei yllä. **Perustelu on siis pinta, ei toiminta** — runner toimii ilman
komentolinkkejä, sillä pollerit kutsuvat skriptejä suoraan eikä yksikään ajo lue
`~/.claude/commands`-hakemistoa. (`agents/` poistettiin kokonaan agenttitehtaan mukana.)

Riippuvuustarkistus (`lib/preflight.sh`) on asentajassa **neuvoa-antava**, orkestraattorin
S0-portissa fataali. Sama lähde, eri vakavuus.

## 4. Tilakone

Lähde: `orchestrate.sh`:n otsikkokommentti + `enter_state`-kutsut,
`docs/diagrams/run-issues-state-machine.mmd`.

```
S0 Preflight → S1 PickIssue → S2 Lock → S2b BlockedCheck → S2c EpicCheck → S3 Claim
   → S4 Worktree → S5 DBClone → S6 CycleReview → [S7 Review-portti]
   → S7b EnvBootstrap → S7c ProvisionTestEnv → S8 Implementer → S9 Evolution
   → S10 Push → S11 PRCreate → S12 Finalize
```

### Porttien säännöt

**Kaikki portit ovat fail-closed:** lukukelvoton tieto tulkitaan estoksi — tietoinen valinta
joka portissa, ei sattumaa.

- **S2b BlockedCheck ja S2c EpicCheck ovat autoritatiivisia, koska hakuindeksi ei ole.**
  Poimintahaun suodattimet lukevat GitHubin *eventually consistent* -indeksiä; kerran laahaava
  indeksi päästi 25 estettyä issueta poimintaan peräkkäisinä tikkeinä. Siksi molemmat portit
  lukevat totuuden **suoraan** (`count_open_blockers` dependencies-API:sta, `is_epic`
  labeleista); halpa esikarsinta hakukyselyssä säilyy sen rinnalla.
- **Sijainti lukon jälkeen, claimia ennen** on molemmilla tarkoituksellinen: vain lukon
  voittaja maksaa API-kutsun, eikä estettyä issueta koskaan assignata itselle.
- **Claimia edeltävät portit eivät lisää `needs-human`-labelia** (ei myöskään S0-preflight).
  Ne poistuvat ennen claimia, issue ei ole meidän, ja aito `blocked_by` jatkuu itsestään kun
  estäjä sulkeutuu — se on odotustila, ei ihmisen tarve.
- **Epic ei ole ajettava.** `auto-run` epicillä on **propagointisignaali**, ei ajosignaali:
  "lisää `auto-run` epicin avoimille alaissueille". Poimittuna implementer polttaisi koko
  timeout-budjetin tehtävään jota ei ole.
- **Nimetyn ajon voi aina pakottaa `--force`illa.** Fail-closed-portti ei saa olla syy siihen,
  ettei ajo käynnisty toimivalla koneella. Sama periaate koskee muidenkin porttien
  ohitusmuuttujia (`docs/env-reference.md`).

### Claimin jälkeinen esto labeloidaan — paitsi odotustila

Terminaalinen esto claimin jälkeen lisää issuelle situation-kommentin lisäksi
`needs-human`-labelin (`_add_needs_human_label`). Poikkeus on sarjoitus (exit 14): se on S2b:n
tavoin itsestään jatkuva odotustila, joten se ei labeloidu — mutta jos varaus jää voimaan, se
labeloituu (exit 15). **Pelkkä kommentti ei riitä: se ei ole suodatettava**, joten jumiin
jäänyt ajo näytti GitHubissa samalta kuin normaali kesken oleva — yksi hiljainen esto pysäytti kuuden issuen riippuvuusketjun yön yli. `cleanup-run.sh` poistaa
labelin, joten elinkaari on suljettu.

### Varaus on label, ei assignaatio (#99) — reititys on (#238)

`claim_issue` assignoi saman tilin jolla ihminenkin assignoi, joten ihmisen assignaatio ja
`claim_issue` assignoi saman tilin jolla ihminenkin assignoi, joten "ihmisen assignaatio" ja
"runnerin varaus" eivät olleet erotettavissa. Varaus on nyt **vain automaation kirjoittama**
`auto-claimed`-label, ja poiminta suodattaa sillä (`no:assignee` poistui) — käsin assignattu
issue lähtee ajoon. `verify_claim`in sääntö: **assignee-joukko claimin jälkeen == joukko ennen
∪ {@me}**. Etukäteen tehty assignaatio ei kaada ajoa, kilpaileva toinen tili huomataan yhä,
eikä perääntyminen poista sitä (`run.json`:n `self_preassigned`, #357).

Assignee palasi poimintaan **reitityksenä** (#238): per-repo `assignees` ANDataan labeleihin —
**opt-in, ja tyhjä lista ei suodata mitään**; vastakkainen luenta pysäyttäisi repon hiljaa ja
ikuisesti, kuten `auto-clean` poimintalabelina.

Label sidotaan `claim_issue`/`unclaim_issue`iin **rakenteellisesti**. Blocked/stalled-finalisoinnit
**eivät** poista sitä: estynyt ajo pysyy varattuna siivoukseen asti.

### Vastattavat kommentit ja jatkomoodit

Terminaalinen `blocked/*`-esto upottaa situation-kommenttiin `awaiting-answer`-markerin. Kun
ihminen vastaa, pollerin `scan_blocked_answered` siivoaa ajon (`cleanup-run.sh --issue`,
**issueta ei suljeta**) ja issue tulee poimituksi uutena ajona tuoreesta basesta — ei vanhan
run-dirin jatkamista, koska blocked-ajon worktree on tyypillisesti haarautettu ennen esteen
poistanutta mergeä. **Silmukkaraja on rakenteellinen ilman laskuria:** uudelleen blocked
päättyvä ajo postaa uuden markerin, ja vastaus vaaditaan *uusimman* markerin jälkeen ⇒ yksi
kommentti = korkeintaan yksi yritys.

Timeout-polku on **ei-vastattava**: se jatkuu `--restart`illa ramppaavalla timeoutilla, ei
kommentilla. Tarkennussilmukka jatkuu `--continue`lla.

## 5. Mitattu — älä riko

Nämä säännöt syntyivät tuotantohäiriöistä ja mittauksista, ja jokainen on sellainen, että
koodi näyttää oikealta ilman sääntöäkin.

### 5.1 Kutsua ei saa koskaan portittaa kiintiölukemalla

2026-08-29 luettiin `gh api rate_limit`, tehtiin kolme kutsua ja luettiin uudelleen: `search`-,
`graphql`- ja `core`-laskurit **eivät liikkuneet lainkaan**. Estotilan aikana sama endpoint
raportoi `graphql 5000/5000, used 0` samalla kun jokainen kutsu kaatui. **Estävä raja on
sekundäärinen eikä ole näkyvissä.** Siksi havainto on **tekstuaalinen**
(`rate_limit_matches` gh:n virhetekstille), ei mittariin perustuva.

Tilatiedosto on **molempien pollerien jakama** — ne kuluttavat samaa
kiintiötä, joten toisen perääntyminen ei auta jos toinen jatkaa. `status.sh` lukee takarajan
muttei **koskaan kirjoita** sitä: sivun päivityksen ei kuulu voida hidastaa pollereita.

### 5.2 Hakuyhteys on erikseen estettävissä — siksi listaukset ovat REST:iä

`gh issue list` reitittää **`--label`-suodatetun** kyselyn GraphQL-`search`-yhteyden kautta;
pelkkä `--state` ei. Tuo yhteys oli estettynä **27 tuntia** 2026-08-28/29 samalla kun REST
vastasi normaalisti. Mittaus yhdellä repolla, **suodattamaton kontrolli lomitettuna**:

| Kutsumuoto | Tulos |
|---|---|
| `gh issue list --limit 1` (kontrolli) | OK ×3 |
| `gh issue list --label X --state all` | torjuttu |
| `gh issue list --search "…"` | torjuttu |
| `gh issue list --state open`, `gh pr list`, `gh issue view` | OK |
| `gh api repos/…/issues?labels=…` | OK |

**Kontrolli on koko koe.** Ilman sitä molemmat haarat kaatuvat ja johtopäätös olisi "tili on
estetty" — mikä johti aiemmin väärään diagnoosiin. Kaksi seurausta, jotka eivät ole pelkkiä
käännöksiä:

1. **Negatiiviset labelisuodattimet paranivat.** `-label:x` epäonnistui **auki**: tuntematon
   negatiivinen kvalifikaattori täsmää kaikkeen, joten kirjoitusvirhe vuoti poissuljettuja
   issueita poimintaan. jq:n `index()`-jäsenyystesti epäonnistuu umpeen.
2. **`-is:blocked` katosi.** Sillä ei ole REST-vastinetta, ja pelkkä poisto **linkoaisi**: S2b
   torjuu estetyn issuen ennen claimia, joten sama issue poimittaisiin joka tikki ikuisesti.
   Tilalla ehdokkaiden koettaminen `count_open_blockers`illa vanhimmasta alkaen
   (`RUN_ISSUES_PICK_BLOCKED_PROBES`).

REST **ANDaa** `labels=`-listan kuten erilliset `label:"x"`-termit, ja REST `/issues` palauttaa
**myös PR:t** — `.pull_request` on aina suodatettava pois.

### 5.3 `state.jsonl`iä ei lueta kokonaan missään koodipolussa

Vain `tail -n N` on sallittu. Mitattu: 256 run-diriä, `state.jsonl` yhteensä **345 MB** ja
1,19 M tapahtumaa, joista **>99,7 %** oli PR-vahdin toistuvaa kolmikkoa (suurin yksittäinen
tiedosto 6,7 MB). `scan_stalled`, `status.sh` ja `pr_last_decision` lukevat kaikki hännän.

### 5.4 Kustannusinvariantti: kysy työstä, älä historiasta

Toistuva vika: skannaus, jonka hinta on `O(historialliset run-dirit)` eikä `O(työ)`.
Kolme mitattua tapausta samasta juuresta:

| Paikka | Ennen | Korjaus |
|---|---|---|
| `scan_teardown` | 337 GraphQL-kutsua/tikki (~4000/h) — yksi `gh issue view` per paikallinen issue | Kysy **labelia**, ei issueita: yksi listaus per repo per purkulabel, leikkaus muistissa |
| `status.sh --github` | 318 turhaa `gh issue view`iä/päivitys | Suljettu issue on **terminaalitila** ⇒ detail kannetaan cache-missin yli |
| PR-vahdin skannaus | 798 hakua/h, ~kaikki jo suljettujen PR:ien uudelleentarkistusta | Lopullisuustarkistus **haun eteen** paikallisesta tilasta |

**Vartija on kutsumäärä, ei valinta.** Valintaportit voivat pysyä vihreinä samalla kun kustannus
palaa lineaariseksi, joten testit assertoivat kutsumäärän eksplisiittisesti gh-shimillä
(`test-scan-clean.sh`, `test-pr-watch-scan-cost.sh`, `test-status-github.sh`) eivätkä päättele
sitä tuloksesta. Kaksi tukirakennetta: arkistointi (`lib/archive.sh`) siirtää
terminaalitilaiset run-dirit pois kuumilta poluilta, ja lokirotaatio (`lib/log-rotate.sh`)
tukkii saman rajattoman kasvun `.runs.log`ista (mitattu 190 MB).

### 5.5 Testien on tehtävä kahdella koneella sama asia

`orchestrate.sh` ja `pr-watch.sh` sourceavat koneen env-tiedoston prosessin sisällä. Tiedosto
on käsin kirjoitettua shelliä täynnä `export FOO=bar` -rivejä, ja **`export` voittaa
komentoetuliitteen** — joten sourceaus ylikirjoitti kutsujan tietoisen valinnan. Testit
stubbaavat agentin `RUN_ISSUES_CLAUDE_CMD`illa, joten koneella jonka env-tiedosto exporttaa
oikean CLI:n `tests/run-all.sh` **käynnisti oikeita, laskutettavia 3600 s agenttiajoja**
väliaikaisrepoa vasten (mitattu 2026-08-31), eikä mikään tuloste kertonut siitä.

Korjaus on `lib/machine-env.sh`:n **nimiavaruussääntö, ei poikkeuslista:** `RUN_ISSUES_*` ja
`PR_WATCH_*` ⇒ kutsujan jo asettama arvo voittaa tiedoston (tyhjäksi asettaminen = asetettu);
muualla (salaisuudet, joita kukaan ei aseta käsin) tiedosto voittaa. **Poikkeuslista olisi
väärä muoto** — se jättäisi seuraavan lisätyn muuttujan kattamatta, mikä on täsmälleen se tapa
jolla tämä vika säilyi. **Ja sääntö kaatuu ajoitukseen:** kutsujan arvot luetaan
`machine_env_capture`illa ennen kirjastolatauksia, koska kirjaston source-hetken
`${VAR:-oletus}` näyttäisi muuten kutsujan valinnalta — npx-oletus voitti env-tiedoston
`RUN_ISSUES_CLAUDE_CMD`in kahdella koneella.

### 5.6 Havainto sidotaan tilaan, ei tekoon

`pr-watch.sh` ajoi purun vain siinä haarassa, jossa vahti **itse** mergesi. Jokainen muu reitti
mergeen — toisen koneen vahti, web-UI, käsin ajettu `gh pr merge`, rotaatiokursorin
nälkiinnyttämä repo — jätti artefaktit ikuisesti, ja §5.5:n vaimennuksen jälkeen **hiljaa**.
Mitattu: 331 ajoa, 314 luokassa `cleanup`, **309 worktreetä levyllä = 166,9 GB**. Pollerin
`scan_finished` päättää nyt **mitkä** ajot ovat valmiita ja delegoi **miten**
`cleanup-run.sh`ille. Kaksi sääntöä, jotka on helppo rikkoa vahingossa:

- **Sovitus ei kommentoi, ei labeloi eikä koskaan sulje issueta.** Se reagoi sulkemiseen, joten
  sen aiheuttaminen tekisi signaalista itsensä toteuttavan — ja 300+ kommentin ryöppy olisi
  haitallisempi kuin ongelma jonka se ilmoittaa.
- **Viisi fail-closed-porttia:** elävä ajo, vieras host, issue ei varmistetusti kiinni, avoin PR,
  ja **pushaamattomat commitit haaralla** (`git branch -D` on tuhoava; S10:n `--set-upstream`
  tekee "onko pushattu" paikallisesti ratkaistavaksi).

### 5.7 Lokikohina vaimennetaan tarkoituksella

Yksi rivi per ohitettu tikki, ei per kutsu: alkuperäinen häiriö kirjoitti **1754 identtistä
riviä** eikä yksikään ollut signaali. Sama periaate: `SKIP_CLOSED`in ensimmäinen siirtymä
kirjataan, toisto vaietaan, ja headiin sidottu ohitus (luonnos, `needs-human`-pidätys) kirjataan
kerran per head (`pr_skip_is_repeat`). **Luonnosta ei tunnista merge-tilasta:** GitHub raportoi
luonnoksen `CLEAN`/`MERGEABLE`na, joten vain `isDraft` estää mergeyrityksen (mitattu 233
torjuttua yritystä yhdelle PR:lle).

**Poikkeus, joka on yhtä tärkeä:** epäonnistunut haku (`SKIP_UNKNOWN`) on aina lokitettava
mutta **ei koskaan kirjattava `state.jsonl`iin päätöksenä**. Tyhjä payload tarkoittaa että haku
epäonnistui, ei että PR on kiinni — ja väärä kirjaus opettaisi hännästä luettavaan historiaan
päätöksen, joka pudottaisi PR:n ajosta pysyvästi.

### 5.8 Windowsilla argumentti ja tuloste muuttuvat matkalla

Kaksi mitattua muunnosta Git Bashissa, molemmat hiljaisia.

**Tuloste.** Natiivi `jq` avaa stdoutin tekstitilaan ⇒ rivi päättyy `\r\n`, ja `$(...)`
poistaa `\n`:n muttei `\r`:ää: olemassa oleva polku testautuu puuttuvaksi, watchlist-rivi
lakkaa täsmäämästä omaan repoonsa, luku luokittuu ei-numeeriseksi. **12/20** Windowsin
punaisesta testitiedostosta kaatui tähän. `lib/jq-binary.sh` varjostaa `jq`:n muotoon
`command jq -b` MINGW-haarassa — **vain** jos jq on olemassa ja ottaa lipun, koska
`command -v jq` on paketin asennustarkistus ja funktio vastaisi "kyllä" ilman jq:ta — ja
**exportataan**, koska jq-luvut hajautuvat prosesseihin. ~700 kutsupaikkaa ei korjata yksi
kerrallaan: seuraava lisätty jäisi hiljaa ulos, joten `tests/test-jq-binary.sh` johtaa entry
point -joukon levyltä fail-closed.

**Sisäänmeno.** MSYS kirjoittaa absoluutin POSIX-polun Windows-muotoon ennen kuin natiivi
ohjelma näkee sen — **sekä argumenteissa että ympäristössä**, mitattu molemmista: `--arg p
/tmp/x` ja `$ENV.P` saapuvat kumpikin muodossa `C:/…/x`, kun luettu **tiedosto** sanoo yhä
`/tmp/x`. `$ENV` ei siis ole pakotie, eikä kytkintä ole: tiedosto-operandi *tarvitsee*
muunnoksen samalla komentorivillä. Ainoa ratkaisu on olla viemättä polkua rajan yli — jq
palauttaa merkinnät, **bash vertaa** (`lib/poller-config.sh`). Tuloste ei muunnu. Vartija on
`windows-latest` `tests.yml`:ssä — pakollinen siinä missä macOS — ei grep.

## 6. Exit-koodit

**Jokaisella suoritettavalla skriptillä on oma exit-koodiavaruutensa** — sama numero tarkoittaa
eri asiaa eri skripteissä. Älä yhtenäistä niitä.

Lähde on kunkin skriptin otsikkokommentti (`# Exit codes:`), josta `tests/test-readme.sh`
**johtaa odotukset suoraan**: uusi koodi ilman taulukkoriviä on punainen testi. Täydet
taulukot: `docs/troubleshooting.md`; `README.md` §9 on oirekartta. Sanasto, joka toistuu
avaruuksien yli: **0** onnistui tai siisti no-op · **1** käyttövirhe ·
**2** kieltäydytty / ei kohdetta, mitään ei muutettu · korkeammat koodit = tilakohtainen
lopputulos (esto, kilpailu, timeout, odottaa ihmistä).

## 7. `lib/`-rakenne

Yksi rivi per moduuli: [`docs/lib-reference.md`](docs/lib-reference.md). Tänne jää vain se,
mikä ei ole hakuteosta.

**Jaetut primitiivit — älä monista.** Kuusi kohtaa, joissa kahden toteutuksen ajautuminen on
aiemmin ollut oikea vika tai olisi ilmeinen: poimintakysely (`pick_oldest_candidate`), epicin
lapsijoukko (`list_epic_children` — **myös näkymä kutsuu tätä**, joten näkymä ja ajo eivät voi
olla eri mieltä), ajon lopetus (`run_terminate`), poimintalabelien resolvointi
(`poller_pick_labels` — `/issue-runner:new-epic` labeloi sillä, jottei se voi kirjoittaa
epicille labelia jota poller ei poimi), konenimi (`runner_host` — sekä host-portin vertailu
että `run.json.host`-kirjaus kulkevat siitä, joten portti ja kirjaus eivät voi olla eri mieltä
koneen nimestä) ja **purun turvaportit** (`teardown_run` + pollerin `scan_teardown`).

Viimeinen on eri luokkaa kuin muut: purkuverbejä on kaksi (`auto-clean` sulkee issuen,
`auto-reset` jättää sen auki poimintaan) ja ne eroavat **viidessä arvossa** — liipaisulabel,
skipped-label, suljetaanko issue, poistetaanko remote-haara (vain `auto-reset`: uusi ajo saa
saman haaranimen, ja suljetun PR:n jäänne hylkäisi sen pushin) ja kommenttiteksti. Portit ovat turvakriittisiä, ja **puuttuva
portti näyttää läpäisseeltä portilta**: kopiossa ajautuminen ei näy mistään. Siksi verbi on
lopputuloskerros, ei toinen toteutus. Sama koskee skannausta — toinen label on toinen
parametri, ei toinen skannausmuoto, jottei §5.4:n kustannusinvariantti kahdennu.

## 8. Ympäristömuuttujat

Nimet, oletukset ja vaikutukset: `docs/env-reference.md` (täysi) ja `README.md` §5
(asennusaikainen osajoukko). Tässä vain säännöt, jotka eivät näy taulukosta.

**Toimituskanava.** launchd ei anna agentille omaa ympäristöä eivätkä login-tiedostot sisällä
mitään run-issues-kohtaista, joten LaunchAgent-ajossa — **ainoassa tuotantotilassa** —
`poller.env` on koneen ainoa itsekonfigurointikanava. Sen lukevat kaikki LaunchAgentit
(molemmat pollerit, `status-render.sh`, `self-update.sh`, `action-server.sh`): yksi
konekohtainen tiedosto konfiguroi kaikki. Sourcelle on kaksi rakenteellista poikkeusta:
`RUN_ISSUES_HOME` ja `RUN_ISSUES_POLLER_ENV_FILE` resolvoidaan ennen sitä.

**Kaksi env-tiedostoa, vastakkaiset etuoikeudet.** Sekoittaminen maksoi kerran oikeita
agenttiajoja (§5.5):

| Tiedosto | Kuka lukee | Etuoikeus |
|---|---|---|
| `poller.env` | LaunchAgentit | **Tiedosto voittaa** ympäristömuuttujan — se on koneen ainoa konfigurointikanava |
| `env` (salaisuudet) | `orchestrate.sh`, `pr-watch.sh` | **Kutsuja voittaa** `RUN_ISSUES_*`- ja `PR_WATCH_*`-nimiavaruudessa; muualla tiedosto voittaa (`lib/machine-env.sh`) |

**Pollerit eivät lue `env`-tiedostoa lainkaan.** Se sisältää salaisuudet, poller ei tarvitse
niistä yhtäkään ja lokittaa runsaasti ⇒ salaisuudet pidetään sen prosessin ulkopuolella.
`tests/test-poller-config.sh` vartioi tätä.

**Host-portilla ei ole oletusta, ja asettamatta jättäminen on eri vika kuin osumattomuus.**
Sisäänrakennettu konenimilista (`POLLER_HOSTS_LEGACY_DEFAULT`) poistui #152:ssa: se oli ainoa
kohta, jossa paketti tunsi yhden koneen nimen, ja se teki **väärin konfiguroidusta koneesta
erottamattoman vieraasta** — molemmat exittasivat 0 hiljaa. Nyt asettamaton
`RUN_ISSUES_POLLER_HOSTS` / `RUN_ISSUES_ACTION_HOSTS` estää ajon **ja** kirjoittaa yhden rivin
(muuttuja + `poller.env`-polku + konenimi); asetettu mutta osumaton lista pysyy hiljaa eikä luo
levylle mitään, koska se on vieras kone ja hiljaisuus on portin tarkoitus. Molemmat exittaavat
**0**: `action-server.sh`:n `KeepAlive.SuccessfulExit=false` crash-looppaisi mistä tahansa
muusta.

**Rivi ei voi mennä pelkkään stderriin, koska portti on stderrin kytkemistä ylempänä.** Portti
ajetaan ennen kuin skripti avaa lokinsa (vieras kone ei saa luoda edes lokihakemistoa), ja
§10:n mukaan plisteissä ei ole `StandardErrorPath`-avainta — LaunchAgent-ajossa rivi meni siis
suljettuun kahvaan ja näkyi vain käsin ajettaessa. `lib/host-gate-notice.sh` kirjoittaa sen
molempiin: stderriin (käsiajo) ja skriptin omaan lokiin (tuotanto). Lokiin **kerran** — 300 s
tikkiväli tuottaisi 288 identtistä riviä/vrk, mikä on §5.7:n kohina — ja vaimennus vertaa lokin
viimeiseen riviin, joten se ei tarvitse omaa tilatiedostoa (§5.3) eikä rivissä saa olla
aikaleimaa.

**Watchlist:** `RUN_ISSUES_WATCHLIST` asetettuna on **ainoa** ehdokas — osumaton override on
virhe, ei fallback. Ilman overridea: `$HOME/.config/run-issues/watchlist.json` →
`$HOME/dotfiles/machine-studio/…` (legacy, §13).

**Testien injektiopisteet eivät ole käyttäjäkonfiguraatiota** — `docs/env-reference.md` merkitsee
ne sellaisiksi yksi kerrallaan. Sääntö, joka ei näy siitä: **testit eivät saa koskea oikeaan
`~/.claude`-hakemistoon**, koska sitä ajaa poller samalla koneella. Siksi jokainen polku
johdetaan `$HOME`:sta tai overridesta — tildelaajennusta ei käytetä missään, jotta
`HOME=$(mktemp -d)` todella pitää.

## 9. Opt-in-mekanismit

**Kaikki on pois päältä oletuksena, ja puuttuva konfiguraatio on hyvänlaatuinen no-op, ei
virhe.** Tämä on koko listan kantava sääntö.

| Mekanismi | Aktivoituu | Ilman sitä |
|---|---|---|
| `status.sh --github` | lippu | jokaisen ajon `github` on `null`, `epics[]` tyhjä |
| `lib/github-app-auth.sh` | App-env-muuttujat | paljas `gh`, henkilökohtainen kiintiö |
| `db-clone/` | kohderepon `.claude/db-clone.json` | S5 no-op |
| `provision-test-env` | kohderepon `.claude/provision-test-env.sh` | S7c no-op |
| `status-digest.sh` | `gws` + vastaanottaja | runko stdoutiin, exit 0 |
| Ohjaamon toimintopalvelu | `RUN_ISSUES_ACTION_BASE` **ja** host-portti | sivu on puhdas lukupinta, ei nappeja |
| `PR_WATCH_ENABLE_CONFLICT_RESOLUTION` | poller nostaa `1`:ksi | konflikti jää ihmiselle |
| `PR_WATCH_ENABLE_CI_REPAIR` | poller nostaa `1`:ksi | punainen CI ⇒ `WAIT_CI` |
| `PR_WATCH_ENABLE_SECURITY_GATE` | poller nostaa `1`:ksi | merge ilman diffin tietoturvakatselmusta |
| `PR_WATCH_ENABLE_SEMANTIC_CHECK` | poller nostaa `1`:ksi | merge ilman sisar-PR:ien vertailua |
| `PR_WATCH_ENABLE_DATA_MIGRATION_GATE` | poller nostaa `1`:ksi | datan tuhoava migraatio mergeytyy ilman ihmistä |
| Auditointilöydösten tarkistus | poller nostaa `RUN_ISSUES_AUDIT_VERIFY=1` | löydös kirjoitetaan tarkistamatta |
| Cycle reviewn havaintoissuet | poller nostaa `RUN_ISSUES_OBSERVED_DEFECTS=1` | havainto jää vain `.out`-tiedostoon |
| Epicin automaattinen arvio | `RUN_ISSUES_EPIC_AUTO_REVIEW=1` | valmis epic odottaa käsin ajettua `epic-review.sh`:ta |
| Valmiin epicin automaattinen sulku ja löydökset lapsiksi | oletus päällä; pois: `RUN_ISSUES_EPIC_AUTO_CLOSE=0` tai epicin `epic-keep-open` | arvio kirjataan, löydökset odottavat ihmistä, epic jää auki |
| Epicin tapahtumaloki ja ilmoitukset | `RUN_ISSUES_EPIC_LOG=1`; ilmoitukset lisäksi `RUN_ISSUES_EPIC_NOTIFY_CMD` | epicin muutoksista ei jää numeroitua lokia; `huomio`-tapahtumat odottavat koostetta |
| Tietoturva-auditoinnin ajastus | `security_audit_interval_days`: repo > watchlist > `poller.env` | repoa ei auditoida |
| Koherenssiauditoinnin ajastus | `coherence_audit_interval_days`: sama ketju | repoa ei auditoida |
| Laatuauditoinnin ajastus | `quality_audit_interval_days`: sama ketju | repoa ei auditoida |
| Riippuvuusskannauksen ajastus | `dependency_scan_interval_days`: sama ketju | skannerit vain auditoinnin mukana |
| Riippuvuuslöydösten merge-label | oletus päällä; `dependency_auto_merge`: sama ketju | poimittava riippuvuuspäivitys odottaa käsin mergeä |
| Kriittisen korjauksen välitön vienti | watchlistin `deploy_*`-avaimet | mitään ei viedä |
| `REVIEW.md`-ehdotukset (`review-guide`) | oletus päällä, 7 vrk; `review_guide_interval_days: 0`: sama ketju | repo ei saa katselmointiohjetta; ehdotusta ei mergetä koskaan automaattisesti |

Viisi sääntöä, jotka eivät näy taulukosta:

- **Rikastus ei saa muuttaa lopputulosta, vain tarkkuutta.** `--github` nostaa
  `class_confidence`in ja tarkentaa syytä; yhden repon verkkovirhe → `repos_failed`, sen ajot
  jäävät `github: null`, muut rikastuvat, exit-koodi ennallaan.
- **CI-korjaus ei saa viherryttää CI:tä huijaamalla** (testin poisto, assertion löysäys,
  `skip`) **eikä muuttaa ajon oman toteutuksen tuotantorivejä** (AC:n käytös on lukittu).
  Rajoitetta vartioi prompt, pushia edeltävä diff-portti **ja** pakollinen CI-revalidointi —
  turvaportit ovat mekaanisia, eivät luottamus agenttiin.
- **Käynnistysvirhettä ei saa raportoida löydöksenä.** `rc=127` (CLI puuttuu) on eri asia kuin
  "agentti ei löytänyt korjausta", eikä yrityskatto saa kulua agenttiin joka ei koskaan
  käynnistynyt: preflight ajetaan **ennen** yritys-eventtiä.
- **`needs-human` on pidätyslippu.** Sen ollessa paikallaan vahti ohittaa ajon hiljaa (ei
  uudelleenkommentointia joka tikillä); kun ihminen poistaa sen, ajo re-armataan.
- **Poikkeus oletuksesta ilmoitetaan commitissa.** Commit, joka kytkee oletuksena päälle uuden
  kohderepoihin näkyvän toiminnan (issueiden, kommenttien, labelien, PR:ien tai ajojen luonti),
  kantaa trailerin `Behavior-Change: <mitä runner nyt tekee oletuksena ja miten sen kytkee pois>`.
  Itsepäivitys nostaa sen operaattorin koneelle (`lib/behavior-notice.sh`).

Ohjaamon toimintopalvelu delegoi viisi toimintoa `execve`llä olemassa oleville skripteille —
**ei riviäkään uutta purku-, merge- tai restart-logiikkaa**, eikä Python koske gh:hun tai
labeleihin. Turvamalli: `README.md` §7.9.

## 10. LaunchAgent-invariantit

- **launchd tunnistaa agentin `Label`ista, ei tiedostonimestä.** Uuden plistin lataaminen ei
  korvaa vanhaa: ilman `bootout`ia koneella ajaisi kaksi polleria samasta koodista, jakaen
  watchlistin ja kilpaillen samasta rinnakkaisuuskatosta. Konventio: `Label` == tiedostonimi
  ilman `.plist`, `plutil -lint` porttina. `com.legacy.*` → `com.claude-issue-runner.*`
  -migraatio: `README.md`.
- **`$HOME` laajenee plistissä vain `ProgramArguments`issa**, koska laajennuksen tekee
  `/bin/bash -l -c` -kääre. `StandardOutPath`/`StandardErrorPath` ovat launchd:n omia avaimia
  eikä se laajenna niissä mitään ⇒ literaali `$HOME` osuisi hakemistoon nimeltä `$HOME`. Siksi
  **plisteissä ei ole näitä avaimia lainkaan**: jokainen skripti omistaa lokipolkunsa itse ja
  ohjaa oman stdout/stderrinsä `$RUN_ISSUES_LOG_DIR`iin. Vaihtoehto (materialisoidut polut)
  rikkoisi INV-OWNin, koska kopiossa ei ole symlinkkiä omistajuuden merkkinä.
- **`install.sh` ei kutsu `launchctl`ia**, se tulostaa komennot: launchd mutatoi elävää
  käyttäjäsessiota, kutsu ei ole idempotentti uudelleenohjatun `$HOME`:n alla eikä siten
  testattavissa, ja migraatio vaatii harkitun kertaluontoisen bootoutin.
- **Deploy kieltäytyy, jos plistin ohjelmapolku ei resolvoidu** (exit 2). Rikkinäisen agentin
  asentaminen olisi asentamatta jättämistä pahempaa: launchd lataisi sen, epäonnistuisi joka
  tikillä eikä raportoisi mitään. "Resolvoituu" on laajempi kuin `[ -x ]` — plan-then-apply
  (INV-OWN 2) tarkoittaa että polku voi olla vasta suunnitelmarivi, joten `program_resolves`
  hyväksyy myös `SCRIPTS_BINDING_TARGET`in kautta resolvoituvan polun. Tämä tekee `main()`:n
  järjestyksestä kantavan.
- **Neljä agenttia tikkaa `StartInterval`illä, yksi on daemon.** `action-server.sh` pitää
  kuuntelevaa socketia ⇒ `KeepAlive`. `KeepAlive.SuccessfulExit=false` hoitaa kaksi asiaa
  yhdellä: host-portti (vieras kone → exit 0 → ei uudelleenkäynnistystä) ja bind-toipuminen
  (Tailscale ei vielä ylhäällä bootissa → exit ≠ 0 → uusi yritys). `self-update.sh` on
  tarkoituksella **tikkaava eikä daemon**, jottei epäonnistunut `install.sh` crash-looppaisi.

## 11. Soft-riippuvuus: `POST_COMMIT_SYNC=1`

`orchestrate.sh` exporttaa sen, ja `lib/hook-runner.sh` ajaa committinsa sen kanssa. Lippu
kertoo dotfilesin post-commit-hookille, että se saa ajaa dokumenttipäivitys- ja
turvatarkistuscommitit **synkronisesti loppuun**, jotta ne päätyvät samalle feature-haaralle.
**Paketti ei vaadi tätä hookia** — ilman sitä lippu on merkityksetön ympäristömuuttuja.

Vastapari: `pr-watch.sh` **ei** aseta lippua — merge-jälkeinen työ ajetaan mainissa, jossa
synkroninen hookketju ei ole toivottu.

## 12. Testien ajo

```bash
bash tests/run-all.sh        # paketin juuresta
bash tests/test-<nimi>.sh    # yksittäinen
```

- Plain bash, ei framework. `set -uo pipefail` — **ei `-e`**: testi kerää kaikki virheet,
  ei kaadu ensimmäiseen.
- Puuttuva esiehto (ei `jq`:ta, ei tietokantaa, väärä host) ⇒ `SKIP: <syy>` ja **exit 0**:
  paketin on oltava testattavissa ilman ylläpitäjän ympäristöä ja dotfiles-kontekstia.
- `run-all.sh` poimii globilla — uusi testi tulee ajoon nimeämällä.
- Tiedostot ajetaan **rinnakkain**, joten hermeettisyys on ehto, ei tyyli: oma mktemp-puu ja
  `HOME`, efemeeri portti. `RUN_ISSUES_TEST_JOBS=1` = sarjassa + live-tuloste.

## 13. Tunnetut avoimet asiat

**Tietoiset ei-päätökset** (älä "korjaa" näitä ilman keskustelua):

- **PR-vahdin merge-strategia on kiinteä, ei konfiguroitava.** Ensin `--rebase`, sitten
  `--merge`. Torjunta on *pysyvä, ei ohimenevä*: GitHub kieltäytyy rebase-mergestä aina kun
  haaralla on merge-commit, eikä haaran muoto muutu itsestään — ilman varapolkua yksi
  rebase-kyvytön PR jumittaisi koko riippuvuusjonon. `PR_WATCH_MERGE_STRATEGY` rajattiin ulos
  cycle reviewssä ei-minimaalisena.
- **Ihmiseen viitataan roolilla — ei nimellä eikä `{{HUMAN}}`-muuttujalla.** #153 korvasi
  kovakoodatun nimen 33 tiedostossa kontekstin mukaisella roolilla ("issuen kirjoittaja",
  "käyttäjä", "ylläpitäjä", "ihminen"). Parametrisointi jäi tekemättä: se kattaisi vain
  `prompts/`, koska `render_prompt` ei koske komentoihin — Claude Code lukee ne suoraan
  levyltä. Roolisana toimii molemmissa ilman mekanismia, joten puoliksi parametrisoitu olisi
  yhä huonompi kuin kumpikaan puhdas vaihtoehto (#9). Toiminnallista vaikutusta ei ole: bot ja
  ihminen erotellaan markerin aikaleimalla, ei nimellä.

**Legacy-shimit** (poistettavissa vasta kun ehto täyttyy):

- **Dotfiles-fallback watchlistille** — kulkee yhden nimetyn muuttujan (`LEGACY_DOTFILES_DIR`)
  kautta, jotta "riippuuko tämä yhä vanhasta rakenteesta?" on yhden rivin kysymys.

**Aidot puutteet:**

- `install.sh --uninstall` puuttuu. Omistajuuspredikaatti riittäisi sellaisenaan toteutukseen.
- **5/13 `docs/diagrams/*.mmd` ei parsiudu** mermaid-cli 11.16.0:lla, eikä syntaksilla ole
  vartijaa. #12 jätti sen tietoisesti tekemättä, koska sen premissi (diagrammit ovat valideja)
  osoittautui vääräksi. Rikkinäinen diagrammi renderöityy tyhjäksi.
- **`state.jsonl`-massan takautuva tiivistäminen.** Kasvun lähde on tukittu kahdesti (#65
  kirjoitukset, #130 haut) ja arkistointi (#128) siirtää massan pois kuumilta poluilta, mutta
  jo levyllä olevan 345 MB:n kutistaminen on oma päätöksensä.

**Skillejä vartioi kolme testiä.** `tests/test-skill-labels.sh` johtaa labelisanaston
**koodista** ja vaatii skilliltä jokaisen — koodiin lisätty label ilman skill-riviä on punainen
testi. Fail-closed: jos johdettu joukko kutistuu alle kahdeksan alkion tai ankkuri `needs-human`
katoaa, testi kaatuu sen sijaan että läpäisisi tyhjästä. `tests/test-skill-surface.sh` tekee
saman komentopinnalle molempiin suuntiin. Molemmat koskevat vain `skills/claude-issue-runner`ia;
`tests/test-skill-triggers.sh` koskee **jokaista** skilliä ja pitää voimassa sen, mikä tekee
skillistä oikean muodon: `description` on ehdollinen lataussääntö, joten ehdoitta laukeava
kuvaus on sama asia kuin sääntö jota ei sovelleta, ja nimetty skilli jota paketti ei toimita on
sama hiljainen vika kuin nimetty komento jota ei ole.

## 14. Languages

Tämän repon kielimäärittely siinä muodossa, jonka `principles/coding.md` dokumentoi ja jonka
`orchestrate.sh`:n `repo_declares_languages` lukee. Ilman tätä lohkoa runnerin oma ajo jättäisi
jokaiseen PR-kuvaukseensa huomautuksen puuttuvasta määrittelystä.

- Code and comments: English
- Commit messages: English
- PR descriptions: Finnish
- Issue comments: Finnish
- Documentation: Finnish
- Plans: Finnish
