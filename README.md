# dustbin-helper – Staubbehälter-Status für Valetudo (Roborock S5 / S7)

Das Script läuft direkt auf dem Roboter. Es veröffentlicht den Status des Staubbehälters per MQTT im Valetudo-Standard-Topic:

```
valetudo/<identifier>/AttachmentStateAttribute/dustbin   →  true | false   (retained)
valetudo/<identifier>/DustbinHelper/status               →  Info-JSON      (retained)
```

## Wie der Status erkannt wird

**Roborock S7 (verifiziert, Firmware 2022062302):** Beim Entnehmen und Einsetzen schreibt die Firmware sofort `RE_Mcu_BinOut` bzw. `RE_Mcu_BinIn` in `/run/shm/EVENTTASK_normal.log`. Diese Muster sind als Preset eingebaut (`PRESET="auto"`). Auf Roborock-Geräten funktioniert die Echtzeit-Erkennung damit ohne weitere Konfiguration. Eigene `REMOVED_REGEX`/`INSERTED_REGEX` haben Vorrang. Die Valetudo-API meldet beim S7 in der Station übrigens **keinen** Fehler, wenn der Behälter fehlt.

1. **Valetudo-API** (sofort aktiv): Meldet der Roboter den Fehler „Behälter fehlt“ (Roborock-Fehlercode 9), sendet das Script `false`. Verschwindet der Fehler wieder, sendet es `true`. Ob der Fehler schon beim Entnehmen in der Station kommt oder erst beim nächsten Start, hängt vom Modell und von der Firmware ab.
2. **Logdateien der Original-Firmware** (nach dem Lernmodus): Beim Entnehmen und Einsetzen schreibt die Firmware oft eine Logzeile, zum Beispiel für die Sprachansage. `dustbin.sh learn` findet diese Zeilen. Wenn du sie als Regex einträgst, wird der Status in Echtzeit erkannt.

Das Script braucht keine zusätzlichen Pakete. Es verschickt MQTT über `mosquitto_pub`, `nc` (auch busybox) oder `bash` mit `/dev/tcp`, je nachdem, was auf dem Roboter vorhanden ist.

## Installation (pro Roboter)

Am PC:

```sh
scp -O dustbin.sh root@<roboter-ip>:/tmp/
ssh root@<roboter-ip>
```

> `-O` erzwingt das alte scp-Protokoll. Ohne die Option bricht neueres OpenSSH oft ab, weil auf dem Roboter kein sftp-server läuft.

Auf dem Roboter:

```sh
sh /tmp/dustbin.sh install          # kopiert nach /data/dustbin-helper (bzw. /mnt/data/...) + Autostart
vi /data/dustbin-helper/dustbin.conf    # MQTT_USER / MQTT_PASS eintragen
/data/dustbin-helper/dustbin.sh test-mqtt
/data/dustbin-helper/dustbin.sh publish false   # in openHAB prüfen, ob der Wert ankommt
/data/dustbin-helper/dustbin.sh start
```

`install` macht außerdem `dustbin.sh` ohne Pfadangabe aufrufbar. Ist das Root-Dateisystem beschreibbar (S5), legt es einen Symlink in `/usr/local/bin` an. Ist es schreibgeschützt, trägt es den Ordner in `~/.profile` bzw. `~/.bashrc` in den PATH ein. Ist auch `/root` schreibgeschützt (S7), überlagert es `/etc/profile` per Bind-Mount mit einer Kopie, die den PATH-Eintrag enthält. Das wird bei jedem Start erneuert, `/root` und `.ssh` bleiben unangetastet. In beiden Fällen wirkt es ab der nächsten SSH-Anmeldung. Ob das geklappt hat, zeigt `dustbin.sh status` unter „Im PATH“.

Broker-Host, Topic-Präfix, Identifier und die MQTT-Zugangsdaten liest das Script automatisch aus `valetudo_config.json`. Wenn das nicht klappt, trägst du sie in `dustbin.conf` ein. TLS wird nicht unterstützt, nutze also den unverschlüsselten Port, meist 1883.

### Persistenz / Autostart

`install` richtet den Autostart automatisch ein, in dieser Reihenfolge:

