#!/usr/bin/env python3
"""Room-talk training data for the wake word (see generate_babble.sh).

  generate_babble.py sentences <en.txt> <de.txt>   everyday sentences for Piper
  generate_babble.py mix <data dir>                 babble backgrounds, positives
                                                    after other speech, talk negatives
"""
import glob, os, random, sys
import numpy as np, soundfile as sf
from scipy.signal import fftconvolve

EN = """I put the keys on the table next to the fruit bowl.
Are we still going to your parents on Sunday?
The bus was twenty minutes late again this morning.
Could you check if the oven is still on?
I don't think that's a good idea, to be honest.
We need to buy new batteries for the remote.
He called while you were in the shower.
What time does the pharmacy close today?
Let's order pizza, I'm too tired to cook.
My phone is almost dead, where's the charger?
The neighbours are having a party again.
I told her we would be there around seven.
Have you seen my glasses anywhere?
It's supposed to rain all weekend.
The washing machine is making that noise again.
Can you help me carry these boxes upstairs?
I already paid the electricity bill last week.
Do you want rice or noodles with that?
The cat knocked the plant off the windowsill.
We should really clean out the garage.
That show is so much better than the last season.
I'll be back in ten minutes, I'm just going to the shop.
Did anyone feed the dog this morning?
The internet is really slow tonight.
She's flying to Berlin on Tuesday for work.
I can't find the scissors, did you take them?
Turn left after the petrol station, then it's on the right.
We could go to the beach if the weather holds.
The water bill was way higher than usual.
Who left the door open, it's freezing in here.
I think the milk has gone off.
Let me finish this email and then we can go.
Did you hear what happened at the school today?
I'm going to bed early tonight.
The car needs new tyres before the trip.
Remind me to call the dentist tomorrow.
That's the third time this week.
Put it in the fridge, we'll eat it later.
I'm not sure, maybe next month.
Grandma sent another picture of her garden.
Okay, so what do we actually need for dinner?
Hey, did you see the message from the landlord?
Hey, come over here for a second.
Okay, fine, we'll do it your way.
Hey, look at this, it's hilarious.
Diego said he might be late.
Ziggy is the name of their new puppy.
That's a big deal for him, you know.
Hey there, how was your day?
The digger outside has been working since six.""".split("\n")
DE = """Ich habe die Schlüssel auf den Tisch neben die Obstschale gelegt.
Fahren wir am Sonntag noch zu deinen Eltern?
Der Bus hatte heute Morgen wieder zwanzig Minuten Verspätung.
Kannst du mal schauen, ob der Ofen noch an ist?
Ehrlich gesagt finde ich das keine gute Idee.
Wir brauchen neue Batterien für die Fernbedienung.
Er hat angerufen, als du unter der Dusche warst.
Wann macht die Apotheke heute zu?
Lass uns Pizza bestellen, ich bin zu müde zum Kochen.
Mein Handy ist fast leer, wo ist das Ladekabel?
Die Nachbarn feiern schon wieder eine Party.
Ich habe ihr gesagt, dass wir gegen sieben da sind.
Hast du irgendwo meine Brille gesehen?
Am Wochenende soll es die ganze Zeit regnen.
Die Waschmaschine macht wieder dieses Geräusch.
Kannst du mir helfen, die Kisten hochzutragen?
Die Stromrechnung habe ich letzte Woche schon bezahlt.
Willst du Reis oder Nudeln dazu?
Die Katze hat die Pflanze von der Fensterbank geworfen.
Wir sollten wirklich mal die Garage aufräumen.
Hey, hast du die Nachricht vom Vermieter gesehen?
Okay, dann machen wir es eben so.
Hey, komm mal kurz her.
Ich bin in zehn Minuten wieder da, ich gehe nur kurz einkaufen.
Hat heute Morgen jemand den Hund gefüttert?
Das Internet ist heute Abend echt langsam.
Sie fliegt am Dienstag beruflich nach Berlin.
Ich finde die Schere nicht, hast du sie genommen?
Wer hat die Tür offen gelassen, hier ist es eiskalt.
Ich glaube, die Milch ist schlecht.""".split("\n")


