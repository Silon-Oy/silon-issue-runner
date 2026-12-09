# Katselmointiohje

Tämä ohje kertoo, mitä tämän repon muutoksissa pidetään vikana ja mitä jätetään katsomatta.
Vakavuus- ja varmuusasteikot sekä löydösrivien muoto tulevat katselmointipromptista, eivät
tästä tiedostosta. Pykäläviittaukset (§) osoittavat repon juuren `CLAUDE.md`:hen, jossa kunkin
säännön peruste ja mittaus on kirjattu.

## Repokohtaiset vikaluokat

Nämä viat näyttävät koodissa oikeilta ja läpäisevät tavallisen testin. Siksi ne löytyvät
vain, kun niitä etsitään nimeltä.

- **Kustannus kasvaa historian, ei työn mukana (§5.4).** Uusi `gh`-kutsu silmukassa, joka
  käy läpi run-direjä, paikallisia issueita tai suljettuja PR:iä. Oikea muoto kysyy labelia
  tai listaa kerran per repo ja leikkaa muistissa. Kun skannausta muutetaan, testin on
  assertoitava kutsumäärä gh-shimillä eikä päätellä sitä tuloksesta.
- **`state.jsonl` luetaan kokonaan (§5.3).** Kaikki muu kuin `tail -n N` on vika, myös
  `cat`, `jq -s` tai `while read` koko tiedostolle.
- **GraphQL-hakuyhteys REST-listauksen paikalla (§5.2).** Uusi `gh issue list --label` tai
  `--search`, kun saman saa `gh api repos/…/issues?labels=…` -listauksesta. REST `/issues`
  palauttaa myös PR:t, joten puuttuva `.pull_request`-suodatus on vika. Negatiivinen
  hakukvalifikaattori (`-label:x`) epäonnistuu auki.
- **Kutsu portitetaan kiintiölukemalla (§5.1).** `gh api rate_limit` -arvoon perustuva
  päätös on vika; rajoitus tunnistetaan virhetekstistä (`rate_limit_matches`).
- **Fail-open-portti (§4).** Lukukelvoton tai tyhjä tieto (epäonnistunut `gh`-kutsu, tyhjä
  jq-tuloste, ei-numeerinen luku) tulkitaan luvaksi edetä. Lisäksi claimia edeltävä portti tai
  S0-preflight, joka lisää `needs-human`-labelin, ja S2b/S2c-portti, joka nojaa hakuindeksiin
  eikä lue totuutta suoraan.
- **Epäonnistunut haku kirjataan päätöksenä (§5.7).** `SKIP_UNKNOWN` tai tyhjä payload
  kirjoitetaan `state.jsonl`iin päätöksenä. Samaan luokkaan kuuluu ohitusloki, joka kirjoittaa
  rivin joka tikillä eikä vaimenna toistoa.
