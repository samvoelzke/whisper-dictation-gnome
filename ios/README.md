# Whisper Rekorder (iPhone)

Native iPhone-App (SwiftUI, iOS 26, Swift 6) zum Heimserver „Whisper Hub“. Vier Tabs:

- **Aufnahme** – großer roter Knopf wie bei Sprachmemos. Quelle: *Nur Mikrofon*, *Nur Systemton*
  oder *Mikrofon + Systemton*. Läuft bei gesperrtem Bildschirm weiter, pausiert bei Anrufen.
  Jede Aufnahme wird zuerst auf dem iPhone gesichert (AAC, 16 kHz mono, 32 kbit/s) und dann
  automatisch hochgeladen, sobald der Heimserver erreichbar ist (WLAN zu Hause oder WireGuard).
  Die Liste „Letzte Aufnahmen“ (Symbol oben rechts) zeigt den Zustand: lokal · wird hochgeladen ·
  auf dem Server · wird transkribiert · fertig. Einstellungen hinter dem Zahnrad.
- **Aufgaben** – alle Aufgaben aus Meetings, eingefügten Mails und eigene Aufgaben, wie in der
  Mac-App: „Bald fällig“, Sehr wichtig / Wichtig / Nice to have, Abhaken mit Widerrufen,
  Aufgabe antippen für Details, Stelle anhören und KI-Hilfe. „Mail einfügen“ (Text oder
  Screenshot) im Menü oben rechts.
- **Transkripte** – Bibliothek nach Datum, Suche, Filter (Meetings, Vorlesungen, Sprachmemos,
  nicht transkribiert), Ordner. Detail mit Überblick (Kurz gesagt, Aufgaben, Dokumente, Kapitel)
  und Transkript; Absatz antippen spielt ab dieser Stelle. ✦ oben rechts: Fragen zur Aufnahme.
- **Assistent** – Fragen über alles, mit Quellen; Gedächtnis (Gehirn-Symbol).

Transkription und KI laufen nicht auf dem iPhone, sondern auf dem Heimserver bzw. deinem Mac
(Worker). Die App zeigt „Wartet auf einen Rechner …“, solange kein Mac online ist.

## Sicherheit

- Verbindungen nur zu privaten IPv4-Adressen (10.x, 172.16–31.x, 192.168.x) – alles andere wird
  verweigert, ebenso Weiterleitungen.
- HTTPS mit festem Zertifikat: Die App vergleicht den SHA-256 des Server-Zertifikats mit dem beim
  Koppeln gespeicherten Fingerabdruck. Keine System-Zertifikate, keine ATS-Ausnahmen außer
  `NSAllowsLocalNetworking`.
- Zugangsschlüssel im Schlüsselbund (nur dieses Gerät, kein iCloud-Schlüsselbund).
- Aufnahmen und Cache liegen in Application Support und sind vom iCloud-Backup ausgenommen.
- Keine Analyse, keine Fremd-SDKs, keine Cloud. Diktat (Mikrofon im Assistenten) nur mit
  Apples Spracherkennung **auf dem Gerät**.
- Einzige Ausnahme vom „nur Heimnetz“: das Whisper-Sprachmodell für die Tastatur wird **einmalig**
  auf Knopfdruck (Diktat & Tastatur › Modell laden) von Hugging Face geladen
  (`huggingface.co/argmaxinc/whisperkit-coreml`, öffentliche Modelldateien, es werden keine
  Daten von dir gesendet); beim ersten Laden holt WhisperKit dazu einmal den Tokenizer
  (`openai/whisper-large-v3`, wenige MB). Danach läuft das Diktat komplett offline. Wer auch das vermeiden will,
  kopiert den Modellordner per Finder/Xcode in den App-Container
  (`Library/Application Support/WhisperRekorder/Models/models/argmaxinc/whisperkit-coreml/<Modell>`).

## Auf dein iPhone bringen

Das Projekt ist für das Team `87XSH3F94M` mit automatischer Signierung eingerichtet (alle vier
Targets: App, Steuerung/Widget, Broadcast-Extension, Tastatur). App, Broadcast-Extension und
Tastatur teilen sich die App Group `group.io.whisperdictation.recorder`.

1. Einmalig: Xcode › Einstellungen › Accounts → mit der Apple-ID des Teams anmelden
   (ohne Account bricht `xcodebuild` mit „No Accounts“ ab).
2. `brew install xcodegen` (einmalig), dann im Ordner `ios/`: `xcodegen generate`
3. Bauen (legt beim ersten Mal App-IDs, App Group und Profile im Team an):

   ```
   xcodebuild -project WhisperRekorder.xcodeproj -scheme WhisperRekorder \
     -destination 'generic/platform=iOS' -allowProvisioningUpdates build
   ```

   Oder in Xcode `WhisperRekorder.xcodeproj` öffnen, „iPhone von Sam“ als Ziel wählen, ▶︎ Run.
4. Beim ersten Start: Lokales Netzwerk erlauben, beim ersten Aufnehmen das Mikrofon.

