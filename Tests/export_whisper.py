"""Offline Core AI export of the standard English small FP16 ggml checkpoint."""
import argparse
import base64
import hashlib
import json
import math
from pathlib import Path
import struct

import numpy as np
import torch
from torch.nn import functional as F

DIGEST = "db8a495a91d927739e50b3fc1cc4c6b8f6c2d022"


def read_model(source, out):
    with source.open("rb") as f:
        if hashlib.file_digest(f, "sha1").hexdigest() != DIGEST:
            raise ValueError("Expected original ggml-small.en.bin")
        f.seek(0)

        def ints(n):
            return struct.unpack("<" + "i" * n, f.read(4*n))

        if ints(14) != (1734831468,51864,1500,768,12,12,448,768,12,12,80,1,80,201):
            raise ValueError("Unsupported Whisper dimensions")
        (out/"mel.bin").write_bytes(f.read(80*201*4))
        tokens = [base64.b64encode(f.read(ints(1)[0])).decode("ascii") for _ in range(ints(1)[0])]
        if len(tokens) != 50257:
            raise ValueError("Unexpected English vocabulary")
        (out/"vocabulary.json").write_text(json.dumps(tokens))
        weights = {}
        while f.peek():
            rank, length, kind = ints(3)
            shape = ints(rank)[::-1]
            name = f.read(length).decode("ascii")
            tensor = np.fromfile(f, dtype={0:"<f4",1:"<f2"}[kind], count=math.prod(shape))
            weights[name] = torch.from_numpy(tensor.reshape(shape)).half()
    return weights


class Tower(torch.nn.Module):
    def __init__(self, weights):
        super().__init__()
        for name, tensor in weights.items():
            self.register_buffer(name.replace(".", "_"), tensor)

    def w(self, name):
        return getattr(self, name.replace(".", "_"))

    def affine(self, name, x):
        bias = getattr(self, (name+".bias").replace(".", "_"), None)
        return F.linear(x, self.w(name+".weight"), bias)

    def ln(self, name, x):
        return F.layer_norm(x, (768,), self.w(name+".weight"), self.w(name+".bias"))

    def attend(self, name, x, k, v, mask=None):
        q = self.affine(name+".query", x)
        def heads(a):
            return a.reshape(1,-1,12,64).transpose(1,2)
        ctx = F.scaled_dot_product_attention(heads(q), heads(k), heads(v), attn_mask=mask)
        return self.affine(name+".out", ctx.transpose(1,2).reshape(1,-1,768))

    def mlp(self, name, x):
        z = self.affine(name+".mlp.0", self.ln(name+".mlp_ln",x))
        return x + self.affine(name+".mlp.2", F.gelu(z))


class Encoder(Tower):
    def forward(self, mel):
        x = mel
        for i in (1,2):
            name = f"encoder.conv{i}"
            x = F.gelu(F.conv1d(x,self.w(name+".weight"),self.w(name+".bias").flatten(),stride=i,padding=1))
        x = x.transpose(1,2) + self.w("encoder.positional_embedding")
        for i in range(12):
            layer = f"encoder.blocks.{i}"
            a = self.ln(layer+".attn_ln", x)
            out = self.attend(layer+".attn", a, self.affine(layer+".attn.key", a),
                              self.affine(layer+".attn.value", a))
            x = self.mlp(layer, x + out)
        x = self.ln("encoder.ln_post", x)
        # Precompute cross-attention keys and values exactly once per utterance.
        return torch.cat([self.affine(f"decoder.blocks.{i}.cross_attn.{kind}",x)
                          for i in range(12) for kind in ("key","value")], dim=0)


class Decoder(Tower):
    def forward(self, token, position, cross, history, mask):
        table = self.w("decoder.token_embedding.weight")
        x = F.embedding(token,table) + F.embedding(position,self.w("decoder.positional_embedding"))
        emitted = []
        for i in range(12):
            layer = f"decoder.blocks.{i}"
            a = self.ln(layer+".attn_ln", x)
            k, v = self.affine(layer+".attn.key", a), self.affine(layer+".attn.value", a)
            emitted.extend((k,v))
            if history is not None:
                k = torch.cat((history[2*i:2*i+1], k), 1)
                v = torch.cat((history[2*i+1:2*i+2], v), 1)
            x = x + self.attend(layer+".attn", a, k, v, mask)
            q = self.ln(layer+".cross_attn_ln", x)
            x = x + self.attend(layer+".cross_attn", q, cross[2*i:2*i+1], cross[2*i+1:2*i+2])
            x = self.mlp(layer, x)
        if history is None:
            return torch.cat(emitted, dim=0)
        return F.linear(self.ln("decoder.ln", x), table), torch.cat(emitted, dim=0)


class HintPrefill(Decoder):
    """Right padding is invisible to earlier rows under the causal mask."""
    def forward(self, token, position, cross, causal):
        return super().forward(token, position, cross, None, causal)


def convert(model, inputs, names, outputs, path, hints=None):
    import coreai_torch
    from coreai_opt.casting import cast_to_16_bit_precision
    print("Export", path, flush=True)
    program = torch.export.export(model.eval(), inputs, strict=False)
    program = program.run_decompositions(coreai_torch.get_decomp_table())
    cast_to_16_bit_precision(program)
    converter = coreai_torch.TorchConverter()
    converter.add_exported_program(program, input_names=names, output_names=outputs, entrypoint_name=path.stem)
    if hints is not None:
        ids = torch.zeros((1, 33),dtype=torch.int32)
        batch = (ids, ids.clone(), inputs[2], torch.zeros(1,1,33,33,dtype=torch.float16))
        ep = torch.export.export(hints.eval(),batch,strict=False)
        ep = ep.run_decompositions(coreai_torch.get_decomp_table())
        cast_to_16_bit_precision(ep)
        converter.add_exported_program(ep,input_names=["token","position","cross","causal"],
                                       output_names=["delta"],entrypoint_name="prefill")
    asset = converter.to_coreai()
    asset.optimize()
    asset.save_asset(path)
    print("Saved",path,flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint",type=Path)
    parser.add_argument("out",type=Path)
    parser.add_argument("--part",choices=["encoder","decoder","both"],default="both")
    parser.add_argument("--sequential",action="store_true",help="Omit the batched vocabulary entry point")
    args = parser.parse_args()
    args.out.mkdir(exist_ok=True, parents=True)
    w = read_model(args.checkpoint,args.out)
    def half(*shape):
        return torch.zeros(shape,dtype=torch.float16)
    if args.part != "decoder":
        convert(Encoder(w),(half(1,80,3000),),["mel"],["cross"],args.out/"encode.aimodel")
    if args.part != "encoder":
        inputs = (torch.tensor([[50257]],dtype=torch.int32),torch.zeros((1,1),dtype=torch.int32),
                  half(24,1500,768),half(24,127,768),half(1,1,1,128))
        convert(Decoder(w),inputs,["token","position","cross","history","mask"],["logits","delta"],
                args.out/"decode.aimodel",None if args.sequential else HintPrefill(w))


if __name__ == "__main__":
    main()
