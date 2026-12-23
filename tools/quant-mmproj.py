#!/usr/bin/env python3
"""quant-mmproj.py IN OUT Q8_0|Q4_0: smaller copy of a vision file (mmproj). Rows must divide by 32: the hidden
layer of the encoder's MLP (4304 in Qwen4) is padded with zero neurons to 4320, which does not change any result
(zero weights and bias in, GELU(0) = 0, zero weights out). With Q4_0 the two mm.* layers that feed the language model get Q8_0."""
import os, sys
if os.environ.get("GGUF_PY"):    # llama.cpp/gguf-py of your llama.cpp checkout; otherwise the installed gguf package (pip install gguf)
    sys.path.insert(0, os.environ["GGUF_PY"])
import numpy as np, gguf
from gguf import GGMLQuantizationType as T, GGUFValueType as V
src, dst, kind = sys.argv[1], sys.argv[2], T[sys.argv[3]]
r = gguf.GGUFReader(src)
w = gguf.GGUFWriter(dst, r.get_field("general.architecture").contents())
for f in r.fields.values():
    if f.name.startswith("GGUF.") or f.name == "general.architecture": continue
    if f.name.endswith("vision.feed_forward_length"):
        FF = f.contents(); PF = (FF + 31) // 32 * 32; w.add_uint32(f.name, PF); continue
    if f.name == "general.file_type":
        w.add_uint32(f.name, int(gguf.LlamaFileType.MOSTLY_Q8_0 if kind == T.Q8_0 else gguf.LlamaFileType.MOSTLY_Q4_0)); continue
    w.add_key_value(f.name, f.contents(), f.types[0], sub_type=f.types[-1] if f.types[0] == V.ARRAY else None)
n = {}; worst = (0, "")
for t in r.tensors:
    q = t.tensor_type
    pad = None      # numpy order: last axis = row
    if t.name.startswith("v.blk.") and PF != FF:
        if t.name.endswith(("ffn_up.weight", "ffn_down.weight", "ffn_up.bias")):
            x = gguf.quants.dequantize(t.data, q).astype(np.float32) if q != T.F32 else np.array(t.data, np.float32)
            axes = [i for i, n_ in enumerate(x.shape) if n_ == FF]; assert len(axes) == 1, (t.name, x.shape)
            pw = [(0, 0)] * x.ndim; pw[axes[0]] = (0, PF - FF); pad = np.pad(x, pw)
    if q == T.BF16 and len(t.shape) == 2 and (pad.shape[-1] if pad is not None else int(t.shape[0])) % 32 == 0 and t.name.endswith(".weight"):
        q = T.Q8_0 if t.name.startswith("mm.") else kind
        x = pad if pad is not None else gguf.quants.dequantize(t.data, t.tensor_type).astype(np.float32)
        d = gguf.quants.quantize(x, q)
        e = float(np.sqrt(((gguf.quants.dequantize(d, q) - x) ** 2).mean() / (x ** 2).mean())); worst = max(worst, (e, t.name))
        w.add_tensor(t.name, d, raw_dtype=q)
    elif pad is not None:
        assert q == T.F32, t.name; w.add_tensor(t.name, pad, raw_dtype=q)
    else:
        w.add_tensor(t.name, t.data, raw_dtype=q)
    n[q.name] = n.get(q.name, 0) + 1
w.write_header_to_file(); w.write_kv_data_to_file(); w.write_tensors_to_file(); w.close()
print(os.path.basename(dst), round(os.path.getsize(dst) / 1e6), "MB", n, "largest relative error %.2f%% (%s)" % (worst[0] * 100, worst[1]))
