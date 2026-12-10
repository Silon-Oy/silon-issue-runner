# Ympäristömuuttujat — täysi referenssi

Tämä on paketin **täysi** ympäristömuuttujaluettelo. Se irrotettiin `CLAUDE.md`:stä, koska
se on hakuteos eikä joka session kontekstia.

**Lähdejärjestys, kun tämä ja koodi ovat eri mieltä:** skriptin otsikkokommentti (`# Env:`)
ja koodin `${VAR:-oletus}` ovat lähde, tämä tiedosto on peilaus. `README.md` §5 listaa
näistä asennus- ja konfigurointiaikaisen osajoukon ihmiselle.


### Orkestraattori

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_AUTO` | `0` | `1` = ei interaktiivisia kehotteita |
| `RUN_ISSUES_REVIEW_GATE` | `interactive` (`auto` jos `RUN_ISSUES_AUTO=1`) | S7-portin tila |
| `RUN_ISSUES_PR_LABELS_CSV` | `auto-merge` | Issuelta PR:lle propagoitavat labelit |
| `RUN_ISSUES_BASE_BRANCH` | *(repon oletushaara)* | Pakotettu base-haara |
| `RUN_ISSUES_MAX_RETRIES` | `1` | `--restart`-budjetti timeoutin jälkeen |
| `RUN_ISSUES_MAX_CLARIFICATIONS` | `3` | Tarkennussilmukan katto |
| `RUN_ISSUES_CLAUDE_TIMEOUT` | *(asettamatta)* = `RUN_ISSUES_CLAUDE_TIMEOUT_DEFAULT` (`3600`) | Perusaikabudjetti per claude-kutsu. **Asettamatta jättäminen on merkitsevää:** `lib/claude-call.sh` ei materialisoi oletusta source-hetkellä, koska `load_repo_timeout` lukee juuri tämän muuttujan asetettuna olon merkkinä siitä, ohittiko joku sen — materialisoitu oletus teki kohderepon `claude_timeout_seconds`istä kuolleen konfiguraation. Oletus sovelletaan kutsuhetkellä (`claude_call_timeout`) |
| `RUN_ISSUES_CLAUDE_TIMEOUT_MAX` | `3600` | Ramppaavan timeoutin katto |
| `RUN_ISSUES_CLAUDE_CMD` | `claude` | Claude-CLI:n kutsu, oletuksena natiiviasennuksen tuoma paljas `claude`-komento. Kone, jolla on npm-paketti mutta ei `claude`-komentoa polulla, saa oletuksesta 127:n ja S0-portin virheilmoituksen — aseta silloin npx-kutsu: `RUN_ISSUES_CLAUDE_CMD='npx --no-install @anthropic-ai/claude-code'`. Saman korjauksen kertoo portin virheilmoituksen vihje. Ohitettu arvo vaihtaa S0:n `probe`-moodin `have`-moodiin: omalle ajurille ei arvata `--version`-semantiikkaa (README §3.2). **Plugin-kontekstin julistus** (#282) kysyy laajemman kysymyksen (`claude_cmd_is_native`): oletusajuriin **ja absoluuttisella polulla annettuun `claude`-binääriin** (esim. `$HOME/.local/bin/claude`, jota launchd-kone tarvitsee) `call_claude` lisää `--strict-mcp-config --setting-sources project,local`, jotta orkestroitu ajo ei peri koneen `~/.claude/settings.json`:n `enabledPlugins`/`extraKnownMarketplaces`-tilaa eikä käyttäjätason MCP-palvelimia. Muuhun ajuriin (muun niminen kääre, monisanainen kutsu kuten npx) ei lisätä, koska sen lippusanastoa ei arvata (`lib/claude-call.sh`) |
| `RUN_ISSUES_CLAUDE_MODEL` | *(tyhjä)* = CLI:n oletusmalli | Välitetään `--model`-lippuna. **Suositus on perhealias** (`opus`, `sonnet`, `haiku`, myös konteksti-ikkunaliitteellä kuten `opus[1m]`), jolloin uusi malliversio tulee käyttöön ilman konfiguraatiomuutosta. Versioitu tunnus (`claude-*`, esim. `claude-opus-4-8`) toimii yhä hätävarana, jos uusi malli osoittautuu ongelmaksi, mutta `call_claude` kirjoittaa siitä ajon lokiin varoitusrivin: tunnus lukitsee version eikä päivity |
| `RUN_ISSUES_CLAUDE_FALLBACK_MODEL` | *(tyhjä)* = ei lippua | Varamalli, välitetään `--fallback-model`-lippuna: CLI vaihtaa siihen, jos ensisijainen malli ei ole saatavilla. Korvaa versiolukituksen keinona estää yksittäisen mallin saatavuuskatkoa pysäyttämästä ajoja. Vain natiiville CLI:lle (`claude_cmd_is_native`), koska omalle ajurille ei arvata lippusanastoa |
| `RUN_ISSUES_CLAUDE_SETTINGS` | *(tyhjä)* = ei lippua | Asetustiedosto, joka välitetään jokaiselle kutsulle `--settings`-lippuna, tyypillisesti lupasäännöt (salaisuustiedostot, joita agentti ei saa lukea). Orkestroitu kutsu lataa vain kohderepon omat asetukset, joten koneen käyttäjätason säännöt eivät muuten ulotu siihen. Kieltosäännöt pätevät myös `--dangerously-skip-permissions`-tilassa. **Fail-closed:** jos tiedosto ei ole luettavissa, ei ole JSONia tai `RUN_ISSUES_CLAUDE_CMD` on ohitettu ajuri, kutsua ei ajeta |
| `RUN_ISSUES_CLAUDE_MODEL_<VAIHE>` | *(tyhjä)* = `RUN_ISSUES_CLAUDE_MODEL` | Vaihekohtainen malli (#306). `<VAIHE>` on `CYCLE_REVIEW`, `LIGHT_REVIEW`, `IMPLEMENTER`, `EVOLUTION`, `CONFLICT`, `CI_REPAIR`, `SECURITY_REVIEW`, `SECURITY_FIX`, `SECURITY_AUDIT`, `EPIC_REVIEW`, `SEMANTIC_REVIEW`, `SEMANTIC_FIX`, `COHERENCE_AUDIT`, `FINDING_VERIFY`, `QUALITY_AUDIT`, `FINDING_GROUP`, `CODE_REVIEW`, `CODE_REVIEW_FIX` tai `REVIEW_GUIDE`; vaihe johdetaan `call_claude`n step-id:stä (`_claude_step_phase`: `01-cycle-review`, `01-cycle-review-light`, `02-implementer`, `03-evolution`, `04-conflict-resolution`, `05-ci-repair`, `06-security-review`, `07-security-fix`, `08-security-audit`, `09-epic-review`, `10-semantic-review`, `11-semantic-fix`, `12-coherence-audit`, `13-finding-verify`, `14-quality-audit`, `15-finding-group`, `16-code-review`, `17-code-review-fix`, `18-review-guide`, `19-gate-finding-verify` → `FINDING_VERIFY`). Etuoikeus: vaihekohtainen → yleinen → CLI:n oletus; tyhjä arvo = asettamaton. Luetaan kutsuhetkellä. Versioidun tunnuksen varoitus nimeää muuttujan, josta malli tuli. Valittu malli lokitetaan jokaisella kutsulla. **`LIGHT_REVIEW`** on `light-run`-issuen kevyt tarkistus S6:ssa (#312); oletus on tyhjä, jolloin kevyt tarkistus käyttää yleistä `RUN_ISSUES_CLAUDE_MODEL`/`RUN_ISSUES_CLAUDE_EFFORT`-asetusta — halvemman vaiheen saa asettamalla esim. `RUN_ISSUES_CLAUDE_MODEL_LIGHT_REVIEW=haiku` ja `RUN_ISSUES_CLAUDE_EFFORT_LIGHT_REVIEW=low`. Kevyt tarkistus ei peri `CYCLE_REVIEW`-asetusta, ja eskalaation jälkeinen täysi cycle review käyttää `CYCLE_REVIEW`-asetusta |
| `RUN_ISSUES_CLAUDE_EFFORT` | *(tyhjä)* = ei lippua, CLI:n oletus | Välitetään `--effort`-lippuna (#306). Sallitut arvot `low`, `medium`, `high`, `xhigh`, `max`; muu arvo kirjoittaa yhden varoitusrivin ja lippu jätetään pois, ajo ei kaadu. Vain natiiville CLI:lle (`claude_cmd_is_native`), koska omalle ajurille ei arvata lippusanastoa. Valittu effort lokitetaan jokaisella kutsulla |
| `RUN_ISSUES_CLAUDE_EFFORT_<VAIHE>` | *(tyhjä)* = `RUN_ISSUES_CLAUDE_EFFORT` | Vaihekohtainen effort; vaiheet ja etuoikeus kuten `RUN_ISSUES_CLAUDE_MODEL_<VAIHE>` |
| `RUN_ISSUES_AB_CLAUDE_MODEL`, `RUN_ISSUES_AB_CLAUDE_MODEL_<VAIHE>` | *(tyhjä)* = ei koetta | A/B-kokeen (#308) kokeiltava malli. Pätee **vain haarassa B**; vaiheet ja etuoikeus kuten `RUN_ISSUES_CLAUDE_MODEL_<VAIHE>`, ja minkä koe jättää tyhjäksi, tulee tavallisista asetuksista. Mikä tahansa ei-tyhjä `RUN_ISSUES_AB_CLAUDE_*`-muuttuja määrittelee kokeen: silloin jokainen uusi ajo arvotaan haaraan A tai B (satunnaisesti, puoliksi) ja haara kirjataan `run.json`:iin kenttään `ab_arm`. `--restart`, `--resume`, `--continue` ja PR-vahdin agentit lukevat haaran `run.json`:sta eivätkä arvo uudelleen. Ilman koetta `ab_arm`-kenttää ei kirjoiteta eivätkä CLI:n argumentit muutu. Luetaan kutsuhetkellä. Vertailu: `status-digest.sh`:n osio "A/B-vertailu haaroittain" |
| `RUN_ISSUES_AB_CLAUDE_EFFORT`, `RUN_ISSUES_AB_CLAUDE_EFFORT_<VAIHE>` | *(tyhjä)* = ei koetta | A/B-kokeen kokeiltava effort; muuten kuten `RUN_ISSUES_AB_CLAUDE_MODEL` |
| `RUN_ISSUES_AB_ARM` | *(tyhjä)* = satunnainen | Pakottaa uuden ajon haaraan `A` tai `B`, kun koe on määritelty; muu arvo = satunnainen. Ensisijaisesti **testien injektiopiste**; ei vaikuta ajoon, jolla haara on jo kirjattu |
| `RUN_ISSUES_PRINCIPLES_FILE` | *(asettamatta)* = paketin `principles/coding.md` | Jokaiseen orkestroituun claude-kutsuun liitettävä koodausstandardi (`--append-system-prompt-file`). **Asettamatta jättäminen ja tyhjäksi asettaminen ovat eri asia:** tyhjä = ei koodausstandardia lainkaan. Lukukelvoton polku ⇒ lokirivi + paketin oletus, ei ajon kaatumista. **Ei koske toimintasopimusta** (`principles/auto-run-contract.md`), joka liitetään samaan järjestelmäkehotteeseen aina eikä ole ohitettavissa |
| `RUN_ISSUES_ENV_BOOTSTRAP_TIMEOUT` | `1200` | S7b:n aikakatto |
| `RUN_ISSUES_FETCH_TIMEOUT` | `120` | S4:n `refresh_origin`-haun (`git fetch`) aikakatto sekunteina (#298). Estää roikkuvaa yhteyttä jumittamasta ajoa S4:ään pollerin tuntisen liveness-rajan asti. Voimassa vain kun GNU `timeout`/`gtimeout` löytyy (`preflight_timeout_bin`); ilman sitä haku on rajaton, kuten `runner_fetch_throttled` ja `claude-call.sh` dokumentoivat. Aikakatkaistu haku palautuu koodilla 1 kuten muukin fetch-virhe, ja `origin-fetch.log` erottaa aikakatkaisun auth-/verkkovirheestä |
| `RUN_ISSUES_NVM_SH` | *(asettamatta)* = `$NVM_DIR/nvm.sh` → `/opt/homebrew/opt/nvm/nvm.sh` | Polku nvm:n `nvm.sh`-integraatioon, jonka `ensure_node_runtime` (npx-ajuri) ja `select_node_runtime` (kohderepon `.nvmrc`-Noden aktivointi, #287) sourceavat. Asetettuna se on **ainoa** ehdokas — osumaton override ei valu oletusehdokkaisiin (sama sääntö kuin `RUN_ISSUES_WATCHLIST`illa). Ensisijaisesti **testien injektiopiste**: pitää testit hermeettisinä koneen oikeaa nvm-asennusta vasten. Käytettävissä myös operaattorin ohituksena, jos nvm on ei-standardissa sijainnissa |
| `RUN_ISSUES_ENV_FILE` | `$HOME/.config/run-issues/env` | Koneistokohtainen env-tiedosto. Tyhjä arvo ⇒ oletus, joten testit osoittavat sen olemattomaan polkuun omassa puussaan eivätkä tyhjään arvoon (#358, vartija `tests/test-env-hermeticity.sh`) |
| `RUN_ISSUES_LOCK_ROOT` | macOS: `$HOME/Library/Application Support/run-issues/locks`; muut: `${XDG_STATE_HOME:-$HOME/.local/state}/run-issues/locks` | Lukkohakemistojen juuri. Oletus haarautuu `uname -s`:llä (`lib/paths.sh`: `default_lock_root`); haara on `Darwin` ⇒ macOS, **kaikki muu** ⇒ XDG, jotta myös `MINGW64_NT-*` osuu oikein |
| `RUN_ISSUES_LOCK_STALE_SECS` | `86400` | Lukon vanhenemisraja |
| `RUN_ISSUES_SITUATION_ARTIFACT_MAX` | `60000` | Tilanneartefaktin kokokatto (tavua) |
| `RUN_ISSUES_EPIC_REVIEW_MAX` | `60000` | Epicin katselmusaineiston (`lib/epic-review.sh`: `epic_review_collect`) kokokatto tavuina. Ylityksessä muutospintaa leikataan ensin; kriteerit ja alaissueet vasta jos ne yksinään ylittävät katon. Katkaisu näkyy aina aineiston viimeisellä rivillä. Luetaan kutsuhetkellä; ei-numeerinen arvo ⇒ oletus |
| `RUN_ISSUES_EPIC_REVIEW_TIMEOUT` | `1800` | Epicin valmistumiskatselmuksen agenttikutsun (`lib/epic-review.sh`: `epic_review_run`, prompti `09-epic-review`) aikakatto sekunteina. Välitetään `call_claude`lle `RUN_ISSUES_CLAUDE_TIMEOUT`ina vain tämän kutsun ajaksi. Aikakatkaistu kutsu (rc 124) on `launch_failed`, ei koskaan hyväksyntä. Luetaan kutsuhetkellä; ei-numeerinen tai nolla-arvo ⇒ oletus |
| `RUN_ISSUES_EPIC_AUTO_REVIEW` | `0` | `1` = poller arvioi valmistuneen epicin automaattisesti (#446). `epic_process_one` nimeää epicin arvioitavaksi, kun sillä on `epic-complete` (tai valmistuminen ilmoitettiin samassa tikissä) ja `epic_review_round_state` (`lib/epic.sh`) nimeää kierroksen aiheelliseksi: katselmusmerkkiä ei ole, tai löydöksiin päättyneen kierroksen jälkeen lapsijoukko on muuttunut tai `epic-attention` on poistettu (#507), tai kierroskaton huomio on kirjaamatta. Poller käynnistää enintään **yhden** arvion tikissä kaikkien repojen yli: `epic-review.sh` irrallisessa tmux-sessiossa (`run-issues-epic-review-…`), `global_max_concurrent`-katon ja käyttörajaportin takana. Kierroksen merkki tekee kierroksesta kertaluonteisen; käynnistysvirhe (exit 5) ei kirjoita mitään, joten seuraava tikki yrittää uudelleen. Luetaan `poller.env`:stä kutsuhetkellä |
| `RUN_ISSUES_EPIC_REVIEW_ROUNDS` | `3` | Epicin katselmuskierrosten enimmäismäärä (#507). Löydöksiin päättyneen kierroksen jälkeen uusi kierros ajetaan, kun kaikki lapset ovat taas kiinni ja lapsijoukko on muuttunut tai `epic-attention` on poistettu. Kun kierroksia on ajettu tämän verran, `epic-review.sh` kirjaa kerran huomion (kommentti ja `epic-attention`, exit 9) agenttia kutsumatta. Koskee sekä pollerin automaattista arviota että käsin ajettua `epic-review.sh`:ta; poller välittää arvonsa käynnistämälleen katselmukselle (`EPIC_REVIEW_FORWARD_VARS`, #528), joten molemmat käyttävät samaa kattoa. Luetaan kutsuhetkellä; ei-numeerinen tai nolla-arvo ⇒ oletus |
| `RUN_ISSUES_EPIC_AUTO_CLOSE` | `1` | Valmiin epicin automaattinen sulku (#546). Kun epicin kaikki lapset ovat kiinni, sääntö `epic_auto_close_decision` (`lib/epic-close.sh`) päättää: **(a)** viimeisin katselmus totesi kriteerit täyttyneiksi nykyiselle lapsijoukolle ⇒ sulku; katselmuksen **löydökset**, kun kierroksia on jäljellä ⇒ jokaisesta löydöksestä epicin alaissue (ajolabelit propagoituvat normaalisti, `epic-attention` poistetaan viimeisenä), ja lapsijoukon muutos käynnistää seuraavan kierroksen; **(b)** löydökset kierroskaton täytyttyä, tai löydöskommentti ilman koneluettavaa löydöslohkoa (vanha katselmus) ⇒ yksi jatkoissue "Epicin #N avoimet löydökset" (`epic-followup`, ei ajolabeleita), `huomio`-tapahtuma ja sulku; **(c)** ilman automaattista katselmusta (`RUN_ISSUES_EPIC_AUTO_REVIEW` ≠ 1) ⇒ sulku, kun lapset ovat olleet kiinni jo edellisellä tikillä (`epic-complete` oli epicillä ennen tätä tikkiä). Sulkukommentti nimeää ehdon. Sama sääntö pollerin epic-kierroksella, valvonnan `sulje_epic`-toimessa ja `epic-review.sh --close-on-met`issa; poller välittää lipun `--close-on-met` katselmukselle, kun asetus on päällä. `0` kytkee kaiken tämän pois (ei sulkua, ei lapsia, ei jatkoissueta); epickohtainen poisto on label `epic-keep-open`. Asettamaton ⇒ `RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET` (alias), muuten oletus. Vain arvo `0` kytkee pois. Luetaan `poller.env`:stä kutsuhetkellä |
| `RUN_ISSUES_EPIC_AUTO_CLOSE_ON_MET` | *(alias)* | Siirtymäajan alias `RUN_ISSUES_EPIC_AUTO_CLOSE`:lle (#546): luetaan vain, kun uutta nimeä ei ole asetettu, ja `0` kytkee automaattisen sulun pois. Ennen #546:ta tämä oli opt-in (`1` = täyttyneet kriteerit sulkevat epicin) |
| `RUN_ISSUES_EPIC_LOG` | `0` | `1` = poller kirjoittaa jokaisesta avoimesta epicistä numeroitua tapahtumalokia (#504): kerran tikissä repokierroksen jälkeen yksi `status.sh --github --json` -luku (sama TTL-cache kuin statussivulla), vertailu tallennettuun tilakuvaan ja muutokset tiedostoon `$RUN_ISSUES_LOG_DIR/epic-events/<owner>__<repo>__<N>.jsonl` (`lib/epic-log.sh`). Myös `epic-review.sh` kirjaa loppukatselmuksen tuloksen samaan lokiin; poller välittää lipun käynnistämälleen katselmukselle (`EPIC_REVIEW_FORWARD_VARS`, #528). Luku: `epic-log.sh`. Loki vain kirjaa. Toimia tekee vain `supervised`-labeloidun epicin valvonta (`lib/epic-supervise.sh`, #505), joka ajetaan lokin jälkeen samassa tikissä: ilman tätä lippua valvonta ei toimi, vaikka epic olisi labeloitu. Ohitetaan, kun rate limit -perääntyminen on voimassa tai GNU `timeout` puuttuu. Luetaan `poller.env`:stä |
| `RUN_ISSUES_EPIC_LOG_TIMEOUT` | `60` | Epicin tapahtumalokin `status.sh --github` -luvun aikakatto sekunteina (`timeout --kill-after=10`). Kattaa kaikki luvun sisäiset gh-kutsut. Aikakatkaisu kirjataan tunnetuille epiceille `haku_epaonnistui`-tapahtumana. Ei-numeerinen arvo ⇒ oletus |
| `RUN_ISSUES_EPIC_LOG_MERGE_WAIT` | `1800` | Sekunnit, jotka lapsen PR saa olla mergevalmis (`pr_decide_verdict` = `MERGE`) ennen kuin lokiin kirjataan `merge_odottaa` (johdettu tila: kirjataan vasta toisella peräkkäisellä tikillä). Ei-numeerinen arvo ⇒ oletus |
| `RUN_ISSUES_RUNNER_DEFECT_REPO` | *(tyhjä)* | `owner/repo`, johon valvotun epicin raportin `runnerin_poikkeama`-tapahtumat kirjataan `runner-anomaly`-labeloiduiksi issueiksi (`lib/epic-report.sh`, #510). Sama poikkeamatyyppi = yksi issue (`lib/finding-issues.sh`:n sormenjälki lajista ja viestistä ilman numeroita). Issueilla ei ole poimintalabeleita eikä assigneeta. Tyhjä ⇒ ei gh-kutsuja, poikkeamat näkyvät vain epicin raportissa. Raportti itse kirjoitetaan aina, kun valvottu epic sulkeutuu ja `RUN_ISSUES_EPIC_LOG=1`. Luetaan `poller.env`:stä |
| `RUN_ISSUES_SUPERVISE_FIX_ROUNDS` | `3` | Valvotun epicin toimen `korjaa_pidatetty_pr` (#541) korjauskierrosten enimmäismäärä pidätettyä PR:ää kohden. Laskuri on PR:n, ei headin: uusi head ei nollaa sitä. Myös kierros, joka ei tuottanut korjausta, kuluttaa kierroksen. Kun kierrokset on käytetty ja PR pidätetään taas, valvonta kirjaa epicin lokiin kerran `valvonta_korjauskatto_taynna` (`huomio`), ja `needs-human` jää paikalleen. Luetaan kutsuhetkellä `poller.env`:stä; ei-numeerinen arvo ⇒ oletus, `0` ⇒ valvonta ei korjaa pidätettyjä PR:iä vaan kirjaa pidätyksestä heti tämän huomion |
| `RUN_ISSUES_EPIC_SUPERVISE_FIX_CMD` | *(asettamatta)* = paketin `pr-watch.sh` | **Testien injektiopiste**, ei käyttäjäkonfiguraatio. Komento, jolla epicin valvonta ajaa pidätetyn PR:n korjauskierroksen (`--supervise-fix`, #541) |
| `RUN_ISSUES_EPIC_SUPERVISE_CLEANUP_CMD` | *(asettamatta)* = paketin `cleanup-run.sh` | **Testien injektiopiste**, ei käyttäjäkonfiguraatio. Komento, jolla epicin valvonta käynnistää pysähtyneen ajon uudelleen (#505) |
| `RUN_ISSUES_EPIC_NOTIFY_CMD` | *(asettamatta)* = ei ilmoituksia | Ilmoituskomento epicin `huomio`-tapahtumille (#509, `lib/epic-notify.sh`). Ajetaan `bash -c`:llä kerran jokaisesta uudesta `huomio`-luokan tapahtumasta ja kerran epicin päättyessä (ihmisen suljettava epic, eli valvomaton ja `RUN_ISSUES_EPIC_AUTO_CLOSE=0`: `epic_valmis`; valvottu tai automaattisesti suljettava epic: sulku eli `valvonta_sulje_epic`, `epic_automaattisulku` tai epic todettu suljetuksi — `epic_ends_on_close`, #544, #546); stdinissä yksi JSON-olio `{v, ilmoitus_id, tyyppi: huomio\|loppu, epic: {repo, numero, url}, tapahtuma: {seq, ts, laji, luokka, lapsi, viesti}, tarvitaan, linkki}`. Exit 0 = lähetetty; muu koodi tai aikakatkaisu ⇒ sama tapahtuma uudelleen seuraavalla tikillä. Kanava (sähköposti, chat, push) on komennon asia. Ajetaan vain, kun `RUN_ISSUES_EPIC_LOG=1`. Ensimmäinen asetettu tikki on lähtötila: kunkin epicin kursoriksi tallennetaan sen lokin suurin `seq` lähettämättä mitään, joten ennen sitä kirjattuja tapahtumia ei lähetetä — raja on järjestysnumero, ei aikaleima (#545). Tila näkyy `status.sh`:n kentässä `runner.epic_notify`. Välitetään pollerin käynnistämälle katselmukselle (`EPIC_REVIEW_FORWARD_VARS`, #528), vaikka ilmoitukset lähettää pollerin `epic_notify_tick` katselmuksen lokirivien perusteella. Luetaan `poller.env`:stä |
| `RUN_ISSUES_EPIC_NOTIFY_TIMEOUT` | `30` | Ilmoituskomennon aikakatto sekunteina per lähetys (`timeout --kill-after=5`). Tikissä lähetetään enintään 20 ilmoitusta; loput seuraavalla. Ei-numeerinen tai `0` ⇒ oletus |
| `RUN_ISSUES_EPIC_LOG_STATUS_CMD` | *(asettamatta)* = paketin `status.sh` | **Testien injektiopiste**, ei käyttäjäkonfiguraatio. Komento, jonka `epic_log_tick` ajaa `status.sh`:n sijaan (#504) |
| `RUN_ISSUES_MAX_IMAGES` | `10` | Issuesta ladattavien kuvien enimmäismäärä |
| `RUN_ISSUES_MAX_IMAGE_BYTES` | `10485760` | Yksittäisen kuvan kokokatto |
| `RUN_ISSUES_IMAGE_TIMEOUT` | `60` | Kuvalatauksen timeout |
| `RUN_ISSUES_IMAGE_MAX_REDIRECTS` | `5` | Kuvalatauksen uudelleenohjausten enimmäismäärä. Uudelleenohjaukset seurataan käsin, ja jokaisen kohde tarkistetaan GitHubin kuvapalvelinlistaa vasten ennen pyyntöä (`lib/issue-images.sh`) |
| `RUN_ISSUES_REPO_SLUG_MAX` | `40` | Repo-slugin pituuskatto ajotunnisteissa |
| `RUN_ISSUES_SKIP_PREFLIGHT` | `0` | `1` = ohita S0-portti. Hätävara: portti ei saa koskaan olla syy siihen, ettei ajo käynnisty toimivalla koneella |
| `RUN_ISSUES_CLAUDE_PROFILES` | *(tyhjä)* = koneen oma claude-kirjautuminen | Järjestetty, välilyönnein tai rivinvaihdoin eroteltu lista `nimi=polku`-tilausprofiileja (#295, `lib/claude-profiles.sh`). Polku osoittaa `claude setup-token` -tunnisteen sisältävään tiedostoon (mode 600); tunniste annetaan vain claude-prosessille `CLAUDE_CODE_OAUTH_TOKEN`ina. Käyttöraja merkitsee profiilin täydeksi nollautumiseen asti (koneen jaettu tila `$RUN_ISSUES_LOG_DIR/.claude-usage-limit.profile-<nimi>`), ja sama askel ajetaan heti seuraavalla vapaalla profiililla; koneen käyttörajaportti laukeaa vasta kun kaikki ovat täynnä, aikaisimpaan nollautumiseen. Rikkinäinen tunnistetiedosto ⇒ profiili ohitetaan lokirivillä, **ei** pudoteta oletuskirjautumiseen (fail-closed). Luetaan `call_claude`ssa (myös PR-vahdin agenteissa), joten paikka on `env`, ei `poller.env`. Raja sidotaan tunnisteen sormenjälkeen (`fp=`, #452), joten tunnisteiden vaihto ei siirrä rajaa väärälle tilaukselle. `call_claude` julkaisee listan ilman tunnisteita tiedostoon `$RUN_ISSUES_LOG_DIR/.claude-usage-limit.profiles`, josta `poller.sh` laskee käyttörajaportin profiileista joka tikillä. `poller.env`:ssä asetettu arvo voittaa julkaistun kopion (hätävara) |
| `RUN_ISSUES_USAGE_LIMIT_DETECTION` | `1` | `0` = poista Clauden käyttörajan tunnistus **ja** sen portti käytöstä (#294). Hätävara samalla perusteella kuin `RUN_ISSUES_RATE_LIMIT_BACKOFF`: uusi portti ei saa olla syy siihen, ettei toimiva kone aja. Luetaan `call_claude`ssa (myös PR-vahdin agenteissa), `poller.sh`:ssa ja `status.sh`:ssa (`lib/usage-limit.sh`) |
| `RUN_ISSUES_USAGE_LIMIT_BACKOFF` | `3600` | Sekunnit, jotka kone odottaa käyttörajaan osumisen jälkeen, kun viestistä ei saada jäsennettyä nollautumisaikaa (#294). Ei-numeerinen tai `0` ⇒ oletus. Jäsennetty aika voittaa aina, ja siihen lisätään 60 s marginaali |
| `RUN_ISSUES_DEPS_FILE` | *(asettamatta)* = paketin `lib/deps.tsv` | **Testien injektiopiste**, ei käyttäjäkonfiguraatio. Riippuvuusluettelo, jonka `lib/deps.sh` lukee (#376) |
| `RUN_ISSUES_DEPS_PLATFORM` | *(asettamatta)* = tunnistettu: `apt` Linuxilla, jolla on `apt-get`, muuten `brew` | **Testien injektiopiste**, ei käyttäjäkonfiguraatio. Kumpi asennussarake (`brew`/`apt`) korjausvihjeisiin valitaan (#376) |
| `RUN_ISSUES_CLAIM_VERIFY_DELAY` | `5` | **Testien injektiopiste**, ei käyttäjäkonfiguraatio. Sekunnit, jotka S3 odottaa `claim_issue`n ja `verify_claim`in välissä, jotta kilpaileva claim ehtii näkyä (#358). Testit asettavat sen nollaksi |
| `RUN_ISSUES_SKIP_REPO_WRITE_CHECK` | `0` | `1` = ohita S0:n repo-kirjoitusoikeuden tarkistus (#256). S0 tarkistaa sillä identiteetillä, jolla ajo oikeasti kirjoittaa, että sillä on kirjoitusoikeus: henkilökohtainen tunnus `gh api repos/<owner/repo> --jq .permissions.push`illa (vähintään Write), GitHub App -tilassa Appin asennus `GET /repos/<owner/repo>/installation`illa (asennus-ID on konfiguroitu ja `issues`, `contents` sekä `pull_requests` ovat `write`). App-tilassa `permissions.push`ia ei käytetä, koska asennustunnuksella luettuna jokainen `permissions`-lippu on `false`. Read-only-tunnus kaatuisi muuten vasta varauslabelin tai pushin kohdalla. Fatal ja **fail-closed**: verkkovirhe tai epäselvä vastaus estää ajon; vain saavuttamaton App-identiteetti (avain tai JWT rikki) on varoitus. Sama hätävaraperuste kuin `RUN_ISSUES_SKIP_PREFLIGHT`illa. Vain uuden ajon poluilla; resume/restart/continue eivät tarkista (claim on jo ohitettu). Repo ilman jäsentyvää GitHub-remotea jää tarkistamatta — se kaatuu joka tapauksessa S1:n issue-haussa ennen claimia |
| `RUN_ISSUES_OBSERVED_DEFECTS` | `0` (poller nostaa `1`:ksi) | `1` = S6:n jälkeen täyden cycle reviewn `CYCLE_REVIEW_OBSERVED_DEFECT`-rivit (perityt viat rajauksen ulkopuolella) kirjataan `observed`-labeloiduiksi issueiksi `lib/observed-defects.sh`:n kautta (#391). Sama havainto useassa ajossa = yksi issue (`lib/finding-issues.sh`:n sormenjälki). Issueilla ei ole poimintalabeleita. Ei portti: jäsentymätön rivi tai epäonnistunut kirjoitus lokitetaan, eikä päätös tai exit muutu. Kevyt polku ei kirjaa havaintoja |
| `RUN_ISSUES_OBSERVED_DEFECT_MAX` | `3` | Montako havaintoissueta ajo enintään kirjaa (#391). Ylimenevät lokitetaan. Ei-numeerinen arvo ⇒ oletus |

**Pollerin käynnistämän epic-katselmuksen asetukset (#528).** `epic-review.sh` käynnistyy tmux-sessiossa, joka perii tmux-palvelimen ympäristön eikä pollerin omaa, eikä `poller.env`:n arvoja ole exportattu. Siksi poller välittää katselmukselle komentorivillä täsmälleen listan `EPIC_REVIEW_FORWARD_VARS` (`lib/epic.sh`) nimet: `RUN_ISSUES_EPIC_LOG`, `RUN_ISSUES_EPIC_REVIEW_ROUNDS`, `RUN_ISSUES_EPIC_REVIEW_MAX`, `RUN_ISSUES_EPIC_REVIEW_TIMEOUT`, `RUN_ISSUES_EPIC_NOTIFY_CMD` ja `RUN_ISSUES_EPIC_NOTIFY_TIMEOUT`. Vain pollerissa asetetut nimet välitetään; asettamaton nimi jättää katselmukselle sen oman oletuksen. Muita `poller.env`:n arvoja ei välitetä. Välitetty arvo voittaa `env`-tiedoston, koska `RUN_ISSUES_*`-nimiavaruudessa kutsuja voittaa.

### Poller

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_POLLER_ENV_FILE` | `$HOME/.config/run-issues/poller.env` | Konekohtaisen konfiguraation tiedosto |
| `RUN_ISSUES_POLLER_HOSTS` | *(ei oletusta — pakollinen)* | Pilkuin/välilyönnein eroteltuja glob-kuvioita, verrataan koneen lyhyeen konenimeen (`runner_host`, `lib/host.sh`). `*` sallii kaikki. Ei osumaa ⇒ poller exittaa 0 luomatta mitään. **Asettamatta poller ei aja millään koneella** ja kirjoittaa yhden rivin — sekä stderriin että omaan lokiinsa, koska LaunchAgent-ajossa stderr ei mene mihinkään — joka nimeää muuttujan ja `poller.env`-polun (#152) |
| `RUN_ISSUES_WATCHLIST` | *(tyhjä)* | Watchlistin polku. Asetettuna se on **ainoa** ehdokas — osumaton override on virhe, ei fallback |
| `RUN_ISSUES_LOG_DIR` | macOS: `$HOME/Library/Logs`; muut: `${XDG_STATE_HOME:-$HOME/.local/state}/run-issues/logs` | Kaikkien neljän lokitiedoston hakemisto per poller (`.log`, `.runs.log`, `.stdout.log`, `.stderr.log`). Oletus haarautuu `uname -s`:llä (`lib/paths.sh`: `default_log_dir`). Myös jaettu rate-limit-tilatiedosto ja PR-vahdin rotaatiokursori asuvat täällä, joten oletuksen vaihtuessa ne aloittavat puhtaalta pöydältä — molemmat ovat fail-soft |
| `RUN_ISSUES_LOG_MAX_BYTES` | `10485760` (10 MB) | Lokirotaation raja (#65). Tikin alussa, ennen ensimmäistä kirjoitusta ja **ennen** `exec`-uudelleenohjausta, molemmat pollerit rotatoivat jokaisen neljästä lokistaan (`mv` → `.1`, yksi sukupolvi) jos koko ylittää rajan. `0` = rotaatio pois päältä. `mv` samalla levyllä on atominen, joten rinnakkainen lukija näkee aina ehjän vanhan tai uuden tiedoston |
| `RUN_ISSUES_HOME` | *(pollerin oma `SCRIPT_DIR`)* | **Testien injektiopiste**, ei käyttäjäkonfiguraatio. Luetaan vain ympäristöstä |
| `RUN_ISSUES_STALE_AFTER` | `3600` | Liveness-raja: vanhempi ajo tapetaan ja finalisoidaan `blocked/stalled_in_<state>`. **Täytyy** ylittää pisin laillinen yksivaiheinen claude-kutsu |
| `RUN_ISSUES_CLEAN_LABEL` | `auto-clean` | Label, joka laukaisee `auto-clean.sh`:n |
| `RUN_ISSUES_RESET_LABEL` | `auto-reset` | Label, joka laukaisee `auto-reset.sh`:n (#202): sama purku kuin siivouksessa, mutta **issue jää auki** ja palaa poimintaan. Luetaan kolmessa paikassa, joiden on oltava samaa mieltä: pollerin reset-skannaus, `pick_oldest_candidate`in poissulku ja `action-dispatch.sh`:n `reset`. Silmukkasuoja `auto-reset-skipped` on kovakoodattu, kuten `auto-clean-skipped` |
| `RUN_ISSUES_PICK_BLOCKED_PROBES` | `20` | Montako poimintaehdokasta enintään koetetaan `count_open_blockers`illa ennen kuin tikki luovuttaa (#133). `-is:blocked`illa ei ole REST-vastinetta, joten esto tarkistetaan ehdokas kerrallaan vanhimmasta alkaen ja pysähdytään ensimmäiseen vapaaseen. Tavallinen hinta on **yksi** koetus (riippuvuusketjussa vanhin lapsi on se ajettava); katto estää kokonaan estetyn backlogin kävelemisen joka tikillä. Katon täyttyminen = "ei ehdokasta", seuraava tikki yrittää uudelleen |
| `RUN_ISSUES_RATE_LIMIT_BACKOFF` | `1` | `0` = poista perääntyminen käytöstä (#126). Hätävara samalla perusteella kuin `RUN_ISSUES_SKIP_PREFLIGHT`: uusi portti ei saa koskaan olla syy siihen, ettei ajo käynnisty toimivalla koneella. Luetaan kummassakin pollerissa, `pr-watch.sh`:ssa ja `status.sh`:ssa |
| `RUN_ISSUES_CLEAN_SCAN_LIMIT` | `200` | **Vain `poller.sh`:n `scan_teardown`** (eli molemmat purkuverbit). Montako riviä purkulabelin repo-laajuinen listaus hakee (#124). Ylittyessään lista ei enää todista poissaoloa, joten kattamattomat paikalliset issuet luetaan yksitellen ja lokiin tulee WARNING. Nosto on halpa; oletus riittää kunnes labeloituja issueita on ≥200 |
| `RUN_ISSUES_OBSERVED_DEFECTS` | `1` (orkestraattorin oletus `0`) | Poller välittää arvon orkestraattorille komentorivillä (`ORCH_ENV`), samoin `RUN_ISSUES_OBSERVED_DEFECT_MAX`, jos se on asetettu. `poller.env`:n `RUN_ISSUES_OBSERVED_DEFECTS=0` kytkee cycle reviewn havaintoissuet pois (#391) |
| `RUN_ISSUES_FINISHED_SCAN_LIMIT` | `500` | **Vain `poller.sh`:n `scan_finished`.** Montako riviä avoimien issueiden ja avoimien PR:ien repo-laajuiset listaukset hakevat (#107). Sama katkaisusemantiikka kuin `RUN_ISSUES_CLEAN_SCAN_LIMIT`illa, mutta **päinvastaisesta syystä**: `scan_teardown` kysyy harvinaista labelia, tämä kysyy *avoimien* joukkoa ja käyttää poissaoloa **sulkeutumisen todisteena** — katkaistu lista ei todista mitään, joten kattamattomat ehdokkaat luetaan yksitellen (`_rest_issue_path`/`_rest_pull_path`) ja lokiin tulee WARNING. Katkaisu saa maksaa **kutsuja, ei ohituksia** |
| `PR_WATCH_GLOBAL_MAX` | *(watchlistin `pr_watch_max_concurrent`, tai sen puuttuessa `global_max_concurrent`)* | **Vain `pr-watch-poller.sh`.** PR-vahdin oma rinnakkaisuuskatto (#47). PR-skannaus on sekuntien työ, joten se voi käydä selvästi korkeammalla katolla kuin kymmenien minuuttien orkestraattoriajot ilman että `poller.sh`:n rinnakkaisuus kasvaa. Ympäristömuuttuja voittaa watchlist-avaimen |

Watchlistin resolvointijärjestys ilman overridea: `$HOME/.config/run-issues/watchlist.json` →
`$HOME/dotfiles/machine-studio/run-issues-watchlist.json`. Jälkimmäinen on **vain fallback**
(ks. §12); ensisijainen polku ei koskaan ole dotfiles-puu.

**Purkuskannauksen kustannusinvariantti (#124).** `scan_teardown` kysyy **labelia, ei issueita**:
yksi `gh issue list --label <clean> --state all` per repo × remote, ja leikkaus paikallisten
run-dirien issue-numeroihin tehdään muistissa. Aiemmin se luki yhden `gh issue view`n **per uniikki
paikallinen issue**, jolloin hinta oli `O(historialliset run-dirit)` eikä `O(työ)` — mitattuna 337
GraphQL-kutsua per tikki (~4000/h pelkästään tästä funktiosta), mikä täytti jaetun GitHub-kiintiön
2026-08-28 ja pysäytti kaikkien 18 repon ajon yli kymmeneksi tunniksi. Invariantti on **kutsumäärä,
ei valinta**: valintaportit voivat pysyä vihreinä samalla kun kustannus palaa lineaariseksi, joten
`tests/test-scan-clean.sh` assertoi kutsumäärän eksplisiittisesti (yksi listaus, nolla per-issue-lukua)
eikä päättele sitä tuloksesta. Kaksi asiaa kantaa korrektiuden: `--state all` (siivottava issue on
usein jo suljettu — mitattuna **jokainen** orgin `auto-clean`-issue oli suljettu) ja katkaisu-fallback
(`RUN_ISSUES_CLEAN_SCAN_LIMIT`), ilman jota katkennut lista lukisi "ei siivottavaa" juuri silloin kun
siivottavaa on. Label ei poistu onnistuneen siivouksen jälkeen, joten se kertyy suljetuille issueille
ja katto on aito eikä teoreettinen.

Toinen purkuverbi (#202) **ei muuta invarianttia vaan skaalaa sen**: sama funktio ajetaan toisella
labeliparilla, eli yksi listaus lisää per repo × remote per tikki — ei toista skannausmuotoa. Portti
"ei paikallisia run-direjä ⇒ ei verkkokutsua" pätee molempiin, joten repo, jolla ei ole tällä koneella
mitään, tekee edelleen nolla kutsua. `tests/test-scan-clean.sh` assertoi myös reset-verbin
kutsumäärän erikseen.

**PR-vahdin rotaatiokursori (#47).** `pr-watch-poller.sh` iteroi watchlistiä
rotaatiokursorilla: se muistaa mihin repoon jäi ja jatkaa seuraavalla tikillä siitä eteenpäin
kiertäen listan ympäri, jotta jokainen repo pääsee vuoroon `ceil(N / PR_WATCH_MAX)` tikin
sisällä. Ilman kursoria iterointi alkoi joka tikki indeksistä 0 ja katkesi kattoon — koska
skannaukset ovat lyhyitä, vain listan `PR_WATCH_MAX` ensimmäistä repoa käytiin koskaan ja hännän
auto-merge-PR:t jäivät ikuisesti auki ilman virhettä missään. Kursorin tila on yksi rivi
(jatkorepon polku, ei indeksi) tiedostossa `$RUN_ISSUES_LOG_DIR/.pr-watch-cursor`; polkuun
sidottuna se kestää watchlistin muokkauksen (muualta lisätty/poistettu entry ei siirrä
jatkokohtaa) ja puuttuva/korruptoitunut tiedosto vain aloittaa alusta. `poller.sh` **ei** käytä
kursoria — sen pitkät ajot varaavat slotit yli tikkien, joten se ei kärsi samasta
nälkiintymisestä. `tests/test-pr-watch-poller-rotation.sh` vartioi rotaatiota, kattoa ja
kursorin kestävyyttä.

**Hakuyhteys on erikseen estettävissä — siksi listaukset ovat REST:iä (#133).** `gh issue list`
reitittää **`--label`-suodatetun** kyselyn GitHubin GraphQL-`search`-yhteyden kautta; pelkkä
`--state` ei. Tuo yhteys oli estettynä **27 tuntia** 2026-08-28/29 samalla kun REST ja
suodattamaton listaus vastasivat normaalisti, joten poiminta ei voinut ajaa lainkaan. Mittaus
yhdellä repolla, neljän sekunnin välein, **suodattamaton kontrolli lomitettuna**:

| Kutsumuoto | Tulos |
|---|---|
| `gh issue list --limit 1` (kontrolli) | OK ×3 |
| `gh issue list --label X --state all` | torjuttu |
| `gh issue list --search "…"` | torjuttu |
| `gh issue list --state open` | OK |
| `gh pr list --state open` | OK |
| `gh issue view <n>` | OK |
| `gh api repos/…/issues?labels=…` | OK |

**Kontrolli on koko koe.** Ilman sitä molemmat haarat kaatuvat ja johtopäätös olisi "tili on
estetty" — mikä johti aiemmin väärään diagnoosiin (purskeeksi, jota tahdistus muka korjaisi;
18 kutsua sekunnin välein kaatui silti).

Siirretyt kyselyt: `pick_oldest_candidate` (`lib/issue.sh`), `epic_list_open` (`lib/epic.sh`),
`scan_teardown`in labelikysely (`poller.sh`) ja `status_github_fetch_epics` (`lib/status-github.sh`)
— moduulin kolme muuta kutsua eivät osu hakuyhteyteen eivätkä siirtyneet. Semantiikka säilyy:
REST **ANDaa** `labels=`-listan kuten erilliset `label:"x"`-termit (mitattu: `labels=auto-run,epic`
→ 0, `labels=auto-run` → 5), ja REST `/issues` palauttaa **myös PR:t**, joten `.pull_request`
suodatetaan aina pois.

Kaksi muutosta, jotka eivät ole käännöksiä:
1. **Negatiiviset labelisuodattimet paranivat.** `-label:x` epäonnistui **auki**: tuntematon
   negatiivinen kvalifikaattori ei virheile vaan täsmää kaikkeen, joten kirjoitusvirhe vuoti
   poissuljettuja issueita poimintaan. jq:n `index()`-jäsenyystesti epäonnistuu umpeen.
2. **`-is:blocked` katosi.** Sillä ei ole REST-vastinetta, ja pelkkä poisto **linkoaisi**: S2b
   torjuu estetyn issuen ennen claimia, joten sama issue poimittaisiin joka tikki ikuisesti.
   Tilalla ehdokkaiden koettaminen `count_open_blockers`illa — sama autoritatiivinen luku jota
   S2b käyttää, REST:n yli, fail-closed — vanhimmasta alkaen ensimmäiseen vapaaseen asti.

**Rate-limit-perääntyminen (#126).** Kumpikin poller tarkistaa tikin **alussa, ennen ensimmäistäkään
gh-kutsua**, jaetun takarajan (`lib/rate-limit.sh`, §6) ja exittaa siististi 0 yhdellä lokirivillä jos se
ei ole ohi. Havainto tehdään **gh:n virhetekstistä**, ei kiintiömittarista, ja tästä on mittaus: 2026-08-29
luettiin `gh api rate_limit`, tehtiin kolme kutsua (`gh issue list --search`, `gh issue view`,
`gh issue list --label`) ja luettiin uudelleen — `search`-, `graphql`- ja `core`-laskurit **eivät liikkuneet
lainkaan**, ja estotilan aikana sama endpoint raportoi `graphql 5000/5000, used 0` samalla kun jokainen
kutsu kaatui. Estävä raja on sekundäärinen eikä ole näkyvissä. **Sitova seuraus: kutsua ei saa koskaan
portittaa kiintiölukemalla.**

Ensimmäisestä havainnosta `poller.sh` keskeyttää koko tikin (`break 2`) sen sijaan että toistaisi saman
kutsun lopuille repoille; `pr-watch.sh` tunnistaa saman `gh_route`ssa — sen ainoassa gh-kuristuskohdassa —
ja pysäyttää skannauksensa. Jo tmuxiin käynnistettyihin ajoihin ei kosketa: ne ovat pitkäkestoisia ja
etenevät ilman listauskutsuja. Vaiennettu stderr saadaan talteen `RUN_ISSUES_GH_ERR`-muuttujalla, jonka
kirjastopolut (`epic_list_open`, siivouslabelin haku, `fetch_issue_json`) kirjoittavat sen sijaan että
heittäisivät virheen `/dev/null`iin; asettamattomana se **on** `/dev/null`, joten muiden kutsujien käytös
ei muutu. Puhtaasti läpi mennyt tikki nollaa portaan. `status.sh --github` keskeyttää sweepin samasta
havainnosta muttei **koskaan kirjoita** takarajaa — se on lukeva näkymä, eikä sivun päivityksen kuulu
voida hidastaa pollereita.

Lokikohina vaimennetaan tarkoituksella: yksi rivi per ohitettu tikki, ei per kutsu. Se on #65:n oppi
sovellettuna — alkuperäinen häiriö kirjoitti 1754 identtistä riviä eikä yksikään niistä ollut signaali.

**Toimituskanava.** launchd ei anna agentille omaa ympäristöä, eivätkä login-tiedostot sisällä
mitään run-issues-kohtaista, joten LaunchAgent-ajossa — ainoassa tuotantotilassa —
`poller.env` on ainoa kanava, jolla kone voi konfiguroida pollerinsa. Se **sourcetaan**, joten
**tiedosto voittaa ympäristömuuttujan**. Poikkeuksia kaksi, molemmat rakenteellisia:
`RUN_ISSUES_HOME` ja `RUN_ISSUES_POLLER_ENV_FILE` resolvoidaan ennen sourcea, joten ne
luetaan vain ympäristöstä. Malli: `examples/run-issues-poller.env.example`.
**`status-render.sh` sourceaa saman `poller.env`in (#78)**, koska se on samanlainen
LaunchAgent samassa ympäristöttömyydessä: yksi konekohtainen tiedosto konfiguroi kaikki
LaunchAgentit, ja `RUN_ISSUES_RENDER_GITHUB` luetaan sitä kautta LaunchAgent-polulla.
`tests/test-poller-config.sh` case 9 laskee siksi myös `status-render.sh`:n poller.env-lukijaksi.
**`self-update.sh` sourceaa saman `poller.env`in samasta syystä (#112)**: sieltä se lukee
`RUN_ISSUES_SELF_UPDATE`-kill-switchin ja jaetut loki-/rotaatiomuuttujat.

**Pollerit eivät lue `$HOME/.config/run-issues/env`-tiedostoa.** Se sisältää salaisuuksia,
jotka `orchestrate.sh` ja `pr-watch.sh` sourceavat itse. Poller ei tarvitse niistä yhtäkään ja
lokittaa runsaasti, joten salaisuudet pidetään sen prosessin ulkopuolella.
`tests/test-poller-config.sh` vartioi tätä.

**`env`-tiedoston etuoikeus on `poller.env`in vastakohta** (`lib/machine-env.sh`, #144):
nimiavaruuksissa `RUN_ISSUES_*` ja `PR_WATCH_*` **kutsuja voittaa tiedoston**, muualla tiedosto
voittaa. Ratkaisevaa on, *milloin* "kutsujan asettama" luetaan: `machine_env_capture` ottaa
tilannekuvan prosessin ympäristöstä ennen kuin yhtäkään kirjastoa on ladattu (#200), joten
paketin omat `${VAR:-oletus}`-materialisoinnit eivät kelpaa kutsujan valinnaksi. Ennen tätä
`lib/claude-call.sh`:n oma oletus palautui env-tiedoston arvon päälle, eikä tiedostosta voinut
asettaa `RUN_ISSUES_CLAUDE_CMD`ia lainkaan.

### Epic-ajo (`run-epic.sh`)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_EPIC_ORCHESTRATE` | *(pakettijuuren `orchestrate.sh`)* | **Testien injektiopiste**, ei käyttäjäkonfiguraatio |
| `RUN_EPIC_STOP_RUN` | *(pakettijuuren `stop-run.sh`)* | **Testien injektiopiste** `--stop`-polulle, ei käyttäjäkonfiguraatio |

### Lapsen lisäys epiciin (`epic-add-child.sh`, #508)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_EPIC_ADD_CHILD_MAX` | `2` | Automaation tekemien lisäysten katto epiciä kohden. Laskenta luetaan GitHubista lasten rungon markerista; ihmisen lisäys ei kuulu kattoon |
| `RUN_ISSUES_AUTO` | *(tyhjä)* | `1` tekee lisääjästä automaation (sama kuin `--auto`): runkoon tulee marker ja katto tarkistetaan |
| `RUN_ISSUES_EPIC_LOG` | *(tyhjä)* | `1` kirjaa lisäyksen myös epicin tapahtumalokiin (`lib/epic-log.sh`), kun loki on asennettu; muuten pelkkä epicin kommentti |

### Self-update (`self-update.sh`, #112)

LaunchAgent (StartInterval 3600), joka pitää asennetun paketin ajan tasalla: kehittäjäkoneella
vartioitu `git pull --ff-only` + `install.sh`, ylläpitäjän submodule-koneella vain `install.sh`
(pull ohitetaan aina, §4/§11). Ei host-porttia — opt-in on agentin bootstrap. Sourceaa saman
`poller.env`in kuin pollerit. Ohjaa oman stdout/stderrinsä `run-issues-self-update.{stdout,stderr}.log`iin
ja rotatoi kolme lokiaan `RUN_ISSUES_LOG_MAX_BYTES`illa (ennen `exec`-uudelleenohjausta, §6
`lib/log-rotate.sh`). **Asennuksen jälkeen ajaa arkistointivaiheen (#128):** iteroi watchlistin
repot ja kutsuu `archive_sweep_repo`n (`lib/archive.sh`) kullekin — terminaalitilaisten,
ikääntyneiden ja PR:ttä vailla olevien run-dirien siirto `run-issues-archive/`iin
(`RUN_ISSUES_ARCHIVE_AFTER_DAYS`). Vaihe on idle-portin **takana** (elävä ajo ⇒ koko tikki
ohitetaan, joten tiedostosiirrot eivät kilpaile ajavan orkestraattorin kanssa) ja best-effort
(repon virhe lokitetaan, ei kaada tikkiä). Poller ei aja tätä — kiintiö- ja aikakriittinen polku
(#128 päätös 5).

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_SELF_UPDATE` | `1` | `0` = ohita tikki (kill-switch), myös käyttäytymismuutosten skannaus (#496). Luetaan `poller.env`istä |
| `RUN_ISSUES_ARCHIVE_AFTER_DAYS` | `30` | Ikäraja (vrk), jonka ylittävä terminaalitilainen + PR:tön run-dir siirretään `.claude/run-issues-archive/`iin arkistointivaiheessa (#128, `lib/archive.sh`). `0` tai alle poistaa arkistoinnin käytöstä (kill-switch samalla perusteella kuin muut portit — uusi vaihe ei saa olla syy siihen, ettei tikki toimi). Luetaan `poller.env`istä |
| `RUN_ISSUES_SELF_UPDATE_INSTALL` | *(pakettijuuren `install.sh`)* | **Testien injektiopiste** asennusvaiheen kutsulle, `RUN_EPIC_ORCHESTRATE`-mallin mukaan. Ei käyttäjäkonfiguraatio |
| `RUN_ISSUES_HOME` | *(scriptin oma `SCRIPT_DIR`)* | Pakettijuuri, johon git-operaatiot, versiorivi ja asennusvaihe kohdistuvat. Testien injektiopiste, luetaan vain ympäristöstä |
| `RUN_ISSUES_WATCHLIST` | *(tyhjä)* | Idle-portin lukema watchlist (sama resolvointi kuin pollerilla). Elävä ajo (`run.json` `initialized`, host == tämä kone) jossain watchlistin repossa ⇒ koko tikki ohitetaan |
| `RUN_ISSUES_LOG_DIR`, `RUN_ISSUES_LOG_MAX_BYTES`, `RUN_ISSUES_POLLER_ENV_FILE`, `RUN_ISSUES_LAUNCH_AGENTS_DIR` | *(kuten pollerit / asennin)* | Lokihakemisto + rotaatioraja, poller.env-polku, ja LaunchAgent-hakemisto uuden plistin havaitsemiseen (bootstrap-NOTE) |

### Kokonaistila (`status.sh`, #59)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_WATCHLIST` | *(tyhjä)* | Watchlistin override. **Sama semantiikka kuin pollerilla:** asetettuna se on ainoa ehdokas — osumaton override on virhe (exit 2), ei fallback. Ilman overridea sama resolvointijärjestys kuin pollereilla (`poller_resolve_watchlist`) |
| `RUN_ISSUES_STALE_AFTER` | `3600` | Jumiutumisraja `idle_seconds`-vertailulle ja `running`/`stalled`-luokittelulle. **Sama muuttuja kuin pollerilla tarkoituksella:** näkymä ja poller eivät saa olla eri mieltä jumiudesta. `--stale-after` ohittaa |
| `RUN_ISSUES_STATUS_TAIL_LINES` | `40` | Montako riviä `state.jsonl`in **hännästä** luetaan per ajo (`pr_local_verdict` + `idle_seconds`). Tiedostoa ei lueta koskaan kokonaan (mitattu reunaehto: `state.jsonl` on 345 MB / 99,7 % PR-vahtikohinaa) — vain `tail -n N` |
| `RUN_ISSUES_STATUS_CACHE_FILE` | `${XDG_CACHE_HOME:-$HOME/Library/Caches}/run-issues/status-github.json` | **Vain `--github` (#60).** GitHub-rikastuksen TTL-cache, avaimena owner/repo. Atominen kirjoitus (`mktemp`+`mv -f`) |
| `RUN_ISSUES_STATUS_CACHE_TTL` | `300` | **Vain `--github`.** Cachen tuoreusikkuna sekunteina. `--cache-ttl <s>` ohittaa, `--no-cache` pakottaa haun. Vertailu on **eksklusiivinen** (`age < ttl`, #147): `0` poistaa owner-cachen käytöstä samalla semantiikalla kuin `DETAIL_TTL=0` poistaa carry-forwardin (kaksi TTL-vertailua ovat samaa mieltä rajatapauksesta). Sivuseuraus: 300 s:n TTL on tuore välillä 0…299 s aiemman 0…300 s sijaan — käytännön merkitys olematon, mutta ilman eksklusiivisuutta `--cache-ttl 0` tarjoili saman sekunnin sisällä kirjoitetun merkinnän cachesta, mikä teki `tests/test-status-github.sh`:sta ei-deterministisen |
| `RUN_ISSUES_STATUS_DETAIL_TTL` | `86400` | **Vain `--github` (#125).** Per-merkintä-TTL suljettujen issueiden detail-luvuille (`status_github_issue_detail`: tila, sulkusyy, otsikko, labelit). Toisin kuin owner-laajuinen `CACHE_TTL`, joka koskee PR/issue/epic-listoja, detail on **terminaalitilan** tieto ⇒ se **kannetaan cache-missin yli** ja luetaan uudelleen vasta kun merkinnän `fetched_epoch` on tätä vanhempi. Vakaassa tilassa poistaa ~318 turhaa `gh issue view` -kutsua per päivitys (mitattu Studiolla). `0` poistaa carry-forwardin (detail luetaan joka missillä). Aikaleimaton legacy-merkintä käsitellään vanhentuneena (kertaluontoinen luku deployn jälkeen). `--no-cache` ohittaa carry-forwardin kokonaan |
| `RUN_ISSUES_STATUS_HUMAN_QUEUE_PAGES` | `5` | **Vain `--github` (#414).** Sivukatto `human_queue`-sweepin REST-listauksille (avoimet PR:t per repo, tapahtumat per jonossa oleva PR, kommentit per `needs-human`-PR), 100 riviä sivulla. Katon täyttävä PR-listaus merkitsee repon `human_queue.repos_truncated`-listaan; katkennut tapahtumaluku palaa luontiaikaan (`waiting_source: "created"`). Katkennut kommenttiluku jättää `held`-kentän pois. Virheellinen tai `0` ⇒ oletus |
| `RUN_ISSUES_LOG_DIR` | *(kuten pollerit)* | Hakemisto, josta `audit_results[]` (#373) lukee auditointien tila- ja tulostiedostot. Vain luku |
| `RUN_ISSUES_NOTICE_DAYS` | `30` | Ikkuna (vrk), jonka sisällä koneelle tulleet käyttäytymismuutosten ilmoitukset näkyvät: `--human`-osio `KÄYTTÄYTYMISMUUTOKSET` ja JSONin top-level `notices[]` (#496). Ilmoitukset kirjoittaa `self-update.sh` lokihakemiston tiedostoon `.behavior-notices.jsonl` (tila: `.behavior-notice-head`, `lib/behavior-notice.sh`). Kelvoton arvo ⇒ oletus |
| `RUN_ISSUES_HOME` | *(scriptin oma hakemisto)* | Testien injektiopiste, luetaan vain ympäristöstä |

`--github` lukee myös PR-vahdin togglet (`PR_WATCH_ENABLE_CONFLICT_RESOLUTION`,
`PR_WATCH_ENABLE_CI_REPAIR`, `PR_WATCH_MERGE_LABEL`) päättääkseen `pr_decide_verdict`in — oletus
`1`/`1`/`auto-merge` (sama kuin pollerit, jotka näitä repoja oikeasti hoitavat), jotta verdict
kertoo mitä vahti **tekisi juuri nyt**. GitHub App -identiteetti kunnioitetaan jos konfiguroitu
(`gha_with_token`, §8, GitHub App -env).

### Kooste (`status-digest.sh`, #61)

Kaikki valinnaisia; `examples/status-digest.env.example` dokumentoi ne. Flag voittaa
env-muuttujan, joka voittaa oletuksen. Env-tiedosto sourcetaan **ensin** (kuten `poller.env`),
joten sen arvot ovat oletuksia joita lippu yhä ohittaa.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_DIGEST_ENV_FILE` | `$HOME/.config/run-issues/digest.env` | Ensin sourcettava konfiguraatiotiedosto. Puuttuva = oletukset. **Ei salaisuuksia** — `gws` kantaa omat tunnisteensa |
| `RUN_ISSUES_DIGEST_TO` | *(tyhjä)* | Vastaanottaja(t), pilkuin. `--to` ohittaa. Tyhjä (eikä `--to`) ⇒ runko stdoutiin |
| `RUN_ISSUES_DIGEST_MAX_SILENCE` | `7` | Hiljaisuusraja vuorokausina: muuttumatonkin tilanne lähetetään tämän jälkeen (hiljaisuus ≠ rikki). `--max-silence` ohittaa; `0` poistaa heartbeatin. Mitataan aina aiempaa lähetystä/baselinea vasten (epoch 0 = ensiajo ≠ ylitys). Sama ikkuna rajaa koosteen vaiheittaiset kulutusmediaanit (#307); `0` ⇒ 7 vrk |
| `RUN_ISSUES_DIGEST_MIN_CLASS` | `stalled` | Alin mukaan otettava luokka: `attention` (vain ihmistä vaativat) tai `stalled` (attention + jumittuneet/orvot). `--min-class` ohittaa |
| `RUN_ISSUES_DIGEST_MAX_ROWS` | `10` | Rivikatto per `class_reason`-ryhmä ennen "…ja M muuta" |
| `RUN_ISSUES_DIGEST_SUBJECT_PREFIX` | `run-issues -kooste` | Otsikon etuliite |
| `RUN_ISSUES_DIGEST_GWS` | `gws` | Lähetyskomento, jonka perään liitetään `gmail +send --to … --subject … --body …`. Arvo on komento ja sen kiinteät alkuargumentit välilyönnein eroteltuina (sama sanakonventio kuin `RUN_ISSUES_CLAUDE_CMD`illa): arvoa ei evaluoida, sanoja ei glob-laajenneta eikä shellin lainausmerkkejä tulkita. Siksi tiliä ensimmäisenä argumenttina ottava wrapper toimii sellaisenaan (`"<wrapper> <tili>"`). Pelkkä `gws` lähettää sen yhden jaetun kirjautumisen tililtä. Epäonnistunut lähetys kirjaa komennon nimen ja exit-koodin, ei tulostetta (exit 3). Myös testien injektiopiste (osoita olemattomaan ⇒ stdout-polku) |
| `RUN_ISSUES_DIGEST_FIX_RATE` | `0` | **#314.** `1` = jälkikorjausmittari päälle oletuksena (sama kuin `--fix-rate`). Koosteen **ainoa** GitHub-kutsuja tekevä osa: watchlistin (`status.sh`:n `sources.watchlist`) jokaiselle repolle jaksolla yhdistetyt `auto-run/`-PR:t, peruutetut (revert-commit tai revert-PR) ja jälkikorjatut (myöhempi issue tai PR viittaa PR:ään). Kolme REST-listausta per repo (`pulls`, `commits`, `issues`), lisäsivu vain jos jakso ulottuu sinne (§5.4, §5.2). Fail-soft: virhe merkitsee repon rivin eikä muuta exit-koodia; kutsuraja pysäyttää kierroksen eikä kirjoita takarajaa (§5.1). Ei sormenjäljessä |
| `RUN_ISSUES_DIGEST_FIX_WINDOW_DAYS` | `14` | **#314.** Mittarin jakso vuorokausina, päättyy syötteen `generated_at`iin. Positiivinen kokonaisluku, muuten exit 1 |
| `RUN_ISSUES_DIGEST_FIX_MAX_PAGES` | `5` | **#314.** Sivukatto (100 riviä/sivu) per REST-listaus. Katon ylittyessä repon rivi merkitään katkenneeksi, jottei vajaa lista näytä nollalta |
| `RUN_ISSUES_DIGEST_STATE_FILE` | `${XDG_STATE_HOME:-$HOME/.local/state}/run-issues/last-digest.sha` | Sormenjälkitiedosto. Rivi 1 = sha256, rivi 2 = viimeisin lähetys-epoch. Kirjoitetaan atomisesti (`mktemp` + `mv -f`) |

### Evolutionin havaintojen kooste (`evolution-digest.sh`, #315)

Käsin ajettava, puhtaasti lukeva raportti. Lippu voittaa env-muuttujan. `--claude` käyttää
lisäksi `lib/claude-call.sh`:n asetuksia (`RUN_ISSUES_CLAUDE_CMD`, `RUN_ISSUES_CLAUDE_MODEL` jne.),
ja koneen `env`-tiedosto sourcetaan sitä varten kuten orkestraattorissa (kutsuja voittaa
`RUN_ISSUES_*`-nimiavaruudessa).

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_EVOLUTION_DIGEST_DAYS` | `30` | Jakson pituus vuorokausina, mitattuna ajon `finished_at`ista (varalla `started_at`). `--since` ohittaa |
| `RUN_ISSUES_EVOLUTION_DIGEST_MIN` | `2` | Montako eri ajoa aihe tarvitsee, jotta se lasketaan toistuvaksi (vähintään 2). `--min-count` ohittaa |
| `RUN_ISSUES_WATCHLIST` | *(tyhjä)* | Watchlistin ohitus, sama semantiikka kuin pollerissa. `--watchlist` ohittaa |

### Katselmoijan regressioaineisto (`review-eval.sh`, #471)

Käsin ajettava. `run` käyttää lisäksi `lib/claude-call.sh`:n asetuksia (`RUN_ISSUES_CLAUDE_CMD`,
porttiaskeleen malli ja effort jne.), ja koneen `env`-tiedosto sourcetaan kuten
orkestraattorissa (kutsuja voittaa `RUN_ISSUES_*`-nimiavaruudessa).

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_REVIEW_EVAL_DIR` | `${XDG_DATA_HOME:-$HOME/.local/share}/run-issues/review-eval` | Aineistohakemisto; tapaukset tiedostoissa `cases/<owner>__<repo>__<pr>.json`. Ei paketin eikä kohderepon sisällä, koska tapaus sisältää toisten repojen koodia ja issuetekstiä. Myös testien injektiopiste |
| `RUN_ISSUES_REVIEW_EVAL_TIMEOUT` | `1800` | Katselmointikutsun aikakatto sekunteina (`call_claude`n `RUN_ISSUES_CLAUDE_TIMEOUT`) |
| `RUN_ISSUES_REVIEW_EVAL_GIT_TIMEOUT` | `600` | Väliaikaisen kloonin `git clone`/`fetch`-aikakatto sekunteina |
| `RUN_ISSUES_REVIEW_EVAL_LINE_SLACK` | `10` | Montako riviä löydöksen rivi saa poiketa tunnetusta rivistä, jotta se lasketaan osumaksi. Rivitön tunnettu sijainti osuu pelkällä tiedostolla |

### Statussivun renderöinti (`status-render.sh`, #62, #78)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_STATUS_OUT_DIR` | `${XDG_STATE_HOME:-$HOME/.local/state}/run-issues/www` | Hakemisto, johon `index.html` ja `status.json` kirjoitetaan. `--out-dir` ohittaa |
| `RUN_ISSUES_RENDER_GITHUB` | `0` | **#78.** `1` = LaunchAgent-polku (ilman `--input`ia) ajaa `status.sh --github`in, jolloin sivulle tulee issue-otsikot (`github.issue_title` rivin pääteksti) ja CI/mergevalmius-chipit avoimen PR:n riveille. Fail-soft: jos `--github`-ajo epäonnistuu kokonaan (exit ≠ 0/3), skripti putoaa paikalliseen luentaan ja renderöi V1-sivun. `status.sh --github` on itsekin fail-soft (repon verkkovirhe → `repos_failed`, ei kaada), joten fallback on varajärjestely. `0` = pelkkä paikallinen luenta, bitilleen kuin ennen #78:aa. Vaikuttaa vain no-`--input`-polkuun. **Otsikot sivulla → sivua ei saa altistaa julkisesti (README §7.8).** Asennusesimerkissä (`examples/run-issues-poller.env.example`) oletukseksi `1` |
| `RUN_ISSUES_LOG_DIR` | macOS: `$HOME/Library/Logs`; muut: `${XDG_STATE_HOME:-$HOME/.local/state}/run-issues/logs` | Skripti ohjaa oman stdout/stderrinsä `status-render.stdout.log`/`.stderr.log`-tiedostoihin täältä, kun ei aja TTY:llä (plistissä ei loki-avaimia, §11) |
| `RUN_ISSUES_HOME` | *(scriptin oma hakemisto)* | Testien injektiopiste; myös `status.sh`:n sijainti LaunchAgent-polulla (ilman `--input`ia) |
| `RUN_ISSUES_ACTION_BASE` | *(tyhjä)* | **#77.** Toimintopalvelun URL selaimen näkökulmasta (esim. `http://studio:8081`). Asetettuna `status-render.sh` upottaa sivulle base-URLin + jaetun tokenin (`<meta>`) ja renderöi viisi toimintonappia; JS POSTaa palveluun. **Tyhjä = puhdas V1-lukupinta, ei nappeja** (koko V2 opt-in). Token vain `index.html`iin, ei koskaan `status.json`iin |

### Ohjaamon toimintopalvelu (`action-server.sh`, `action-dispatch.sh`, #77)

Tailnetiin sidottu HTTP-toimintopalvelu, joka delegoi neljä Ohjaamo-nappia olemassa oleville
skripteille/labeleille. `action-server.sh` (bash) omistaa elinkaaren; `lib/action-service.py`
(Python-stdlib) omistaa socketin + autentikoinnin; `action-dispatch.sh` (bash) delegoi. **Sama
host-portti ja lokirotaatio kuin pollereilla** (§7 poller-taulukko); `poller.env` on sama
konfiguraatiokanava (LaunchAgent-ympäristöttömyys).

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_ACTION_HOSTS` | *(ei oletusta — pakollinen)* | Host-portti, sama muoto ja semantiikka kuin `RUN_ISSUES_POLLER_HOSTS`, myös oletuksen puuttuminen. Ei osumaa ⇒ palvelu exittaa 0 luomatta mitään; asettamatta sama, lisäksi yksi selittävä rivi |
| `RUN_ISSUES_ACTION_BIND` | `tailscale ip -4` ensimmäinen | Bind-osoite. **Ei koskaan wildcard**: jos tyhjä eikä Tailscale-osoitetta ratkea ⇒ exit 3 (launchd yrittää uudelleen — boot-ennen-tailnetiä-toipuminen). Testit asettavat `127.0.0.1` |
| `RUN_ISSUES_ACTION_PORT` | `8081` | Kuunneltava portti (8080 on Caddyn) |
| `RUN_ISSUES_ACTION_ALLOWED_USERS` | *(tämän noden oma tailnet-omistaja)* | Sallittujen LoginName-lista (CSV). Oletus resolvoidaan `tailscale status --json`illa. **Luottamusraja on tailnet-käyttäjä, ei laite** — myös puhelin/läppäri läpäisee (haluttu). Tyhjä ⇒ fail-closed exit 4 |
| `RUN_ISSUES_ACTION_ORIGIN` | `http://<bind>:8080` | Sallittujen Origin-headerien valkolista (CSV). CSRF-kerros 1 |
| `RUN_ISSUES_ACTION_TOKEN_FILE` | `$HOME/.config/run-issues/action-token` | Jaettu token (`lib/action-token.sh`, mode 0600). CSRF-kerros 3 |
| `RUN_ISSUES_TAILSCALE_BIN` | *(resolvoidaan)* | Tailscale-CLI:n polku: env → `command -v` → app-nippu → brew. Ei raakaa LocalAPI:a (standalone-variantilla ei socketia). Testien shim-piste |
| `RUN_ISSUES_ACTION_PYTHON` | `python3` | Python-tulkin ohitus |
| `RUN_ISSUES_LOG_DIR`, `RUN_ISSUES_LOG_MAX_BYTES` | *(kuten pollerit)* | Palvelun stdout/stderr + audit-loki (`run-issues-action.audit.log`) tänne; rotaatio samalla rajalla. Audit-loki rotatoidaan **avaa–append–sulje**-kuviolla (pitkäikäinen daemon ei rotatoisi jo avattua fd:tä) |

### PR-vahti

**Missä tiedostossa `PR_WATCH_*` vaikuttaa** (#375). Poller välittää vahdille komentorivillä
**jokaisen** asetetun ja ei-tyhjän `PR_WATCH_*`-muuttujan — yksi sääntö nimiavaruuden yli, ei
nimilistaa, joten myös myöhemmin lisätty asetus kulkee ilman koodimuutosta. Siksi taulukon
jokainen asetus vaikuttaa pollerin ajossa `poller.env`istä. Komentorivin etuliite on vahdille
kutsujan asettama arvo, joten jos sama `PR_WATCH_*` on molemmissa tiedostoissa, **`poller.env`
voittaa `env`-tiedoston** pollerin käynnistämässä vahdissa. Käsin ajettu `pr-watch.sh` lukee vain
ympäristönsä ja `env`-tiedoston. Tyhjää arvoa ei välitetä, koska tyhjä etuliite peittäisi
`env`-tiedoston arvon.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `PR_WATCH_AUTO` | `0` | `1` = ei interaktiivisia kehotteita |
| `PR_WATCH_MERGE_LABEL` | `auto-merge` | Label, joka sallii auto-mergen |
| `PR_WATCH_LABELS_CSV` | *(tyhjä)* | Label-suodatin scan-tilassa |
| `PR_WATCH_TICK_LOG` | *(tyhjä)* = `${RUN_ISSUES_LOG_DIR}/pr-watch-ticks.jsonl` (lokihakemisto, kun `RUN_ISSUES_LOG_DIR` puuttuu) | Tikkiloki (#444): jokainen `pr-watch.sh`-ajo lisää tiedostoon **tasan yhden JSON-rivin**, myös varhaisesta poistumisesta (gh-portin exit 9, tyhjän scanin exit 2). Kentät: `ts` (ISO 8601 UTC), `taso` (`error`, kun `virheet` > 0; `warn`, kun merge-yrityksiä oli mutta mergeä ja tilamuutoksia ei — jumin tunnusmerkki; muuten `info`), `viesti`, `repo`, `remote` (`--remote` tai `all`), `prs` (käsitellyt PR:t), `merge_yritykset` (jokainen `gh pr merge`, myös `--merge`-varapolku), `mergetty`, `tilamuutokset` (`state.jsonl`-kirjaukset havaintotrion `pr_watch_started` / `pr_classified` / `pr_watch_skipped` ulkopuolelta — havainnot eivät muuta tilaa ja juuri ne toistuivat jumissa), `pidatetty` (`needs-human`-pidätys, myös hiljainen toisto, sekä tällä tikillä tehty luovutus ihmiselle tai datamigraatiopidätys), `ohitettu_luonnos` (myös hiljainen toisto), `virheet` (`gh pr view` -virhe, `SKIP_UNKNOWN`, migraatiovirhe, kutsurajahavainto, gh-portti; GitHubin torjuma merge **ei** ole virhe vaan näkyy `warn`-tasona) ja `exit`. Kirjoitusvirhe menee vain stderriin eikä muuta paluukoodia. PR-vahdin poller kiinnittää resolvoidun polun tähän muuttujaan jokaiselle vahdille ja rotatoi tiedoston `RUN_ISSUES_LOG_MAX_BYTES`-rajalla |
| `PR_WATCH_ENABLE_CONFLICT_RESOLUTION` | `0` (poller nostaa `1`:ksi) | AI-avusteinen rebase-konfliktin ratkaisu |
| `PR_WATCH_CONFLICT_TIMEOUT` | `1800` | Konfliktinratkaisun aikakatto |
| `PR_WATCH_ENABLE_CI_REPAIR` | `0` (poller nostaa `1`:ksi) | AI-avusteinen punaisen CI:n korjaus (FIX_CI, ks. §8) |
| `PR_WATCH_MAX_CI_REPAIRS` | `1` | CI-korjauksen yrityskatto per PR (johdetaan run-dirin tapahtumalogista) |
| `PR_WATCH_CI_REPAIR_TIMEOUT` | `1800` | CI-korjauksen claude-kutsun aikakatto |
| `PR_WATCH_CI_LOG_MAX` | `60000` | Agentin promptiin syötettävän CI-lokiotteen kokokatto (tavua) |
| `PR_WATCH_CI_MAX_POLLS` | `40` | CI-odotuksen kierrosten määrä |
| `PR_WATCH_CI_POLL_SECS` | `15` | CI-odotuksen kierrosväli (40 × 15 s = 10 min) |
| `PR_WATCH_CI_NO_REPORT_MAX` | `3` | Montako kierrosta valvojan itse pushaaman headin CI saa olla antamatta tulosta ennen kuin PR pidätetään ihmiselle (#525): `needs-human`-label, kommentti, jonka mukaan CI ei raportoinut (ei väitä sitä punaiseksi), ja ajo `blocked/ci_not_reported_pr_<n>`. Ensimmäinen kierros on itse pushin jälkeinen odotus (`PR_WATCH_CI_MAX_POLLS` × `PR_WATCH_CI_POLL_SECS`); jokainen myöhempi on valvojan kierros, jolla saman headin CI odottaa yhä. Aikakatkaisu yksin ei siis pidätä, eikä head, jonka joku muu pushasi odotuksen aikana, pidätä lainkaan: ajo päätetään seuraavalla kierroksella uutta headia vasten. Muiden PR:ien odottava CI ei laske kierroksia. Ei-numeerinen tai `0` ⇒ oletus |
| `PR_WATCH_CI_EMPTY_GRACE_SECS` | `120` | Pushin jälkeen tyhjä tarkistuslista pushatulla SHA:lla on `PENDING`, kunnes se on pysynyt tyhjänä tämän ajan; sen jälkeen `GREEN` (repo ilman CI:tä, #354). **Ei koskaan `GREEN`, jos PR:llä oli tarkistuksia ennen pushia**: repossa on silloin CI, ja tyhjä lista tarkoittaa vain, ettei GitHub ole vielä rekisteröinyt niitä — odotus aikakatkeaa ihmiselle. Aika lasketaan kierroksista (kierros × `PR_WATCH_CI_POLL_SECS`). Pidä pienempänä kuin (`PR_WATCH_CI_MAX_POLLS` − 1) × `PR_WATCH_CI_POLL_SECS`, muuten CI:tön repo aikakatkeaa hyväksynnän sijaan |
| `PR_WATCH_ENABLE_SECURITY_GATE` | `0` (poller nostaa `1`:ksi) | Merge-hetken tietoturvaportti (#334): agentti katselmoi PR:n lopullisen diffin ennen jokaista mergeä, ja löydökset korjataan tai PR pidätetään (exit 10). README §7.12 |
| `PR_WATCH_MAX_SECURITY_FIXES` | `1` | Tietoturvalöydösten korjausyritysten katto per PR (`merge_gate_fix_attempted`, luetaan `state.jsonl`in hännästä) |
| `PR_WATCH_SECURITY_REVIEW_TIMEOUT` | `1800` | Tietoturvakatselmuksen kutsun aikakatto (claude tai codex) |
| `PR_WATCH_SECURITY_FIX_TIMEOUT` | `1800` | Tietoturvakorjauksen claude-kutsun aikakatto |
| `PR_WATCH_SECURITY_HOLD_MIN_SEVERITY` | `high` | Lievin vakavuus, joka pidättää mergen (`critical`, `high`, `medium`, `low`). Rajan alittavat löydökset raportoidaan PR-kommentissa ilman pidätystä. **Kohderepon `.claude/run-issues.json` `.security.hold_min_severity` voittaa tämän**, ks. alla. Tuntematon arvo ⇒ tiukin (`low`), fail-closed |
| `PR_WATCH_SECURITY_REVIEWER` | `claude` | Tietoturvakatselmuksen katselmoija: `claude` tai `codex` (#335). Toinen malliperhe näkee eri asioita kuin koodin kirjoittaja. Korjaukset tekee aina Claude-agentti. Codex on valinnainen, eikä paketti asenna sitä. Jos `codex` on valittu mutta CLI puuttuu, kaatuu tai tuottaa jäsentymättömän tuloksen, tai arvo on tuntematon, katselmus ei toteutunut ⇒ PR pidätetään (exit 10). **Portti ei koskaan vaihda hiljaa Claudeen eikä päästä läpi.** Preflight tarkistaa Codexin vain, kun se on valittu |
| `PR_WATCH_CODEX_CMD` | `codex` | Codex-CLI:n kutsu (tokenit); ajuri lisää `exec --sandbox read-only --skip-git-repo-check --color never --output-last-message <step>.out -`. Oletus tarkistetaan `--version`-koettimella, ylikirjoitetusta vain ensimmäisen tokenin löytyminen. Testien injektiopiste tai oma ajuri |
| `PR_WATCH_ENABLE_SEMANTIC_CHECK` | `0` (poller nostaa `1`:ksi) | Semanttisen konfliktin merge-portti (#341), ajetaan tietoturvaportin jälkeen samalla mekanismilla. **Laukaisin ei kutsu agenttia:** REST-listaus (`pulls?state=closed&base=<base>&sort=updated`, `runner_merged_prs` — sama listaus kuin koherenssiauditoinnilla) ja paikallinen git. Listausta luetaan sivu kerrallaan (100 riviä) vain niin pitkälle kuin ikkuna ulottuu: seuraava sivu haetaan, jos sivu on täysi ja sen vanhin `updated_at` on ikkunan sisällä. Tavallisesti kutsuja on yksi, enintään kolme; jos kolmaskin sivu ulottuu yhä ikkunaan, PR:ää ei mergetä (rc 4), koska sisar voi jäädä näkemättä. Sisar on mergetty `auto-run/`-PR, jonka `merge_commit_sha` on basen first-parent-ketjussa ajon `started_at`-hetken jälkeen. Ikkuna alkaa ajon alusta eikä merge-basesta, koska vahdin rebase siirtää merge-basen basen kärkeen. Sisaren muutos on sen commitit edellisen sisaren jälkeen (rebase-merge on useita committeja). Väliin osuva ihmisen commit lasketaan seuraavalle sisarelle, mikä voi vain lisätä katselmuksen. Jos yksikään sisar ei jaa hakemistoa tämän PR:n kanssa (sama `dirname`, juuri = `.`), portti läpäisee. Muuten agentti saa sisarten diffit ja etsii kaksoistoteutusta, varjostavaa abstraktiota ja ristiriitaista konventiota. **Jo mergetty toteutus voittaa:** korjaus muuttaa vain tätä PR:ää, ja CI revalidoidaan. Epäonnistunut listaus ⇒ ei mergeä (rc 4), ei läpäisy. Ohimenevä virhe (verkko, 5xx, kiintiöraja) yritetään uudelleen seuraavalla tikillä; pysyvä (HTTP 401/403/404, joka ei ole kiintiöraja, tai muu kuin JSON-taulukko) pidättää PR:n ihmiselle `needs-human`-labelilla ja kommentilla, kun se toistuu `PR_WATCH_GATE_TRIGGER_FAIL_MAX` kertaa peräkkäin. Tulos kirjataan headin **ja** basen SHA:han. Kun korjaus pushaa uuden headin, portti ajetaan uudelleen haetulla basella ennen mergeä, joten korjauksen CI-odotuksen aikana mergetty sisar katselmoidaan. **Tunnettu rajoite:** ikkuna kulkee basen `--first-parent`-ketjua. Jos mainissa on `git pull` -merge, jonka ensimmäinen vanhempi on ihmisen paikallinen puoli ja toinen `origin/main`, ketju kulkee paikallista puolta pitkin. Silloin GitHubin mergeämät sisaret jäävät toisen vanhemman puolelle ikkunan ulkopuolelle, ja portti läpäisee ne näkemättä. README §7.13 |
| `PR_WATCH_MAX_SEMANTIC_FIXES` | `1` | Semanttisen konfliktin korjausyritysten katto per PR |
| `PR_WATCH_SEMANTIC_REVIEW_TIMEOUT` | `1800` | Semanttisen tarkistuksen claude-kutsun aikakatto |
| `PR_WATCH_SEMANTIC_FIX_TIMEOUT` | `1800` | Semanttisen korjauksen claude-kutsun aikakatto |
| `PR_WATCH_SEMANTIC_HOLD_MIN_SEVERITY` | `low` | Kuten tietoturvaportin raja, mutta oletus on tiukin: jokainen raportoitu konflikti korjataan tai pidätetään. **Kohderepon `.semantic.hold_min_severity` voittaa** |
| `PR_WATCH_SEMANTIC_CONTEXT_MAX` | `60000` | Promptiin syötettävien sisardiffien kokokatto (tavua); katkaistu konteksti nimeää `git diff` -komennon lopun lukemiseen |
| `PR_WATCH_REVIEW_HOLD_MIN_SEVERITY` | `medium` | Koodikatselmusportin (`review`) pidätysraja. **Portilla ei ole kytkintä:** se ajetaan jokaiselle PR:lle, jonka ajon `issue.json` kantaa `heavy-run`-labelia (`issue_run_path`), **sekä valvotun epicin lapsen PR:lle ajopolusta riippumatta** (#512), ja vain niille. Valvotun lapsen katselmus saa lisäksi epicin rungon ja sisarissueiden otsikot ja arvioi erikseen, toteuttaako muutos epicin tavoitetta (löydöksen sijainti `tavoite`). Tavoitetta koskeva pidätys kirjataan epicin lokiin `huomio`-tapahtumana `tavoite_pidatetty` kerran per head. Vanhemman lukuvirhe ⇒ ei mergeä tällä tikillä; valvonnan lukuvirhe ⇒ katselmoidaan. Ajetaan ensimmäisenä porteista, koska sen korjaukset ovat laajimmat. Agentti katselmoi lopullisen diffin toiminnallisten vikojen varalta ja saa issuen tekstin sekä ajon vahvistaman hypoteesin. **Kohderepon `.review.hold_min_severity` voittaa.** Puuttuva `issue.json` ⇒ ajoa ei tulkita raskaaksi. README §7.12 |
| `PR_WATCH_MAX_REVIEW_FIXES` | `1` | Koodikatselmuksen löydösten korjausyritysten katto per PR |
| `PR_WATCH_REVIEW_TIMEOUT` | `1800` | Koodikatselmuksen claude-kutsun aikakatto |
| `PR_WATCH_SAMPLE_DATA_TIMEOUT` | `600` | Valvotun epicin lapsen esimerkkidata-ajon aikaraja sekunteina (#512). Komento on watchlistin repomerkinnän `sample_data_command`, ja se ajetaan PR:n headissa ennen koodikatselmusta (`timeout --kill-after`, stdin `/dev/null`). Ympäristö on allowlist (#526): `env -i`, perityistä vain `PATH`, `LANG`, `LC_ALL`, `LC_CTYPE` ja `TZ`, `HOME`, `TMPDIR`, `XDG_*` ja `GH_CONFIG_DIR` ajon omaan väliaikaishakemistoon (koneen gh-kirjautuminen ei ole käytettävissä), sekä merkinnän `sample_data_env`-listan nimeämät muuttujat valvojan ympäristöstä. Muu ei periydy, ei myöskään GitHub Appin avainpolku ja tunnisteet tai valvojan env-tiedoston salaisuudet. Tämä ei ole hiekkalaatikko: tiedostojärjestelmä ja verkko ovat komennon käytettävissä. Merkinnän `sample_data_timeout_seconds` voittaa. Aikarajan ylitys, nollasta poikkeava paluuarvo, puuttuva timeout-ohjelma tai worktreetä muuttanut komento on deterministinen `high`-löydös sijainnilla `esimerkkidata`, jota tarkastaja ei voi kumota. Ilman avainta ei ajeta mitään |
| `PR_WATCH_SAMPLE_DATA_MAX_BYTES` | `20000` | Esimerkkidata-ajon tulosteen kokokatto katselmuksen kontekstissa; katkaistusta tulosteesta näytetään loppu (#512) |
| `PR_WATCH_REVIEW_FIX_TIMEOUT` | `1800` | Koodikatselmuksen korjauksen claude-kutsun aikakatto |
| `PR_WATCH_REVIEW_VERIFY_TIMEOUT` | `600` | Koodikatselmuksen yhden löydöksen tarkastajakutsun aikakatto sekunteina (#474). Jokainen katselmoijan löydös annetaan yksinään tarkastajalle (prompti `19-gate-finding-verify`), joka yrittää kumota sen koodista ja selvittää, oliko vika base-haarassa jo ennen PR:ää. `REFUTED` ja `PRE_EXISTING` eivät pidätä mergeä, eivät mene korjaukseen eivätkä kuluta `PR_WATCH_MAX_REVIEW_FIXES`-kattoa; ne listataan PR:n kommenttiin perusteineen. Aikakatkaisu, käynnistysvirhe tai jäsentymätön vastaus luetaan `UNSURE`ksi, jolloin löydös säilyy. Tarkastaja, joka muuttaa worktreetä, mitätöi koko katselmuksen |
| `PR_WATCH_GATE_TRIGGER_FAIL_MAX` | `3` | Montako portin laukaisimen **pysyvää** virhettä (esim. sisarlistauksen 403/404) peräkkäin sallitaan ennen kuin PR pidätetään ihmiselle (`needs-human` + kommentti). Mikä tahansa portin myöhempi katselmus-, läpäisy- tai pidätyskirjaus nollaa laskurin; ohimenevät virheet eivät laske eivätkä nollaa. Ei-numeerinen tai `0` ⇒ oletus |
| `PR_WATCH_BASE_SYNC_TIMEOUT` | `60` | Aikakatkaisu (s) kullekin mergeä edeltävän kohdehaaratarkistuksen GitHub-kutsulle (#560). Ennen **jokaista** mergeä konfliktinratkaisun asetuksesta riippumatta PR:n head verrataan kohdehaaran nykyiseen kärkeen (`compare base...head`, `behind_by`). Jäljessä oleva head päivitetään GitHubissa (`update-branch` parametrilla `expected_head_sha`, ei pakkopushia), ja merge odottaa uuden headin vihreää CI:tä seuraavilla kierroksilla. Lukukelvoton tai aikakatkaistu vertailu ⇒ ei mergeä, uusi yritys seuraavalla kierroksella. Ilman `timeout`/`gtimeout`-binääriä kutsu ajetaan rajaamatta ja siitä kirjoitetaan lokirivi. Ei-numeerinen tai `0` ⇒ oletus |
| `PR_WATCH_MERGE_FAIL_MAX` | `3` | Montako GitHubin torjumaa merge-yritystä (`gh pr merge` epäonnistuu kummallakin strategialla) **samalla headilla** sallitaan ennen kuin PR pidätetään ihmiselle: `needs-human`-label, yksi kommentti GitHubin syyllä ja ajo `blocked/merge_failed_pr_<n>`. Uusi head aloittaa nollasta, ja labelin poisto virittää ajon uudelleen. Ilman tätä sama torjuttu yritys toistui joka kierroksella. Ei-numeerinen tai `0` ⇒ oletus |
| `PR_WATCH_GATE_TAIL_LINES` | `1000` | Montako riviä `state.jsonl`in hännästä merge-portti lukee (headin aiempi tulos, yritysmäärä). Hännän ulkopuolelle jäänyt kirjaus johtaa uuteen katselmukseen, ei ohitettuun |
| `PR_WATCH_ENABLE_DATA_MIGRATION_GATE` | `0` (poller nostaa `1`:ksi) | Datan tuhoavan migraation pidätys (#409), ajetaan **ennen** merge-portteja eikä kutsu agenttia (`lib/data-migration.sh`). Skannaa PR:n tuomat **lisätyt** rivit (`base...head` PR:n omalla remotella) tiedostoista, jotka osuvat oletuskuvioihin (`**/migrations/**/*.{sql,php,py,js,ts}`, `**/db/migrate/**/*.rb`) tai kohderepon `.claude/run-issues.json`-avaimen `.data_migration.paths` (taulukko glob-merkkijonoja, esim. `["scripts/backfill*"]`) kuvioihin. Avain **lisää** kuvioita oletusten rinnalle, ja se luetaan **base-haarasta**, joten PR ei voi kaventaa omaa skannaustaan. Tunnistettavat lauseet (kirjainkoosta riippumatta, sanarajoin): `DROP COLUMN`, `DROP TABLE`, `TRUNCATE`, `DELETE`, `UPDATE` ja rivi, jossa on sekä `ALTER` että `TYPE`. Tunnistus on tarkoituksella karkea sanahaku ilman SQL-jäsennystä. Ainoa poikkeus on viiteavaimen toimintoehto (`ON DELETE`/`ON UPDATE` + `CASCADE`, `RESTRICT`, `NO ACTION`, `SET NULL` tai `SET DEFAULT`, #466): se poistetaan rivistä ennen hakua, koska se on taulun määrittelyä eikä tuhoa dataa, ja ORM (esim. Drizzle) kirjoittaa sen jokaiseen viiteavaimeen. Rivin muut osat tarkistetaan, joten saman rivin `DELETE FROM` tai `DO UPDATE SET` osuu yhä. **Osuma tai skannaus, joka ei voinut ajaa** (ref ei resolvoidu, `git diff` kaatui, kelvoton avain) ⇒ PR:lle `manual-merge`-label ja yksi markerikommentti (`<!-- run-issues:data-migration-gate -->`) per head, exit 10. Jokainen head skannataan: pidätetty PR pysyy pidätettynä, koska sama muutos osuu uudelleen (labelia ja kommenttia ei kirjoiteta toiseen kertaan), eikä `manual-merge`-label yksin pidätä PR:ää — raskaan polun PR, jolle ihminen on lisännyt `auto-merge`n, mergeytyy ilman osumaa kuten ennenkin. Ilman merge-portteja merge sidotaan skannattuun headiin (`--match-head-commit`), ja merge-portin korjauksen siirtämä head skannataan uudelleen. README §7.14 |
| `RUN_ISSUES_GITLEAKS_BIN` | *(tyhjä)* = `command -v gitleaks` | Salaisuusskanneri (`lib/security-scan.sh`, #336). Polku, joka ei ole suoritettava ⇒ skanneri on "ei asennettu" (testit piilottavat koneen oikean skannerin näin). Vaatii `gitleaks git` -alikomennon (8.19+) |
| `RUN_ISSUES_OSV_SCANNER_BIN` | *(tyhjä)* = `command -v osv-scanner` | Riippuvuushaavoittuvuusskanneri, sama sääntö. Tarvitsee verkon; katkos näkyy epäonnistuneena skannerina (`low`-rivi), ei puhtaana tuloksena |
| `RUN_ISSUES_SECURITY_SCAN_TIMEOUT` | `600` | Yhden skannerikutsun aikakatto sekunteina (vain kun `timeout`/`gtimeout` on saatavilla). Aikakatkaisu = epäonnistunut skanneri |

**Pidätysrajassa repo voittaa koneen — tietoinen poikkeus §8:n "kutsuja voittaa" -säännöstä.**
Muualla konekohtainen arvo voittaa, koska asetus kuvaa konetta: aikakattoja, kiintiöitä,
polkuja. Pidätysraja taas kuvaa **sovellusta**: maksujärjestelmä ja sisäinen työkalu sietävät
eri riskin, ja sama repo voi olla kahden koneen vahdin alla. Jos koneen arvo voittaisi, repon
raja riippuisi siitä, kumpi kone sattuu mergeämään. Järjestys on siksi repo → kone
(`poller.env` tai `env`) → oletus `high`. **Repon arvo luetaan PR:n base-haarasta, ei
headista**, joten katselmoitava PR ei voi laskea omaa rajaansa. Rajamuutos tulee voimaan vasta,
kun se on mergetty. Kelvoton JSON tai tuntematon arvo tulkitaan tiukimmaksi (`low`).

#### Kriittisen korjauksen välitön vienti (`lib/critical-deploy.sh`, #506)

PR-vahti vie mergetyn kriittisen korjauksen tuotantoon heti, kun repon watchlist-merkintä
sallii sen. Vienti käynnistyy kahdesta kohdasta: vahdin oman mergen jälkeen (P8c) ja kun vahti
näkee muuta reittiä mergetyn PR:n ensimmäistä kertaa (`SKIP_CLOSED`, tila `MERGED`, ajo tältä
koneelta). Molemmat kutsuvat samaa moduulia, ja idempotenssimerkki estää saman mergen kaksoisviennin.

**Watchlistin repomerkinnän avaimet** (skalaareja, luetaan `poller_watchlist_repo_value`lla):

| Avain | Merkitys |
|---|---|
| `deploy_command` | Vientikomento, ajetaan `bash -c` repo-juuressa. Ympäristössä `RUN_ISSUES_DEPLOY_SHA` (tarkistettu oletushaaran commit — komento voi vaatia juuri sen, koska haara voi liikkua tarkistuksen ja viennin välissä) ja `RUN_ISSUES_DEPLOY_PR` |
| `deploy_health_url` | Terveysosoite; 2xx-vastaus aikarajan sisällä = onnistunut vienti |
| `deploy_production_commit_command` | Tulostaa tuotannossa olevan commitin (7–40 heksamerkkiä) |
| `deploy_immediate_label` | Issuen label, joka sallii välittömän viennin. Oletusta ei ole |

Ilman yhtäkään avainta mitään ei tapahdu (ei gh-kutsua, ei levykirjoitusta). Vajaa asetus
kirjaa yhden `huomio`-tapahtuman per merge eikä vie mitään.

**Ehdot (fail-closed: jokainen lukuvirhe = ei vientiä, `huomio`-tapahtuma ehdon nimellä):**
`label` — mergetyn PR:n issuella on label; `lisaaja` — labelin viimeisimmän lisääjän hyväksyy
sama luottamussääntö kuin epicin valvonnassa (`lib/epic-supervise.sh`: ihminen, jolla on
`admin`-, `maintain`- tai `write`-oikeus, ei botti eikä runnerin App), eikä lisääjä ole vahdin oma
paljas `gh api user` -login; `tuotannon_commit` — tuotannon commit saadaan
selvitettyä; `ikkuna` — välin `<tuotanto>...<oletushaara>` jokainen commit kuuluu mergettyyn PR:ään,
jonka jokaisella issuella (`closingIssuesReferences` + runner-haaran issuenumero) on sama
ihmisen lisäämä label, ja mergetyn PR:n commit on välillä. **Personal-account-tilassa** ihmisen
ja runnerin login on sama, joten vienti ei lähde koskaan — erillinen runner-identiteetti (App)
on käyttöönoton edellytys.

**Kirjaus:** `${RUN_ISSUES_LOG_DIR}/deploy/<owner>__<repo>.jsonl` (`laji` = `vienti_onnistui`,
`vienti_epaonnistui` tai `vienti_ohitettu`; `luokka` = `eteneminen`, kun vienti onnistui, muuten
`huomio`: viennin vika on kohderepon asetuksissa eikä runnerissa, joten epäonnistuminen tuottaa
epicin ilmoituksen eikä koskaan `runner-anomaly`-issueta), epicin lapsella lisäksi epicin tapahtumaloki, sekä PR-kommentti. Vientikomennon
tuloste menee vain vahdin omaan lokiin. Merkki
`${RUN_ISSUES_LOG_DIR}/deploy/<owner>__<repo>/pr-<N>-<merge-sha>` luodaan ennen arviointia;
epäonnistunutta vientiä ei yritetä uudelleen eikä peruta. Jos mergen commitia ei saada luettua
tai merkkiä ei voi luoda, vientiä ei tehdä, ja siitä kirjataan `huomio` (ehto `mergen_commit`
tai `merkki`). Pollerin `scan_finished` odottaa purussa viennin päätöstä vain ajolta, jonka PR:n
vahti vielä lukee (valmis ajo tai `needs-human`-luovutus). Vahdin pidätys koskee vain avointa
PR:ää, joten ihmisen labelia poistamatta mergeämä PR luokitellaan ja ajo puretaan. Ilman `timeout`/`gtimeout`-ohjelmaa ei viedä.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_DEPLOY_TIMEOUT` | `900` | Vientikomennon aikaraja sekunteina |
| `RUN_ISSUES_DEPLOY_COMMIT_TIMEOUT` | `60` | Tuotannon commitin selvityskomennon aikaraja |
| `RUN_ISSUES_DEPLOY_HEALTH_TIMEOUT` | `300` | Terveysodotuksen kokonaisdeadline |
| `RUN_ISSUES_DEPLOY_HEALTH_INTERVAL` | `10` | Terveyskyselyjen väli (myös yksittäisen `curl --max-time`-kutsun yläraja) |
| `RUN_ISSUES_DEPLOY_MAX_COMMITS` | `50` | Commit-ikkunan katto; ylitys = ehto `ikkuna` ei todennettu |
| `RUN_ISSUES_DEPLOY_SHA`, `RUN_ISSUES_DEPLOY_PR` | — | Moduulin vientikomennolle asettamat arvot, eivät asetuksia |

### Tietoturva-auditointi (`security-audit.sh`, #339)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_SECURITY_AUDIT_AUTO_RUN_MIN_SEVERITY` | `high` | Lievin vakavuus, jonka löydösissue saa poimintalabelit (`critical`, `high`, `medium`, `low` tai `none`). Rajan alittavat luodaan ilman niitä. Luetaan ympäristöstä (kutsuja tai `env`-tiedosto), muuten `poller.env`:stä — vain tämä yksi muuttuja, alikuoressa. **Kohderepon `.claude/run-issues.json` `.security.audit_auto_run_min_severity` voittaa tämän** samalla perusteella kuin pidätysrajassa; repon arvo luetaan remoten oletushaarasta. Tuntematon arvo tai kelvoton JSON ⇒ `none`: issuet luodaan, mutta mikään ei käynnisty itsestään (turvallinen suunta on päinvastainen kuin merge-portissa) |
| `RUN_ISSUES_SECURITY_AUDIT_DEPENDENCY_AUTO_MERGE` | `true` | Saako riippuvuuslöydös, joka saa poimintalabelit, myös merge-labelin (`PR_WATCH_MERGE_LABEL`, `poller_merge_label`), jolloin sen PR mergeytyy merge-porttien kautta ilman ihmistä (#397). Agentin koodilöydös ei saa merge-labelia koskaan. Ketju: kohderepon `.security.dependency_auto_merge` (oletushaarasta) > watchlistin repomerkinnän `security_dependency_auto_merge` > tämä (ympäristö, muuten `poller.env`) > oletus `true`. Kelpaa `true`/`false`, `1`/`0`, `yes`/`no`, `on`/`off`. Tuntematon arvo tai kelvoton JSON ⇒ `false`: turvallinen suunta on ihmisen merge |
| `RUN_ISSUES_SECURITY_AUDIT_TIMEOUT` | `3600` | Auditointiagentin kutsun aikakatto sekunteina |
| `RUN_ISSUES_SECURITY_AUDIT_FETCH_TIMEOUT` | `300` | Remoten `git fetch`in aikakatto ennen auditointia |
| `RUN_ISSUES_AUDIT_RETRY_HOURS` | `24` | Pollerin ajastus (#340): montako tuntia epäonnistuneen tai kesken katkenneen auditoinnin käynnistyksestä on kuluttava ennen uutta yritystä. Koskee kaikkia auditointilajeja. Muu kuin positiivinen kokonaisluku ⇒ oletus |
| `RUN_ISSUES_SECURITY_AUDIT_INTERVAL_DAYS` | *(tyhjä)* = ei ajastusta | Pollerin ajastus (#340): montako päivää edellisen auditoinnin **käynnistyksestä** on kuluttava, ennen kuin poller käynnistää uuden repo×remote-parille. Luetaan `poller.env`:stä. Koneen oletus, jonka watchlistin repomerkintä ja kohderepo voittavat: ks. [etusija](#auditointien-ajastuksen-etusija). Arvoksi kelpaa positiivinen kokonaisluku. `0`, muu arvo tai kelvoton JSON tarkoittaa, ettei repoa auditoida (§9) |

Poimintalabelit tulevat watchlististä (`poller_pick_labels`); repo, jota watchlist ei listaa,
saa sisäänrakennetun oletuksen.

**Riippuvuuslöydökset ryhmitellään paketin version mukaan (#397, `lib/dependency-findings.sh`).**
osv-scannerin löydöksistä syntyy yksi issue per `<ekosysteemi>/<paketti>@<versio>`, ei yksi per
haavoittuvuustunniste: yksi versiopäivitys korjaa ne kaikki. Runko listaa jokaisen tunnisteen
(vakavuus ja korjaava versio), lukkotiedostot ja pienimmän version, joka korjaa kaikki
tunnisteet, jos skanneri kertoo korjatun version jokaiselle. Issuen vakavuus on sen
vakavimman tunnisteen vakavuus. Sormenjälki on paketti ja versio, joten:

- uusi tunniste samaan versioon **täydentää** avointa issueta (runko päivitetään, kommentti
  nimeää uudet tunnisteet, labelit lisätään, jos vakavuus nousi rajan yli)
- päivitetyn version issue ei avaudu uudelleen, ja uuden version löydökset saavat uuden issuen
- ennen #397:ää luodut tunnistekohtaiset **avoimet** issuet tunnistetaan vanhasta
  sormenjäljestä ja suljetaan (`completed`) kommentilla, joka viittaa pakettikohtaiseen
  issueen. Siirtymä toistuu joka ajossa niin kauan kuin skanneri raportoi tunnisteen, joten
  epäonnistunut sulkeminen konvergoi seuraavalla ajolla. Tunnistekohtaista issueta, jonka
  paketti on jo päivitetty pois, ei löydetä sormenjäljellä, ja se jää ennalleen.

`--dry-run` näyttää toiminnot `update` ja `supersede #vanha → #uusi`. Sama ryhmittely ja
merge-politiikka koskevat `dependency-scan.sh`:ta, koska se on sama koodipolku.

#### Auditointien ajastuksen etusija

Sama ketju koskee jokaista lajia (`<laji>` = `security`, `coherence`, `quality`, `dependency-scan`
tai `review-guide`, #373, #382, #473). `dependency-scan`-lajin avaimet poikkeavat nimeltään: repossa
`."dependency-scan".audit_interval_days`, watchlistissä `dependency_scan_interval_days` ja
ympäristössä `RUN_ISSUES_DEPENDENCY_SCAN_INTERVAL_DAYS`; `review-guide`-lajilla vastaavasti
`."review-guide".audit_interval_days`, `review_guide_interval_days` ja
`RUN_ISSUES_REVIEW_GUIDE_INTERVAL_DAYS`.
Ensimmäinen taso, jolla arvo on asetettu, ratkaisee:

| Taso | Lähde | Avain | Voittaa |
|---|---|---|---|
| 1 | Kohderepon `.claude/run-issues.json` (remoten oletushaarasta) | `.<laji>.audit_interval_days` | kaikki — väli on sovelluksen ominaisuus |
| 2 | Watchlistin repomerkintä | `<laji>_audit_interval_days` | `poller.env`in / ympäristön |
| 3 | `poller.env` tai ympäristö | `RUN_ISSUES_<LAJI>_AUDIT_INTERVAL_DAYS` | — |

- **Avain puuttuu** (tai on `null`) ⇒ seuraava taso. Jos millään tasolla ei ole arvoa,
  repoa ei auditoida (§9: puuttuva konfiguraatio on no-op). Poikkeus on `review-guide`, jonka
  oletusväli on 7 päivää (`audit_kind_default_days`).
- **`0` on asetettu arvo**, ei puuttuva: watchlistin `0` kytkee auditoinnin pois tältä
  koneelta, vaikka `poller.env` asettaisi oletuksen. Repon oma arvo voittaa silti myös sen.
- **Kelvoton arvo** (`1.5`, `"x"`, `-1`) tarkoittaa, ettei ajasteta (fail-closed). Watchlistin
  kelvoton arvo kirjataan pollerin lokiin kerran (`… in the watchlist`), repon samoin.
- Watchlist on koneen konfiguraatiota, joten se syötetään `audit_interval_days`ille koneen
  arvona (`audit_machine_interval`); toista etusijalogiikkaa ei ole. Luku kulkee
  `lib/poller-config.sh`:n `poller_watchlist_repo_value`n kautta (§5.8).

**Viimeisin tulos.** `status.sh` listaa `audit_results[]`-kentässä jokaisen watchlist-repon
× git-remoten × lajin viimeisimmän käynnistyksen (`started_at`, `exit_code`, `outcome`:
`ok`, `scanner_failed` = exit 5, `unchanged` = exit 6, `no_scanner` = exit 7, `failed` tai
`pending` = ei vielä tulosta), ja ohjaamo näyttää
saman. Lähde on alla kuvattu tila- ja tulostiedosto, ei historia. Hakemisto on
`RUN_ISSUES_LOG_DIR` (oletus sama kuin pollereilla), joten `status.sh` näkee vain oman
koneensa auditoinnit.

**Ajastus pollerista** (`lib/audit-schedule.sh`). Poller ajaa auditoinnin irrallisessa
tmux-istunnossa `run-issues-audit-<laji>-<repo-slug>`. Istunto lasketaan samaan
`global_max_concurrent`-kattoon kuin orkestraattoriajot, ja `status.sh` (`audits[]`,
`totals.audits`) sekä ohjaamo listaavat käynnissä olevat istunnot erikseen, koska ne eivät
ole ajoja. Täysi katto lykkää auditoinnin seuraavaan tikkiin, ja lykkäys näkyy lokissa
(`deferring <laji> audit`). Ajastus koskee vain watchlistin repoja, se on
host-portin takana, eikä se käynnisty Clauden käyttörajan aikana. Käynnistyshetki kirjataan
yksiriviseen tiedostoon `$RUN_ISSUES_LOG_DIR/.audit-last-<laji>-<repo-slug>`. Sen poistaminen
pakottaa auditoinnin seuraavalla tikillä. Kirjaus tehdään käynnistyksessä, joten aina kaatuva
auditointi ei käynnisty joka tikillä. Istunto kirjaa lopputuloksensa viereen
(`….result`: käynnistysaika ja exit-koodi). Käynnistys ilman onnistunutta lopputulosta
(exit muu kuin 0, 5 tai 6, tai istunto katkesi ennen kirjausta) yritetään uudelleen
`RUN_ISSUES_AUDIT_RETRY_HOURS`-ajan (oletus 24 h) kuluttua eikä vasta koko välin päästä.
**Pysäytys:** `tmux kill-session -t run-issues-audit-<laji>-<repo-slug>`. `stop-run.sh` ei
koske auditointiin, koska sillä ei ole run-diriä. Katkaistu istunto ei kirjaa onnistunutta
lopputulosta, joten se yritetään uudelleen `RUN_ISSUES_AUDIT_RETRY_HOURS`in kuluttua;
pysyvä pois kytkentä on väli `0`. **Välitön uusinta:** poista `.audit-last-<laji>-<repo-slug>`.
**Lokiin kerran:** jos väli on asetettu mutta repon `.claude/run-issues.json` on kelvoton tai
sen `audit_interval_days` ei ole `0` tai positiivinen kokonaisluku (esim. `1.5`), poller
kirjaa yhden rivin (`… audit not scheduled`). Sama vaimennus koskee rivejä "audit script not
executable" ja "cannot record … audit start": rivi toistuu vasta, kun viesti muuttuu tai ehto
on välillä poistunut (`.audit-last-….notice-<tag>`). Istunto saa pollerin
`RUN_ISSUES_POLLER_ENV_FILE`-polun, joten auditointi lukee saman `poller.env`in kuin poller.
**Tunnettu rajoite:** ajastus ei koordinoi koneiden välillä. Jos kaksi konetta valvoo samaa
repoa ja repo asettaa välin, molemmat auditoivat sen ja voivat luoda samat löydösissuet.
Valvo repoa auditoinnin osalta yhdellä koneella: aseta väli sen koneen watchlistiin, ei
repoon. Repon väli luetaan remoten oletushaaran viimeksi haetusta tilasta
(`<remote>/HEAD`) ilman verkkokutsua. Skannerit ja agentti käyttävät yllä kuvattuja
`RUN_ISSUES_GITLEAKS_BIN`-, `RUN_ISSUES_OSV_SCANNER_BIN`- ja `RUN_ISSUES_CLAUDE_*`-asetuksia.

**Muuttumaton koodi** (#382). Onnistunut täysi auditointi (exit 0 tai 5) kirjaa auditoidun
oletushaaran commitin tiedostoon `.audit-last-security-<repo-slug>.sha`. Kun seuraava ajastettu
auditointi käynnistyy ja oletushaara on yhä samassa commitissa, agenttikierros ohitetaan ja vain
skannerit ajetaan (exit 6, `unchanged`): uusi haavoittuvuus muuttumattomassa riippuvuudessa
löytyy skannerilla, mutta saman koodin uusi katselmus ei tuo uutta tietoa. Epäonnistunut ajo ei
pyyhi kirjattua committia. Käsiajo ja `--dry-run` auditoivat aina kokonaan. **Täysi uusinta:**
poista `.sha`-tiedosto.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_AUDIT_STATE_FILE` | *(tyhjä)* | **Sisäinen injektiopiste, ei käyttäjäkonfiguraatiota.** `audit_run` asettaa sen ajastetulle auditoinnille (tilatiedoston polku). Ilman sitä `security-audit.sh` ei lue eikä kirjaa auditoitua committia |

### Riippuvuusskannaus (`dependency-scan.sh`, #382)

`security-audit.sh --scanners-only`: samat skannerit (`gitleaks`, `osv-scanner`) koko repolle,
sama sormenjälki ja ryhmittely paketin version mukaan, `security`-label, vakavuusraja,
riippuvuuslöydösten merge-label ja assignee-reititys — ilman agenttikutsua,
joten ajo ei maksa Claude-kulutusta. Löydös on sama issue, jonka täysi auditointi loisi. Jos
yhtään skanneria ei ole asennettu, ajo päättyy koodiin 7 eikä raportoi puhdasta tulosta.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_DEPENDENCY_SCAN_INTERVAL_DAYS` | *(tyhjä)* = ei ajastusta | Pollerin ajastus samalla mekanismilla kuin auditoinneissa (`lib/audit-schedule.sh`, oma tilatiedosto `.audit-last-dependency-scan-<repo-slug>`). Koneen oletus; watchlistin `dependency_scan_interval_days` ja kohderepon `."dependency-scan".audit_interval_days` voittavat sen ([etusija](#auditointien-ajastuksen-etusija)). Tyypillisesti tiheämpi kuin tietoturva-auditoinnin väli |

### Auditointilöydösten tarkistus (`lib/repo-audit.sh`, #394)

Jaettu auditointirunko tarkistaa jokaisen **agentin** löydöksen ennen kuin siitä tulee issue:
erillinen agentti (`prompts/13-finding-verify.md`, step-id `13-finding-verify-<n>`, vaihe
`FINDING_VERIFY`) saa yhden löydöksen ja auditoidun commitin ja yrittää kumota sen koodista.
Koskee tietoturva- ja koherenssiauditointia. `CONFIRMED` kirjoitetaan tavalliseen tapaan,
`REFUTED` pudotetaan ja lokitetaan, ja `UNSURE` kirjoitetaan issueksi merkinnällä, pelkällä
lajin labelilla eikä assigneeta, vakavuudesta riippumatta. Käynnistysvirhe, aikakatkaisu ja
jäsentymätön vastaus luetaan tulokseksi `UNSURE`, ei koskaan `REFUTED`. Tarkastaja ajetaan
saman vain-luku-vartijan alla kuin auditointi: siirtynyt HEAD tai likainen worktree hylkää koko
auditoinnin (exit 3). Skannerien löydöksiä ei tarkisteta, koska ne ovat deterministisiä.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_AUDIT_VERIFY` | `0` (poller: `1`) | `1` = löydökset tarkistetaan. Auditointiskriptit ovat oletuksena pois päältä; poller nostaa arvon `1`:ksi auditointisessiolle, ja `poller.env` voi viedä `RUN_ISSUES_AUDIT_VERIFY=0` kytkeäkseen sen pois. Tietoturvalöydöksen `CONFIRMED` pysyy vahvistettuna vain, kun tarkastaja merkitsee jokaisen hyödynnettävyyden esiehdon tilaan `met` (`PRECONDITION`-rivit). Muuten löydös kirjataan epävarmana, ja esiehdot näkyvät issuessa |
| `RUN_ISSUES_AUDIT_VERIFY_TIMEOUT` | `600` | Yhden tarkastajakutsun aikakatto sekunteina |
| `RUN_ISSUES_CLAUDE_MODEL_FINDING_VERIFY`, `RUN_ISSUES_CLAUDE_EFFORT_FINDING_VERIFY` | *(tyhjä)* = yleinen asetus | Tarkastajan malli ja effort (`RUN_ISSUES_CLAUDE_MODEL_<VAIHE>`). Koskee myös koodikatselmusportin löydösten tarkastajaa (`19-gate-finding-verify`, #474) |

### Auditointilöydösten ryhmittely (`--group`, `lib/repo-audit.sh`, #396)

Käsiajon tila tietoturva-, koherenssi- ja laatuauditoinnille; poller ei käytä sitä. Uudet vahvistetut
löydökset ryhmitellään korjauksen kokoisiksi issueiksi ja ne epiceiksi vakavuuden mukaan
(`prompts/15-finding-group.md`, step-id `15-finding-group`, vaihe `FINDING_GROUP`). Pelkkä
`--group` tulostaa suunnitelman eikä kirjoita mitään; `--group --write` kirjoittaa epicin,
lapset, sub-issue-linkit ja riippuvuudet ilman poimintalabeleita. Löydös, jonka avaimessa on tunnistejoukko (paketin version riippuvuuslöydös, #397), ei ryhmity vaan kulkee tavallista polkuaan samalla sormenjäljellä ja korvattujen issueiden sulkemisella.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_AUDIT_GROUP_TIMEOUT` | `1800` | Ryhmittelyagentin aikakatto sekunteina |
| `RUN_ISSUES_CLAUDE_MODEL_FINDING_GROUP`, `RUN_ISSUES_CLAUDE_EFFORT_FINDING_GROUP` | *(tyhjä)* = yleinen asetus | Ryhmittelijän malli ja effort (`RUN_ISSUES_CLAUDE_MODEL_<VAIHE>`) |

### Koherenssiauditointi (`coherence-audit.sh`, #342)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_COHERENCE_AUDIT_INTERVAL_DAYS` | *(tyhjä)* = ei ajastusta | Pollerin ajastus samalla mekanismilla kuin tietoturva-auditoinnissa (`lib/audit-schedule.sh`, oma tilatiedosto `.audit-last-coherence-<repo-slug>`). Koneen oletus; watchlistin repomerkintä ja kohderepo voittavat sen ([etusija](#auditointien-ajastuksen-etusija)). Sama ketjun tulos on ensimmäisen ajon ikkuna, kun kursoria ei vielä ole; käsiajossa ilman arvoa ikkuna on 7 päivää. Skripti lukee arvon ympäristöstä, muuten `poller.env`:stä, ja watchlistin `--watchlist`-polusta tai pollerin tavalla resolvoidusta watchlististä |
| `RUN_ISSUES_COHERENCE_AUDIT_TIMEOUT` | `3600` | Auditointiagentin kutsun aikakatto sekunteina |
| `RUN_ISSUES_COHERENCE_AUDIT_FETCH_TIMEOUT` | `300` | Remoten `git fetch`in aikakatto ennen auditointia |
| `RUN_ISSUES_COHERENCE_AUDIT_MAX` | `60000` | Promptiin menevän muutospinnan kokokatto tavuina. Katkaisu näkyy aineistossa itsessään; ei-numeerinen arvo ⇒ oletus |

Katselmoitava joukko on runnerin PR:t (head-haara `auto-run/`), jotka on mergetty remoten
oletushaaraan kursorin jälkeen, epicistä riippumatta. **Kursori on auditoinnin oma**
(`$RUN_ISSUES_LOG_DIR/.audit-coherence-cursor-<repo-slug>`: uusimman katselmoidun PR:n
`merged_at`), ja se siirtyy vain exit 0:lla. Ajastuksen tilatiedosto ei kelpaa siihen, koska se
kirjaa auditoinnin *aloitusajan*: epäonnistunut auditointi pudottaisi muuten PR:nsä
katselmoinnista hiljaa. Kursorin poistaminen palauttaa ikkunan välin mittaiseksi. Löydösissuet
saavat `coherence`-labelin eikä koskaan poimintalabeleita: refaktorointi on ihmisen valinta.
Listaus on sama `runner_merged_prs` kuin semanttisella merge-portilla (`lib/runner-pr.sh`, #375):
sivu kerrallaan vain niin pitkälle kuin kursori ulottuu, enintään 10 sivua. Jos kymmeneskin sivu
ulottuu yhä ikkunaan, listaus epäonnistuu (exit 4, mitään ei kirjoiteta) eikä katkennut joukko
siirrä kursoria katselmoimattomien PR:ien ohi.

### Laatuauditointi (`quality-audit.sh`, #395)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_QUALITY_AUDIT_AUTO_RUN_MIN_SEVERITY` | `none` | Lievin vakavuus, jonka löydösissue saa poimintalabelit (`critical`, `high`, `medium`, `low` tai `none`). Oletus poikkeaa tietoturva-auditoinnin `high`ista tarkoituksella: laatukorjaus on ihmisen valinta, ellei kone tai repo ota sitä käyttöön. Luetaan ympäristöstä, muuten `poller.env`:stä; kohderepon `.quality.audit_auto_run_min_severity` (oletushaarasta) voittaa. Tuntematon arvo ⇒ `none` |
| `RUN_ISSUES_QUALITY_AUDIT_INTERVAL_DAYS` | *(tyhjä)* = ei ajastusta | Pollerin ajastus samalla mekanismilla kuin muissa lajeissa (`lib/audit-schedule.sh`, oma tilatiedosto `.audit-last-quality-<repo-slug>`). Koneen oletus; watchlistin `quality_audit_interval_days` ja kohderepon `.quality.audit_interval_days` voittavat sen ([etusija](#auditointien-ajastuksen-etusija)) |
| `RUN_ISSUES_QUALITY_AUDIT_TIMEOUT` | `3600` | Auditointiagentin kutsun aikakatto sekunteina |
| `RUN_ISSUES_QUALITY_AUDIT_FETCH_TIMEOUT` | `300` | Remoten `git fetch`in aikakatto ennen auditointia |

Auditointi kattaa koko repon oletushaarassa seitsemässä luokassa (`[data-integrity]`,
`[rule-consistency]`, `[default-allow]`, `[resilience]`, `[test-reliability]`,
`[maintainability]`, `[accessibility]`). Löydösissuet saavat `quality`-labelin. Kohdesovelluksen
toimialasäännöt eivät ole promptissa: `[rule-consistency]` lukee ne kohderepon `CLAUDE.md`:stä.
Skannereita ja kursoria ei ole, joten exit-koodiavaruus on 0–4.

### Katselmointiohjeen ehdotus (`review-guide-audit.sh`, #473)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_REVIEW_GUIDE_INTERVAL_DAYS` | `7` | Pollerin ajastus samalla mekanismilla kuin muissa lajeissa (`lib/audit-schedule.sh`, tilatiedosto `.audit-last-review-guide-<repo-slug>`). **Ainoa laji, joka on päällä oletuksena** (`audit_kind_default_days`): oletusväli koskee repoa, jolle mikään taso ei aseta väliä. `0` millä tahansa tasolla kytkee ehdotukset pois; watchlistin `review_guide_interval_days` ja kohderepon `."review-guide".audit_interval_days` voittavat koneen arvon ([etusija](#auditointien-ajastuksen-etusija)). Sama ketju ratkaisee myös käsin ajetun skriptin: kieltäytynyt repo poistuu koodilla 0 ilman yhtään GitHub-kutsua |
| `RUN_ISSUES_REVIEW_GUIDE_RECUR_MIN` | `3` | Montako uutta merge-porttien löydöstä ohjeen viimeisimmän muutoksen jälkeen avaa päivitysarvion. Yksi revertti tai jälkikorjaus avaa sen yksinään |
| `RUN_ISSUES_REVIEW_GUIDE_MAX_FINDINGS` | `200` | Montako löydösriviä luetaan aineistoksi run-direistä (aktiiviset ja arkisto), uusimmat ensin |
| `RUN_ISSUES_REVIEW_GUIDE_WINDOW_DAYS` | `90` | Kuinka kaukaa revertit ja jälkikorjaukset luetaan (`lib/fix-rate.sh`:n `fix_rate_scan`). Päivitystilassa ikkuna alkaa aikaisintaan ohjeen viimeisimmästä commitista |
| `RUN_ISSUES_REVIEW_GUIDE_TIMEOUT` | `1800` | Päivitysarvion agenttikutsun aikakatto sekunteina |
| `RUN_ISSUES_REVIEW_GUIDE_FETCH_TIMEOUT` | `300` | Remoten `git fetch`in aikakatto |

Kun kohderepon oletushaarasta puuttuu `REVIEW.md`, skripti luo yhden luonnosissuen ilman
agenttikutsua: rungossa on tiedoston speksi (vikaluokat, nittien katto, ohitettavat polut,
tiedosto- ja rivinäyttö, yhteenvedon aloitus löydösten lukumäärällä) ja aineisto. Kun tiedosto
on olemassa, agentti (`prompts/18-review-guide.md`) arvioi aukon vain, jos päivityskynnys
täyttyy. Issue saa labelit `review-guide`, poimintalabelit ja `manual-merge` sekä reititetyn
assigneen, **ei koskaan merge-labelia**, ja PR-vahti pidättää jokaisen tiedostoa muuttavan PR:n
(`SKIP_REVIEW_GUIDE`). Puuttuvan tiedoston sormenjälki on kiinteä ja päivityksen sormenjälki on
ohjeen viimeisin commit, joten sama ehdotus ei synny kahdesti. Auki oleva tiedostoa muuttava PR
estää uuden ehdotuksen (exit 6).

### Julkaisu julkiseen peiliin (`publish-release.sh`, #155)

Kaikki kolme ovat **testien injektiopisteitä**, eivät käyttäjäkonfiguraatiota: tuotannossa arvot ovat skriptin omia vakioita, koska asiakasnimiä sisältävä konfiguraatiotiedosto olisi itsessään vuotopinta.

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_PUBLISH_DENYLIST_FILE` | *(skriptin sisäänrakennettu lista)* | Korvaa vuotoporttien ja uudelleenkirjoituksen sääntölistan tiedostolla (yksi sääntö per rivi muodossa `termi` tai `termi==>korvaus`, `#` = kommentti). Osoitettu mutta puuttuva tiedosto ⇒ exit 3 (fail-closed), samoin tyhjä lista |
| `RUN_ISSUES_PUBLISH_MAILMAP_FILE` | *(skriptin sisäänrakennettu lista)* | Korvaa tekijöiden sähköpostiosoitteiden normalisointilistan (git-shortlog(1)-muoto). Osoitettu mutta puuttuva tiedosto ⇒ exit 3 |
| `RUN_ISSUES_PUBLISH_FILTER_REPO` | `git filter-repo` | Komento, jolla historian uudelleenkirjoitus ajetaan. Puuttuva tai kaatuva komento ⇒ exit 6; komento, joka ei kirjoita mitään uusiksi, pysähtyy historiaporttiin (exit 4) |

### Asennin

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_CLAUDE_HOME` | `$HOME/.claude` | Kohdehakemisto, johon agentit ja komennot linkitetään |
| `RUN_ISSUES_LAUNCH_AGENTS_DIR` | `$HOME/Library/LaunchAgents` | Plistien kohdehakemisto (`--with-launchagents`) |
| `RUN_ISSUES_POLLER_ENV_FILE` | `$HOME/.config/run-issues/poller.env` | **Vain luku.** Asennin sourceaa koneen `poller.env`in aliprosessissa ja tulostaa neuvoa-antavan host-porttiraportin (#170). Se ei luo eikä muokkaa tiedostoa — konenimen arvaaminen on juuri se kytkös yhteen koneeseen, jonka #152 poisti |

Kaksi ensimmäistä ovat olemassa yhtä syytä varten: **testit eivät saa koskea oikeaan
`~/.claude`-hakemistoon**, koska sitä ajaa poller samalla koneella. Jokainen asentajan polku
johdetaan `$HOME`:sta tai näistä overrideista — tildelaajennusta ei käytetä missään, jotta
`HOME=$(mktemp -d)` todella pitää.

**Host-porttiraportti on neuvoa-antava, ei portti.** Fail-closed host-portilla ei ole oletusta
(#152), joten kone jonka `poller.env` ei aseta `RUN_ISSUES_POLLER_HOSTS`:ia ei aja mitään — mutta
sen kertova rivi syntyy vasta ajossa, hetkellä jolloin kukaan ei katso. Asennus on ainoa hetki
jolloin ihminen on paikalla, joten asennin tulostaa **saman rivin** (kirjaimellisesti sama
`poller_host_unset_message`) jo silloin. Kolme sääntöä: se **ei muuta exit-koodia** (`poller.env`
saa perustellusti syntyä vasta asennuksen jälkeen — vrt. plist-portti, joka kieltäytyy, koska
rikkinäinen ohjelmapolku ei korjaudu itsestään), se **ei syötä `PLAN`iin, `REFUSALS`iin eikä
`CONFLICTS`iin**, ja `RUN_ISSUES_ACTION_HOSTS`:ista varoitetaan **vain jos**
`RUN_ISSUES_ACTION_BASE` on asetettu (toimintapalvelu on opt-in). Tiedosto sourcetaan
aliprosessissa nimet ensin unsetattuina, koska LaunchAgent — ainoa tuotantotila — ei peri
ympäristöä: asentavan shellin muuttuja olisi väärä puhtaan paperin lupaus.

### GitHub App (opt-in, ks. §8)

`RUN_ISSUES_GITHUB_APP_ID`, `RUN_ISSUES_GITHUB_APP_INSTALLATION_ID`,
`RUN_ISSUES_GITHUB_APP_PRIVATE_KEY_PATH`, `RUN_ISSUES_GHA_CACHE_FILE`,
`RUN_ISSUES_GHA_REFRESH_BUFFER_SECONDS` (`300`),
`RUN_ISSUES_GHA_TOKEN_ENDPOINT_BASE` (`https://api.github.com`).


### Testipaketti (`tests/run-all.sh`)

| Muuttuja | Oletus | Vaikutus |
|---|---|---|
| `RUN_ISSUES_TEST_JOBS` | 2 × koneen ytimet, rajattuna välille 2–32 | Montako testitiedostoa ajetaan yhtä aikaa. `1` palauttaa sarja-ajon **ja** live-tulosteen (rinnakkaisajossa tiedoston tuloste odottaa lohkona sen valmistumista) |

Kerroin kaksi on mitattu, ja se maksaa itsensä takaisin vain siellä missä estynyt työntekijä
jättää ytimensä tyhjäkäynnille: macOS-runner 111 s → 74 s ja 14-ytiminen kone 34 s → 30 s,
mutta Windows-runner 1015 s → 1020 s, koska `fork()`:in emulointi on itsessään
prosessorityötä. Oletus pidetään, koska se voittaa kahdella alustalla ja mahtuu kolmannen
hajontaan. Katto 32 on vartija eikä mitattu optimi.

Ydinluku otetaan **suurimpana** viidestä mittarista (`nproc`, `getconf`, `sysctl`,
`/proc/cpuinfo`, `%NUMBER_OF_PROCESSORS%`), ja yhteenvetorivi nimeää vastanneen mittarin.
Nimeäminen on se osa joka maksaa itsensä takaisin: luku `2` ei erota kaksiytimistä konetta
väärin vastanneesta mittarista, ja vain lähde kertoo kummasta on kyse. Poikkeus, jota varten
override on olemassa: CPU-kiintiöidyssä kontissa suurin vastaus voi ylittää kiintiön, koska
`/proc/cpuinfo` laskee isäntäkoneen ytimet.

Oletus on rinnakkainen, koska paketti ei kuormita prosessoria vaan käynnistää prosesseja: samat
92 tiedostoa veivät yhdessä CI-ajossa macOS:llä 4,1 min ja Windowsissa 20,3 min, ja ne 63
tiedostoa jotka macOS ajoi alle sekunnissa veivät Git Bashissa keskimäärin 6,3 s. Katto 16 ei
ole resurssiraja vaan piste, jonka jälkeen kokonaisaikaa sitoo hitain yksittäinen tiedosto eikä
poolin koko. Lukukelvoton arvo putoaa arvoon `1` — ainoaan tilaan, joka käyttäytyy täsmälleen
kuin poolia ei olisi.

Rinnakkaisuuden ehto on testien hermeettisyys: oma `mktemp`-puu, `HOME` ja `RUN_ISSUES_*`-polut
sen sisällä, efemeeri portti. Sama ehto koskee jokaista uutta testiä.
