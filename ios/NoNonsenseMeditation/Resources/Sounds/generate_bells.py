#!/usr/bin/env python3
"""
Generate the meditation bell and interval-nudge sounds by modal synthesis.

Requires numpy, plus `afconvert` (built into macOS) or `ffmpeg` for the final
WAV -> AAC (.m4a) conversion. Without either, the WAV files are kept as-is and
the app plays those instead.

    pip install numpy
    python3 generate_bells.py

Approach
--------
A struck bowl, bell, chime bar or wood block rings as a sum of exponentially
decaying vibration modes. What makes it sound like a real object rather than
an organ tone is:

1. **Inharmonic partial ratios.** The modes are not integer multiples of the
   fundamental; each object family has a characteristic set of ratios.
2. **Frequency-dependent damping.** Higher modes die away much faster than the
   fundamental, so the timbre darkens as the sound decays.
3. **Beating from split degenerate modes.** Real bowls and bells are never
   perfectly axisymmetric, so each mode is a pair of nearly equal frequencies
   that beat against each other (the "wah-wah" of a singing bowl).
4. **A short broadband strike transient** from the mallet or clapper.

Partial ratios used (approximate, and every real instrument differs):
  * Singing bowl:  1 : 2.76 : 5.12 : 8.2 : 11.9
      (cf. Inácio, Henrique & Antunes, "The dynamics of Tibetan singing
       bowls", Acta Acustica united with Acustica 92, 2006)
  * Western bronze bell: hum 0.5, prime 1, tierce 1.2, quint 1.5, nominal 2,
      superquint 3, octave nominal 4
      (cf. Rossing, "The Science of Sound", ch. on bells; Fletcher & Rossing,
       "The Physics of Musical Instruments", ch. 21)
  * Free-free bar (chime): 1 : 2.756 : 5.404 : 8.933 (Euler-Bernoulli beam)
  * Wood block: loosely based on measured block/temple-block spectra;
      a few low-Q modes with ~50-200 ms decay plus a bright click.

Output goes to the app's bundled sound folder:
  ios/NoNonsenseMeditation/NoNonsenseMeditation/Resources/Sounds/

The original "classic" sine-stack bells (meditation_*.wav) are left untouched.
"""

import os
import shutil
import subprocess
import wave

import numpy as np

SAMPLE_RATE = 44100
RNG = np.random.default_rng(seed=7)  # fixed seed -> reproducible files

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
OUTPUT_DIR = os.path.normpath(
    os.path.join(SCRIPT_DIR, "..", "..", "NoNonsenseMeditation", "Resources", "Sounds")
)


# ---------------------------------------------------------------------------
# Building blocks
# ---------------------------------------------------------------------------

def time_axis(duration):
    return np.arange(int(duration * SAMPLE_RATE)) / SAMPLE_RATE


def decaying_mode(t, freq, amp, t60, beat_hz=0.0, beat_depth=0.0):
    """One vibration mode, optionally split into a beating pair.

    t60 is the time (s) for the mode to decay by 60 dB.
    """
    envelope = amp * np.exp(-6.908 * t / t60)
    phase = RNG.uniform(0, 2 * np.pi)
    tone = np.sin(2 * np.pi * freq * t + phase)
    if beat_hz > 0 and beat_depth > 0:
        # Second member of the degenerate pair, slightly detuned.
        tone = (1 - beat_depth) * tone + beat_depth * np.sin(
            2 * np.pi * (freq + beat_hz) * t + phase + RNG.uniform(0, np.pi)
        )
    return envelope * tone


def one_pole_lowpass(x, cutoff_hz):
    a = np.exp(-2 * np.pi * cutoff_hz / SAMPLE_RATE)
    y = np.empty_like(x)
    acc = 0.0
    for i, v in enumerate(x):
        acc = (1 - a) * v + a * acc
        y[i] = acc
    return y


def strike_transient(t, length_s, brightness_hz, level):
    """Short filtered noise burst for the mallet/clapper contact."""
    n = int(length_s * SAMPLE_RATE)
    burst = RNG.standard_normal(n)
    burst = one_pole_lowpass(burst, brightness_hz)
    burst -= one_pole_lowpass(burst, 200.0)  # remove rumble -> band-pass-ish
    burst *= np.exp(-np.linspace(0, 6, n))
    out = np.zeros_like(t)
    out[:n] = burst / (np.max(np.abs(burst)) + 1e-12) * level
    return out


