# Anleitung: GrapheneOS auf dem neuen Handy

Diese Anleitung ist für dich: Du sitzt an deinem Laptop, dein neues Handy liegt daneben.
Du brauchst: das Handy, deinen Laptop, ein **USB-C-Kabel, das Daten kann**
(am besten das aus der Handy-Schachtel). Kein USB-Hub, direkt in den Laptop.
Wir machen alles Übrige aus der Ferne. Dauer: etwa 1 Stunde, meist warten.
Wenn etwas anders aussieht als hier beschrieben: **nichts drücken, Dave Bescheid sagen.**

## A. Vorher (Handy noch mit Google-Android)

1. Handy **voll aufladen** (mindestens 50 %).
2. Handy einschalten, die Einrichtung durchtippen, **mit dem WLAN verbinden**.
   Kein Google-Konto nötig (überspringen geht).
3. **Entwickleroptionen einschalten:** Einstellungen → *Über das Telefon* →
   ganz unten **7-mal auf „Build-Nummer“ tippen**, bis „Du bist jetzt Entwickler“ erscheint.
4. Einstellungen → *System* → *Entwickleroptionen*:
   - **„OEM-Entsperrung“ einschalten** (braucht Internet; ist es grau, 1 Stunde
     am WLAN lassen und noch mal schauen),
   - **„USB-Debugging“ einschalten**.
5. Handy mit dem Kabel **an den Laptop** stecken. Laptop bleibt an und am Internet.
6. Auf dem Handy kommt **„USB-Debugging zulassen?“**: Haken bei
   **„Von diesem Computer immer zulassen“**, dann **„Zulassen“**.
7. Dave sagen: **„fertig, Handy hängt dran“**.

## B. Während der Installation (wir sagen dir Bescheid)

8. Das Handy startet von selbst neu in ein Menü mit **rotem Dreieck** und
   „Fastboot Mode“. **Nichts drücken.**
9. Wenn wir sagen „jetzt entsperren“: oben steht **„Unlock the bootloader?“**.
   Mit den **Lautstärketasten** auf **„Unlock the bootloader“** wechseln,
   dann **einmal kurz die Einschalttaste** drücken.
10. **Warten** (ca. 5–10 Minuten). Der Bildschirm wechselt mehrmals. Kabel nicht ziehen!
11. Wenn wir sagen „jetzt sperren“: oben steht **„Lock the bootloader?“**.
    Lautstärketasten → **„Lock the bootloader“**, dann **Einschalttaste**.
12. Das Handy startet. Ein **gelber Bildschirm** zeigt „Your device is loading a
    different operating system“ und eine **ID**. Sie muss mit
    **d8f879d1** anfangen. Foto davon an Dave schicken (oder die ersten Zeichen vorlesen).
    Der Bildschirm ist nur etwa 10 Sekunden zu sehen. Verpasst ist nicht schlimm:
    er kommt bei jedem Neustart wieder.

## C. GrapheneOS einrichten

13. Sprache **Deutsch** wählen, dann *Weiter*.
14. **WLAN** verbinden. SIM-Karte: wie du magst.
    **„Wiederherstellen“ / „Restore from backup“: überspringen.**
15. **Standort**: wie du magst (an oder aus, geht später zu ändern).
16. **PIN** festlegen (und Fingerabdruck, wenn du willst). PIN gut merken!
17. **KEIN Konto hinzufügen** (kein Google, keine E-Mail, keine Apps einrichten).
18. Letzter Bildschirm: Haken bei **„OEM-Entsperrung deaktivieren“** (englisch
    *„Disable OEM unlocking“*) **drin lassen**. → *Starten*.
19. **Noch einmal Entwickleroptionen:** Einstellungen → *Über das Telefon* →
    7-mal auf **„Build-Nummer“** → PIN eingeben.
20. Einstellungen → *System* → *Entwickleroptionen* → **„USB-Debugging“ an**.
21. Handy **entsperrt lassen**, am Kabel. „USB-Debugging zulassen?“ →
    Haken **„Immer zulassen“** → **„Zulassen“**.
22. Dave sagen: **„fertig, GrapheneOS läuft“**. Wir richten jetzt die Verwaltung ein (ca. 5 Minuten).
    **Bildschirm an und entsperrt lassen, bis wir „fertig“ sagen** (sperrt sich
    das Handy, bricht die Verbindung zum Laptop ab). Bitte noch kein Konto und keine Apps hinzufügen.

## D. Zum Schluss (wenn wir sagen „fertig“)

Das Handy sieht dann aus wie ein normales GrapheneOS-Handy mit dem gewohnten
Startbildschirm. Neu ist nur eine App: **„Headwind MDM“** (unsere Verwaltung).

23. Einstellungen → *System* → *Entwickleroptionen* → **„USB-Debugging“ AUS**.
    (Das ist wichtig für die Sicherheit: so kann niemand per Kabel ins Handy.)
24. Kabel abziehen. **Fertig!** Jetzt darfst du Apps und Konten einrichten.