| Mechanismus | typisch für |
|---|---|
| Block in `/data/_root_postboot.sh` bzw. `/mnt/data/_root_postboot.sh` | falls vorhanden |
| `/mnt/data/_root_postboot.sh` anlegen bzw. Block in `/mnt/reserve/_root.sh` | Roborock mit dustbuilder-Image (z. B. S7): Root-FS read-only, `rc.local` ruft `/mnt/reserve/_root.sh` auf |
| upstart-Job `/etc/init/dustbin-helper.conf` | S5 (Ubuntu-basiert) |
| Block in `/etc/rc.local` | Fallback |

Welcher Mechanismus aktiv ist, zeigt `dustbin.sh status` unter „Autostart“. Das Script startet 30 s nach dem Boot. Ein Supervisor startet es bei einem Absturz nach 10 s neu.

Prüfen: Roboter neu starten (`reboot`), nach etwa 1 Minute `dustbin.sh status`.

### Nach Updates

| Ereignis | Was passiert | Zu tun |
|---|---|---|
| **Valetudo-Update** (Updater im Webinterface) | ersetzt nur die Valetudo-Programmdatei. Script, Config, Autostart und `rrlog.conf` bleiben unverändert. | **nichts** |
| **Roborock-Firmware-Update** (neues dustbuilder-Image flashen) | ersetzt das Root-Dateisystem. Script und Config in `/mnt/data` bleiben erhalten. Beim S5 gehen der Autostart in `/etc/rc.local` und `LOG_LEVEL=6` in `rrlog.conf` verloren. Beim S7 ist unklar, ob `/mnt/reserve/_root.sh` erhalten bleibt. | `dustbin.sh install`, dann `reboot` |
| **Werksreset** | löscht `/mnt/data`, also auch Valetudo und das Script | Script neu hochladen und installieren |

Nach einem Firmware-Flash setzt das Script mit `RRLOG_LEVEL="6"` beim ersten Start das Loglevel automatisch wieder. Wirksam wird es aber erst nach dem nächsten Neustart, daher das `reboot`. `install` kannst du beliebig oft ausführen: Vorhandene Autostart-Einträge werden erst entfernt und dann neu gesetzt.

Entfernen: `dustbin.sh uninstall`

## Lernmodus – Echtzeit-Erkennung einrichten

Der Roboter steht in der Station.

```sh
/data/dustbin-helper/dustbin.sh learn
```

Ablauf: 20 s Ruhe-Messung, dann Behälter **entnehmen** und Enter drücken, dann wieder **einsetzen** und Enter drücken. Danach zeigt das Script neue Logzeilen an, die nur bei diesen Aktionen entstanden sind. Wenn dort eindeutige Zeilen auftauchen, kommen sie in `dustbin.conf`:

```sh
REMOVED_REGEX="dustbin_out"     # Beispiel – echte Werte aus learn übernehmen
INSERTED_REGEX="dustbin_in"
```

Welche Ordner durchsucht werden, legt `LEARN_DIRS` in der Config fest. Jeder Schritt zeigt an, wie viele Dateien sich geändert haben, welche neuen Zeilen nicht schon in der Ruhe-Messung vorkamen und welchen Status Valetudo gerade meldet.

Anschließend `dustbin.sh restart`. Bei unklarem Ergebnis: `report` erstellen und mir schicken.

### S5 und andere ältere Firmwares

**Roborock S5 (verifiziert, Firmware 2020112701):** Diese Firmware schreibt nichts Verwertbares ins Log (`LOG_LEVEL=3` in `rrlog.conf`). Beim Entnehmen und Einsetzen öffnet `RoboController` aber kurz die Ansage `/mnt/data/rockrobo/sounds/bin_out.wav` bzw. `bin_in.wav`. Das Script prüft dafür mehrmals pro Sekunde `/proc/<pid>/fd` (`SOUND_WATCH`, im Roborock-Preset automatisch aktiv). Busybox-`sleep` kann keine Sekundenbruchteile, deshalb wartet das Script zwischen den Prüfungen über `bash`.

Einschränkung: Wenn die Sprachausgabe stumm geschaltet ist, wird die Datei möglicherweise nicht geöffnet. Das ist nicht getestet.

Für andere Geräte sucht `dustbin.sh probe` nach solchen Signalen: geöffnete Sounddateien, `/sys/class/switch`, GPIOs und Interrupts. Außerdem sammelt es die rrlog-Konfiguration.

### Firmware-Loglevel erhöhen (S5) mit Größenlimit