- **Päätösdata epäluotetun kirjoittajan kommentista (kommenttien luottamus, `lib/issue.sh`,
  #343).** Marker, löydöslohko, kierrosmerkintä tai sulku- tai jatkopäätös luetaan issuen
  kommenteista, jotka on haettu `fetch_issue_json`illa ilman `issue_trusted_json`-suodatusta.
  Vika on myös oma kirjoittajatarkistus jaetun suodattimen rinnalla. Kuka tahansa
  kommentoija voi kirjoittaa markerin, joten väärennetty marker ohjaa silloin automaatiota:
  sulkee epicin tai kuluttaa kierroksen. Ilman suodatusta luotettu on vain issuen runko.
  Toinen muoto: luottamustarkistuksen ohimenevä virhe (oikeuksien API-kutsu kaatuu,
  välimuisti on tyhjä) muuttuu päätökseksi kumpaan tahansa suuntaan. Joko luotetun
  kirjoittajan kommentti pudotetaan hiljaa ja puuttuva marker luetaan "ei markeria"
  -tilaksi, jolloin toimenpide toistuu, tai tarkistamaton kommentti hyväksytään.
  Lukukelvoton luottamus on tuntematon tila: oikea muoto ohittaa tikin eikä tee päätöstä.
- **Havainto sidotaan tekoon, ei tilaan (§5.6).** Siivous tai jälkityö ajetaan vain siinä
  haarassa, jossa skripti itse teki muutoksen, ja muut reitit samaan tilaan jäävät ilman.
  Purkupoluilla puuttuva turvaportti (elävä ajo, vieras host, issue ei varmasti kiinni, avoin
  PR, pushaamattomat commitit) on vika.
- **Ympäristömuuttujien etuoikeus (§5.5, §8).** Env-tiedosto ylikirjoittaa kutsujan
  `RUN_ISSUES_*`- tai `PR_WATCH_*`-arvon, kutsujan arvot luetaan vasta kirjastolatausten
  jälkeen (`machine_env_capture` ennen niitä), tai poller sourceaa salaisuuksien
  `env`-tiedoston. Uusi muuttuja ilman `docs/env-reference.md`-riviä on vika.
- **Windows-siirrettävyys (§5.8).** Uusi entry point, joka käyttää jq:ta lataamatta
  `lib/jq-binary.sh`:ta, tai POSIX-polku viedään jq:lle `--arg`- tai `$ENV`-arvona ja
  verrataan jq:n sisällä. Polun vertailu kuuluu bashille.
- **Jaetun primitiivin monistus (§7).** Toinen toteutus poimintakyselylle
  (`pick_oldest_candidate`), epicin lapsijoukolle (`list_epic_children`), ajon lopetukselle
  (`run_terminate`), poimintalabeleille (`poller_pick_labels`), konenimelle (`runner_host`) tai
  purun turvaporteille (`teardown_run`, `scan_teardown`). Purkuverbi on parametri, ei kopio.
- **Asentaja rikkoo INV-OWNin (§3, §10).** Kirjoitus tai poisto polkuun, joka ei puutu eikä
  ole paketin juureen resolvoituva symlink; tarkistus ja kirjoitus samassa silmukassa
  (plan-then-apply rikki); `launchctl`-kutsu asentajasta. Plistissä `StandardOutPath`- tai
  `StandardErrorPath`-avain, tai `Label`, joka ei vastaa tiedostonimeä.
- **Repo-juuren rakenne (§2).** `claude/`-hakemisto juureen, skriptien siirto alihakemistoon
  tai polku, joka nousee `../..`-tasolle `SCRIPT_DIR`/`HERE`-resolvoinnin sijaan.
- **Exit-koodit (§6).** Uusi exit-koodi ilman riviä skriptin `# Exit codes:` -otsikossa ja
  `docs/troubleshooting.md`:n taulukossa, tai skriptien numeroavaruuksien yhtenäistäminen.
- **Testien hermeettisyys (§8, §12).** Testi koskee oikeaan `~/.claude`-hakemistoon tai
  käyttää tildelaajennusta `$HOME`:n sijaan, jakaa tiedostoja tai portteja rinnakkaisten
  testien kanssa, käyttää `set -e`:tä, kaatuu puuttuvaan esiehtoon `SKIP: <syy>` ja exit 0
  -konvention sijaan, tai voi käynnistää oikean agentti-CLI:n stubin ohi.
- **Opt-in oletuksena päällä (§9).** Uusi mekanismi, joka on päällä ilman konfiguraatiota,
  tai puuttuva konfiguraatio, joka tuottaa virheen hyvänlaatuisen no-opin sijaan. Host-portille
  annettu oletuslista (§8).
- **Omistajuuspredikaatti (§1).** Henkilön, koneen, organisaation, asiakkaan tai credentialin
  nimi pakettiin, erityisesti `principles/`- ja `prompts/`-hakemistoihin. Ihmiseen viitataan
  roolilla (§13).
- **Turvaportin heikennys (§9).** CI-korjaus, joka poistaa testin, löysää assertiota tai
  lisää `skip`in, tai muuttaa ajon oman toteutuksen tuotantorivejä. Statussivulla
  (`status-render.sh`) data-merkkijono lisätään `innerHTML`:llä `textContent`in sijaan, tai
  sivulle päätyy kenttiä sallittujen kenttien listan ohi (`allowlist-output`).
- **Vartiotestin ohitus (§6, §13).** Uusi label, komento tai exit-koodi ilman riviä, jonka
  vastaava testi johtaa koodista tai levyltä (`test-skill-labels.sh`,
  `test-skill-surface.sh`, `test-readme.sh`). Testin johdetun joukon kaventaminen niin, että
  se läpäisee tyhjästä, on vika.

## Nittien katto

Pelkkiä tyylihuomioita ei raportoida lainkaan: nimeäminen, kommenttien sanamuoto,
lainausmerkkien tyyli, rivinpituus tai muotoilu eivät ole löydöksiä, ellei niistä seuraa
toiminnallista vikaa. Vakavuus `low` on varattu todennetuille vähäisille vioille.

## Ohitettavat polut

Näitä ei katselmoida:

- `docs/design-history.md` — historiallinen aineisto, ei ylläpidetty.
- `LICENSE` ja `NOTICE`.
- `docs/diagrams/*.mmd` -tiedostojen mermaid-syntaksi — tunnettu, vartijaton aukko (§13).
  Diagrammin ja koodin välinen sisällöllinen ristiriita on silti löydös.

Repossa ei ole lukkotiedostoja, vendoroitua koodia eikä build-tulosteita. Jos sellaisia
ilmestyy, niitä ei katselmoida.

## Tiedosto- ja rivinäyttö

Jokainen löydös nimeää tiedoston ja rivin, ja väitteen on oltava todennettavissa niistä tai
nimetystä testistä. Jos vika johtuu kahden kohdan yhteisvaikutuksesta, nimeä se rivi, jonka
muutos tuo vian, ja mainitse toinen kohta kuvauksessa. Löydöstä, jota ei voi sitoa
tiedostoon ja riviin, ei raportoida.

## Yhteenvedon aloitus

Katselmoinnin yhteenveto alkaa löydösten lukumäärällä, esimerkiksi "3 löydöstä." tai
"0 löydöstä.". Tämä koskee vain yhteenvedon ensimmäistä lausetta, ei löydösrivejä eikä
lopetusriviä.