def apply_attack_and_release(x, attack_s=0.003, release_s=0.4):
    a = int(attack_s * SAMPLE_RATE)
    r = int(release_s * SAMPLE_RATE)
    if a > 0:
        x[:a] *= np.sin(np.linspace(0, np.pi / 2, a)) ** 2
    if r > 0:
        x[-r:] *= np.cos(np.linspace(0, np.pi / 2, r)) ** 2
    return x


def normalize(x, peak):
    return x / (np.max(np.abs(x)) + 1e-12) * peak


def write_wav(name, signal):
    path = os.path.join(OUTPUT_DIR, name)
    pcm = np.int16(np.clip(signal, -1, 1) * 32767)
    with wave.open(path, "wb") as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(SAMPLE_RATE)
        f.writeframes(pcm.tobytes())
    print(f"  ✓ {name}  ({len(signal) / SAMPLE_RATE:.1f}s)")
    return path


def convert_to_m4a(wav_paths, bitrate_kbps=128):
    """Convert WAVs to AAC in an .m4a container and delete the WAVs.

    Uses afconvert on macOS, else ffmpeg. Returns False (keeping the WAVs)
    when neither tool is available or a conversion fails.
    """
    if shutil.which("afconvert"):
        def command(src, dst):
            return ["afconvert", "-f", "m4af", "-d", "aac", "-b", str(bitrate_kbps * 1000), src, dst]
    elif shutil.which("ffmpeg"):
        def command(src, dst):
            return ["ffmpeg", "-y", "-loglevel", "error", "-i", src,
                    "-c:a", "aac", "-b:a", f"{bitrate_kbps}k", dst]
    else:
        print("\n⚠ Neither afconvert nor ffmpeg found: keeping WAV files.")
        return False

    print(f"\nConverting to AAC ({bitrate_kbps} kb/s .m4a)")
    for src in wav_paths:
        dst = os.path.splitext(src)[0] + ".m4a"
        try:
            subprocess.run(command(src, dst), check=True)
        except subprocess.CalledProcessError as error:
            print(f"  ✗ {os.path.basename(src)}: {error}; keeping WAV files.")
            return False
        os.remove(src)
        print(f"  ✓ {os.path.basename(dst)}  ({os.path.getsize(dst) // 1024} KB)")
    return True


# ---------------------------------------------------------------------------
# Instruments
# ---------------------------------------------------------------------------

def singing_bowl(f0, duration, decay_scale=1.0, hardness=0.6, peak=0.8):
    """Struck singing bowl. hardness (0-1) controls how much the upper modes ring."""
    t = time_axis(duration)
    ratios = [1.0, 2.76, 5.12, 8.20, 11.9]
    amps = [1.0, 0.55, 0.28, 0.13, 0.06]
    t60s = [16.0, 9.0, 5.0, 2.8, 1.6]
    beats = [0.9, 1.7, 2.6, 3.4, 4.4]
    depth = [0.22, 0.25, 0.25, 0.22, 0.18]  # 0.5 would be full-depth beating

    sig = np.zeros_like(t)
    for k, (r, a, d, b, bd) in enumerate(zip(ratios, amps, t60s, beats, depth)):
        weight = a * (hardness ** k if k > 0 else 1.0) ** 0.5
        sig += decaying_mode(t, f0 * r, weight, d * decay_scale, b, bd)

    sig += strike_transient(t, 0.012, 3000 + 4000 * hardness, 0.10 * hardness)
    return normalize(apply_attack_and_release(sig, 0.002, 0.6), peak)


def bronze_bell(prime, duration, decay_scale=1.0, peak=0.8):
    """Western bronze bell with its classic minor-third (tierce) partial."""
    t = time_axis(duration)
    partials = [
        # ratio, amp,  t60,  beat Hz, beat depth
        (0.50, 0.55, 14.0, 0.6, 0.18),  # hum
        (1.00, 0.45, 8.0, 0.9, 0.18),  # prime / fundamental
        (1.20, 0.40, 6.0, 1.3, 0.18),  # tierce (minor third)
        (1.50, 0.18, 4.5, 1.6, 0.15),  # quint
        (2.00, 0.75, 4.5, 1.1, 0.15),  # nominal (perceived strike note)
        (2.51, 0.12, 2.5, 2.0, 0.15),  # major third above nominal
        (3.00, 0.25, 2.2, 2.4, 0.15),  # superquint
        (4.00, 0.12, 1.4, 3.0, 0.15),  # octave nominal
    ]
    sig = np.zeros_like(t)
    for r, a, d, b, bd in partials:
        sig += decaying_mode(t, prime * r, a, d * decay_scale, b, bd)
    sig += strike_transient(t, 0.008, 7000, 0.12)
    return normalize(apply_attack_and_release(sig, 0.0015, 0.6), peak)


