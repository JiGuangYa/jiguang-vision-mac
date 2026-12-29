"""Copied by energy-policy-test.py under each actual tool name."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

tool = Path(sys.argv[0]).name
binary = json.loads(os.environ["JGV_ENERGY_BINARIES"])[tool]
args = sys.argv[1:]
trace = Path(os.environ["JGV_ENERGY_TRACE"]) / f"{os.getpid()}.json"
entry = dict(tool=tool, args=args, pid=os.getpid(), start=time.monotonic_ns())
trace.write_text(json.dumps(entry))

# Only this explicit case rejects a hardware probe and decoder. All software
# retries, frame processing, muxing and quality gates still run for real.
if tool == "ffmpeg" and os.getenv("JGV_ENERGY_FALLBACK") == "1" and (
        "hevc_videotoolbox" in args or "-hwaccel" in args):
    trace.write_text(json.dumps(dict(entry, rejected=True)))
    sys.exit(72)

if tool == "ffmpeg" and any("freezedetect@" in item for item in args):
    # Preserve the production streams. Record successful execution and actual
    # stream mappings for every sample, not just a planned list of -ss values.
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        result = subprocess.run([binary, *args], stdin=subprocess.DEVNULL, stdout=out, stderr=err, timeout=45)
        out.seek(0)
        err.seek(0)
        diagnostic = err.read()
        entry.update(end=time.monotonic_ns(), code=result.returncode, mappings=[
            line.strip() for line in diagnostic.decode(errors="replace").splitlines()
            if "Stream #" in line and " -> " in line
        ])
        trace.write_text(json.dumps(entry))
        sys.stdout.buffer.write(out.read())
        sys.stderr.buffer.write(diagnostic)
    sys.exit(result.returncode)

os.execv(binary, [binary, *args])
