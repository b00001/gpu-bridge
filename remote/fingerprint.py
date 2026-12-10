"""Same fixed inputs on every machine; the team compares the numbers to see how far each GPU drifts from ours."""
import json, sys

out = {"python": sys.version.split()[0]}
try:
    import numpy as np
    rng = np.random.default_rng(0)
    a, b = rng.standard_normal((256, 256)), rng.standard_normal((256, 256))
    out["numpy"] = np.__version__
    out["np64"] = (a @ b)[::16, ::16].ravel().tolist()
except Exception as e:
    out["numpy_error"] = repr(e)
try:
    import torch
    out["torch"] = torch.__version__
    out["cuda"] = torch.cuda.is_available()
    g = torch.Generator().manual_seed(0)
    a, b = torch.randn(512, 512, generator=g), torch.randn(512, 512, generator=g)
    runs = [("cpu32", "cpu", torch.float32)]
    if out["cuda"]:
        out["gpu"] = torch.cuda.get_device_name(0)
        runs += [("gpu32", "cuda", torch.float32), ("gpu16", "cuda", torch.float16)]
    for name, dev, dt in runs:
        c = (a.to(dev, dt) @ b.to(dev, dt)).float().cpu()
        out[name] = c[::32, ::32].flatten().tolist()
except Exception as e:
    out["torch_error"] = repr(e)
print("@@JSON " + json.dumps(out))