Mit `LOG_LEVEL=6` in `/opt/rockrobo/rrlog/rrlog.conf` schreibt auch der S5 `RE_Mcu_BinOut`/`RE_Mcu_BinIn` in `EVENTTASK_normal.log`. Das ist verifiziert und funktioniert auch bei stumm geschalteter Sprachausgabe. Das Script kann das dauerhaft sicherstellen und die Log-Archive auf dem Flash begrenzen:

```sh
RRLOG_LEVEL="6"              # wird bei jedem Start geprüft und ggf. wieder gesetzt (z. B. nach Firmware-Flash)
RRLOG_ARCHIVE_MAX_MB="50"    # älteste Ordner in /mnt/data/rockrobo/rrlog löschen, sobald > 50 MB
                             # (Standard bei Roborock: 50; "0" = nie löschen)
```

- Beim ersten Ändern legt das Script die Original-Datei als `rrlog.conf.orig` im Script-Ordner ab. Das neue Loglevel wirkt erst nach einem **Neustart** des Roboters.
- Gelöscht werden nur nummerierte Archiv-Ordner (`004754.2025…`) in `…/rrlog`, älteste zuerst, nie der neueste. Geprüft wird beim Start und danach alle 10 Minuten.
- Die laufenden Logs in `/run/shm` liegen im RAM und werden von `rrlogd` selbst rotiert. Das Script fasst sie nicht an.
- Zurück zum Original: `dustbin.sh rrlog-restore`, dann `RRLOG_LEVEL` leeren und neu starten.
- Beim S7 ist das Root-Dateisystem read-only. Dort lässt sich `rrlog.conf` nicht ändern (das Script meldet das im Log), das Archivlimit funktioniert aber.

## Debugging

| Befehl | Zweck |
|---|---|
| `dustbin.sh status` | Dienst, aktueller Status, Konfiguration, letzte Logzeilen |
| `dustbin.sh log` | Log live verfolgen (`/tmp/dustbin-helper/dustbin.log`) |
| `dustbin.sh run` | im Vordergrund starten, Ausgabe direkt im Terminal (vorher `stop`) |
| `dustbin.sh test-mqtt` | Broker-Verbindung testen, zeigt den CONNACK-Fehler im Klartext |
| `dustbin.sh publish true` | Wert manuell senden |
| `DEBUG="1"` in der Config | ausführliches Log, letzte API-Antwort wird gespeichert |
| **`dustbin.sh report`** | **erstellt `/tmp/dustbin-report-….tar.gz` zum Weitergeben** |

Der Report enthält Systeminfos, verfügbare Tools, die effektive Konfiguration, das Log, Valetudo-API-Antworten, den MQTT-Test, den Autostart-Status und die Ergebnisse aus `learn`. Passwörter, Token und PSKs werden geschwärzt. Sieh ihn vor dem Versenden trotzdem kurz durch.

```sh
scp -O root@<roboter-ip>:/tmp/dustbin-report-*.tar.gz .
```

Das Log liegt im RAM (`/tmp`), um den Flash zu schonen, und ist nach einem Neustart leer. Bei Problemen den Report also vor dem Neustart erstellen.

## openHAB (Beispiel)

```
// things/valetudo.things – Broker-UID anpassen
Thing mqtt:topic:mosquitto:s7_dustbin "S7 Staubbehälter" (mqtt:broker:mosquitto) {
    Channels:
        Type switch : dustbin "Behälter eingesetzt" [ stateTopic="valetudo/<ID>/AttachmentStateAttribute/dustbin", on="true", off="false" ]
        Type string : helper  "Helper-Status"       [ stateTopic="valetudo/<ID>/DustbinHelper/status" ]
}
```

```
// items/valetudo.items
Switch S7_Dustbin       "S7 Staubbehälter eingesetzt" { channel="mqtt:topic:mosquitto:s7_dustbin:dustbin" }
String S7_DustbinHelper "S7 Dustbin-Helper"           { channel="mqtt:topic:mosquitto:s7_dustbin:helper" }
```

Für den S5 dasselbe mit dessen Identifier.

## Grenzen

- Getestet unter dash/bash mit einem nachgebauten MQTT-Broker und einer simulierten Valetudo-API, noch nicht auf echter Roborock-Hardware.
- Die Muster für die Logzeilen sind modellabhängig und vorab unbekannt. Ohne `learn` arbeitet das Script nur über den Valetudo-Fehler.
- Ein Füllstand lässt sich nicht erkennen, nur „eingesetzt“ oder „entnommen“.
