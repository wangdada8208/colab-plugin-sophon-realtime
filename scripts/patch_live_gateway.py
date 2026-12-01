#!/usr/bin/env python3
"""Idempotent Sophon Live gateway patches used by scripts/run.sh."""
import sys
from pathlib import Path

path = Path(sys.argv[1])
s = path.read_text(encoding="utf-8")

if "SOPHON_CHIEF_CPU_ASR_V1" not in s:
    old = '''    def __init__(self, path: str, device: str = "cuda"):
        import torch
        import transformers
        self.torch = torch
        self.proc = transformers.AutoProcessor.from_pretrained(path)
        self.model = transformers.AutoModelForMultimodalLM.from_pretrained(path, torch_dtype=torch.bfloat16).to(device).eval()
        self.device = device
'''
    new = '''    def __init__(self, path: str, device: str = "cuda"):
        import torch
        import transformers
        # SOPHON_CHIEF_CPU_ASR_V1: CUDA_VISIBLE_DEVICES="" makes CUDA unavailable;
        # in that case run the small 0.6B ASR on CPU instead of crashing an L4 session.
        self.torch = torch
        self.device = device if (device != "cuda" or torch.cuda.is_available()) else "cpu"
        self.dtype = torch.bfloat16 if self.device.startswith("cuda") else torch.float32
        self.proc = transformers.AutoProcessor.from_pretrained(path)
        self.model = transformers.AutoModelForMultimodalLM.from_pretrained(path, torch_dtype=self.dtype).to(self.device).eval()
'''
    if old not in s:
        raise SystemExit("ASR constructor block not found")
    s = s.replace(old, new, 1)
    old_call = 'inp = self.proc.apply_transcription_request(audio=a16k).to(self.device, self.torch.bfloat16)'
    new_call = 'inp = self.proc.apply_transcription_request(audio=a16k).to(self.device, self.dtype)'
    if old_call not in s:
        raise SystemExit("ASR dtype call not found")
    s = s.replace(old_call, new_call, 1)

if "SOPHON_CHIEF_UNBOUND_SAY_V1" not in s:
    old = '''            if d is None:
                log.warning("%s with unknown delegation_id=%s is accepted but has no effect", t, did); return
'''
    new = '''            if d is None:
                # SOPHON_CHIEF_UNBOUND_SAY_V1: the chief console's fallback channel may send
                # commentary without a model-created delegation. Treat text after the --- marker
                # as verbatim speech so a missed 4B delegation can still be spoken aloud.
                if kind == "commentary" and content.strip() and self.engine is not None:
                    spoken = content.strip()
                    if "\\n---\\n" in spoken:
                        spoken = spoken.split("\\n---\\n", 1)[1].strip()
                    ok = await self.engine.say(spoken)
                    log.info("unbound commentary -> direct say ok=%s (%d chars)", ok, len(spoken))
                else:
                    log.warning("%s with unknown delegation_id=%s is accepted but has no effect", t, did)
                return
'''
    if old not in s:
        raise SystemExit("unbound commentary block not found")
    s = s.replace(old, new, 1)

path.write_text(s, encoding="utf-8")
print("gateway patches applied")
