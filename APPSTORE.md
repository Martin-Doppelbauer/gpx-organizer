# Mac App Store – Checkliste

## Technik (erledigt in diesem Repository)
- `swift build -Xswiftc -DAPPSTORE` / `APPSTORE=1 ./build_app.sh`: Sandbox-Variante. Unterschiede zur Direktversion: gemerkte Ordner als Security-Scoped Bookmarks (`ScopedAccess.swift`), Garmin-USB über die alte IOUSBLib (die Sandbox erlaubt IOUSBHost nicht), Freigabe des Garmin-Laufwerks per Öffnen-Dialog.
- `GPXOrganizer.entitlements`: Sandbox, Netzwerk (Client), USB, vom Nutzer gewählte Dateien (lesen/schreiben), Bookmarks, Drucken.
- `appstore.sh`: baut, signiert und erzeugt das `.pkg`.
- Direktversion (`release.sh`, Developer ID, notarisiert) bleibt unverändert.

## Was du im Developer-Portal und in App Store Connect tun musst
1. developer.apple.com → Certificates, Identifiers & Profiles:
   - **Identifier** (App ID, macOS) mit der Bundle-ID `org.gpxorganizer.GPXOrganizer` (oder eine eigene; dann `BUNDLE_ID` setzen).
   - Zertifikate **Apple Distribution** (oder Mac App Distribution) und **Mac Installer Distribution** erzeugen und installieren.
   - **Provisioning Profile** „Mac App Store“ für die App ID erzeugen und laden.
2. App Store Connect → Apps → „+“ → Neue App (macOS), gleiche Bundle-ID, SKU frei wählen.
3. `TEAM_ID=… APP_SIGN=… INSTALLER_SIGN=… PROFILE=… ./appstore.sh`, danach `.pkg` mit **Transporter** hochladen.
4. Texte: `AppStore/metadata-de|en|fr.md`; Bildschirmfotos: `App Store/Prepared/*.png` (2880×1800, max. 10 auswählen, Reihenfolge = Dateinummer).
5. Datenschutz-URL und Support-URL (Seiten auf deiner Homepage; Entwurf: `AppStore/PrivacyPolicy.md`).
6. App-Datenschutz („Privacy Nutrition Label“): kein Tracking; keine Daten vom Entwickler erhoben. Die Dienste Dritter erhalten Koordinaten/IP für Karten, Höhen und Routing: ehrlich angeben (z. B. „Standort – App-Funktionalität – nicht mit Identität verknüpft“), falls du die Dienste als „Partner“ ansiehst.
7. Altersfreigabe (Fragebogen: keine bedenklichen Inhalte), Preis, Verfügbarkeit, Export-Compliance: bereits `ITSAppUsesNonExemptEncryption=false` (nur HTTPS).

## Risiken vor der Einreichung
- **Dienste Dritter:** open-meteo.com (kostenlos nur nicht-kommerziell), Komoot-Anbindung (inoffizielle Schnittstelle?), die öffentlichen Kartenserver, Online-Routing. Nutzungsbedingungen prüfen; ggf. Dienste ersetzen oder kostenpflichtige Zugänge nutzen.
- **Marken:** „Garmin“, „Komoot“ nur beschreibend nennen; nicht im App-Namen oder Icon.
- **Dateizugriff:** Der Hauptordner muss beim ersten Start gewählt werden (Hinweis steht in README und User Guide); „↑“ über den gewählten Ordner hinaus braucht erneute Wahl, „Macintosh HD“ als Hauptordner ist möglich.
- **Bildschirmfotos** enthalten private Pfade/Fotoordner (z. B. `/Volumes/Daten/Pictures`): vorher prüfen oder neu aufnehmen.
