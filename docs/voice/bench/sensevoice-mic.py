"""Say a phrase after the prompt; SenseVoice transcribes it. Ctrl-C to stop."""
import sys, time, glob, os
import numpy as np, sounddevice as sd, sherpa_onnx
# The unpacked sherpa-onnx SenseVoice model folder, as the second argument.
model_dir = sys.argv[2] if len(sys.argv) > 2 else glob.glob("sensevoice/model/*/")[0]
recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(model=model_dir + "model.int8.onnx", tokens=model_dir + "tokens.txt",
                                                            num_threads=4, use_itn=True, language="auto")
seconds = float(sys.argv[1]) if len(sys.argv) > 1 else 4
while True:
    input(f"\nPress Return, then speak (recording {seconds:.0f} s)...")
    audio = sd.rec(int(seconds * 16000), samplerate=16000, channels=1, dtype="float32"); sd.wait()
    stream = recognizer.create_stream(); stream.accept_waveform(16000, audio[:, 0])
    t = time.time(); recognizer.decode_stream(stream); took = time.time() - t
    r = stream.result
    print(f"  [{r.lang} {r.event}] {r.text}   ({took*1000:.0f} ms)")
