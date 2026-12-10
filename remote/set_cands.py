"""OWLv2 candidates for any picture set and prompt folder, straight from the organizer's Finder (no cache file kept).
usage: python set_cands.py SET_FOLDER PROMPT_FOLDER OUT.json [--fp16]
  float32 on the GPU by default; --fp16 is what Colab's T4 runs. OUT.json: {set name: {file: [candidates]}}"""
import json, os, sys
import torch

sys.path.insert(0, os.environ.get("SIITEC_ORG", "C:/Users/zcban/siitec-org"))
import siitec_owl as so, siitec_ui as ui

folder, pfolder, out = sys.argv[1], sys.argv[2], sys.argv[3]
F = so.Finder()
F.dtype = torch.float16 if "--fp16" in sys.argv else torch.float32
F.model = F.model.to(F.dtype)
d = json.load(open(os.path.join(folder, "labels.json")))
prompts = ui.parse_prompts(open(os.path.join(pfolder, "prompts.txt"), encoding="utf-8").read(), d["classes"])[0]
cache = F.embed_pictures(os.path.join(folder, "images"), d["images"], batch=2)
cands = F.find(cache, d["images"], prompts)
json.dump({os.path.basename(folder.rstrip("/\\")): {r["file"]: c for r, c in zip(d["images"], cands)}}, open(out, "w"))
print(f"wrote {out}: {len(cands)} pictures, {sum(map(len, cands))} candidates, {F.dtype}")