def load(p):
    x, sr = sf.read(p, dtype="float32", always_2d=True)
    x = x.mean(1)
    if sr != 16000:
        from scipy.signal import resample_poly
        from math import gcd
        g = gcd(sr, 16000); x = resample_poly(x, 16000 // g, sr // g).astype(np.float32)
    return x


def rms(x):
    return float(np.sqrt((x ** 2).mean()) + 1e-9)


def main():
    if sys.argv[1] == "sentences":
        for p, s in ((sys.argv[2], EN), (sys.argv[3], DE)):
            if not os.path.exists(p):
                open(p, "w").write("\n".join(s) + "\n")
        return
    D = sys.argv[2]; rng = np.random.default_rng(21); random.seed(21)
    talk = sorted(glob.glob(f"{D}/talk/*/*.wav"))
    rirs = [load(f) for f in sorted(glob.glob(f"{D}/mit_rirs/*.wav"))]
    rirs = [h / (np.abs(h).max() + 1e-9) for h in rirs]
    cache = {}

    def clip(p):
        if p not in cache:
            x = load(p); nz = np.flatnonzero(np.abs(x) > 0.02 * np.abs(x).max())
            cache[p] = x[nz[0]:nz[-1]] if len(nz) else x
        return cache[p]

    def reverb(x):
        if not rirs or rng.random() < 0.2:
            return x
        y = fftconvolve(x, rirs[rng.integers(len(rirs))])[: len(x)]
        return (y * rms(x) / rms(y)).astype(np.float32)

    def stream(n):
        out = []; m = 0
        while m < n:
            c = clip(talk[rng.integers(len(talk))]); c = c / rms(c)
            g = np.zeros(int(rng.uniform(0.05, 0.6) * 16000), np.float32)
            out += [c, g]; m += len(c) + len(g)
        x = np.concatenate(out); o = rng.integers(0, len(x) - n + 1)
        return reverb(x[o:o + n])

    def babble(n, k):
        x = sum(stream(n) * 10 ** (rng.uniform(-8, 0) / 20) for _ in range(k))
        return x / rms(x)

    def write(p, x):
        os.makedirs(os.path.dirname(p), exist_ok=True)
        x = x / max(1.0, float(np.abs(x).max()) / 0.95)
        sf.write(p, (x * 32767).astype(np.int16), 16000)

    out = f"{D}/babble_16k"
    if not os.path.exists(f"{out}/.done"):
        for i in range(1500):  # 10 s backgrounds: 1-6 talkers (1-2 = "someone talking nearby")
            write(f"{out}/b{i:04d}.wav", 0.1 * babble(160000, int(rng.choice([1, 1, 2, 2, 3, 4, 6]))))
        open(f"{out}/.done", "w").close()
    out = f"{D}/babble_neg"
    if not os.path.exists(f"{out}/.done"):
        for i in range(6000):  # room talk alone, as negatives (1-3 talkers, 2-3.2 s)
            n = int(rng.uniform(2.0, 3.2) * 16000)
            write(f"{out}/n{i:04d}.wav", 0.1 * babble(n, int(rng.choice([1, 1, 1, 2, 3]))))
        open(f"{out}/.done", "w").close()
    out = f"{D}/babble_neg2"
    if not os.path.exists(f"{out}/.done"):
        # denser room talk (2-6 overlapping talkers, levels apart): hey_diggi v2,
        # trained with babble_neg alone, fired 4x as often as v1 on such chatter
        for i in range(12000):
            n = int(rng.uniform(1.6, 3.2) * 16000)
            write(f"{out}/n{i:05d}.wav", 0.1 * babble(n, int(rng.choice([2, 2, 3, 3, 4, 6]))))
        open(f"{out}/.done", "w").close()
    out = f"{D}/positives_hey_ctx"
    if not os.path.exists(f"{out}/.done"):
        pos = sorted(glob.glob(f"{D}/positives_hey/**/*.wav", recursive=True))
        for i, p in enumerate(pos):  # the wake phrase right after someone else spoke
            w = clip(p); w = w / rms(w)
            pre = stream(int(rng.uniform(0.8, 2.2) * 16000)) * 10 ** (rng.uniform(-8, 6) / 20)
            gap = np.zeros(int(rng.uniform(0.0, 0.5) * 16000), np.float32)
            x = np.concatenate([pre, gap, w])
            if rng.random() < 0.4:  # sometimes they keep talking under it
                x = x + stream(len(x)) * 10 ** (rng.uniform(-15, -5) / 20)
            write(f"{out}/{i:05d}.wav", 0.1 * x / rms(w))
        open(f"{out}/.done", "w").close()
    print("mix-done", flush=True)


main()
