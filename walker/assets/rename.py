
from pathlib import Path
import shutil

SOURCE = Path(__file__).resolve().parent
DEST = SOURCE / "v6_final_named"

# New filename: original filename
FILES = {
    "idle_close_mic.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Close-mic recor_2026-12-24T14_51_25.mp3",

    "acceleration_multi_shift.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Naturally aspir_2026-12-24T14_51_14.mp3",

    "acceleration_pull_fade.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Naturally aspir_2026-12-24T14_51_24.mp3",

    "passby_slow.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Naturally aspir_2026-12-24T14_51_32.mp3",

    "passby_fast.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Naturally aspir_2026-12-24T14_51_37.mp3",

    "acceleration_hard_burst.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Performance V6 _2026-12-24T14_52_09 (1).mp3",

    "exhaust_crackles.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Performance V6 _2026-12-24T14_52_09.mp3",

    "rear_exhaust_ambience.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Rear exhaust pe_2026-12-24T14_52_25.mp3",

    "stationary_rev_gentle.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Stationary V6 s_2026-12-24T14_52_09.mp3",

    "stationary_rev_hard.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Stationary V6 s_2026-12-24T14_52_36.mp3",

    "rpm_mid_steady.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Steady naturall_2026-12-24T14_51_07 (1).mp3",

    "rpm_low_steady.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Steady naturall_2026-12-24T14_51_07.mp3",

    "rpm_high_steady.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_Steady naturall_2026-12-24T14_51_11.mp3",

    "gear_change_bassy.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_V6 supercar agg_2026-12-24T14_52_02.mp3",

    "engine_fade_deceleration.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_V6 supercar dec_2026-12-24T14_52_09.mp3",

    "downshift_rev_blip.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_V6 supercar dow_2026-12-24T14_51_06.mp3",

    "engine_shutdown.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_V6 supercar eng_2026-12-24T14_52_20 (1).mp3",

    "engine_startup.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_V6 supercar eng_2026-12-24T14_52_20.mp3",

    "upshift_single.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_V6 supercar hig_2026-12-24T14_51_07.mp3",

    "throttle_blip_light.mp3":
        "ElevenLabs_audio_elevenlabs-sound-effects-v3_V6 supercar thr_2026-12-24T14_51_13.mp3",
}

missing = [
    original for original in FILES.values()
    if not (SOURCE / original).is_file()
]

if missing:
    raise SystemExit(
        "STOP — missing original files:\n" + "\n".join(missing)
    )

if len(FILES) != 20 or len(set(FILES.values())) != 20:
    raise SystemExit("STOP — mapping does not contain 20 unique files.")

if DEST.exists():
    raise SystemExit(
        f"STOP — destination already exists: {DEST}\n"
        "No files were changed. Rename or move that folder first."
    )

DEST.mkdir()

try:
    for new_name, original_name in FILES.items():
        shutil.copy2(SOURCE / original_name, DEST / new_name)
        print("Copied:", new_name)

    notes = """
V6 AUDIO - WORKING FILE MANIFEST

These are copies of the original MP3 files.
Original files have not been renamed or modified.

Some classifications are based on listening impressions and remain provisional.

Unresolved:
- No recording has been confidently identified as a distinct exhaust bang.
- A dedicated pinned-redline loop has not yet been confirmed.
- The bassier gear-change effect needs its exact shift role confirmed.
- Pass-by recordings are separate from the core vehicle engine loops.
"""

    (DEST / "MANIFEST.txt").write_text(notes.strip() + "\n")

except Exception:
    shutil.rmtree(DEST, ignore_errors=True)
    raise

print("\nSUCCESS — 20 named copies created.")
print("Original files are untouched.")
print("Destination:", DEST)
