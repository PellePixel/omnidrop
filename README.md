# OmniDrop

Skicka filer i valfri storlek direkt mellan Windows, macOS, Linux, Android och iOS.
Ingen server, inget konto, ingen mellanhand. Enheterna pratar direkt med varandra.

## Så funkar det

- **Upptäckt:** UDP på port 47820. Varje enhet broadcastar och skannar dessutom sitt /24-nät
  med unicast. Det gör att den hittas även där broadcast blockeras, till exempel på iOS.
- **Överföring:** TCP på port 47821. Filerna delas i bitar om 8 MB som skickas över
  4 parallella anslutningar och skrivs direkt till disk. Inget läses in i minnet, så
  storleken är obegränsad.
- **Återupptagning:** mottagaren sparar vilka bitar som redan kommit fram (i `.omnidrop-partial/`).
  Om du skickar samma fil igen efter ett avbrott fortsätter den där den slutade.
- **Över internet:** tryck "Via IP" och ange mottagarens publika IP. Mottagaren måste då
  port-forwarda TCP 47821 i routern, eller ha IPv6.

## Bygga

```bash
export PATH=~/development/flutter/bin:$PATH
./tool/build_mac.sh             # bygger och signerar Mac-appen (behåller Hjälpmedel-behörigheten)
flutter build apk --release     # build/app/outputs/flutter-apk/app-release.apk
flutter build ios --release     # kräver Apple-utvecklarkonto för att installera på iPhone
```

Windows och Linux måste byggas på respektive OS. Installera Flutter där, kopiera
projektmappen och kör:

```bash
flutter build windows --release   # på Windows (kräver Visual Studio med "Desktop C++")
flutter build linux --release     # på Linux (kräver clang cmake ninja-build libgtk-3-dev, och zenity för filväljaren)
```

## Testa kärnan

```bash
dart run tool/bench.dart 2048     # 2 GB lokalt, med avbrott + återupptagning och byte-för-byte-kontroll
```

## Kända begränsningar

- På iOS och Android pausas överföringen om appen läggs i bakgrunden.
- På Android kopieras en fil som väljs via systemets filväljare först till appens cache,
  så det behövs tillfälligt dubbelt så mycket ledigt utrymme.
- Ingen kryptering ännu (trafiken går okrypterat på det lokala nätet).
