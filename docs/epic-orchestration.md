# Epic-ajon arkkitehtuuri

> **Toteutustila (päivitetty #93).** Tämä oli alun perin **suunnitteludokumentti** (#80),
> kirjoitettu *ennen* toteutusta. Sittemmin epic-koneisto on rakennettu:
>
> - **#81 toteutti auto-run-tason semantiikan** — muutoskohdat M1–M5 ja M7 (§6): epicin
>   poissulku poiminnasta (`-label:epic` molemmissa hauissa), autoritatiivinen **S2c
>   EpicCheck** -portti (`orchestrate.sh` + `lib/issue.sh:is_epic`, exit 12), lapsijoukon
>   resolvointi (`lib/issue.sh:list_epic_children`), ajolabelien idempotentti propagointi +
>   `needs-human`-lapsen eskalaatio + valmiuskommentti/-label (`lib/epic.sh`, pollerin
>   `scan_epics`-vaihe).
> - **#82 toteutti `/issue-runner:run-epic`-komennon** — M6 (§6): `run-epic.sh` + `commands/issue-runner/run-epic.md`,
>   validointi suunnittele–sovella-jaolla, `epic`-labelin idempotentti lisäys, ajolabelien
>   propagointi jaetulla `propagate_run_labels`illa, `--dry-run` ja `--start-now`.
> - **#90 toteutti epicin keskeytyksen** — M6:n täydennys (§6) ja päätös H: `run-epic.sh --stop`
>   pysäyttää elävät lapsiajot delegoimalla `stop-run.sh`:lle ja poistaa ajolabelit (epiciltä
>   ensin, sitten avoimilta lapsilta), plan-then-apply-jaolla kuten käynnistyspolku.
>
> Kymmenestä alla luetellusta avoimesta päätöksestä (§"Avoimet päätökset") **kaikki on
> ratkaistu koodissa**; kunkin ratkaisukohta on nimetty päätöstaulukon ratkaisusarakkeessa.
> Viimeisenä ratkesi **H (epicin keskeytys)** → #90. Lapsijoukon jaettu resolvointi (§1.3) →
> **#91** ja cross-repo-tuki (§Rajaukset) → **#92** on niin ikään toteutettu.
>
> Dokumentin arvo ei ole enää suunnitelmana vaan **perusteluna**: se kertoo *miksi* koneisto on
> tällainen. Alkuperäiset ehdotukset ja "avoin päätös" -laatikot on säilytetty, mutta kukin on
> merkitty ratkaistuksi tai avoimeksi, jottei niitä lueta nykytilan kuvauksena.

Alla oleva dokumentti määrittelee, miten `/run-issues`-runner ajaa kokonaisen *epicin* — usean
toisiinsa liittyvän issuen ketjun — ilman ihmistä silmukassa. Kohdeyleisö oli alun perin ne
toteutusissueet (auto-run epic-tasolla; `/issue-runner:run-epic`-komento), jotka kirjoitettiin suoraan tämän
dokumentin pohjalta; nyt se palvelee epic-koneiston kokonaisesityksenä. Alkuperäiset
*ehdotukset* ja *avoimet päätökset* on merkitty näkyvästi; niiden toteutumistila kerrotaan yllä
ja päätöskohtaisesti.

**Lähtökohta.** Runnerilla on jo ajettu kokonaisia epicejä — mm. tämän repon statusnäkymä-epic
(#59–#65) — mutta **käsityönä**: ihminen kirjoittaa alaissueet, luo `blocked_by`-riippuvuudet,
lisää `auto-run`-labelit, ja poller ajaa ketjun oikeassa järjestyksessä S2b-portin (#28)
valvomana. Tämä dokumentti kodifioi tuon konvention ja määrittelee, mitä epic-tason
automaatio (auto-run epicille, `/issue-runner:run-epic`) sen päälle vaatii.

**Suunnittelun johtoajatus on minimimuutos.** Runnerin nykyinen riippuvuusajo — poiminta, lukot,
S2b-esto-portti, PR-vahti — kantaa jo epic-ketjun. Epic-tason automaatio on ohut kerros sen
*päällä*: se ei aja alaissueita itse, vaan **valmistelee ne** niin, että olemassa oleva poller
poimii ne normaalisti. Jokainen kohta alla arvioidaan tätä vasten: mitä tarvitaan aidosti
uutta, ja mikä on jo olemassa.

## Rajaukset

- **Cross-repo-epicit ovat tuettuja (#92).** Epicin alaissue voi olla toisessa repossa kuin
  epic-issue itse. `list_epic_children` säilyttää jokaisen lapsen oman `owner/repo`n (natiivi
  sub-issue `repository_url`ista, task-lista-fallback `owner/repo#N`-viittauksesta), ja
  epic-kerros käsittelee lapsen aina sen **omassa repossa**: ajolabelit propagoidaan sinne,
  eskalaatio- ja valmiuskommentti nimeävät lapsen `owner/repo#N`-muodossa, ja S2b-esto-portti
  (`count_open_blockers`) laskee myös toisen repon estäjän. Jokainen lapsi ajetaan silti **omassa
  repossaan omana ajonaan ja omana PR:nään** — runnerin poiminta, lukot ja worktree ovat
  repo-kohtaisia, eikä sitä muuteta. **Yhä rajattu ulos (Scope-out):** ei cross-repo-worktreetä
  eikä yhtä useaa repoa kattavaa PR:ää, eikä cross-org-App-tunnistautumisen laajennusta (App-token
  on org-kohtainen; vieraan orgin lapsi kirjoitetaan henkilökohtaisella identiteetillä tai
  epäonnistuu näkyvästi, ei hiljaa). `/issue-runner:run-epic` raportoi lapset **repoittain** ja varoittaa
  erikseen lapsista, joiden repo ei ole tämän koneen watchlistissä (mikään poller ei aja niitä).
- **Ei näkyvyysmuutoksia Ohjaamo-näkymään.** Epicin tila esitetään erikseen Ohjaamon
  V4-näkymäissuessa; tämä dokumentti määrittelee vain *ajon* arkkitehtuurin. Jaettu vaatimus
  molemmille on sama kanoninen muoto ja sama fallback (§1) — tämä dokumentti on siitä
  yksi totuudenlähde.
- **Tämä dokumentti ei sisällä koodia.** Kohdan §6 muutoskohdat on nimetty tiedosto- ja
  funktiotasolla, mutta ne toteutetaan erillisissä issueissa.

## Nykytila-analyysi lyhyesti (§2:n löydös etukäteen)

> **Historiallinen (kirjoitushetki #80).** Löydös oli tosi kun tämä kirjoitettiin, ja se on
> sittemmin **korjattu #81:ssä** (`-label:epic` poiminnassa + S2c EpicCheck -portti). Säilytetty
> tähän, koska §2 perustelee siihen koko epic-poissulun tarpeen — mutta sitä ei saa lukea
> nykytilana. Nykytila: epic **ei** enää poimiudu.
>
> **Löydös (kirjoitushetkellä):** epic-labelillinen issue, jolla on `auto-run` eikä estäjää,
> poimittiin *tuolloin* tavallisena työissuena. Koodissa ei ollut mitään, joka erottaisi epicin
> lehti-issuesta. Tarkka koodianalyysi ja seuraukset §2:ssa.

---

## 1. Epicin kanoninen rakenne

Epic on GitHub-issue, joka **kokoaa** joukon ajettavia alaissueita. Se ei ole itse ajettava:
sen "toteutus" on sen lasten toteutus.

### 1.1 Kanoninen muoto

| Elementti | Vaatimus |
|---|---|
| **`epic`-label** | Pakollinen ja **kanoninen** epicin tunnus. Ihminen (tai `/issue-runner:run-epic`, §5) lisää sen. Tämä on ainoa signaali, jolla runner erottaa epicin lehti-issuesta — labelin nimi on kiinteä (ei konfiguroitava, ks. §6). |
| **Natiivit sub-issuet** | Kanoninen tapa liittää alaissueet epiciin: GitHubin natiivi sub-issue-relaatio (parent → children). Luetaan API:sta `GET /repos/{owner}/{repo}/issues/{N}/sub_issues`; issue-objektissa on myös `sub_issues_summary` (`total`, `completed`, `percent_completed`) ja lapsi-issuessa `parent`-viittaus. |
| **Alaissueiden väliset riippuvuudet** | GitHubin natiivi **`blocked_by`** -relaatio, sama jota S2b-portti (#28) lukee. Riippuvuudet ilmaisevat ajojärjestyksen; ilman niitä alaissueet ovat rinnakkaisia. Riippuvuus **ei** ole sub-issue-relaatio — ne ovat kaksi eri graafia (ks. §1.4). |
| **Epic-issuen runko** | Sisältää: (a) epic-tason **tavoite**, (b) keskeiset **päätökset** ja rajaukset, (c) alaissueiden luettelo. Runko on ihmiselle ja PR-katselmoijalle; runner ei toteuta sitä. |
| **Hyväksyntäkriteerit** | **Kanoninen kuvaus siitä, missä epicin kriteerit ovat.** Kriteerit asuvat ensisijaisesti **alaissueissa**, kunkin rungon `## Hyväksyntäkriteerit`-osiossa — `/issue-runner:new-epic` kirjoittaa ne sinne eikä epicin runkoon, koska epic ei ole ajettava. Epic-tason kriteerit epicin rungossa ovat sallittuja. Valmistumiskatselmus (§4.4) lukee epicin rungon kriteerit, jos ne on kirjoitettu; muuten se kokoaa kriteerit alaissueiden rungoista ja merkitsee, mistä alaissueesta kukin tulee. Löydös `(ei kriteereitä)` syntyy vain, kun kriteerejä ei ole epicissä eikä yhdessäkään alaissueessa. |

**Suositus (kanoninen minimi):** epicillä on `epic`-label **ja** ≥1 natiivi sub-issue. Muut
elementit (riippuvuudet, runko-osiot) ovat suositeltuja mutta eivät estä ajoa.

### 1.2 Task-lista-fallback (vanhat epicit)

Ennen natiivien sub-issueiden vakiintumista epicit linkitettiin **rungon task-listalla**:

```markdown
- [ ] Alaissue A → #101
- [ ] Alaissue B → #102
```

Repoissa esiintyy molempia muotoja (havaittu samassa repossa: yksi epic 14 natiivilla
lapsella, toinen task-listalla). **Päätös: natiivit sub-issuet ovat kanoniset, task-lista
luetaan vain fallbackina.**

**Fallbackin lukusäännöt:**

1. **Etusijajärjestys:** jos issuella on ≥1 natiivi sub-issue, käytä **vain** niitä. Task-listaa
   **ei** lueta lainkaan — se voi olla vanhentunut tai päällekkäinen natiivien kanssa, ja
   kahden lähteen yhdistäminen tuottaisi haamu- tai kaksoislapsia. Natiivi voittaa aina.
2. **Fallback laukeaa vain** kun natiiveja lapsia on nolla. Vasta silloin runko jäsennellään.
3. **Jäsennyssääntö:** poimi rivit, jotka täsmäävät kuvioon `- [ ] … #<N>` tai `- [x] … #<N>`
   (GitHub-checkbox + issue-viittaus). Numero `<N>` on saman repon issue. `[x]` = valmis (ei
   poimita ajoon), `[ ]` = avoin. Rivin muu teksti on kuvaus, ei koneelle.
4. **Cross-repo-viittaukset** (`owner/repo#N`) fallback-listassa ovat **tuettuja (#92):** lapsi
   säilytetään sen omassa `owner/repo`ssa, ja sen tila ratkaistaan autoritatiivisesti kyseisen
   repon avoimien issueiden joukosta (kerran per repo haettu), aivan kuten saman repon `#N`.
   Lukukelvoton toisen repon avoin-joukko on fail-closed (rc 2), ei hiljainen ohitus.

> **Päätös A — kirjoittaako fallback natiivit lapset?** — **Ratkaistu (#81):** vaihtoehto (i),
> fallback on vain lukusääntö (`lib/issue.sh:list_epic_children`). Alkuperäinen harkinta:
> Vaihtoehdot: (i) fallback on **vain lukusääntö** — runner poimii task-listasta ajettavat
> numerot mutta ei muuta epiciä; (ii) `/issue-runner:run-epic` **migratoituu** kertaalleen kirjoittamalla
> task-listan lapset natiiveiksi sub-issueiksi (`POST …/sub_issues`), minkä jälkeen epic on
> kanonisessa muodossa.
> **Suositus: (i).** Migraatio on sivuvaikutus, joka muuttaa ihmisen kirjoittamaa rakennetta;
> se kuuluu erilliseen, eksplisiittiseen työkaluun, ei ajon sivutuotteeksi. Fallback pysyy
> puhtaana lukusääntönä, jolloin sama koodipolku kelpaa myös pelkkään raportointiin.

### 1.3 Skeemayhteensopivuus Ohjaamon V4-näkymän kanssa

Sama kanoninen muoto ja sama fallback pätevät molemmissa (hyväksyntäkriteeri 4): natiivit
sub-issuet ovat totuudenlähde, task-lista fallback vain kun natiiveja ei ole. Kumpikin kuluttaja
— ajava runner ja näyttävä Ohjaamo — johtaa epicin lapsijoukon **identtisellä** logiikalla,
jotta näkymä ja ajo eivät voi olla eri mieltä siitä, mitkä issuet epiciin kuuluvat. Käytännön
seuraus toteutukselle: lapsijoukon resolvointi (`sub_issues` → fallback) kannattaa toteuttaa
**yhtenä jaettuna funktiona** (`lib/issue.sh`, §6), jota molemmat kutsuvat.

> **Toteutustila (TOTEUTETTU, #91).** Invariantti on voimassa: epicin lapsijoukolle on
> **yksi** resolvointitoteutus, `lib/issue.sh:list_epic_children`, ja sitä kutsuvat **kaikki**
> kuluttajat — ajopuoli (`run-epic.sh`, `lib/epic.sh`: `propagate_run_labels`,
> `epic_process_one`) **ja** näkymäpuoli (`lib/status-github.sh:status_github_build_epics`,
> Ohjaamon epic-rollup #79). Näkymän aiemmat omat funktiot (`status_github_fetch_sub_issues`,
> `status_github_parse_task_list`) on **poistettu** — `grep -rn "sub_issues" lib/ --include="*.sh"`
> ei enää löydä kahta resolvointia. #91 laajensi jaetun funktion kattamaan näkymän tarpeet ilman
> että ajopuolen semantiikka muuttui:
>
> - **Fallback-lapsen tila on autoritatiivinen molemmilla puolilla** (ei enää checkbox-arvaus):
>   avoimien issueiden joukko ratkaisee — numero joukossa ⇒ `open`; puuttuu + `[x]` ⇒ `closed`;
>   puuttuu + `[ ]` ⇒ ohitetaan. Näkymä injektoi joukon (`--open-map`, sillä se on jo haettu ⇒
>   ei lisäkutsua per epic); ajopuoli hakee sen kerran laiskasti ensimmäiselle task-lista-lapselle.
> - **Fail-closed molemmilla:** lukukelvoton natiivigraafi tuottaa rc 2. Ajo kieltäytyy; näkymä
>   merkitsee epicin `source: "unreadable"` (tyhjä `sub_issues`) eikä pudota task-lista-fallbackiin.
> - **Cross-repo-lapsi suodatetaan identtisesti** — sama funktio, joten näkymä ja ajo eivät voi
>   olla eri mieltä (§Rajaukset; cross-repo-**tuki** toteutettu #92:ssa — kumpikin puoli
>   säilyttää lapsen oman `owner/repo`n ja käsittelee sen samalla logiikalla).
> - **Identiteettiä ei sidota funktioon:** kutsuja valitsee (`--gh-runner`) — näkymä ajaa
>   `gha_with_token`-kääreen läpi (GitHub App), ajo käyttää paljasta `gh`-CLI:tä.
>
> Lähde on nyt tämä yksi funktio: jos näkymä ja ajo näyttäisivät eri lapsijoukon, se olisi bugi
> `list_epic_children`issä, ei kahden toteutuksen ajautuma.

### 1.4 Kaksi eri graafia — älä sekoita

Epicissä on kaksi toisistaan riippumatonta GitHub-relaatiota, ja niiden erottaminen on
arkkitehtuurin ydin:

| Graafi | Relaatio | Kuka lukee | Merkitys |
|---|---|---|---|
| **Kokoava** | parent → sub-issue | epic-tason automaatio (uusi) | *Mitkä* issuet kuuluvat epiciin |
| **Järjestävä** | `blocked_by` | S2b-portti (#28, olemassa) | *Missä järjestyksessä* alaissueet ajetaan |

Järjestävä graafi kuvaa **sisällöllistä** järjestystä: lapsi käyttää toisen lapsen tuottamaa
koodia, skeemaa, rajapintaa tai päätöstä. Se, että kaksi lasta muuttaa samaa tiedostoa, ei ole
peruste kaarelle — tiedostotörmäyksen hoitavat ajonaikainen sarjoitus (#338) ja PR-vahdin
semanttinen portti (#341). Pelkästä törmäyksestä merkityt kaaret jonottaisivat ajot turhaan
sarjaan ja vaatisivat käsin ylläpitoa (`/issue-runner:new-epic`, kohta *Riippuvuudet*).

Epic **ei** ole automaattisesti `blocked_by`-estetty lastensa toimesta — sub-issue-relaatio ei
luo estoa. Tämä on olennaista §2:n löydökselle: mikään olemassa oleva portti ei pidättele
epiciä, koska S2b lukee vain järjestävää graafia.

---

## 2. Tunnistus ja poiminta — koodianalyysi kirjoitushetkeltä (historiallinen)

> **Historiallinen.** Tämän luvun kaikki lainaukset on luettu repon `main`-tilasta commitissa
> `4ad8d5b`, joka on **#81:tä edeltävä** tila. Poimintahaut **eivät** silloin vielä sisältäneet
> `-label:epic`iä eikä S2c-porttia ollut. Luku kuvaa siis lähtötilan, jota vasten M1/M2
> perusteltiin — **ei nykytilaa**. Nykyinen poimintahaku sisältää `-label:epic`in ja S2c
> pyydystää epicin autoritatiivisesti (§2.2:n merkintä).

**Hyväksyntäkriteeri 2 vaati, että tämä analyysi tehdään koodia vasten, ei arvailtu.** Alla
lainatut kohdat on luettu suoraan repon `main`-tilasta (commit `4ad8d5b`, ennen #81:tä).

### 2.1 Poimintahaku kirjoitushetkellä (ennen #81:tä)

Poiminta tapahtuu **yhdessä paikassa** (#99 konvergoi aiemman duplikaation: `poller.sh`
delegoi kirjastofunktiolle eikä toista hakua):

- `lib/issue.sh` → `pick_oldest_candidate()` (ent. `pick_oldest_unassigned`):

  ```
  is:open -label:auto-claimed -is:blocked -label:waiting -label:wip -label:epic -label:${clean_label} sort:created-asc
  ```

  johon lisätään AND-ehtoina konfiguroidut positiiviset labelit (`label:"auto-run"` jne.).

- `poller.sh` kutsuu `pick_oldest_candidate "$REPO_PATH" "$LABELS_CSV" "$OWNER_REPO"` — **ei enää
  omaa inline-hakua** (#99).

Suodattimet siis ovat: avoin, ei `auto-claimed`-varausta (#99: ei enää `no:assignee` —
assignaatio ei ole varaus), ei `blocked_by`-estetty, ei `waiting`/`wip`/`epic`/`auto-clean`-labelia,
ja kaikki konfiguroidut labelit (tyypillisesti `auto-run`) läsnä.

> **Päivitys (#133): sama suodatinjoukko, eri kanava.** Poiminta ei ole enää GitHub-haku vaan
> REST-listaus (`gh api repos/…/issues?labels=…&state=open&sort=created&direction=asc`), jonka
> päälle poissulkuehdot (`auto-claimed`/`waiting`/`wip`/`epic`/`auto-clean` + PR:t) suodatetaan
> paikallisesti jq:lla ja esto koetetaan `count_open_blockers`illa vanhimmasta alkaen. Syy:
> `--label`-suodatettu `gh issue list` kulkee GraphQL-hakuyhteyden kautta, joka oli estettynä 27
> tuntia 2026-08-28/29 muun API:n vastatessa normaalisti. Alla olevat kvalifikaattorimuodot
> (`-label:epic` jne.) kuvaavat siis mekanismia, joka on korvattu — **ehto itsessään on ennallaan**.
> Ks. CLAUDE.md §5.2.

### 2.2 Löydös (historiallinen): epic poimittiin tavallisena issuena — korjattu #81:ssä

> **Historiallinen.** Tämä koko alaluku on **nykytila-analyysi kirjoitushetkeltä (#80)** ja
> kuvaa vian, jonka #81 nimenomaan korjasi. Nykyään `epic`-labelia **suodatetaan** molemmissa
> poimintakyselyissä (`-label:epic`, M1) ja **S2c EpicCheck** -portti (M2) pyydystää epicin
> autoritatiivisesti lukon jälkeen ja claimia ennen (fail-closed, exit 12). Epic ei siis enää
> poimiudu eikä aja. Alaluku on säilytetty, koska se perustelee, *miksi* poissulku on
> pakollinen — mutta se ei kuvaa nykytilaa. **Älä "korjaa" tästä mitään: asia on jo korjattu.**

Löydös kirjoitushetkellä:

> **`epic`-labelia ei suodatettu kummassakaan poimintakyselyssä.** Jos epic-issuelle lisättiin
> `auto-run` *tuolloin*, ja se oli avoin, assignoimaton eikä `blocked_by`-estetty, se täytti
> poimintaehdon täsmälleen kuten lehti-issue ja tuli poimituksi.

Seuraukset, kun näin *tuolloin* kävi (nyt M1+M2 estävät tämän):

1. Orkestraattori etenee normaalisti: lukko (S2), S2b-esto-portti, claim (S3), worktree (S4).
   **S2b ei pidättele epiciä**, koska `count_open_blockers` (`lib/issue.sh:218`) lukee
   `dependencies/blocked_by` -graafia — eikä epic ole estetty *lastensa* toimesta (§1.4).
   Ainoa tapa, jolla S2b pidättelisi epiciä, on jos joku on käsin merkinnyt epicin itsensä
   `blocked_by`-estetyksi, mikä ei ole kanoninen muoto.
2. Implementer (S8) ajetaan epicin runkoa vasten. Runko on kokoava tavoite, **ei konkreettinen
   toteutustehtävä**. Todennäköinen lopputulos: implementer joko tuottaa merkityksettömän PR:n,
   palauttaa `BLOCKED`in, tai polttaa timeout-budjettinsa jäsentäessään tehtävää, jota ei ole.
3. Epic-issue jää assignatuksi (varaus ei vapaudu epäonnistuneesta ajosta, README 6.4), joten
   se ei toistu — mutta ei myöskään etene ilman siivousta.

**Johtopäätös (toteutui näin):** epicin poiminnan esto oli **pakollinen ennakkoehto** kaikelle
epic-tason automaatiolle — ilman sitä `epic`-labelin ja `auto-run`in samanaikaisuus olisi ollut
haitallinen. Tämä oli §6:n ensimmäinen ja tärkein muutoskohta, ja **#81 toteutti sen** (M1
`-label:epic` + M2 S2c-portti).

### 2.3 Kuinka erottaa epic poiminnassa

> **Toteutettu (#81):** molempiin poimintakyselyihin lisättiin `-label:epic` (M1), ja
> autoritatiivinen S2c-portti täydentää sen (M2, päätös B). Alla alkuperäinen perustelu.

**Suositus:** lisää molempiin poimintakyselyihin negatiivinen kvalifikaattori **`-label:epic`**.
Se on symmetrinen olemassa olevien `-label:waiting -label:wip` -suodattimien kanssa, halpa (ei
lisä-API-kutsua), ja käyttää GitHubin natiivia hakua.

**Varaus — hakuindeksin viive.** *(Poistunut #133:ssa: poiminnan poissulut eivät enää nojaa
hakuindeksiin lainkaan — alla oleva harkinta on historiallinen.)* Kuten `-is:blocked`, myös
`-label:epic` nojaa GitHubin
*eventually consistent* -hakuindeksiin. Tuntematon negatiivinen label-kvalifikaattori **ei
kaada hakua** vaan täsmää kaikkeen (mitattu #28:n yhteydessä: `-is:totallynotreal` palautti
kaikki avoimet). `-label:epic` on kuitenkin *tunnettu* labelisuodatin heti kun `epic`-label on
luotu repoon, joten indeksin viive koskee vain juuri lisättyä labelia — sama luokka viivettä
kuin `-is:blocked`illa, ja `epic`-labelin lisäys edeltää `auto-run`in lisäystä normaalissa
työjärjestyksessä.

> **Päätös B — tarvitaanko autoritatiivinen toinen luku (S2b-tyyliin)?** — **Ratkaistu (#81):**
> vaihtoehto (ii), autoritatiivinen **S2c EpicCheck** -portti lukon jälkeen ja claimia ennen
> (`orchestrate.sh` + `lib/issue.sh:is_epic`, fail-closed, exit 12). Alkuperäinen harkinta:
> S2b (#28) syntyi, koska hakuindeksin viive päästi 25 estettyä issueta poimintaan. Sama riski
> koskee teoriassa `-label:epic`iä: jos epic-label lisätään ja `auto-run` heti perään, viipyvä
> indeksi voisi päästää epicin poimintaan yhden tikin ajan.
> Vaihtoehdot: (i) luota `-label:epic`iin, kuten `-label:waiting`/`-label:wip`iin luotetaan
> nyt (ei toista lukua); (ii) lisää claimin ja worktreen väliin **autoritatiivinen epic-portti**
> — luetaan issuen labelit suoraan (`gh issue view --json labels` tai `sub_issues_summary`
> ≠ null) ja perääntytään jos issue on epic, S2b:n mallilla (fail-closed, lukko vapautetaan).
> **Suositus: (ii) kevyessä muodossa.** `epic`-labelilla ajaminen on kalliimpi virhe kuin
> estetyllä issuella ajaminen (implementer polttaa timeout-budjetin epic-runkoon), ja portti
> on halpa: yksi label-luku, joka tehdään vasta lukon voittajalle — täsmälleen S2b:n sijainti
> ja hinta. Toteutuksena `_add_needs_human_label`-tyylinen best-effort ei riitä; portin pitää
> perääntyä ennen claimia. Ks. §6.

---

## 3. Auto-run-semantiikka epicille

### 3.1 Mitä `auto-run` epic-issuella tarkoittaa

**Ehdotus (issuen mukainen):** `auto-run` epic-issuella on **propagointisignaali**, ei
ajosignaali. Se tarkoittaa: "aja tämä epic" = "lisää `auto-run` epicin avoimille alaissueille,
joilla sitä ei vielä ole, ja anna pollerin ajaa ketju normaalisti S2b-portin varassa".

Epic-issue itse ei koskaan aja (§2:n esto huolehtii siitä). Sen `auto-run` propagoituu lapsiin;
lasten `auto-run` + `blocked_by`-järjestys tuottaa ajon täsmälleen kuten käsin rakennetussa
ketjussa tänään.

### 3.2 Propagoinnin ajankohta

Propagointi voi tapahtua kolmessa kohdassa:

| Vaihtoehto | Kuka | Milloin |
|---|---|---|
| **P1** | `/issue-runner:run-epic`-komento | Kertaluontoisesti komennon ajohetkellä |
| **P2** | poller | Joka tikillä, kun se kohtaa `auto-run`+`epic`-issuen |
| **P3** | molemmat | `/issue-runner:run-epic` tekee ensilisäyksen, poller ylläpitää |

> **Päätös C — propagoinnin ajankohta.** — **Ratkaistu (#81/#82):** P3, painottuen P2:een.
> Pollerin `scan_epics` propagoi joka tikki ennen poimintaa (`lib/epic.sh:epic_process_one`);
> `/issue-runner:run-epic` tekee ensilisäyksen (`run-epic.sh`). Molemmat kutsuvat samaa
> `propagate_run_labels`ia. Alkuperäinen harkinta:
> **Suositus: P3, painottuen P2:een.** Perustelu: propagoinnin on oltava **jatkuvaa**, ei
> kertaluontoista, koska alaissueita voidaan lisätä epiciin myöhemmin (uusi sub-issue keskellä
> ajoa). Kertapropagointi (`/issue-runner:run-epic` yksin) jättäisi myöhemmin lisätyn lapsen ilman
> `auto-run`ia. Siksi poller on luonteva ylläpitäjä: se skannaa epic-issuet joka tikillä (uusi
> `scan_epics`-vaihe, §6) ja varmistaa propagoinnin idempotentisti. `/issue-runner:run-epic` tekee saman
> heti, jotta ajo alkaa odottamatta seuraavaa tikkiä. **Kumpikin kutsuu samaa funktiota.**
> Poller skannaa epicit ennen normaalia poimintaa, jotta juuri propagoitu lapsi on
> poimintakelpoinen samalla tikillä.

**Missä poller skannaa epicit:** epic-issuet löytyvät haulla `is:open label:epic` (ei
varaussuodatinta — epic ei koskaan ole assignattu eikä `auto-claimed` automaation toimesta,
#99) niiden labelien kera, jotka
watchlist vaatii repolle. Skannaus on halpa (epicejä on vähän), ja se voi jakaa
`pr-watch-poller.sh`:n rotaatiokursorin (#47) hengen, jos epicejä on paljon — mutta oletuksena
se ajetaan joka tikki, koska joukko on pieni.

### 3.3 Idempotenssi

Propagointi **on idempotentti** ja se on kriittinen ominaisuus (poller toistaa sen joka tikki):

1. **Lisää `auto-run` vain lapsille, joilla sitä ei ole.** Luetaan lapsen labelit ensin; jos
   `auto-run` on jo läsnä, ei tehdä mitään. `labels_add` (`lib/labels.sh:85`) on jo
   best-effort-idempotentti REST-API:n kautta, joten kaksinkertainenkin lisäys on vaaraton,
   mutta labelin esitarkistus välttää turhat kirjoitukset ja lokirivit.
2. **Vain avoimille lapsille.** Suljettua alaissuetta ei labeloida (se on jo tehty). `[x]`
   fallback-listassa ohitetaan samoin.
3. **Ei koskaan poista `auto-run`ia.** Propagointi on monotoninen lisäys; ihmisen manuaalinen
   `auto-run`-poisto lapselta (esim. "en halua tätä lasta ajoon") ei kilpaile propagoinnin
   kanssa toistuvasti — **paitsi** jos poller propagoi joka tikki. Ks. avoin päätös D.
4. **`epic`-labelia ei propagoida.** Vain `auto-run` (ja watchlistin muut ajolabelit tarpeen
   mukaan, ks. avoin päätös E) siirtyy; `epic` jää epicille.
5. **`auto-merge` (`PR_WATCH_MERGE_LABEL`) propagoituu oletuksena (#284).** `auto-run` epicillä
   tarkoittaa "aja ketju kerralla läpi ilman ihmisen mergejä", joten merge-label kulkee
   poimintalabelien mukana lapselle, ja `orchestrate.sh:propagate_pr_labels` siirtää sen PR:lle
   avaushetkellä. Opt-out on `manual-merge`: epicillä se estää propagoinnin koko ketjulle,
   lapsella vain siltä lapselta (lapsi ajetaan silti — vain automerge jää pois). Opt-out on
   **label eikä labelin poisto**, samasta syystä kuin `wip` (päätös D): propagointi on
   monotoninen ja idempotentti joka tikki, joten poistettu `auto-merge` palaisi seuraavalla
   tikillä. Nimi resolvoidaan yhdestä jaetusta paikasta (`lib/poller-config.sh:poller_merge_label`),
   ei toisteta kovakoodattuna. Jo `auto-claimed`-lapsi ei muutu takautuvasti: `propagate_pr_labels`
   lukee ajon alussa otetun `issue.json`:n.

> **Päätös D — voiko ihminen jättää lapsen ajon ulkopuolelle?** — **Ratkaistu (#81):** vaihtoehto
> (i), olemassa oleva `wip` (ja `blocked_by`); `scan_epics` ohittaa `wip`-lapset propagoinnissa,
> ei uutta opt-out-labelia. Alkuperäinen harkinta:
> Jos poller propagoi `auto-run`in joka tikki idempotentisti, ihminen ei voi pysyvästi poistaa
> sitä yksittäiseltä lapselta — se palaa seuraavalla tikillä.
> Vaihtoehdot: (i) hyväksy tämä — epicin lapset ajetaan kaikki, poikkeukset hoidetaan `wip`- tai
> `blocked_by`-merkinnällä (jotka poiminta kunnioittaa, joten labeloitu-mutta-`wip` lapsi ei
> aja); (ii) käytä opt-out-labelia (esim. `epic-skip`), jonka läsnäolo estää propagoinnin
> kyseiselle lapselle.
> **Suositus: (i).** `wip` on jo olemassa ja tekee juuri tämän (README 6.3: "teen tämän itse"),
> joten uusi opt-out-label olisi päällekkäinen mekanismi. Dokumentoidaan: "jätä lapsi ajon
> ulkopuolelle `wip`-labelilla tai `blocked_by`-riippuvuudella".

> **Päätös E — mitkä labelit propagoituvat?** — **Ratkaistu (#81), laajennettu (#284):**
> watchlistin repolle vaatima ajolabelijoukko (`auto-run` + repon vaatimat) **sekä PR-vahdin
> merge-label (`auto-merge`) oletuksena** → `lib/epic.sh:propagate_run_labels` /
> `_epic_propagate_child`. Alkuperäinen harkinta:
> Watchlist voi vaatia repolle useampia labeleita (esim. `["auto-run", "backend"]`, AND).
> Silloin lapsi tarvitsee **kaikki** ne poimintaan.
> **Suositus:** propagoi täsmälleen se labelijoukko, jonka watchlist vaatii kyseiselle repolle
> (`labels` / `default_labels`). Näin propagoitu lapsi täyttää poimintaehdon riippumatta siitä,
> montako labelia repo vaatii. Yksittäistapaus `["auto-run"]` on tämän erikoistapaus.
> **#284:n lisäys:** merge-label ei ole poimintaehto (se ei kuulu epic-listaushakuun eikä
> lapsen poimintaan), joten se lisätään vasta propagointihetkellä `_epic_propagate_child`issa,
> `manual-merge`-opt-outilla (§3.3 kohta 5). `epic`-labelia ei edelleenkään propagoida (kohta 4).

---

## 4. Elinkaari

### 4.1 Milloin epic on valmis

**Ehdotus:** epic on valmis, kun **kaikki sen alaissuet ovat suljettuja**. GitHub laskee tämän
valmiiksi: `sub_issues_summary.completed == sub_issues_summary.total` (ja `total > 0`).

> **Päätös F on korvattu (#546):** runner sulkee valmiin epicin automaattisesti, kun
> sulkusääntö täyttyy (§4.4.1). Ihminen voi pitää epicin auki labelilla `epic-keep-open`.
> Alla oleva on alkuperäinen päätös.
>
> **Päätös F — kuka sulkee epicin?** — **Ratkaistu (#81):** vaihtoehto (ii) oletuksena, (iii)
> jos repo konfiguroitu. Runner ei sulje — merkitsee valmiuden (yhteenvetokommentti +
> `epic-complete`-label, `lib/epic.sh:_epic_announce_complete`); ihminen sulkee, GitHubin natiivi
> auto-close voittaa jos konfiguroitu. Alkuperäinen harkinta:
> Vaihtoehdot: (i) **runner sulkee automaattisesti** — kun poller havaitsee epicin, jonka kaikki
> lapset ovat kiinni, se sulkee epic-issuen ja postaa yhteenvetokommentin; (ii) **ihminen
> sulkee** — runner vain postaa "kaikki alaissuet valmiit" -kommentin ja jättää sulkemisen
> ihmiselle; (iii) **GitHub sulkee** — jos repossa on käytössä GitHubin "auto-close parent"
> -asetus (sub-issues-ominaisuuden osa), parent sulkeutuu itsestään.
> **Suositus: (ii) oletuksena, (iii) jos repo on konfiguroitu.** Epicin sulkeminen on
> merkityksellinen tila (se kertoo kokonaisuuden valmiiksi ja voi laukaista jatkotyötä), ja
> epic-runko voi sisältää hyväksyntäkriteereitä, jotka ihmisen on tarkistettava — automaattinen
> sulku ohittaisi tarkistuksen. Runner tekee valmiuden **näkyväksi** (kommentti +
> mahdollinen label, esim. `epic-complete`), ihminen tekee sulkupäätöksen. Jos repo käyttää
> GitHubin natiivia auto-closea, se voittaa ja runner vain kunnioittaa lopputilaa.

### 4.2 Kun alaissue päätyy `blocked`/`needs-human`-tilaan

**Ehdotus (issuen mukainen):** epic saa **näkyvän merkinnän**, ja muut riippumattomat haarat
jatkavat.

Tämä nojaa olemassa olevaan käytökseen (§7.1 hyötykäyttönä):

1. **Riippumaton eteneminen on ilmaista.** S2b-portti ajaa vain ne lapset, joiden estäjät ovat
   kiinni. Jos lapsi B on `blocked`/`needs-human`-tilassa mutta lapsi C ei riipu B:stä, C ajetaan
   normaalisti — poller poimii sen, koska sillä on `auto-run` eikä avointa estäjää. **Mitään
   uutta ei tarvita** haarojen rinnakkaiseen etenemiseen: se on riippuvuusajon suora seuraus.
2. **B:stä riippuvat lapset odottavat itsestään.** Jos D on `blocked_by: B`, D ei aja ennen kuin
   B sulkeutuu. Tämä on jo S2b:n käytös.
3. **Näkyvä merkintä epicille:** kun alaissue saa `needs-human`-labelin (mikä tapahtuu jo
   automaattisesti terminaaliselle estolle, CLAUDE.md §4), epic-tason automaatio postaa
   **epic-issuelle** kommentin, joka nimeää jumittuneen lapsen ja linkittää siihen. Näin epicin
   katselija näkee, että ketju on osin pysähtynyt, avaamatta jokaista lasta. Merkintä on
   idempotentti: sama lapsi ei tuota toistuvaa kommenttia (vrt. #65:n `SKIP_CLOSED`-vaimennus —
   luetaan viimeisin kirjattu tila, ei kommentoida uudelleen samasta lapsesta).

> **Päätös G — epic-merkinnän muoto.** — **Ratkaistu (#81):** kommentti + label. Per-child
> piilomarker vartioi kertaluonteisuuden ja `epic-attention`-label tekee jumittuneen epicin
> suodatettavaksi (`lib/epic.sh:_epic_escalate_child`). Alkuperäinen harkinta:
> Kommentti vai label vai molemmat? **Suositus:** kommentti (linkittää lapsen ja syyn) + kevyt
> label epicille (esim. `epic-attention`), jotta jumittunut epic on **suodatettavissa** —
> sama oppi kuin #43:n `needs-human`-label alaissuetasolla: pelkkä kommentti ei ole
> suodatettava, joten pysähtynyt epic näyttäisi terveeltä. Label mahdollistaa "näytä
> huomiota vaativat epicit" -haun.

### 4.3 Keskeytyksen semantiikka

> **Toteutettu #90:ssä** — `run-epic.sh <N> --stop` (ks. §5). Tämä osio kuvaa semantiikan; alla
> oleva vastaa toteutusta.

**Ehdotus (issuen mukainen):** epicin keskeytys = **elävän ajon pysäytys + jonossa olevien
vapautus poiminnasta**.

Kaksi osaa, molemmat olemassa olevalla koneistolla:

1. **Elävät ajot:** epicin ne alaissuet, joilla on elävä ajo, pysäytetään `stop-run.sh`:llä
   (#64) — se finalisoi ajon `blocked/stopped_by_operator` ja purkaa lukon
   ei-destruktiivisesti. Epicin keskeytys iteroi elävät lapsiajot ja kutsuu `stop-run.sh`:n
   (tai suoraan `lib/run-terminate.sh`:n `run_terminate`in) kullekin.
2. **Jonossa olevat:** alaissuet, jotka eivät vielä aja, vapautetaan poiminnasta **poistamalla
   ajolabelit** (propagoinnin käänteisoperaatio, `labels_remove` = `labels_add`in sisar). Ilman
   `auto-run`ia poller ei poimi niitä. **Järjestys on olennainen:** labelit poistetaan **ensin
   epiciltä, sitten avoimilta lapsilta** — toisin päin `scan_epics` ehtisi propagoida labelit
   takaisin kesken operaation. Epiciltä poisto lakkauttaa propagoinnin; lapsilta poisto siivoaa
   jo lisätyt labelit. Toteutus tekee molemmat tässä järjestyksessä.

> **Päätös H — keskeytyskomennon muoto. RATKAISTU #90:ssä → `/issue-runner:run-epic <N> --stop`.**
> Keskeytys on osa `/issue-runner:run-epic`-komentoa (ei erillistä `/stop-epic`iä), symmetrinen ajon
> käynnistyksen kanssa, koska molemmat operoivat samaa lapsijoukkoa samalla resolvointilogiikalla.
> Se delegoi elävien ajojen pysäytyksen `stop-run.sh`:lle monistamatta turvakriittistä
> lopetuslogiikkaa (sama periaate kuin #64 ↔ #63). Toteutettu `run-epic.sh --stop`ina
> plan-then-apply-jaolla; osittainen onnistuminen (vieras kone / terminaalitila) erottuu
> täydestä exit-koodilla 6.

---

### 4.4 Valmistumisen katselmus (`epic-review.sh`, #274)

`epic-complete` kertoo vain, että jokainen lapsi on kiinni — ei sitä, täyttävätkö lasten
muutokset **yhdessä** epicin hyväksyntäkriteerit. `epic-review.sh <N>` (komento
`/issue-runner:epic-review`) vastaa siihen: se kokoaa aineiston (`epic_review_collect`, #272),
ajaa katselmusagentin (`epic_review_run`, #273) ja kirjaa tuloksen epicille. Kriteerien
lähde (epicin runko tai alaissueet) on kuvattu §1.1:ssä.

- **Opt-in-pinta.** Oletuksena ihminen käynnistää sen. Kun `poller.env` asettaa
  `RUN_ISSUES_EPIC_AUTO_REVIEW=1` (#446), `epic_process_one` nimeää valmiin epicin, jolta
  puuttuu katselmus tai jolle uusintakierros tai kierroskaton huomio on aiheellinen, ja poller käynnistää `epic-review.sh`:n tmuxiin enintään kerran tikissä
  (`global_max_concurrent`- ja käyttörajaportin takana). Tikki ei odota agenttia, ja skripti
  lukee koneen env-tiedoston itse, koska poller ei lue sitä.
- **PR-lähde (#503, #555).** Katselmus ja valmistumisyhteenveto lukevat lapsen toimittaneet
  PR:t samasta funktiosta, `_epic_child_pr_refs`istä. Lähteitä on neljä, ja seuraavaa kysytään
  vain, jos aiemmat antoivat tyhjän tuloksen suljetulle lapselle:
  1. GitHubin linkki (`closedByPullRequestsReferences`).
  2. Mergetty runner-PR, jonka haara kuuluu lapselle. Tieto luetaan yhdestä suljettujen
     PR:ien REST-listauksesta, joka ulottuu 24 tuntia ennen lapsen sulkemista.
  3. Saman listauksen mergetty PR, jonka kuvauksessa on sulkuavainsana ja viittaus lapseen
     (`Closes #N` tai `owner/repo#N`, numero kokonaisena). Tämä löytää rebase-mergetyn
     ihmisen PR:n, jota GitHub ei linkittänyt, eikä vaadi lisäkutsua.
  4. Lapsen sulkeneen commitin mergetyt PR:t (`closed`-tapahtuman `commit_id` →
     `commits/{sha}/pulls`). Lähde vaatii kaksi kutsua, joten se on viimeisenä.

  Avoimelle lapselle ei käytetä varalähteitä. Epäonnistunut tai mahdollisesti katkennut luku
  palauttaa rc 1 eikä koskaan tulosta "ei PR:ää", joten katselmus pysyy fail-closed.
- **Suunnittele–sovella.** Epic olemassa, avoin, `epic`-label, lapsia ≥ 1, aineisto luettavissa
  ja agentilta tuomio — vasta sitten ensimmäinen kirjoitus. Yksikin kieltäytyminen ⇒ nolla
  muutosta. `--dry-run` ajaa agentin (raportti tarvitsee tuomion) muttei kirjoita mitään.
- **Kirjaus olemassa olevalla sanastolla**, samalla primitiivillä kuin §4.2:n eskalaatio
  (`_epic_post_attention`): löydökset ⇒ kommentti kriteereittäin + `epic-attention`; kriteerit
  täyttyvät ⇒ kommentti **ilman** labelia. Label kirjoitetaan ennen kommenttia, koska kommentin
  marker kuluttaa kierroksen.
- **Katselmuskierrokset luetaan GitHubista (#507).** Jokainen kierros kirjataan omana
  kommenttinaan, jonka ensimmäinen rivi on numeroitu marker
  `<!-- run-issues:epic-review round=<N> result=<findings|criteria_met> children=<fp> -->`
  (`fp` = lapsijoukon `owner/repo#N`-viitteiden sha256, 12 merkkiä). Päätös tehdään **yhdessä**
  funktiossa (`epic_review_round_state`, `lib/epic.sh`), jota sekä pollerin `_epic_review_due`
  että `epic-review.sh` kutsuvat. Kriteerit täyttäneen kierroksen jälkeen uutta kierrosta ei
  tehdä. Löydöksiin päättyneen kierroksen jälkeen kierros N+1 alkaa, kun kaikki lapset ovat
  taas kiinni **ja** joko lapsijoukko on muuttunut (uusi korjauslapsi) tai ihminen on poistanut
  `epic-attention`-labelin (väärä hälytys kuitattu). Muussa tapauksessa agenttia ei kutsuta eikä
  mitään kirjoiteta.
- **Kierroskatto.** Enintään `RUN_ISSUES_EPIC_REVIEW_ROUNDS` kierrosta (oletus 3). Kun laukaisin
  täyttyy katon jälkeen, kirjataan ilman agenttia kerran huomio (kommentti markerilla
  `<!-- run-issues:epic-review-cap round=<N> -->` ja `epic-attention`, exit 9). Automaattisen
  sulun ollessa päällä (§4.4.1) huomion sijaan löydökset siirtyvät jatkoissueen ja epic suljetaan.
- **Koneluettavat löydökset (#546).** Löydöskommentin toisella rivillä on piilolohko
  `<!-- run-issues:epic-findings round=<N> data=<base64(JSON [{i, crit, desc}])> -->`
  (`epic_review_findings_block` / `epic_review_findings_read`, `lib/epic-close.sh`). Base64 pitää
  löydöksen tekstin sisäisen `-->`-merkkijonon kommentin sisällä. Kierrosmarkeria ei muuteta.
- **Vanha numeroimaton marker** `<!-- run-issues:epic-review -->` on kierros 1. Sen tulos
  luetaan kommentin otsikosta, mutta lapsijoukkoa ei tunneta, joten vain `epic-attention`-labelin
  poisto laukaisee sen jälkeen uusinnan. Suunta on fail-closed: kierrosta ei kuluteta turhaan.
- **Labelin puuttuminen on laukaisin, ei sen poistotapahtuma.** Jos löydöskierroksen label jäi
  kirjoittamatta (exit 7), uusinta laukeaa heti seuraavalla tikillä; kierroskatto rajaa tämän.
- **Käynnistysvirhe ei ole tuomio** (CLAUDE.md §9): ei kommenttia, ei labelia, eikä kierros
  kulu — seuraava ajo yrittää samaa kierrosta uudelleen.
- **Sulku vain lipulla `--close-on-met`** (poller välittää sen, kun automaattinen sulku on
  päällä, eli oletuksena): kriteerit täyttyvät ⇒ ensin katselmuskommentti, sitten sulku tilaan
  `completed` kommentilla, joka nimeää ehdon ja kertoo uudelleenavauksesta. Käynnistysvirhe ei
  sulje koskaan; epäonnistunut sulku jättää epicin auki (exit 8). Ennen sulkua skripti lukee epicin
  uudelleen ja kysyy sulkusäännöltä (`epic_auto_close_decision`, §4.4.1), joka kysyy sulkuportilta
  (`epic_review_close_ready`, #527): uusimman kierroksen merkki on `result=criteria_met`
  nykyiselle lapsijoukolle (merkin `children=`-tiiviste), eikä epicillä ole
  `epic-attention`-labelia. Jos sääntö kieltäytyy, epic jää auki ja skripti päättyy koodiin 8 ja
  nimeää syyn. Kattohaarassa sama sääntö siirtää löydökset jatkoissueen ja sulkee (exit 9).
- Ei koske lapsiin, ei mergeä eikä tee git-kirjoituksia. Exit-koodit:
  [`docs/troubleshooting.md`](troubleshooting.md).

### 4.4.1 Automaattinen sulku ja löydössilmukka (#546)

Ennen #546:ta valmis epic jäi auki pysyvästi, ellei katselmus päättynyt tulokseen
`criteria_met`: löydökset odottivat ihmistä, kierroskatto jätti vain huomion, eikä ilman
automaattista katselmusta mikään sulkenut epiciä. Nyt runner vie silmukan loppuun. **Oletuksena
päällä**; pois koneelta `RUN_ISSUES_EPIC_AUTO_CLOSE=0` (vanha nimi `…_ON_MET` on alias) ja
epiciltä label `epic-keep-open`. Pois päältä ⇒ ei sulkua, ei lapsia, ei jatkoissueta.

**Yksi sääntö** (`epic_auto_close_decision`, `lib/epic-close.sh`) kolmella kutsujalla: pollerin
epic-kierros (`epic_process_one`), valvonnan `sulje_epic` (§4.5) ja `epic-review.sh
--close-on-met`. Sääntö lukee vain samalla tikillä GitHubista luetun epicin (kommentit ja
labelit) ja lapsijoukon tiivisteen, ei paikallista tilaa. Kun kaikki lapset ovat kiinni:

| Tila | Toimi |
|---|---|
| (a) viimeisin katselmus `criteria_met` nykyiselle lapsijoukolle, ei `epic-attention`ia | sulku |
| löydökset, `epic-attention` paikallaan, löydöslohko olemassa, kierros < katto | jokaisesta löydöksestä epicin alaissue |
| (b) löydökset kierroskatolla, tai löydöskommentti ilman löydöslohkoa (vanha katselmus) | jatkoissue + `huomio` + sulku |
| (c) automaattinen katselmus pois, `epic-complete` oli epicillä jo ennen tätä tikkiä | sulku |
| katselmus puuttuu tai on kesken, tai `criteria_met` toiselle lapsijoukolle | odota (uusi kierros) |

- **Löydökset lapsiksi.** Jokainen löydös on natiivi alaissue samassa repossa
  (`epic_write_add_child`, #508: luodaan `wip`-labelilla, linkitetään, `wip` pois viimeisenä).
  Runko on paketin issue-muotoinen (tavoite, hyväksyntäkriteerit, rajaukset), ja siinä on merkki
  `<!-- run-issues:epic-finding epic=<N> round=<R> i=<K> -->`. Otsikko alkaa `Epicin #N löydös R.K:`.
  Ajolabelit tuo pollerin normaali propagointi seuraavalla tikillä. `epic-attention` poistetaan
  **viimeisenä**, vasta kun jokainen kierroksen lapsi on paikallaan: keskeytys ei voi jättää
  tilaa, jossa label on poissa mutta lapsia puuttuu. Lapsijoukon muutos käynnistää seuraavan
  kierroksen olemassa olevalla säännöllä (#507/#540). Nämä lapset eivät kuluta
  `RUN_ISSUES_EPIC_ADD_CHILD_MAX`-kattoa.
- **Idempotenssi luetaan GitHubista.** Uusintayritys ohittaa löydöksen, jonka merkki on jo
  jollain alaissueella, ja viimeistelee aiemman tikin jättämän `wip`-lapsen (yksi REST-listaus
  repon avoimista `wip`-issueista) luomatta uutta. Puolivalmis muunnos tunnistetaan jo luetusta
  lapsilistasta (otsikkoetuliite, ei `wip`ia) myös silloin, kun osa uusista lapsista on auki,
  joten viimeistely ei odota muiden valmistumista eikä maksa lisäkutsuja.
- **Jatkoissue (ehto b).** Yksi issue "Epicin #N avoimet löydökset", label `epic-followup`, **ei
  ajolabeleita eikä alaissuelinkkiä** (avoin lapsi estäisi sulun). Siinä ovat jäljelle jääneet
  löydökset (löydöslohkosta tai vanhan kommentin riveistä) ja linkki viimeiseen katselmukseen.
  Merkki `<!-- run-issues:epic-followup epic=<N> round=<R> -->` tunnistetaan uusinnassa yhdellä
  REST-listauksella. Jatkoissue luodaan **ennen** sulkua; tapahtumalokiin `epic_jatkoissue`
  (`huomio`, #509 ilmoittaa siitä).
- **Vanhat epicit.** "Käyttöönottoa vanhempi" on deterministinen ilman kelloa: löydöskommentti
  ilman löydöslohkoa. Sellaisesta ei synny ajettavia lapsia, vaan se käsitellään kuten ehto b.
  Käyttöönotto ei siis käynnistä ajoja vanhoissa repoissa.
- **Kaksi tikkiä (ehto c)** luetaan GitHubista: `epic-complete` lisätään valmistumistikillä, joten
  sen olemassaolo ennen tikin lukua tarkoittaa, että lapset olivat kiinni jo edellisellä tikillä.
  Valvonnassa ehdon täyttää `done_streak >= 2`.
- **Sulkukommentti** nimeää ehdon (a, b tai c) ja mahdollisen jatkoissuen; tapahtumalokiin
  `epic_automaattisulku` (`eteneminen`, `tiedot: {ehto, kierros, jatkoissue?}`).
- **Valvottu epic** (`supervised` + `RUN_ISSUES_EPIC_LOG=1`): pollerin epic-kierros tekee
  löydösten muunnoksen, mutta sulkee aina valvonta (`sulje_epic`) samalla säännöllä.
- **Tietoiset rajaukset.** Kriteerit täyttäneen kierroksen jälkeinen kierroskatto, kun lapsijoukko
  muuttui, jää ihmiselle (`valvonta_katselmus_kierrokset_taynna`), koska täyttynyt kriteeri ei ole
  löydös. Katselmuksen sisältöä ja kierrosnumerointia ei muuteta. Epic, jonka lapsia on auki, ei
  sulkeudu.

### 4.5 Valvonta (`supervised`, #505)

Valvonta on epicin ominaisuus: ihminen lisää epicille `supervised`-labelin, ja poller tekee
valvojan rutiinitoimet ilman avointa sessiota. Valvonta on epicin tapahtumalokin
(`RUN_ISSUES_EPIC_LOG=1`, `lib/epic-log.sh`) jälkivaihe samassa tikissä. Ilman lokia valvonta ei
toimi, vaikka label olisi paikallaan.

- **Kytkin on label ja sen lisääjä.** Valvonta lukee epicin tapahtumista uusimman
  `labeled`-tapahtuman. Lisääjän on oltava ihminen, jolla on `admin`-, `maintain`- tai
  `write`-oikeus (sama sääntö kuin kommenttien luottamuksessa). Botti, runnerin App tai
  lukukelvoton tapahtumalista tarkoittaa, ettei valvonta toimi, ja tästä kirjataan lokiin kerran
  `valvonta_ei_kaytossa`. Runner ei kirjoita labelia koskaan. Labelin poisto kytkee valvonnan
  pois.
- **Lukko.** Epiciä kohden on yksi `mkdir`-lukko koneen lukkojuuressa. Se vapautuu passin
  lopussa, tai kun omistajaprosessi on kuollut samalla koneella (muuten `RUN_ISSUES_LOCK_STALE_SECS`).
  **Sääntö: yhtä repoa valvoo vain yksi kone.** Lukkojuuri ja tehtyjen toimien merkinnät ovat
  koneen paikallisia, joten kahden koneen pollerit samassa epicissä eivät sulje toisiaan pois.
  Merkinnät pitävät toimen kertaluontoisena vain koneen itsensä sisällä: kaksi konetta samassa
  repossa voi tehdä saman toimen kahdesti (esimerkiksi sulkea lapsen tai käynnistää ajon
  uudelleen). Siksi yhden repon valvonta on yhden koneen watchlistin vastuulla, eikä samaa repoa
  listata kahden valvovan koneen watchlistiin. Koneiden yhteistä lukkoa ei ole (#532).
- **Toimitaulukko** (`_EPIC_SUPERVISE_ACTIONS`). Jokaisella rivillä on peruttavuusluokka, ja
  jokainen tehty toimi kirjataan lokiin lajina `valvonta_<toimi>` kentällä `tiedot.peruttavuus`:

  | Toimi | Luokka | Ehto |
  |---|---|---|
  | `sulje_lapsi` | peruttava | Lapsen runner-PR on mergetty ja issue auki kahdella peräkkäisellä tikillä (`mergetty_issue_auki`) |
  | `kaynnista_uudelleen` | peruttava | Lapsen ajo on `blocked`/`stalled_in_*` kahdella peräkkäisellä tikillä, ajo on tämän koneen. Polku on `cleanup-run.sh --issue`, minkä jälkeen normaali poiminta ajaa issuen uudelleen. Kerran ajoa kohden, enintään kaksi kertaa lasta kohden |
  | `korjaa_pidatetty_pr` | peruttava | Lapsen runner-PR on pidätetty korjattavasta syystä, ajo on tämän koneen, ja kierroksia on jäljellä (`RUN_ISSUES_SUPERVISE_FIX_ROUNDS`). Korjaa pidätyksen löydökset PR:n haaraan, pushaa uuden headin ja poistaa `needs-human`-labelin; ks. alla *Pidätetyn PR:n korjaus* (#541) |
  | `sulje_epic` | peruuttamaton | Kaksi peräkkäistä onnistunutta lukua, joissa kaikki lapset ovat kiinni (`done_streak`), **ja** automaattisen sulun sääntö (§4.4.1, #546) sanoo `close`: ehto a (loppukatselmus hyväksytty, `epic_review_close_ready` #527), b (jatkoissue ensin) tai c. Tapahtuma `valvonta_sulje_epic` kantaa `tiedot.ehto`n; jatkoissueen kanssa luokka on `huomio`. Lukuvirhe nollaa laskurin |
  | `vie_tuotantoon` | peruuttamaton | Ei valvontatikin toimi (ehto ja toimi ovat `-`, ajuri ohittaa rivin). Kriittisen korjauksen tuotantoon viennin laukaisee PR-vahti mergen jälkeen (`lib/critical-deploy.sh`). Rivi on taulukossa, jotta luokka on yhdessä paikassa: epicin lapsen tehty ja epäonnistunut vienti (`vienti_onnistui`, `vienti_epaonnistui`) kirjaa lokiin `tiedot.toimi` ja `tiedot.peruttavuus` tästä rivistä. Ohitettu vienti ei ole toimi eikä saa luokkaa (#530) |

  Epicin sulku ei käytä `epic_valmis`-tapahtumaa, koska loki kirjaa sen jo ensimmäisellä
  havainnolla. **Sulku odottaa loppukatselmusta** (#527): kun laskuri on täynnä, valvonta lukee
  epicin GitHubista (aikarajattu luku, vain niin kauan kuin sulku odottaa) ja sulkee vain, kun
  uusimman katselmuskierroksen merkki on `result=criteria_met`, merkin lapsijoukon tiiviste on
  sama kuin nykyisen joukon, eikä epicillä ole `epic-attention`-labelia. Muuten epic jää auki,
  ja lokiin kirjataan kerran tilaa kohden `valvonta_odottaa_katselmusta` (`eteneminen`:
  katselmusta ei ole, tai se koski eri lapsijoukkoa) tai `valvonta_katselmus_loydoksia`
  (`huomio`: katselmus löysi puutteita, tai `epic-attention` on yhä epicillä). Jos lapsijoukko
  muuttui kriteerit täyttäneen kierroksen jälkeen, kierrostila antaa uuden kierroksen (#540:
  sama tiivistevertailu kuin sulkuportissa); jos kierroskatto on täynnä, lokiin kirjataan
  `valvonta_katselmus_kierrokset_taynna` (`huomio`), koska uutta kierrosta ei voi ajaa. Löydösten
  muunnoksen ajan (#546) odotus kirjataan tilana `converting` (`valvonta_odottaa_katselmusta`),
  ja kun automaattinen sulku on pois, kerran `valvonta_sulku_pois`. Lukukelvoton epic
  ei sulje eikä kirjaa riviä. Sama portti on `epic-review.sh --close-on-met`in sulkuehto, joten
  kumpikaan sulkija ei voi sulkea epiciä, jota toinen ei sulkisi. Ilman automaattista katselmusta
  (`RUN_ISSUES_EPIC_AUTO_REVIEW`) valvonta sulkee epicin ehdolla c (§4.4.1). Muihin `blocked`-syihin ei kosketa, koska ne ovat ihmisen vastattavia.
  `timed_out`- ja `usage_limited`-ajot poller käynnistää jo itse. Epäonnistunut toimi kirjataan
  kerran (`valvonta_toimi_epaonnistui`) ja yritetään uudelleen seuraavalla tikillä.
- **Pidätetyn PR:n korjaus (`korjaa_pidatetty_pr`, #541).** Epicin #501 ajossa valvojan
  tavallisin työ oli korjata merge-portin pidättämä lapsen PR, ja runnerin oma yksi
  korjausyritys headia kohden ei onnistunut kertaakaan. Valvottu epic tekee tämän itse:
  - **Sallitut syyt** ovat yhdessä listassa (`PR_SUPERVISE_FIXABLE_REASONS`,
    `lib/pr-watch-lib.sh`, luetaan `pr_supervise_fixable_reason`illa): koodikatselmuksen
    löydökset (`review_gate_failed`), semanttisen portin löydökset (`semantic_gate_failed`),
    epäonnistunut CI-korjaus (`ci_repair_failed`) ja rebasen jälkeinen punainen CI
    (`ci_red_after_resolution`). **Kaikki muu jää ihmiselle** (allowlist, fail-closed):
    tietoturvaportti, datamigraatioportti (`manual-merge`, ei `needs-human`-pidätys lainkaan),
    toistuva merge-kieltäytyminen (`merge_failed`), erkaantunut worktree, rebase-konflikti,
    raportoimaton CI ja ihmisen käsin lisäämä `needs-human` ilman pidätysmerkkiä.
  - **Milloin.** Avoimen lapsen ajo on tämän koneen, sen `blocked_reason` on sallittu, ja ajon
    `state.jsonl`:n hännän uusin `pr_held`-tapahtuma on sallitusta syystä headilla, jota ei ole
    vielä yritetty (paikallinen luku). Ennen kirjoitusta `pr-watch.sh --supervise-fix` lukee
    PR:n GitHubista: PR on auki, sillä on `needs-human`, sen **uusin** pidätysmerkki on sallitusta
    syystä ja merkin head on PR:n nykyinen head. Muuten mitään ei tehdä (exit 11).
  - **Korjaus.** Kierros ottaa issuen lukon, synkkaa ajon worktreen PR:n etäheadiin #524:n
    jaetulla synkkauksella (`_pr_sync_worktree_to_remote`) ja kirjoittaa headin merkin
    (`supervise-fix.<head>` run-dirissä) atomisesti **ennen** agenttikutsua. Agentti saa syyn
    oman korjausprompin (`17-code-review-fix`, `11-semantic-fix` tai `05-ci-repair`), headin
    löydökset ja issuen hyväksyntäkriteerit. Agentin raporttiin ei luoteta: uusi commit ja puhdas
    työpuu todennetaan, CI-syillä myös #482:n tarkistus, ettei korjaus kumoa toteutuksen
    tuotantorivejä. Sitten tarkistetaan, ettei PR ole mergetty tai suljettu, ja pushataan
    eksplisiittisellä leasella. Onnistuessa `needs-human` poistetaan ja PR:ään kirjoitetaan
    kommentti. PR-vahti virittää ajon uudelleen, ja merge-portit katselmoivat uuden headin
    normaalisti. CI todennetaan samalla normaalilla polulla. Mitään ei mergetä tässä, joten toimi
    on peruttava.
  - **Epäonnistuminen.** Kierros, joka ei tuota pushattavaa korjausta, palauttaa haaran
    synkattuun headiin (hylätty commit talteen ei-haaraviitteeseen), jättää `needs-human`-labelin
    ja kommentoi PR:ää. Worktree, jota ei voi synkata, pidätetään `worktree_diverged`-syyllä
    mitään pushaamatta. Molemmat kuluttavat kierroksen, ja lokirivin luokka on `huomio`.
  - **Kierroskatto.** Kierroksia on PR:ää kohden enintään `RUN_ISSUES_SUPERVISE_FIX_ROUNDS`
    (oletus 3). Laskuri on PR:n, ei headin, koska epicin #501 ajossa jokainen uusi head toi uuden
    löydöksen. Kun katto on täynnä ja PR pidätetään taas, lokiin kirjataan kerran PR:ää kohden
    `valvonta_korjauskatto_taynna` (`huomio`, josta #509 ilmoittaa), ja `needs-human` jää.
  - **Toisto.** Valvontatilan `done`-avain `korjaa_pidatetty_pr|<repo>#<n>|pr<P>|<head>` estää
    saman headin toisen kierroksen, ja run-dirin merkki kattaa kesken kaatuneen kierroksen.
    Ohimenevä virhe (lukko, luku, fetch) kirjataan kerran ja yritetään seuraavalla tikillä.
  - **Kirjaus.** Jokainen kierros on lokissa `valvonta_korjaa_pidatetty_pr` kentin
    `tiedot.peruttavuus`, `kierros`, `katto`, `syy`, `vanha_head` ja `uusi_head` (tai `tulos` ja
    `selitys`), ja #510:n raportti laskee kierrokset peruttaviin toimiin. Katon rivillä ei ole
    peruttavuutta, koska se ei ole toimi.
  - **Kustannus.** Kierros ajetaan pollerin tikin lopussa synkronisesti aikarajan alla (pisin
    `PR_WATCH_*_FIX_TIMEOUT`/`PR_WATCH_CI_REPAIR_TIMEOUT` + 300 s), joten korjaus viivästyttää
    seuraavaa tikkiä. Katto rajaa viiveen PR:ää kohden, ja **tikkiä kohden ajetaan enintään yksi
    kierros** kaikkien valvottujen epicien yli: muut pidätetyt PR:t odottavat seuraavaa tikkiä
    kirjaamatta mitään, joten yksi tikki viivästyy enintään yhden kierroksen aikarajan verran.
    Kierros, joka ei löytänyt korjattavaa (pelkkä luku), ei kuluta tikin kierrosta. Pidätys, jonka GitHub-luku hylkää (esim. ihminen
    pushasi uuden headin mutta jätti labelin), maksaa yhden PR-luvun tikissä, kunnes PR-vahti
    pidättää sen uudelleen tai label poistetaan.
  - **Rajaus.** Valvomaton epic ja tavallinen issue eivät saa tätä korjausta: niillä runnerin
    oma yhden yrityksen korjaus säilyy ennallaan. Merge-porttien pidätysrajat ja katselmuksen
    sisältö eivät muutu. Raskaan polun diagnoosiportin pysähdys (`diagnosis_unconfirmed`) on ajon
    eikä PR:n pidätys, eikä kuulu tähän.
- **Lapsen PR katselmoidaan epicin tavoitetta vasten** (#512). Kun PR:n issue on valvotun
  epicin lapsi, PR-vahti ajaa koodikatselmuksen (merge-portti `review`) ajopolusta riippumatta.
  Katselmus saa epicin rungon ja sisarissueiden otsikot ja arvioi erikseen, toteuttaako muutos
  epicin tarkoitusta: lapsen kriteerit voivat täyttyä, vaikka epicin tavoite jää toteutumatta.
  PR-vahti etsii epicin (`issue_epic_of`: natiivi vanhempi, tai valvottu epic, jonka
  lapsijoukko `list_epic_children`in säännöllä sisältää issuen task-listalla) ja lukee kytkimen
  (`epic_supervise_is_supervised`,
  sama sääntö kuin yllä mutta kirjoittamatta lokiin) suoraan GitHubista merge-hetkellä, joten
  tämä ei vaadi `RUN_ISSUES_EPIC_LOG=1`:tä. Watchlistin repomerkinnän `sample_data_command`
  ajetaan PR:n headissa aikarajalla ennen katselmusta, ja sen tuloste liitetään katselmukseen.
  Komento ajetaan allowlist-ympäristössä (`env -i`, väliaikainen `HOME` ja gh-asetushakemisto,
  lisäksi vain merkinnän `sample_data_env` nimeämät muuttujat), ja tuloste upotetaan aidan
  sisään, jota tuloste ei voi sulkea (`lib/prompt-fence.sh`).
  Epäonnistunut ajo on deterministinen `high`-löydös. Tavoitetta tai esimerkkidataa koskeva
  pidätys kirjataan epicin lokiin kerran per head: `tavoite_pidatetty`, luokka `huomio`.
  Asetukset: `docs/env-reference.md`, `PR_WATCH_SAMPLE_DATA_*`.
- **Valvomaton epic on ennallaan.** Ilman labelia valvonta ei lue mitään, ei kirjoita tiedostoa
  eikä tee kutsuja, ja lokin tila on tavu tavulta sama kuin ilman valvontaa
  (`tests/test-epic-supervise.sh`).
- **Ikkuna sessioon (`/issue-runner:watch-epic`, `watch-epic.sh`, #511).** Valvonta ei tarvitse
  sessiota; ikkuna antaa ihmiselle näkymän ja kiinnioton. `--enable` lisää labelin käyttäjän
  omalla `gh`-tunnuksella (ei App-reititystä), jotta luottamustarkistus hyväksyy sen. Ikkuna lukee
  tilatiedoston nimetyt kentät ja lokin `epic-log.sh --since`-luvulla session lukukohdasta, joka
  tallennetaan epiciä kohden tiedostoon `$XDG_STATE_HOME/run-issues/watch-epic/` (vain kasvaa,
  `mktemp` + `mv -f`). Lokihakemistoon ikkuna ei kirjoita, joten useampi samanaikainen ikkuna
  on sallittu **saman koneen sisällä**. Toisella koneella `--enable` ja pollerin toimet kuuluvat yhä sille koneelle,
  jonka watchlist valvoo repoa (ks. Lukko yllä).

### 4.6 Ilmoitukset huomiota vaativista tapahtumista (`lib/epic-notify.sh`, #509)

Epicin tapahtumaloki (#504, `RUN_ISSUES_EPIC_LOG=1`) kirjaa, mikä vaatii ihmistä, mutta ei vie
sitä kenellekään. Ilmoituskuluttaja tekee sen: kun koneen `poller.env` nimeää komennon
`RUN_ISSUES_EPIC_NOTIFY_CMD`, poller ajaa sen tapahtumalokin jälkeen jokaisella tikillä.

- **Mitä lähtee.** Jokainen uusi `huomio`-luokan tapahtuma, kirjoittajasta riippumatta (poller,
  `epic-review.sh`, tulevat kirjoittajat), sekä **yksi** loppuilmoitus. Valinta tehdään
  luokasta, joten uusi `huomio`-laji kulkee läpi ilman muutosta.
- **Mikä on epicin loppu (#544, #546).** Loppu riippuu siitä, kuka epicin sulkee. Kun epicin
  sulkee ihminen (valvomaton epic ja automaattinen sulku pois, `RUN_ISSUES_EPIC_AUTO_CLOSE=0`),
  loppu on `epic_valmis` (kaikki lapset kiinni). Kun sen sulkee valvonta hyväksytyn
  loppukatselmuksen jälkeen tai runnerin automaattinen sulku (oletus), loppu on sulku:
  `valvonta_sulje_epic`, `epic_automaattisulku` tai lokin tilatiedoston `absent: true` (epic
  todettu suljetuksi tai labelittomaksi). Silloin `epic_valmis` ei lähetä mitään, koska
  katselmuksen löydökset muuttuvat sen jälkeen uusiksi lapsiksi; löydökset ja jatkoissue kertovat
  itsestään `huomio`na. Sulku päättää kummankin tyypin epicin, ja `final_sent` pitää
  loppuilmoituksia tasan yhden. Sääntö on yksi funktio, `epic_ends_on_close` (`lib/epic-log.sh`):
  valvottu (`epic_is_supervised`: valvontatiedosto on olemassa, mikä säilyy labelin poistuttua)
  tai automaattinen sulku päällä (`epic_auto_close_env_enabled`, sama asetuksen luenta kuin
  sulkusäännöllä). `epic-keep-open`-labelin epic päättyy automaattisen sulun ollessa päällä
  sulkuunsa, koska label ei näy lokissa eikä ilmoittaja kutsu gh:ta. Raportin jonotus (§4.7)
  käyttää `epic_is_supervised`-ehtoa: raportti kirjoitetaan vain valvotusta epicistä.
- **Mitä komento saa.** Yhden JSON-olion stdinissä: epic, tapahtuma, mitä ihmiseltä tarvitaan ja
  suora linkki (lapsen issue, PR tai epic). Vastaus annetaan GitHubissa, kuten ajon kysymykseen
  nytkin; uutta vastauskanavaa ei ole. Kanava on konfiguraatiota, ei paketin sisältöä.
- **Idempotenssi.** Epickohtainen kursori siirtyy vasta, kun komento palautti 0. Epäonnistunut
  tai aikakatkaistu lähetys yritetään seuraavalla tikillä. Jos prosessi kuolee onnistuneen
  lähetyksen ja kursorin tallennuksen välissä, yksi ilmoitus voi toistua: `ilmoitus_id` on
  vakaa, joten komento voi poistaa tuplan.
- **Lähtötaso.** Ensimmäistä asetettua tikkiä vanhempia tapahtumia ei lähetetä, eikä jo
  suljetuksi todetusta epicistä lähde loppuilmoitusta.
- **Rajat.** Jokainen lähetys `RUN_ISSUES_EPIC_NOTIFY_TIMEOUT`-rajalla (oletus 30 s), enintään 20
  lähetystä tikissä. Ilman GNU `timeout`-binääriä mitään ei lähetetä.
- **Näkyvyys.** `status.sh`:n `runner.epic_notify` kertoo, onko komento asetettu, montako
  ilmoitusta odottaa ja viimeisimmän virheen syyn. Arvo `null` = tapahtumaloki pois.
- **Rajaus.** Ilmoitukset koskevat jokaista epiciä, jonka lokia poller kirjoittaa. Kerran
  päivässä lähtevään koosteeseen (`status-digest.sh`) ei kosketa.

### 4.7 Valvontaraportti (#510)

Kun valvottu epic sulkeutuu, poller kirjoittaa epicille yhden kommentin, josta näkee, kulkiko
epic läpi ilman ihmistä (`lib/epic-report.sh`). Raportti ei päätä eikä käynnistä mitään.

- **Laukaisu on tila, ei teko.** Epic saa raportin, kun GitHub vahvistaa sen tilaksi `CLOSED` ja
  sillä on valvontatila (`<…>.supervise.json`, säilyy labelin poiston jälkeen). Ihmisen,
  valvonnan ja GitHubin itsensä sulkema epic raportoidaan samoin. Pelkkä `epic`-labelin poisto
  ei ole sulku, eikä valvomaton epic saa raporttia.
- **Mittarit.** Kokonaiskesto ensimmäisestä poiminnasta sulkuun. Jokaisen PR:n odotus
  mergevalmiista mergeen: loki kirjaa mergevalmiuden alun tapahtumana `pr_mergevalmis`, ja
  raportti parittaa sen `pr_mergetty`-tapahtuman kanssa pollerin kierroksen tarkkuudella.
  Ihmisen väliintulot: vastaukset tarkennuskysymyksiin, käsin tehdyt sulut ja labelimuutokset
  ensimmäisestä poiminnasta lähtien. Automaattiset toimet peruttavuusluokittain lokin
  `tiedot.peruttavuus`-kentästä: raportti tuntee täsmälleen toimitaulukon luokat
  (`epic_supervise_classes`), näyttää jokaisen myös nollana eikä laske taulukon ulkopuolista
  luokkaa. Rivi, jonka laji päättyy `_epaonnistui`, lasketaan erikseen epäonnistuneeksi. Runnerin poikkeamat (`runnerin_poikkeama`).
- **Kuka on ihminen.** Tekijän luokittelee sama sääntö kuin valvonnan kytkimen
  (`_epic_supervise_actor_verdict`): kirjoitusoikeus ja ei botti. Runnerin omat kirjoitukset
  eivät ole väliintuloja: claim-label, lisätty `needs-human`, commitin tai PR:n sulku ja
  valvonnan lokiin kirjaama sulku jätetään pois. **Rajoitus:** henkilökohtaisen tilin tilassa
  runner kirjoittaa ihmisen tunnuksella, joten muut runnerin kirjoitukset lasketaan
  väliintuloiksi. App-tilassa erottelu on tarkka.
- **Kerran ja fail-closed.** Marker `<!-- run-issues:epic-report -->` epicin kommenteissa
  tarkoittaa, että raportti on jo kirjoitettu. Kommenttien, tapahtumien tai lokin lukuvirhe ei
  kirjoita mitään, ja seuraava tikki yrittää uudelleen. Tekijä, jonka oikeutta ei voi lukea,
  lykkää raporttia, kunnes lykkäyksiä on kertynyt `EPIC_REPORT_MAX_DEFERS`; sen jälkeen raportti
  julkaistaan ja tunnistamattomat toimet lasketaan erikseen.
- **Poikkeamaissuet.** Kun `RUN_ISSUES_RUNNER_DEFECT_REPO` on asetettu, jokaisesta
  poikkeamasta tehdään issue siihen repoon `runner-anomaly`-labelilla. Sormenjälki on laji ja
  viesti ilman numeroita, joten sama poikkeama toisessa lapsessa tai epicissä on sama issue.
  Issue ei saa koskaan poimintalabelia.

## 5. `/issue-runner:run-epic`-komennon UX

### 5.1 Syöte

`/issue-runner:run-epic <epic-issue-numero> [--stop] [--dry-run] [--repo <path>] [--remote <name>]`

- **`<epic-issue-numero>`** (pakollinen): epic-issuen numero. Komento resolvoi repon
  nykyhakemistosta tai `--repo`:sta, kuten `/issue-runner:run-issue`.
- **`--dry-run`**: tulostaa suunnitelman (mitkä lapset, mikä ajojärjestys, mitä labeleita
  lisättäisiin) kirjoittamatta mitään.
- **`--stop`**: keskeytys (§4.3).

### 5.2 Validointi

Komento validoi **ennen** kuin se koskee mihinkään:

1. **Onko issue epic?** `epic`-label läsnä. Jos ei, komento voi (avoin päätös I) joko
   kieltäytyä tai lisätä `epic`-labelin.
2. **Onko rakenne kanoninen?** ≥1 natiivi sub-issue **tai** (fallback) task-lista, jossa ≥1
   avoin `- [ ] … #N` -rivi. Jos molemmat tyhjiä → virhe (§7: epic ilman alaissueita).
3. **Ovatko riippuvuudet asyklisiä?** Alaissueiden `blocked_by`-graafi ei saa sisältää sykliä
   (§7: syklinen graafi). Validointi rakentaa graafin (`count_open_blockers` / suora
   `blocked_by`-luku per lapsi) ja tarkistaa syklittömyyden ennen ajoa.
4. **Ovatko alaissuet ajokelpoisia?** Cross-repo-lapsi on **tuettu (#92):** se ei kaada epiciä
   eikä jää ajon ulkopuolelle, vaan käsitellään omassa repossaan. `/issue-runner:run-epic` raportoi lapset
   repoittain ja varoittaa erikseen lapsista, joiden repo ei ole tämän koneen watchlistissä
   (labelit lisätään, mutta mikään paikallinen poller ei aja niitä).
5. **Onko jollain lapsella jo elävä ajo?** Ei virhe — propagointi on idempotentti ja poller
   hoitaa (§7).

> **Päätös I — lisääkö `/issue-runner:run-epic` puuttuvan `epic`-labelin?** — **Ratkaistu (#82):** kyllä,
> `run-epic.sh` lisää `epic`-labelin idempotentisti jos puuttuu (`--dry-run` ei lisää). Näin
> komento myös **muuntaa** kokoavan issuen epiciksi. Alkuperäinen harkinta:
> **Suositus: lisää se** (idempotentisti), koska komennon nimi ilmaisee jo aikomuksen "aja tämä
> epicinä". Tämä tekee komennosta myös tavan **muuntaa** tavallinen kokoava issue epiciksi
> yhdellä komennolla. `--dry-run` ei lisää.

### 5.3 Mitä komento tekee

> **Päätös J — käynnistääkö komento ajon vai pelkkä labelointi?** — **Ratkaistu (#82):** (i)
> oletuksena, (ii) lipulla `--start-now`. `run-epic.sh` propagoi labelit ja jättää ajon
> pollerille; `--start-now` käynnistää ensimmäisen ajokelpoisen lapsen heti. Alkuperäinen
> harkinta:
> Vaihtoehdot: (i) **pelkkä labelointi** — komento lisää `epic`-labelin (tarvittaessa) ja
> propagoi `auto-run`in avoimille lapsille, sitten jättää ajon **pollerin varaan**; (ii)
> **labelointi + ensimmäisen ajokelpoisen käynnistys** — komento tekee saman ja lisäksi
> käynnistää heti ensimmäisen estämättömän lapsen (`/issue-runner:run-issue #<lapsi>`), jotta ajo alkaa
> odottamatta seuraavaa pollertikkiä.
> **Suositus: (i) oletuksena, (ii) lipulla `--start-now`.** Perustelu: labelointi + poller on
> **minimimuutos** ja nojaa täysin olemassa olevaan koneistoon — komennon ei tarvitse tietää
> orkestraattorin sisäisistä tiloista. Poller poimii ketjun seuraavalla tikillä. Koneella,
> jolla poller ei ole aktiivinen (esim. kertakäyttö ilman LaunchAgentia), `--start-now` antaa
> synkronisen käynnistyksen. Näin komento on hyödyllinen molemmissa käyttötavoissa ilman että
> oletus monimutkaistuu.

**Oletuspolku (i):**
1. Validoi (§5.2).
2. Lisää `epic`-label epicille jos puuttuu (avoin päätös I).
3. Propagoi ajolabelit (`auto-run` + watchlistin vaatimat, §3.3) epicin avoimille lapsille
   idempotentisti.
4. Raportoi (§5.4).

### 5.4 Raportointi

Komento tulostaa (ja `--dry-run` vain tulostaa, ei kirjoita):

- Epicin numero ja otsikko.
- Lapsijoukko: montako natiivia sub-issuea vs. task-lista-fallback, montako avointa/suljettua.
- Ajojärjestys: `blocked_by`-graafista johdettu topologinen järjestys (mikä ajaa heti, mikä
  odottaa mitä).
- Propagointi: mille lapsille `auto-run` lisättiin (ja mille se oli jo), mitkä ohitettiin
  (`wip`, suljettu).
- Ajojärjestys **repoittain ryhmiteltynä** (#92): cross-repo-epicin lapset listataan kunkin
  `owner/repo`n alla.
- Varoitukset: lapset joiden repo ei ole tämän koneen watchlistissä (#92: labelit lisätään,
  mutta mikään paikallinen poller ei aja niitä), mahdollinen syklihavainto (joka estää ajon, §7).

---

## 6. Suhde olemassa olevaan — muutoskohdat tiedosto/funktio-tasolla

**Johtoajatus toistettuna:** orkestrointi nojaa jo olemassa olevaan riippuvuusajoon.
Alla erottelu: mikä **riittää sellaisenaan** ja mihin tarvitaan **muutos**.

### 6.1 Riittää sellaisenaan (ei muutosta)

| Koneisto | Miksi riittää |
|---|---|
| **S2b-esto-portti** (`lib/issue.sh:count_open_blockers`, `orchestrate.sh:718`) | Ajaa alaissuet oikeassa järjestyksessä `blocked_by`-graafin varassa. Epic-ketju on täsmälleen se, mille S2b on rakennettu. |
| **Poiminta-ajo** (`pick_oldest_candidate`, pollerin delegoima) | Poimii propagoidut lapset normaalisti. Ainoa muutos on epicin **poissulku** (6.2), ei uusi poimintapolku lapsille. |
| **Lukot** (`lib/locking.sh`) | Issue-kohtaisia; lapsiajot lukkiutuvat itsenäisesti. Epic ei tarvitse omaa lukkoa (se ei aja). |
| **PR-vahti** (`pr-watch.sh`, `pr-watch-poller.sh`) | Kunkin lapsen PR mergetään itsenäisesti. Epic-ketjun merge-järjestys seuraa `blocked_by`sta: estävän lapsen PR mergetään ennen kuin estetty lapsi vapautuu poimintaan. |
| **Terminaalisen eston merkintä** (`_add_needs_human_label`, CLAUDE.md §4) | Antaa jumittuneelle lapselle jo `needs-human`-labelin; epic-merkintä (4.2) *lukee* tämän, ei korvaa. |
| **`stop-run.sh` / `lib/run-terminate.sh`** | Keskeytyksen (4.3) elävien ajojen pysäytys delegoidaan tänne monistamatta. |

### 6.2 Tarvitsee muutoksen

> **Toteutustila.** M1–M5 ja M7 toteutettiin **#81:ssä**, M6 **#82:ssa** (keskeytys `--stop`
> täydennettiin **#90:ssä**), ja M8 on suurelta
> osin tehty (README + CLAUDE.md + tämä statuspäivitys). Kunkin kohdan alla kerrotaan, mihin se
> päätyi. Alkuperäinen "tehdään näin" -kuvaus on säilytetty; toteutus seurasi sitä ellei toisin
> mainita.

**M1 — Epicin poissulku poiminnasta (pakollinen, §2:n löydös).** — **TOTEUTETTU (#81):**
`-label:epic` lisätty poimintakyselyyn.
- `lib/issue.sh:pick_oldest_candidate` (ent. `pick_oldest_unassigned`): lisää `-label:epic`
  hakumerkkijonoon. **#99 konvergoi kahden haun duplikaation:** `poller.sh` delegoi nyt tälle
  funktiolle eikä toista hakua, joten "pidä kaksi hakua synkassa" -huoli poistui rakenteellisesti
  (edellä ehdotettu jaetuksi vakioksi nostaminen toteutui delegointina). Vartija:
  `tests/test-issue-pick.sh` varmistaa ettei `poller.sh`:ssa ole enää omaa poimintaa.
  **#133 siirsi kyselyn REST:iin:** `epic`- ja `auto-claimed`-poissulku ei ole enää
  hakukvalifikaattori vaan paikallinen jq-jäsenyystesti (joka epäonnistuu umpeen, toisin kuin
  `-label:`), joten testi ei enää pinnaa hakumerkkijonoa vaan ajaa oikean suodattimen
  fixture-JSONia vasten ja todistaa jokaisen poissulkuehdon erikseen.

**M2 — (Päätös B) Autoritatiivinen epic-portti claimia ennen.** — **TOTEUTETTU (#81):**
S2c EpicCheck -portti, `lib/issue.sh:is_epic`, exit 12, `blocked/is_epic_not_runnable`
(tai `epic_check_failed`), ei `needs-human`-labelia.
- `orchestrate.sh`: uusi portti S2b:n viereen (lukon jälkeen, claimia ennen), joka lukee issuen
  labelit / `sub_issues_summary`n ja perääntyy jos issue on epic. Uusi finalisointisyy esim.
  `blocked/is_epic_not_runnable`, uusi exit-koodi (jatkaa orkestraattorin koodiavaruutta, §5
  CLAUDE.md). Ei `needs-human`-labelia (kuten S2b:n claimia edeltävät portit, CLAUDE.md §4).
- `lib/issue.sh`: uusi `is_epic <repo> <N> [<owner/repo>]` (label-luku, fail-closed samaan
  tapaan kuin `count_open_blockers`).

**M3 — Lapsijoukon resolvointi (jaettu, §1.3).** — **TOTEUTETTU AJOPUOLELLA (#81), NÄKYMÄPUOLI
AVOIN (#91).**
- `lib/issue.sh`: uusi `list_epic_children <repo> <N> [<owner/repo>]` — lukee natiivit
  `GET …/issues/{N}/sub_issues`; jos tyhjä, jäsentää rungon task-listan (`- [ ] … #N`).
  Palauttaa lapsi-issuenumerot + tilan. **Toteutunut poikkeama:** funktion piti palvella ajoa
  **ja** Ohjaamon näkymää (hyväksyntäkriteeri 4), mutta tällä hetkellä sitä käyttää vain
  ajopuoli (`run-epic.sh`, `lib/epic.sh`); Ohjaamon rollup (`lib/status-github.sh`, #79)
  resolvoi lapset omilla funktioillaan. Näkymän kokoaminen samaan funktioon on **#91** (§1.3).

**M4 — Ajolabelien propagointi (§3).** — **TOTEUTETTU (#81):** sijainti `lib/epic.sh`.
- `lib/epic.sh:propagate_run_labels` — iteroi avoimet lapset, lisää puuttuvat ajolabelit
  idempotentisti `labels_add`illa. Ohittaa `wip`- ja suljetut lapset. Propagoinnin yksi jaettu
  primitiivi `_epic_propagate_child` palvelee sekä `epic_process_one`ia (poller) että
  `propagate_run_labels`ia (`/issue-runner:run-epic`) — ei kahta toteutusta (#82 AC4).

**M5 — Pollerin epic-skannaus (§3.2, päätös C).** — **TOTEUTETTU (#81):**
- `poller.sh`: `scan_epics`-vaihe ennen normaalia poimintaa — hakee `is:open label:epic`
  (+ watchlistin labelit, `lib/epic.sh:epic_list_open`), kutsuu `epic_process_one`in kullekin
  (best-effort, aina rc 0), ja emittoi epic-merkinnän (4.2) jumittuneista lapsista. Sijoitus
  poiminnan eteen, jotta juuri propagoitu lapsi on poimittavissa samalla tikillä. Host-portti ja
  watchlist-resolvointi kuten muillakin poller-vaiheilla (`lib/poller-config.sh`).

**M6 — `/issue-runner:run-epic`-komento (§5).** — **TOTEUTETTU (#82), täydennetty (#90):** komento **ja**
ohut skripti; keskeytys `--stop` tuli #90:ssä.
- `commands/issue-runner/run-epic.md` (slash-komento, Claude Code lukee sen suoraan) **ja** `run-epic.sh`
  repo-juuressa, koska komento tarvitsi ei-triviaalia bash-logiikkaa (syklintarkistus Kahnin
  algoritmilla bash 3.2:ssa ilman assosiatiivisia taulukoita, topologinen järjestys) —
  symmetrinen `stop-run.sh`:n kanssa. Validointi suunnittele–sovella-jaolla, delegoi propagoinnin
  jaettuun `propagate_run_labels`iin (M4). `--dry-run`, `--start-now`; keskeytys `--stop` jäi
  #82:ssa tietoisesti pois ja toteutettiin **#90:ssä** (päätös H) samalla
  plan-then-apply-jaolla, delegoiden elävien ajojen pysäytyksen `stop-run.sh`:lle.
- Asennus: `install.sh` linkittää `commands/issue-runner/*.md` jo globilla, joten komento tuli asennukseen
  pelkällä nimeämisellä (CLAUDE.md §3). Juuren skripti näkyy automaattisesti litteässä juuressa
  (CLAUDE.md §2).

**M7 — Epicin näkyvä merkintä (§4.2, päätös G).** — **TOTEUTETTU (#81):**
- Osa M5:tä: kommentti epic-issuelle jumittuneesta lapsesta (`lib/epic.sh:_epic_escalate_child`,
  per-child piilomarker) + kevyt `epic-attention`-label. Idempotenssi #65:n
  `pr_last_decision`-hengessä (kertaluonteinen per lapsi). Lisäksi valmiuden merkintä
  (`_epic_announce_complete`: yhteenvetokommentti + `epic-complete`-label, päätös F).

**M8 — Dokumentaatio.** — **TOTEUTETTU (#82) + statuspäivitys (#93) + keskeytys (#90):**
- `README.md`: alaluku "Epicit — usean issuen ketjun ajaminen `auto-run`illa" ihmiselle (#82).
- `CLAUDE.md`: epic-koneisto kuvattu §4:ssä ja §7:ssä; viittaus tähän dokumenttiin.
- Uudet exit-koodit (12 orkestraattori; `run-epic.sh`-avaruus) ja labelit CLAUDE.md §4/§6:ssa.
- **#93:** dokumentin statuspäivitys — suunnitelmasta toteutustilan kuvaukseksi.
- **#90:** `--stop` dokumentoitu README §6.5:ssä, `commands/issue-runner/run-epic.md`:ssä ja CLAUDE.md §6:n
  `run-epic.sh`-exit-koodeissa; §4.3 ja päätös H merkitty ratkaistuiksi.

### 6.3 Muutosten kokoluokka

M1 ja M2 olivat **pakollisia ennakkoehtoja** (ilman niitä epic+auto-run olisi ollut haitallinen,
§2). M3–M7 olivat varsinainen epic-automaatio. Kaikki nojasivat olemassa oleviin abstraktioihin;
mitään ydinkoneistoa (S2b, lukot, PR-vahti) ei kirjoitettu uusiksi. Tämä oli issuen tavoittelema
minimimuutos, ja se toteutui suunnitellusti (#81 M1–M5 + M7, #82 M6).

---

## 7. Virhetilanteet

| Tilanne | Käytös |
|---|---|
| **Syklinen riippuvuusgraafi** (A `blocked_by` B, B `blocked_by` A) | `/issue-runner:run-epic`-validointi (§5.2) havaitsee syklin topologisessa järjestyksessä ja **kieltäytyy ajamasta**, nimeten sykliin osallistuvat issuet. Ilman `/issue-runner:run-epic`iä (pelkkä poller) sykli ei kaada mitään, mutta jokainen sykliin kuuluva lapsi on ikuisesti `blocked_by`-estetty (S2b pitää ne poiminnan ulkopuolella), joten ketju vain pysähtyy hiljaa — siksi `/issue-runner:run-epic`-validointi on ainoa paikka, joka **havaitsee** syklin aktiivisesti. Suositus: epic-merkintä (4.2) nostaa myös "N lasta ikuisesti estettynä" -tilan näkyviin. |
| **Alaissue toisessa repossa** | **Tuettu (#92).** `list_epic_children` (M3) säilyttää lapsen oman `owner/repo`n; propagointi, eskalaatio, valmius ja S2b-esto käsittelevät sen omassa repossaan, ja `/issue-runner:run-epic`-raportti (§5.4) ryhmittelee lapset repoittain. Valmius edellyttää **kaikkien** lasten sulkeutumista repoista riippumatta. Lapsi ajetaan omassa repossaan omana ajonaan ja PR:nään (ei cross-repo-worktreetä/PR:ää — Scope-out). Jos lapsen repo ei ole tämän koneen watchlistissä, raportti varoittaa: labelit lisätään, mutta mikään paikallinen poller ei aja sitä. |
| **Epic ilman alaissueita** | `list_epic_children` palauttaa tyhjän (ei natiiveja, ei fallback-rivejä). `/issue-runner:run-epic`-validointi (§5.2.2) **kieltäytyy** — ei propagoitavaa. Poller-skannaus (M5) ohittaa hiljaa (ei lapsia = ei työtä), ei kaada tikkiä. Epicin poissulku poiminnasta (M1) on silti voimassa, joten tyhjä epic ei koskaan aja vahingossa. |
| **Alaissue jolla on jo elävä ajo** | Ei virhe. Propagointi (M4) on idempotentti: jos lapsella on jo `auto-run` ja elävä ajo, mitään ei tehdä (label on jo, poller ei poimi assignattuja, README 6.4). `/issue-runner:run-epic`-raportti mainitsee "N lasta jo ajossa". |
| **Epicin alaissueen manuaalinen sulkeminen kesken ajon** | Suljettu lapsi tippuu poiminnasta (`is:open`), ja sen mahdollinen elävä ajo jää orvoksi — poller havaitsee sen liveness-rajalla (`RUN_ISSUES_STALE_AFTER`) ja finalisoi `stalled_in_*` normaalisti. `blocked_by`-riippuvuudet: suljettu lapsi lakkaa estämästä siitä riippuvia (sulku = ei enää avoin estäjä), joten seuraavat lapset vapautuvat — mikä on oikea käytös, jos ihminen sulki lapsen "valmiina". Jos lapsi suljettiin **keskeneräisenä**, epic-merkintä (4.2) ei sitä huomaa; se on ihmisen tietoinen toimenpide, jonka semantiikka on "tämä on hoidettu". |
| **Epic-runko + task-lista + natiivit ristiriidassa** | Natiivi voittaa aina (§1.2 sääntö 1): jos natiiveja lapsia on, task-listaa ei lueta lainkaan, joten ristiriita on rakenteellisesti mahdoton. |
| **`epic`-label lisätty mutta hakuindeksi laahaa** | M1:n `-label:epic` nojaa hakuindeksiin; M2:n autoritatiivinen portti (jos toteutetaan, avoin päätös B) pyydystää epicin claimia ennen, vaikka indeksi laahaisi — sama fail-closed-suoja kuin S2b:llä. |

---

## Avoimet päätökset — yhteenveto

**Kaikki kymmenen on ratkaistu koodissa** (#81, #82, #90). Ratkaisusarake nimeää kunkin
toteutuskohdan tiedosto/funktio-tasolla. Suositus-sarake on
säilytetty osoittamaan, että toteutus seurasi (tai poikkesi) alkuperäisestä suosituksesta —
perustelut ovat laatikoissa yllä. Ristiriitatilanteessa **koodi (ja CLAUDE.md §13) voittaa**.

| # | Kysymys | Alkuperäinen suositus | Ratkaisu (toteutuskohta / avoin) |
|---|---|---|---|
| A | Kirjoittaako task-lista-fallback natiivit lapset? | Ei — fallback on vain lukusääntö | **Ratkaistu (#81):** fallback on vain lukusääntö → `lib/issue.sh:list_epic_children` (natiivit `sub_issues` kanoninen, task-lista fallback vain kun natiiveja on nolla; ei kirjoita natiiveja) |
| B | Autoritatiivinen epic-portti claimia ennen? | Kyllä, kevyt label-luku S2b:n mallilla | **Ratkaistu (#81):** S2c EpicCheck lukon jälkeen, claimia ennen → `orchestrate.sh` + `lib/issue.sh:is_epic`, fail-closed, **exit 12**, ei `needs-human`-labelia |
| C | Propagoinnin ajankohta? | Poller ylläpitää joka tikki, `/issue-runner:run-epic` tekee ensilisäyksen | **Ratkaistu (#81/#82):** pollerin `scan_epics`-vaihe joka tikki ennen poimintaa (`lib/epic.sh:epic_process_one`); `/issue-runner:run-epic` tekee ensilisäyksen (`run-epic.sh`). Molemmat kutsuvat samaa `propagate_run_labels`ia |
| D | Voiko lapsen jättää ajon ulkopuolelle? | Kyllä, olemassa olevalla `wip`illä (ei uutta labelia) | **Ratkaistu (#81):** olemassa oleva `wip` → `scan_epics` ohittaa `wip`-lapset propagoinnissa, poiminta ei poimi `wip`-issueita. Ei uutta opt-out-labelia |
| E | Mitkä labelit propagoituvat? | Watchlistin repolle vaatima joukko | **Ratkaistu (#81):** watchlistin ajolabelit (`auto-run` + repon vaatimat) → `lib/epic.sh:propagate_run_labels` |
| F | Kuka sulkee valmiin epicin? | Ihminen oletuksena; GitHubin auto-close jos konfiguroitu | **Ratkaistu (#81):** runner ei sulje — merkitsee valmiuden (yhteenvetokommentti + `epic-complete`-label, `lib/epic.sh:_epic_announce_complete`); ihminen sulkee, GitHubin natiivi auto-close voittaa jos konfiguroitu. Poikkeus: valvottu epic (§4.5, #505) |
| G | Epic-merkinnän muoto jumittuneesta lapsesta? | Kommentti + suodatettava `epic-attention`-label | **Ratkaistu (#81):** kommentti (per-child piilomarker, kertaluonteinen) + `epic-attention`-label → `lib/epic.sh:_epic_escalate_child` |
| H | Keskeytyskomennon muoto? | `/issue-runner:run-epic <N> --stop`, delegoi `stop-run.sh`:lle | **Ratkaistu (#90):** `/issue-runner:run-epic <N> --stop` osana samaa komentoa, plan-then-apply-jaolla → `run-epic.sh`; elävien ajojen pysäytys delegoidaan `stop-run.sh`:lle, osittainen onnistuminen (vieras kone / terminaalitila) erottuu **exit-koodilla 6** |
| I | Lisääkö `/issue-runner:run-epic` puuttuvan `epic`-labelin? | Kyllä, idempotentisti | **Ratkaistu (#82):** `run-epic.sh` lisää `epic`-labelin idempotentisti jos puuttuu (`--dry-run` ei lisää) |
| J | Käynnistääkö komento ajon vai pelkkä labelointi? | Labelointi + poller oletuksena, `--start-now` synkroniseen | **Ratkaistu (#82):** oletus labelointi + poller; `--start-now` käynnistää ensimmäisen ajokelpoisen lapsen heti (`run-epic.sh`) |