Bundle-IDs: `io.whisperdictation.recorder`, `….controls`, `….broadcast`, `….keyboard`. Wer sie
ändert, muss auch `BroadcastShared.extensionBundleID` und die App Group in den drei
`.entitlements`-Dateien sowie in `Shared/BroadcastShared.swift` / `Shared/DictationShared.swift`
anpassen.

## Whisper Tastatur (Diktat überall)

1. Einstellungen › Allgemein › Tastatur › Tastaturen › Neue Tastatur hinzufügen › **Whisper Tastatur**.
2. Whisper Tastatur antippen → **Vollen Zugriff erlauben** (nötig, damit die Tastatur Whisper
   Rekorder öffnen und das Ergebnis lesen kann; Haptik ebenfalls nur damit).
3. In Whisper Rekorder › Zahnrad › Diktat & Tastatur das Sprachmodell laden (Standard
   „Automatisch“ = Large v3 Turbo ab 6 GB RAM, sonst Small; einmaliger Download von Hugging Face).
4. In einer beliebigen App die Whisper Tastatur wählen (Globus), Mikrofon-Taste links neben der
   Leertaste tippen. Beim ersten Mal öffnet sich Whisper Rekorder („Diktat bereit“) – oben links
   „‹ Zurück“ tippen oder zurückwischen, dann noch einmal das Mikrofon: sprechen, erneut tippen,
   der Text wird eingefügt.

Warum der Umweg über die App: Tastatur-Erweiterungen dürfen unter iOS nicht aufs Mikrofon
zugreifen. Die App hält deshalb eine Diktat-Sitzung offen (oranger Mikrofon-Punkt in der
Statusleiste); aufgenommen wird nur zwischen den Tipps auf die Mikrofon-Taste. Nach 5 Minuten
ohne Diktat endet die Sitzung. Erkannt wird komplett auf dem iPhone (WhisperKit, Neural Engine),
ohne KI-Nachbearbeitung.

Ehrlich gesagt: Tastaturen von Drittanbietern bekommen von iOS keine Apple-Autokorrektur, keine
Apple-Wortvorhersage und kein Wischen-Tippen. Die Whisper Tastatur hat QWERTZ mit Umlauten,
langem Drücken für Akzente, 123/#+=, Shift/Feststelltaste, Löschen mit Wiederholung, Leertaste
als Trackpad (lange drücken), doppelte Leertaste = Punkt und eine einfache Vorschlagsleiste
(Rechtschreibprüfung von iOS + deine Textersetzungen) – aber eben nicht Apples Vorhersage.
In sicheren Textfeldern (Passwörter) und bei Telefonnummern-Feldern zeigt iOS immer die
System-Tastatur.

## Koppeln

1. Auf dem NAS: `ssh nas1 'docker exec whisper-hub hub pair "iPhone"'`
   → zeigt Code (10 Minuten gültig), Fingerabdruck, einen `whisperhub://`-Link und einen QR-Code.
2. In der App: Aufnahme → Zahnrad → *Mit Heimserver koppeln* → *QR-Code scannen*
   (oder den Link auf dem iPhone öffnen, oder Adresse, Code und Fingerabdruck eintippen).
3. Adresse und Fingerabdruck prüfen, *Koppeln* tippen. Die VPN-Adresse (Standard
   `10.66.66.1`) wird mitgespeichert; die App probiert zuerst die Heimnetz-Adresse, dann das VPN.
4. Trennen: Einstellungen → *Vom Heimserver trennen*. Auf dem NAS zusätzlich sperren:
   `ssh nas1 'docker exec whisper-hub hub revoke "iPhone"'`

## Systemton aufnehmen (Zoom, Teams, YouTube …)

iOS erlaubt Apps nicht, den Ton anderer Apps direkt mitzuschneiden. Dafür gibt es die
Broadcast-Extension „Whisper Rekorder“: Quelle *Nur Systemton* oder *Mikrofon + Systemton* wählen,
roten Knopf tippen → iOS zeigt den Dialog „Bildschirmübertragung“ → *Übertragung starten*.
Bei *Mikrofon + Systemton* im Dialog das Mikrofon-Symbol einschalten. Gespeichert wird nur der Ton
(gemischt, mono, AAC); beendet wird über den roten Statusbalken oder den Knopf in der App.
Danach landet die Aufnahme automatisch in der Warteschlange.

## Schnell aufnehmen

„Aufnahme starten“ gibt es als Kurzbefehl (Action-Button: Einstellungen › Action-Button ›
Kurzbefehl), als Siri-Satz und als Steuerung im Kontrollzentrum bzw. auf dem Sperrbildschirm.

## Entwicklung

- Projekt wird aus `project.yml` erzeugt (`xcodegen generate`).
- Simulator-Test ohne Mikrofon: Debug-Builds importieren Audiodateien, die in
  `Library/Application Support/WhisperRekorder/Import/` des App-Containers liegen
  (`xcrun simctl get_app_container booted io.whisperdictation.recorder data`).
- `scripts/make-icon.swift` erzeugt das App-Symbol.