def chime_bar(f0, duration, peak=0.5):
    """Free-free metal bar, like a single wind/meditation chime."""
    t = time_axis(duration)
    ratios = [1.0, 2.756, 5.404, 8.933]
    amps = [1.0, 0.35, 0.12, 0.05]
    t60s = [3.5, 1.4, 0.6, 0.3]
    sig = np.zeros_like(t)
    for r, a, d in zip(ratios, amps, t60s):
        sig += decaying_mode(t, f0 * r, a, d, 0.5, 0.15)
    sig += strike_transient(t, 0.004, 9000, 0.06)
    return normalize(apply_attack_and_release(sig, 0.001, 0.3), peak)


def wood_block(f0, duration=0.45, peak=0.5):
    """Hollow wood block: a few short, low-Q modes and a bright stick click."""
    t = time_axis(duration)
    modes = [
        # ratio, amp, t60
        (1.00, 1.00, 0.20),
        (1.47, 0.45, 0.13),
        (2.09, 0.30, 0.09),
        (2.83, 0.18, 0.06),
        (3.95, 0.10, 0.04),
    ]
    sig = np.zeros_like(t)
    for r, a, d in modes:
        # Slight random detune keeps it from sounding synthetic.
        sig += decaying_mode(t, f0 * r * RNG.uniform(0.995, 1.005), a, d)
    sig += strike_transient(t, 0.005, 6000, 0.35)
    return normalize(apply_attack_and_release(sig, 0.0008, 0.05), peak)


def double_knock(f0, gap_s=0.16, second_gain=0.8, peak=0.5):
    """Two wood-block taps in quick succession, the second a little softer.

    Each tap is synthesized separately, so the random detune and click differ
    slightly between them, as with two real strikes.
    """
    first = wood_block(f0, peak=1.0)
    second = wood_block(f0, peak=1.0) * second_gain
    offset = int(gap_s * SAMPLE_RATE)
    out = np.zeros(offset + len(second))
    out[: len(first)] += first
    out[offset:] += second
    return normalize(out, peak)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main():
    os.makedirs(OUTPUT_DIR, exist_ok=True)
    print(f"Writing sounds to {OUTPUT_DIR}\n")

    # Phone speakers roll off below ~300-400 Hz, so the fundamentals sit low
    # enough to feel warm on headphones while the 2nd/3rd partials carry the
    # sound on the built-in speaker.

    written = []

    def write(name, signal):
        written.append(write_wav(name, signal))

    print("Singing bowl set")
    write("bowl_start.wav", singing_bowl(261.6, 8.0))  # C4
    write("bowl_pause.wav", singing_bowl(329.6, 3.0, decay_scale=0.25, hardness=0.4, peak=0.6))  # E4, damped
    write("bowl_resume.wav", singing_bowl(293.7, 6.0, decay_scale=0.7, hardness=0.5, peak=0.7))  # D4
    write("bowl_completion.wav", singing_bowl(196.0, 12.0, decay_scale=1.2, hardness=0.7))  # G3

    print("\nBronze bell set")
    write("bell_start.wav", bronze_bell(440.0, 8.0))  # nominal A5
    write("bell_pause.wav", bronze_bell(523.3, 3.0, decay_scale=0.25, peak=0.6))
    write("bell_resume.wav", bronze_bell(493.9, 6.0, decay_scale=0.7, peak=0.7))
    write("bell_completion.wav", bronze_bell(329.6, 12.0, decay_scale=1.2))

    print("\nInterval nudges")
    write("nudge_woodblock.wav", double_knock(880.0))
    write("nudge_bowl.wav", singing_bowl(523.3, 4.0, decay_scale=0.3, hardness=0.3, peak=0.45))
    write("nudge_chime.wav", chime_bar(1567.98, 4.0, peak=0.4))  # G6

    convert_to_m4a(written)

    print("\nDone.")


if __name__ == "__main__":
    main()
