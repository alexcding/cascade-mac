"""SenseVoice through sherpa-onnx: load time, then each clip's text and how long it took."""
import sys, time, glob, os
import numpy as np, soundfile as sf, sherpa_onnx

model_dir, clips_dir = sys.argv[1], sys.argv[2]
quant = os.environ.get("MODEL", "model.int8.onnx")
began = time.time()
recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
    model=os.path.join(model_dir, quant), tokens=os.path.join(model_dir, "tokens.txt"),
    num_threads=int(os.environ.get("THREADS", "4")), use_itn=True, language="auto")
print(f"model {quant} loaded in {time.time() - began:.2f} s")

expected = {}
if os.path.exists(os.path.join(clips_dir, "list.txt")):
    for line in open(os.path.join(clips_dir, "list.txt")):
        name, text = line.rstrip("\n").split("|", 1)
        expected[name] = text

def run(path):
    samples, rate = sf.read(path, dtype="float32")
    if samples.ndim > 1: samples = samples.mean(axis=1)
    stream = recognizer.create_stream()
    stream.accept_waveform(rate, samples)
    t = time.time()
    recognizer.decode_stream(stream)
    return time.time() - t, len(samples) / rate, stream.result

paths = sorted(glob.glob(os.path.join(clips_dir, "*.wav")))
run(paths[0])  # first decode warms the runtime
for path in paths:
    took, seconds, result = run(path)
    name = os.path.splitext(os.path.basename(path))[0]
    print(f"{name:4} {seconds:4.1f}s audio  decoded in {took*1000:4.0f} ms  [{result.lang} {result.event}]  {result.text}")
    if name in expected: print(f"     said: {expected[name]}")
