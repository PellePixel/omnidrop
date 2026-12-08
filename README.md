# OmniDrop

Dela filer, mus och tangentbord direkt mellan dina datorer och telefoner:
Windows, macOS, Linux och Android (filöverföring även iOS). Ingen server, inget
konto, ingen molntjänst. Enheterna pratar direkt med varandra på ditt nätverk.

**[Ladda ner senaste versionen →](https://github.com/PellePixel/omnidrop/releases/latest)**

| | Windows | macOS | Linux | Android | iOS |
|---|:-:|:-:|:-:|:-:|:-:|
| Skicka filer och mappar i valfri storlek | ✅ | ✅ | ✅ | ✅ | ✅ |
| Klistra in kopierade filer (Ctrl/⌘+V) | ✅ | ✅ | ✅ | ✅ | ✅ |
| Skicka meddelanden | ✅ | ✅ | ✅ | ✅ | ✅ |
| Dela mus och tangentbord (upp till 5 datorer) | ✅ | ✅ | – | – | – |
| Se och styra en annan dators skärm (bild-i-bild) | ✅ | ✅ | ✅ ³ | ✅ ³ | ✅ ³ |
| Den andra datorn som extra skärm i systeminställningarna | ✅ | ✅ | – | – | – |
| Dra fönster till en annan dator (körs kvar där det startade) | ✅ | ✅ | – | – | – |
| Enheten blir en extra skärm till en Mac eller PC | ✅ | ✅ | ✅ | ✅ | ✅ |
| Skicka utan router (eget wifi eller kabel) | ✅ ⁴ | ✅ ⁵ | ✅ ⁵ | ✅ ⁴ | ✅ ⁵ |
| Uppdaterar sig själv | ✅ | – ¹ | ✅ | ✅ ² | – |

¹ Mac-appen byggs och signeras lokalt (se [Bygga](#bygga)).
² Android hämtar uppdateringen själv men ber dig trycka *Installera*.
³ Kan se och styra Mac- och Windows-datorer. Den egna skärmen kan inte delas härifrån än.
⁴ Kan skapa ett eget wifi (Android: lokal surfzon, Windows: Wi-Fi Direct) med QR-kod.
⁵ Ansluter till ett sådant wifi, eller direkt med kabel.

---

## Kom igång

1. Ladda ner rätt fil för varje enhet från [Releases](https://github.com/PellePixel/omnidrop/releases/latest):
   - **Windows:** `OmniDrop-Windows.zip`. Packa upp hela mappen och starta `omnidrop.exe`.
     Programmet är inte kodsignerat, så SmartScreen varnar: välj *Mer information → Kör ändå*.
     När brandväggen frågar, tillåt *Privata nätverk*.
   - **macOS:** `OmniDrop-macOS.zip`. Packa upp och högerklicka sedan på appen → *Öppna* första gången.
   - **Android:** `OmniDrop-Android.apk`. Öppna filen på telefonen och tillåt installation.
   - **Linux:** `OmniDrop-Linux.tar.gz`. Packa upp och kör `./omnidrop`.
2. Starta OmniDrop på enheterna. På samma nätverk hittar de varandra automatiskt.
3. Klicka på en enhet för att skicka filer, eller tryck **Via IP** om den inte syns.
   Pratbubblan vid enheten skickar meddelanden, direkt mellan enheterna
   (krypterat till ihopkopplade enheter).

### Se och styra en annan dators skärm

Tryck på **skärmikonen** vid en ihopkopplad dator, på startsidan eller under
musikonen. Du ser dess skärm och styr den med mus, tangentbord och scroll, eller
med fingret på en telefon.
- **Bild-i-bild:** fönstret krymper till ett litet fönster i hörnet som ligger
  överst, över andra program.
- **Helskärm:** fyller hela skärmen.
- **Bara titta:** stänger av styrningen så att du inte klickar av misstag.
- På datorn som visas syns en banner om vem som tittar, med en knapp som stoppar delningen.
- **macOS:** första gången frågar Macen om behörigheten *Skärminspelning*. Slå på
  OmniDrop och starta om appen.

### Telefon eller surfplatta som extra skärm

Slå på telefonen i Macens eller PC:ns lista (musikonen) med OmniDrop öppet på
telefonen. Telefonen blir då en riktig extra skärm till datorn: den vrider sig
liggande, fyller skärmen och syns i systemets skärminställningar under datorns
skärm. Dra fönster dit, tryck för att klicka, dra för att dra och scrolla med två
fingrar. En Mac kan ha flera sådana skärmar samtidigt; en PC en per virtuell
skärm i drivrutinen. Krysset uppe till vänster eller att stänga av den i listan
tar bort skärmen. Tappar telefonen wifi en kort stund (upp till 1,5 minut) finns
skärmen och fönstren på den kvar när den kommer tillbaka.

### Dra fönster mellan datorerna

Med *virtuell skärm* påslagen: dra ett fönster i titelraden över kanten till den
andra datorn och släpp. Fönstret körs kvar på sin egen dator (med dess utseende)
men visas på den andra som ett eget fönster som du klickar, scrollar och skriver
i därifrån. Dra tillbaka det på samma sätt. Försvinner den andra datorn i mer än
en minut flyttas fönstret tillbaka till den egna skärmen av sig själv.

### Meddelanden

Pratbubblan vid en enhet på startsidan öppnar en konversation. Meddelanden går
direkt mellan enheterna, krypterat till ihopkopplade enheter. En bock visar att
de kommit fram.

### Utan router

Wifi-ikonen *Utan router* på startsidan: en Android-telefon eller Windows-dator
skapar ett eget wifi och visar namn, lösenord och en QR-kod som telefoner kan
skanna med kameran. Allt går sedan rakt mellan enheterna utan internet. Två
datorer med en nätverkskabel emellan hittar varandra av sig själva.

### Dela mus och tangentbord

1. Klicka på **musikonen** uppe till höger på båda datorerna.
2. **macOS:** OmniDrop behöver behörigheten *Hjälpmedel* för att läsa och styra musen.
   Klicka på *Öppna inställningar* i appen och slå på OmniDrop.
3. Välj datorn att koppla ihop med och tryck **Koppla ihop**. Båda datorerna visar en
   sexsiffrig kod. Godkänn bara om koden är samma på båda.
4. Dra de andra datorernas skärmar dit de står på ditt skrivbord. Sedan glider musen över
   kanten precis som till en extra skärm, med tangentbord och urklipp.

**Tips:**
- Kortkommandon följer med: ⌘C på en Mac blir Ctrl+C på Windows och tvärtom.
- **Tryck Esc tre gånger snabbt för att alltid ta tillbaka musen** till datorn den sitter i.
- Slå på *virtuell skärm* så syns den andra datorn i systemets skärminställningar
  (macOS: *Systeminställningar → Skärmar*, Windows: *Inställningar → System → Bildskärm*)
  och kan placeras där. Placeringen synkas åt båda hållen. På Windows installerar
  OmniDrop drivrutinen åt dig med ett klick (se [Tredjepart](#tredjepart)).

---

## Så fungerar det

### Hitta varandra
UDP på port **47820**. Varje enhet broadcastar och skannar dessutom sitt eget /24-nät
med vanliga unicast-paket. Det gör att enheter hittas även där broadcast blockeras,
till exempel på iOS eller vissa wifi-nät.

### Filöverföring
TCP på port **47821**. Filer delas i bitar om 8 MB som skickas över 4 parallella
anslutningar och skrivs direkt till disk. Inget läses in i minnet, så storleken är
obegränsad. Mottagaren sparar vilka bitar som kommit fram (i `.omnidrop-partial/`),
så en avbruten överföring fortsätter där den slutade om du skickar samma fil igen.
Över internet: mottagaren behöver port forwarding för TCP 47821, eller IPv6.

### Delad mus och tangentbord
TCP på port **47822**, alltid krypterat.

- **Parkoppling:** X25519-nyckelutbyte. Båda användarna jämför en sexsiffrig kod som
  härleds ur den delade hemligheten, vilket skyddar mot en mellanhand. Den långsiktiga
  nyckeln sparas bara på de två datorerna.
- **Varje anslutning:** nya sessionsnycklar (HKDF) och ChaCha20-Poly1305 med räknare som
  nonce. Meddelanden kan alltså inte läsas, förfalskas, spelas upp igen eller kastas om.
  En okänd enhet kan inte ansluta.
- **Geometri:** varje annan dators skrivbord är en rektangel placerad på ditt, som en
  extra skärm. Pekaren går över där en egen skärmkant möter den, och punkten räknas
  om exakt till den andra datorns koordinater. Rörelser skickas i logiska punkter, så
  farten känns lika på skärmar med olika upplösning och skalning.
- **Tangenter** skickas som USB HID-koder (fysisk tangent), och mottagarens egen
  tangentbordslayout avgör tecknet, som om tangentbordet satt i den datorn.
- **Säkerhetsnät:**
  - En placering där skärmarna inte möts godkänns aldrig.
  - En dator utan behörighet att styra musen får aldrig ta emot den.
  - Hållna tangenter släpps när musen lämnar en dator, och om anslutningen bryts
    kommer pekaren tillbaka.
- **Native-delar:** `macos/Runner/MainFlutterWindow.swift` (CGEventTap, CGVirtualDisplay)
  och `windows/runner/input_controller.cpp` (low-level hooks på egen tråd, Raw Input,
  SendInput).

### Skärmdelning
Samma krypterade länk som musdelningen. Datorn som visas fångar skärmen
(macOS: ScreenCaptureKit, Windows: GDI på en egen tråd) och skickar JPEG-bilder.
Oförändrade bilder skickas inte. Varje tittare får en ny bild först när den förra
har kommit fram, så en långsam anslutning ger färre bilder i stället för fördröjning.
Klick och tangenter skickas tillbaka som absoluta punkter och HID-koder. Bara en
ihopkopplad enhet som faktiskt tittar kan styra.

Bara det som ändrats sedan förra bilden skickas (ofta några kB), som rå bytes.
Den som tittar målar in delen på bilden den har och ber om en hel bild om något
gått förlorat. Upp till tre bilder är på väg samtidigt, och svarstiden styr
JPEG-kvaliteten. Stora bilder krypteras i en egen tråd så att gränssnitt och
mus aldrig hackar.

### Uppdateringar
Appen frågar GitHub efter senaste release vid start och sedan var 30:e minut. Den nya
versionen laddas ner och **kontrolleras mot GitHubs SHA-256-checksumma** innan något
installeras. På Windows och Linux startar appen om i den nya versionen när du inte
skickar filer, delar musen eller skärmen och inte använder datorn just då. Varje
Windows-version provstartas automatiskt innan den släpps.

---

## För andra Mac-appar

Andra appar på Macen kan använda OmniDrop, till exempel en Touch Bar-app.

**Första gången** en app öppnar en `omnidrop://`-länk frågar OmniDrop om
appen får använda den (Tillåt/Neka). Svaret sparas per app (bundle-id) och
kan tas tillbaka under OmniDrops inställningar. En app som inte går att
identifiera tillfrågas varje gång. Nekas appen får den `se.omnidrop.result`
med `ok = false` och `error = "denied"`. Mottagaren av en fil frågar som
vanligt om den vill ta emot (om inte "Ta emot automatiskt" är på).

Öppna länkarna med `NSWorkspace.OpenConfiguration` där `activates = false`,
så att OmniDrop inte hoppar fram. OmniDrop visar sig bara när den måste
fråga eller när användaren ska välja enhet.

**Länkar** (alla tar en valfri `rid=` som kommer tillbaka i svaret):

| Länk | Gör |
|---|---|
| `omnidrop://hello` | Ber om lov (första gången) och skickar enhetslistan. |
| `omnidrop://open` | Visar OmniDrop. |
| `omnidrop://send?file=/väg&file=/väg2&to=<enhet>` | Skickar filer eller mappar (absoluta sökvägar). Utan `to` väljer användaren enhet. |
| `omnidrop://clipboard?to=<enhet>` | Skickar filer kopierade i Finder, annars texten i urklipp som meddelande (bara ihopkopplade enheter). |
| `omnidrop://cancel?id=<överföring>` | Avbryter en överföring. |
| `omnidrop://reveal?id=<överföring>` | Visar en mottagen överföring i Finder. |
| `omnidrop://accept?id=<överföring>` | Tar emot en överföring som väntar på svar (se `se.omnidrop.offer`). Dialogen i OmniDrop stängs. |
| `omnidrop://decline?id=<överföring>` | Nekar den. |

`<enhet>` är enhetens `id` från enhetslistan eller dess namn (exakt, utan
hänsyn till stora och små bokstäver). Värden ska vara URL-kodade.

**Notiser** (`DistributedNotificationCenter`, `object` = `"se.omnidrop.omnidrop"`).
De skickas bara medan minst en app har lov, och innehåller aldrig filinnehåll:

| Notis | `userInfo` |
|---|---|
| `se.omnidrop.result` | `action` String, `ok` Bool, `rid` String?, `error` String?, `transfer` String? |
| `se.omnidrop.devices` | `devices` [{`id` String, `name` String, `os` String, `paired` Bool, `connected` Bool}] |
| `se.omnidrop.transfer` | `id`, `title`, `direction` ("send"/"receive"), `device` String; `bytesDone`, `totalBytes` Int; `progress` Double 0–1; `status` ("waiting", "running", "done", "failed", "declined", "cancelled"); `error` String? |
| `se.omnidrop.received` | `id`, `device`, `path` String; `files` [String] (högst 20); `count`, `totalBytes` Int |
| `se.omnidrop.remote` | `active` Bool, `device` String? (datorn som styr Macen). Skickas när styrningen börjar och slutar, och var 20:e sekund medan den pågår. |
| `se.omnidrop.offer` | En överföring väntar på användarens svar: `id`, `device` String; `verified` Bool (avsändaren bevisat vem den är med parkopplingsnyckeln; `false` = namnet kan vara påhittat); `files` [String] (högst 20); `count`, `totalBytes` Int; `accept`, `decline` String (färdiga länkar). Skickas en gång per överföring. |
| `se.omnidrop.state` | Hela läget på en gång: `pv` Int (protokollversion, nu 2); `version` String (appens); `name` String (den här enhetens namn); `devices` (som i `se.omnidrop.devices`); `transfers` [som `se.omnidrop.transfer`, plus `retrying` String?] – pågående och de senaste 10; `offers` [som `se.omnidrop.offer`]; `autoAccept` Bool; `remote` String? (datorn som styr Macen); `controlling` String? (datorn Macen styr). Skickas vid start, vid varje ändring (högst var 150:e ms, bara när något ändrats) och när en app postar `se.omnidrop.state.request`. |
| `se.omnidrop.launched` | `pv` Int, `version` String. OmniDrop har startat (`se.omnidrop.state` följer direkt). |
| `se.omnidrop.terminating` | Inget. OmniDrop avslutas: töm det som visas. |

Felkoder i `error`: `denied`, `nofile`, `notfound`, `nodevice`, `empty`,
`emptyclipboard`, `noto`, `notpaired`, `notdelivered`, `notransfer`,
`nooffer` (ingen överföring med det id:t väntar på svar), `unknown`, `failed`.

**Protokollversion:** `pv` i `se.omnidrop.state` och `se.omnidrop.launched`.
En OmniDrop utan `pv` (före version 2) skickar varken `state`, `offer`,
`launched` eller `terminating`; visa då gärna "Uppdatera OmniDrop".

Inställningar (namn, parkopplingar, ta emot automatiskt) ändras bara i
OmniDrop själv, men syns i `se.omnidrop.state`. `send` med `to` fungerar bara
till parkopplade enheter (annars `nodevice`).

Enhetslistan skickas när den ändras, efter `hello`, och när en app postar
notisen `se.omnidrop.devices.request` (utan `userInfo`). `se.omnidrop.transfer`
kommer när status ändras och högst var 250:e ms under en överföring.

I Finder finns också **Tjänster → Skicka med OmniDrop** för markerade filer.

## Låt Claude styra en annan dator

Claude Code på den här datorn kan se och använda skärmen på en parkopplad dator
(till exempel Visual Studio eller vilken app som helst på PC:n): skärmbild, klick,
dra, scrolla, text och kortkommandon. Allt går genom OmniDrops krypterade länk.

1. Slå på **Inställningar → Låt program styra andra datorer** i OmniDrop. Det
   lokala gränssnittet nås bara från den här datorn och kräver en nyckel i
   `automation.json` som bara ditt konto kan läsa. Slå av för att stänga det.
2. Bygg och registrera MCP-servern (en gång):

```bash
export PATH=~/development/flutter/bin:$PATH
dart compile exe tool/omnidrop_mcp.dart -o ~/.local/bin/omnidrop-mcp
claude mcp add omnidrop -- ~/.local/bin/omnidrop-mcp
```

Verktygen heter `omnidrop_devices`, `omnidrop_screenshot`, `omnidrop_click`,
`omnidrop_move`, `omnidrop_drag`, `omnidrop_scroll`, `omnidrop_type` och
`omnidrop_key`. Koordinater är pixlar i den senaste skärmbilden; tangenter
skrivs som på den styrda datorn (`ctrl+shift+b`, `win+r`, `f5`).

## Felsökning

- **Musen kommer inte över:** öppna musikonen. En röd ruta förklarar vad som saknas
  (oftast *Hjälpmedel* på Macen). Kontrollera också att skärmarna i placeringsvyn
  faktiskt rör varandra.
- **Musen sitter fast på fel dator:** tryck Esc tre gånger snabbt.
- **Diagnostik:** `kvm-status.json` i appens supportmapp visar vad båda datorerna ser:
  behörighet, anslutning, placering, version, varför appen senast stängdes, krascher
  och de senaste händelserna.
- **Svart skärm efter den virtuella skärmen (Windows):** tryck Windows+P, pil upp
  fyra gånger och Enter (*Endast datorns skärm*). Appen ser också själv till att en
  riktig skärm är på och är huvudskärm. På macOS ligger den i
  `~/Library/Application Support/se.omnidrop.omnidrop/`.

## Kända begränsningar

- Filöverföringen (port 47821) är ännu inte krypterad. Skicka inget känsligt på öppna
  wifi-nät. Meddelanden, mus, tangentbord, skärmar och fönster mellan ihopkopplade
  enheter är alltid krypterade.
- På iOS och Android pausas överföringar när appen läggs i bakgrunden, och en telefon
  är bara extra skärm medan OmniDrop är öppet på den.
- Mus- och tangentbordsdelning: iOS går inte att styra utifrån, och Linux stöds inte än.
  Linux, Android och iOS kan visa och styra andra datorer och vara extra skärm, men inte
  dela sin egen skärm.
- En PC kan ha lika många extra skärmar som den virtuella drivrutinen har skärmar (en
  som standard). En Mac kan ha en per ihopkopplad enhet.
- Ett fönster som dragits till en annan dator visas där som en bild som uppdateras; det
  körs fortfarande på sin egen dator. Från en PC syns överlappande fönster i varandras
  bild där de täcker varandra (PC:n tar bilden av området på skärmen), och dialogrutor
  som "Spara som" följer inte med som egna fönster.
- Windows: fönster som körs som administratör och inloggningsskärmen kan inte styras.
  Det är en spärr i Windows.

---

## Bygga

```bash
export PATH=~/development/flutter/bin:$PATH
./tool/build_mac.sh            # bygger och signerar Mac-appen (behåller Hjälpmedel-behörigheten)
flutter build apk --release    # Android
```

Windows, Linux, Android och macOS byggs automatiskt av
[GitHub Actions](.github/workflows/build.yml) vid varje push till `main`, och varje
bygge blir en release `v1.0.<nummer>`. Windows-zipen får den signerade virtuella
skärmdrivrutinen inlagd (verifierad med SHA-256).

## Tester

```bash
dart run tool/bench.dart 2048   # filöverföring: 2 GB med avbrott, återupptagning och byte-för-byte-kontroll
dart run tool/kvm_test.dart     # musdelning: parkoppling, kryptering, placering och flera datorer i rad
dart run tool/messages_test.dart # meddelanden mellan enheter
dart run tool/transfer_test.dart # många filer, samma namn, Windows-namn, läckor
dart run tool/multi_test.dart    # tre datorer + telefon: en gemensam placering, musen runt
dart run tool/update_test.dart  # uppdatering mot riktiga releaser, inklusive en manipulerad fil
```

## Tredjepart

- **[Virtual Display Driver](https://github.com/VirtualDrivers/Virtual-Display-Driver)**
  (MIT-licens, Copyright © 2024 Virtual Display). Skickas med i Windows-versionen för
  den virtuella skärmen, med licenstexten i `vdd/LICENSE-VirtualDisplayDriver.txt`.
  Signerad av SignPath Foundation.
- Byggt med [Flutter](https://flutter.dev), [cryptography](https://pub.dev/packages/cryptography),
  [file_picker](https://pub.dev/packages/file_picker) och [path_provider](https://pub.dev/packages/path_provider).
