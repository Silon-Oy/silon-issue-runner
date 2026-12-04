---
argument-hint: [#N]
description: Avaa sessioon ikkuna valvottuun epiciin — kytkee valvonnan päälle ihmisen nimissä, näyttää tilannekuvan ja poissaolon aikaiset tapahtumat ja herää uuteen tapahtumaan. Ei tee valvontatoimia itse.
---

# /issue-runner:watch-epic

Avaa tähän sessioon **ikkunan valvottuun epiciin**. Valvonta ei riipu sessiosta: poller tekee
valvontatoimet (`supervised`-label, [`docs/epic-orchestration.md`](../../docs/epic-orchestration.md)
§4.5) myös silloin, kun yksikään sessio ei ole auki. Tämä komento antaa ihmiselle näkymän ja
keskustelun ja ottaa kiinni kaiken, mitä session poissaollessa tapahtui.

**Rajaus:** komento ei tee valvontatoimia itse. Se ei sulje issueita, ei käynnistä ajoja
uudelleen, ei mergeä eikä kirjoita epicin tapahtumalokiin. Ainoa kirjoitus on valvonnan
kytkeminen päälle (label) ja session oma lukukohta. Useampi samanaikainen ikkuna samaan epiciin
on turvallinen vain **saman koneen sisällä**: ikkuna vain lukee, ja toimet tekee poller lukon
alla, mutta lukko on koneen paikallinen. Yhtä repoa valvoo vain yksi kone (§4.5, Lukko).

## Shell-lohkot ajetaan bashilla

Aja jokainen lohko `bash -c '…'`-kääreessä tai bash-istunnossa. Lohkon ensimmäinen rivi pysäyttää
sen äänekkäästi, jos se päätyy zsh:hon.

## 1. Kytke valvonta ja ota kiinni

Käytä **nykyistä työhakemistoa kohdereposijaintina** (`pwd`); skripti päättelee `owner/repo`:n
siitä. Poimi käyttäjän antama epic-numero argumentista `#N`.

```bash
[ -n "${BASH_VERSION:-}" ] || { echo "FAIL: lohko vaatii bashin — ks. Shell-lohkot ajetaan bashilla"; exit 1; }
EPIC="<n>"        # käyttäjän antama epic-issuen numero, esim. 101

set +e
"$HOME/.claude/scripts/run-issues/watch-epic.sh" --epic "$EPIC" --enable
RC=$?
set -e
echo "WATCH_EPIC_EXIT=$RC"
```

`--enable` lisää epicille `supervised`-labelin, jos sitä ei vielä ole. Label lisätään **käyttäjän
omalla `gh`-tunnuksella**, koska komennon ajaa ihminen ja poller luottaa labeliin vain, kun sen
lisääjä on kirjoitusoikeuden omaava ihminen (ei botti eikä runnerin App). Jos label on jo
paikallaan, mitään ei kirjoiteta.

Tuloste on kolmiosainen:

1. **Tilannekuva** pollerin tallentamasta tilasta: valvonnan tila, lukutila, lapset tiloineen,
   ajon luokka ja PR.
2. **Tapahtumat** session tallennetusta lukukohdasta eteenpäin (`#<seq> <aika> [<luokka>] <laji>
   <lapsi> <viesti>`).
3. Rivit `WATCH_EPIC_LOG=<polku>` ja `WATCH_EPIC_LAST_SEQ=<n>`. Ota molemmat talteen.

| RC | Mitä tarkoittaa | Mitä tee |
|---|---|---|
| 0 | Luettu (myös kun lokia ei vielä ole) | Näytä tilannekuva ja tapahtumat kohdan 3 mukaan. |
| 1 | Käyttövirhe | Tulosta virheviesti; tarkista numero ja että työhakemisto on kohderepo. |
| 2 | Issue ei ole avoin epic | Kerro käyttäjälle; tarkista numero, tila ja `epic`-label. |
| 3 | Labelien luku tai kirjoitus GitHubiin epäonnistui | Valvontaa ei kytketty. Tarkista `gh auth status` ja yritä uudelleen. |
| 4 | Lukukohdan kirjoitus epäonnistui | Tarkista tilahakemiston oikeudet (`$XDG_STATE_HOME/run-issues/watch-epic/`). |

Kun tapahtumat on näytetty käyttäjälle, **merkitse ne luetuiksi**:

```bash
[ -n "${BASH_VERSION:-}" ] || { echo "FAIL: lohko vaatii bashin — ks. Shell-lohkot ajetaan bashilla"; exit 1; }
EPIC="<n>"
SEQ="<WATCH_EPIC_LAST_SEQ>"   # edellisen ajon tulosteesta
"$HOME/.claude/scripts/run-issues/watch-epic.sh" --epic "$EPIC" --mark "$SEQ"
```

Lukukohta tallennetaan tiedostoon epiciä kohden (`$XDG_STATE_HOME/run-issues/watch-epic/`), joten
uusi tai tiivistetty sessio jatkaa siitä. Merkitse vasta näyttämisen jälkeen: keskeytynyt sessio
näyttää silloin tapahtuman uudelleen eikä hukkaa sitä. Lukukohta ei koskaan pienene.

Jos tuloste kertoo, ettei lokia vielä ole, loki syntyy pollerin ensimmäisestä havaitsemasta
muutoksesta. Lokin kirjoittaa poller vain, kun `RUN_ISSUES_EPIC_LOG=1` on pollerikoneen
`poller.env`-tiedostossa. Ilman sitä valvonta ei toimi, vaikka label olisi paikallaan; kerro tämä
käyttäjälle.

## 2. Herää uuteen tapahtumaan

Viritä **Monitor** epicin tapahtumalokin perään. Polku on `WATCH_EPIC_LOG`-rivin arvo:

```bash
tail -n 0 -F "<WATCH_EPIC_LOG>"
```

- Jokainen uusi rivi on uusi tapahtuma. Kun Monitor herättää, aja **kiinniotto** eli kohdan 1
  ensimmäinen lohko ilman `--enable`-lippua, näytä tulos ja merkitse luetuksi. Älä tulkitse
  Monitorin riviä sellaisenaan: kiinniotto lukee lukukohdasta eteenpäin, joten se kattaa myös
  rivit, jotka tulivat herätysten välissä.
- **Kun Monitor päättyy** (aikakatkaisu, tiedoston rotaatio, virhe), viritä se uudelleen samalla
  komennolla ja aja kiinniotto heti, jottei katkon aikana tullut tapahtuma jää näkymättä.
- Aseta lisäksi **varmistusherätys noin 20 minuutin välein** (esimerkiksi ajastettu herätys tai
  `/loop 20m`), joka ajaa saman kiinnioton. Se ottaa kiinni sen, minkä Monitor ohitti, ja
  havaitsee Monitorin hiljaisen kuoleman.

## 3. Näytä tapahtumat ihmiselle

Tapahtumalla on luokka (`[eteneminen]`, `[huomio]` tai `[runnerin_poikkeama]`):

- **`huomio` ja `runnerin_poikkeama`** nostetaan käyttäjälle erikseen ja selvästi. Kerro jokaisesta,
  **mikä siinä vaatii valvojan harkintaa** ja mitä vaihtoehtoja on. Erityisesti:
  - `valvonta_toimi_epaonnistui`: poller yritti valvontatoimea, mutta se epäonnistui. Poller yrittää
    uudelleen seuraavalla tikillä; toistuessa syy on luettava tapahtuman viestistä.
  - `valvonta_ei_kaytossa`: label on paikallaan, mutta poller ei luota siihen (lisääjä ei ole
    kirjoitusoikeuden omaava ihminen, tai tapahtumia ei voitu lukea). Ehdota, että käyttäjä
    poistaa ja lisää labelin itse tai ajaa tämän komennon `--enable`-lipulla.
  - `ajo_jumissa`, `ajo_kysyy`, `merge_odottaa`, `haku_epaonnistui`: kerro, odottaako tilanne
    ihmistä (esimerkiksi tarkennuskysymykseen vastaamista) vai jatkuuko se itsestään.
- **`eteneminen`** tiivistetään: montako lasta eteni ja miten (poimittu, PR avattu, mergetty,
  suljettu, valvonnan tekemä toimi). Rivejä ei tarvitse toistaa yksitellen.

Älä tee itse toimea, jota tapahtuma ehdottaa. Jos käyttäjä päättää toimia, hän tekee sen itse tai
pyytää erikseen.

## 4. Session kestävyysasetukset

Valvontaikkuna on pitkäikäinen sessio. Kolme asetusta pitää sen hengissä; kerro ne käyttäjälle,
jos niitä ei ole tehty:

- **`CLAUDE_CODE_RETRY_WATCHDOG`** (ympäristömuuttuja ennen session käynnistystä): jumittunut
  API-kutsu yritetään uudelleen sen sijaan, että sessio jäisi odottamaan rajattomasti. Pitkässä
  sessiossa yksi jumittunut kutsu pysäyttäisi muuten herätykset.
- **`idleCompaction` pois päältä** (Claude Coden asetus): joutokäynnillä tehty automaattinen
  tiivistys voi pudottaa kontekstista Monitorin ja varmistusherätyksen viritysohjeen. Lukukohta
  säilyy tiedostossa, mutta ikkuna ei enää heräisi.
- **Päätteen multiplekseri (`tmux` tai `screen`) pollerikoneella**, johon liitytään toiselta
  koneelta. Monitor lukee pollerikoneen paikallista lokia, joten session on ajettava siellä.
  Multiplekseri pitää session hengissä, kun yhteys katkeaa tai kannettava menee lepoon.

Asetusten nimet ovat Claude Coden, eivät tämän paketin. Jos jokin niistä ei ole käytössä
asennetussa Claude Code -versiossa, kerro se käyttäjälle sen sijaan että arvaisit korvaajan.
