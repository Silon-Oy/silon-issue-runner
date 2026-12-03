---
argument-hint: [#N] [--dry-run] [--start-now] [--stop]
description: Käynnistä koko epic yhdellä komennolla — validoi rakenteen, propagoi ajolabelit alaissueille ja raportoi ketjun tilan. --stop keskeyttää.
---

# /issue-runner:run-epic

Käynnistää **epic-issuen** ajon: validoi epicin rakenteen, propagoi ajolabelit (`auto-run`) sen
avoimille alaissueille, ja poller ajaa ketjun normaalisti `blocked_by`-järjestyksessä. Tämä on
eksplisiittinen käynnistyspinta sille, minkä poller muutenkin tekee joka tikki (ks.
[`docs/epic-orchestration.md`](../../docs/epic-orchestration.md)) — komennolla ketju lähtee heti,
odottamatta seuraavaa tikkiä, ja epicin rakenne tarkistetaan ennen mitään kirjoitusta.

Epic on GitHub-issue jolla on **`epic`-label**; sen alaissueet liitetään GitHubin natiivilla
**sub-issue**-toiminnolla (vanhoissa epiceissä rungon task-lista `- [ ] Otsikko #123` toimii
varamuotona). Epic **ei koskaan itse aja** — sen "toteutus" on alaissueiden toteutus.

## 1. Aja komento

Käytä **nykyistä työhakemistoa kohdereposijaintina** (`pwd`). Poimi käyttäjän antama epic-numero
argumentista `#N`.

```bash
REPO_ROOT=$(pwd)
EPIC="<n>"        # käyttäjän antama epic-issuen numero, esim. 101

set +e
"$HOME/.claude/scripts/run-issues/run-epic.sh" "$EPIC" --repo "$REPO_ROOT"
RC=$?
set -e
echo "RUN_EPIC_EXIT=$RC"
```

Liput:

- `--dry-run` — tulostaa saman raportin (mitä labeloitaisiin, mikä ajaa ensin, mitkä ovat
  estettyjä ja minkä takana, ketjun pituus, **lapset repoittain ryhmiteltynä**) **kirjoittamatta
  mitään**. Aja tämä ensin, jos haluat nähdä suunnitelman.
- `--start-now` — labeloinnin jälkeen käynnistää heti ensimmäisen ajokelpoisen alaissueen
  (`orchestrate.sh`) odottamatta pollerin tikkiä. Hyödyllinen koneella, jolla poller ei aja.
- `--stop` — **keskeyttää** epicin: pysäyttää elävät lapsiajot (delegoi `stop-run.sh`:lle) ja
  poistaa ajolabelit **ensin epiciltä, sitten avoimilta lapsilta**. Ei yhteensopiva
  `--start-now`n kanssa (käyttövirhe). Ks. alla oleva keskeytysosio.
- `--remote <nimi>` / `--labels <csv>` — monirepo- ja monilabel-tapauksiin (oletus `origin`,
  `auto-run`).

## 2. Toimi exit-koodin mukaan

Koodit 1/2/3/5 ovat yhteisiä molemmille moodeille; 4 on vain käynnistys, 6 vain `--stop`.

| RC | Mitä tarkoittaa | Mitä tee |
|---|---|---|
| 0 | Käynnistys: validoitu + propagoitu. `--stop`: epic kokonaan pysäytetty. (Tai `--dry-run` tulosti suunnitelman.) | Tulosta raportti. Käynnistyksessä kerro mikä alaissue ajaa ensin; keskeytyksessä kerro mitkä ajot pysäytettiin ja mitkä lapset vapautettiin. |
| 1 | Käyttövirhe (tuntematon lippu / puuttuva tai epäkelpo epic-numero / `--stop` yhdessä `--start-now`n kanssa) | Tulosta virheviesti. |
| 2 | Epic-issueta ei löytynyt tai se ei ole avoin | Kerro käyttäjälle — tarkista numero ja tila. |
| 3 | Epic ilman alaissueita | Kerro että epiciin pitää lisätä alaissueet (natiivit tai task-lista) ennen ajoa. |
| 4 | Käynnistys: syklinen `blocked_by`-graafi alaissueiden välillä | Tulosta virheviesti **sellaisenaan** — se nimeää sykliin osallistuvat issuet. Käyttäjän on purettava sykli. |
| 5 | Riippuvuusgraafia ei saatu luettua (fail-closed) | GitHub-lukuvirhe — yritä uudelleen tai tarkista `gh`-yhteys. |
| 6 | `--stop`: osittainen — epic vapautettiin mutta ≥1 elävää lapsiajoa ei voitu pysäyttää (vieras kone / terminaalitila ilman `--force`ia / moniselitteinen / delegoitu `stop-run.sh` epäonnistui) | Tulosta raportti **sellaisenaan** — se nimeää mikä lapsi jäi ja miksi. Pysäytä vieraan koneen ajo siellä; terminaalitilan ajon voi purkaa `stop-run.sh --force`illa jos todella halutaan. |

## Huomioita

- **Kirjoitukset tehdään vasta validoinnin jälkeen** (suunnittele–sovella, kuten `install.sh`):
  yksikin validointivirhe ⇒ nolla muutosta.
- Jos epiciltä puuttuu `epic`-label, komento **lisää sen** — komennolla voi siis muuntaa
  kokoavan issuen epiciksi (`--dry-run` ei lisää).
- **GitHub-tila on globaali**, joten labelointi toimii miltä koneelta tahansa; ketjun ajaa se
  kone, jonka poller pollaa repoa (host-portti). Jos tällä koneella ei ole polleria, käytä
  `--start-now`.
- Jätä yksittäinen alaissue ajon ulkopuolelle `wip`illä — älä poista siltä `auto-run`ia.
- **Cross-repo-alaissueet ovat tuettuja.** Alaissue voi olla toisessa repossa kuin epic-issue
  itse; komento propagoi labelit kunkin lapsen **omaan repoon** ja raportoi lapset **repoittain**.
  Jos jonkin lapsen repo ei ole tämän koneen watchlistissä, raportti varoittaa erikseen
  (`NOT RUN HERE`): labelit lisätään, mutta mikään paikallinen poller ei aja sitä — ketjun ajaa se
  kone, jonka watchlist kattaa kyseisen repon. Kerro tämä varoitus käyttäjälle sellaisenaan.

## 3. Keskeytys — `--stop`

`/issue-runner:run-epic #N --stop` keskeyttää käynnissä olevan epicin. Se on **symmetrinen** käynnistyksen
kanssa: sama suunnittele–sovella-jako (kaikki luokittelu ensin, mitään ei kirjoiteta ennen kuin
suunnitelma on koossa; `--dry-run` tulostaa saman suunnitelman kirjoittamatta) ja sama jaettu
lapsijoukon resolvointi. Keskeytys on kaksiosainen:

1. **Elävät lapsiajot** pysäytetään **delegoimalla** `stop-run.sh`:lle (turvakriittistä
   lopetuslogiikkaa ei monisteta). Vieraan koneen ajoa ei kosketa (host-portti), eikä
   terminaalitilan ajoa pakoteta — molemmat raportoidaan ja tekevät exitistä osittaisen (6).
2. **Jonossa olevat** vapautetaan poiminnasta poistamalla ajolabelit **ensin epiciltä, sitten
   avoimilta lapsilta** — toisin päin poller ehtisi propagoida labelit takaisin kesken
   operaation.

Raportti vastaa neljään kysymykseen: mitkä ajot pysäytettiin, mitkä lapset vapautettiin, mitkä
jäivät koskematta ja **miksi** (suljettu / vieras kone / `wip` / terminaalitila), ja jäikö jotain
kesken. Keskeytys **ei siivoa** worktreetä/haaraa/run-diriä — käytä `cleanup-run.sh`ia tai
`auto-clean`-labelia teardowniin. Uudelleenkäynnistys: `--stop` + myöhempi `/issue-runner:run-epic #N`.

```bash
set +e
"$HOME/.claude/scripts/run-issues/run-epic.sh" "$EPIC" --repo "$REPO_ROOT" --stop
RC=$?
set -e
echo "RUN_EPIC_EXIT=$RC"
```

## 4. Lapsen lisäys käynnissä olevaan epiciin

Kun katselmus tai ihminen on todennut, että epiciin tarvitaan uusi alaissue, se lisätään yhdellä
komennolla. Komento **ei päätä, mitä lisätään** — se tekee vain kirjoitukset. Neljä käsin tehtyä
tointa (issue, sub-issue-linkki, riippuvuus, seurannan päivitys) korvautuvat tällä:

```bash
set +e
"$HOME/.claude/scripts/run-issues/epic-add-child.sh" "$EPIC" --repo "$REPO_ROOT" \
  --title "<otsikko>" --body-file <runko.md> [--blocked-by <n,n>] [--run-path light-run|heavy-run]
RC=$?
set -e
echo "EPIC_ADD_CHILD_EXIT=$RC"
```

- Kirjoitusjärjestys on issue → sub-issue-linkki → `blocked_by`. Lapsi luodaan **`wip`-labelin
  kanssa**, ja `wip` poistetaan vasta, kun jokainen riippuvuus on kirjoitettu. Poimintalabelia
  komento ei lisää: käynnissä olevan epicin poller propagoi `auto-run`in seuraavalla
  kierroksella, ja lapsijoukko päivittyy natiivista linkistä ilman muuta toimenpidettä.
- **Automaation lisäyksillä on katto**: `--auto` tai `RUN_ISSUES_AUTO=1` tekee lisääjästä
  automaation, ja silloin epiciin voi lisätä enintään `RUN_ISSUES_EPIC_ADD_CHILD_MAX` (oletus 2)
  lasta. Laskenta luetaan GitHubista lasten rungon markerista, ei paikallisesta tilasta.
  **Ihmisen lisäys ei kuulu kattoon** eikä kanna markeria.
- Lisäys kirjataan epicin kommenttiin, ja `RUN_ISSUES_EPIC_LOG=1`:llä myös epicin
  tapahtumalokiin, kun loki on asennettu.
- `--dry-run` tulostaa suunnitelman ja kattolukeman kirjoittamatta mitään.

| RC | Mitä tarkoittaa | Mitä tee |
|---|---|---|
| 0 | Lapsi lisätty (tai `--dry-run` tulosti suunnitelman) | Kerro lapsen numero. |
| 1 | Käyttövirhe (lippu, puuttuva otsikko tai runkotiedosto, väärä `--run-path`) | Tulosta virheviesti. |
| 2 | Epiciä ei löytynyt, se ei ole avoin tai siltä puuttuu `epic`-label | Tarkista numero. |
| 3 | Automaation katto täynnä, tai samanniminen avoin lapsi on jo olemassa | Mitään ei kirjoitettu. Katon ylittävä lisäys on ihmisen päätös. |
| 4 | Lukuvirhe (epic, alaissuet tai estäjä) — fail-closed | Mitään ei kirjoitettu; yritä uudelleen. |
| 5 | Issuen luonti epäonnistui | Mitään ei kirjoitettu. |
| 6 | Osittainen: lapsi luotiin, mutta linkki, riippuvuus tai `wip`-poisto epäonnistui | Lapsi jää `wip`iin eikä sitä poimita. Epicin kommentti nimeää epäonnistuneen kirjoituksen: tee se käsin ja poista `wip`. |
