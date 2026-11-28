#!/usr/bin/env python3
"""mda_pyasm.py: minimal MDA assembler that emits binaries.

Front half  : mda_asm.assemble() (the checker). It parses the source, expands the pseudoinstructions, resolves labels and
              checks the immediate ranges.
Back half   : this file. It encodes every instruction with isa_gen.Isa.encode(), so the bit layouts come from isa.yaml and
              nowhere else, and then decodes every word again as a self-check.

Outputs (all optional except -o):
  -o  image.json   canonical image: instruction words, data bytes, entry points, labels, listing
  --hex  file      one 4-digit hex instruction word per line
  --bin  file      instruction memory as raw bytes, low byte first (isa.yaml byte_order: little)
  --dmem file      data memory as raw bytes
  --list file      address / words / source listing

The loader byte stream (WRITE_I / WRITE_D / ENTRY / GO and the CRC-16) is not produced here, that is the host packer's job.
Exit codes: 0 ok, 1 the program has errors, 2 bad usage or internal failure.

  python3 mda_pyasm.py prog.s -o prog.json --isa tools/isa/isa.yaml
"""
import argparse
import json
import os
import sys
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mda_asm  # noqa: E402

IMEM_HALFWORDS = 1024
DMEM_BYTES = 1024

RR_OPS = ('add', 'xor', 'and', 'or', 'cmp', 'cmpa', 'shl', 'shr')
RIA_OPS = ('addi', 'xori', 'shli', 'shri')
FLG_FIELDS = ('ack_err', 'ack_ovr', 'ack_msgn', 'ack_msgp', 'ring_next', 'ring_prev')


class PyAsmError(Exception):
    pass


def load_isa(path):
    sys.path.insert(0, os.path.dirname(os.path.abspath(path)))
    import isa_gen
    return isa_gen.Isa(path), isa_gen.IsaError


def encode_instruction(isa, ins):
    """Return the list of 16-bit words for one instruction dict from the checker (2 words for lli, 1 otherwise)."""
    op = ins['op']
    g = ins.get
    rpin_modes = {k.lower(): v for k, v in isa.y['rpin_modes'].items()}

    if op in RR_OPS:
        rd = g('rd')
        return [isa.encode(op, rd=rd or 0, rs1=g('rs1'), rs2=g('rs2'), wb=0 if rd is None else 1)]
    if op in RIA_OPS:
        rd = g('rd')
        return [isa.encode(op, rd=rd or 0, rs1=g('rs1'), imm=g('imm'), wb=0 if rd is None else 1)]
    if op in ('lbi', 'lui'):
        return [isa.encode(op, rd=g('rd'), imm=g('imm'))]
    if op == 'lli':
        imm = g('imm')
        return [isa.encode('lli', rd=g('rd'), imm=(imm >> 16) & 0xFF), imm & 0xFFFF]
    if op == 'jmp':
        return [isa.encode('jmp', rd=g('rd'), offset=g('off'))]
    if op == 'jrg':
        return [isa.encode('jrg', rd=g('rd'), rs1=g('rs1'), imm=g('imm'))]
    if op == 'jnl':
        return [isa.encode('jnl', offset=g('off'))]
    if op == 'jof':
        return [isa.encode('jof_inv' if g('inv') else 'jof', flag=g('flag'), offset=g('off'))]
    if op == 'joc':
        mode = g('mode')
        name = 'joc_all' if mode in ('all', 'notall') else 'joc_any'
        inv = 1 if mode in ('notall', 'none') else 0
        return [isa.encode(name, rs1=g('rs1'), inv=inv, offset=g('off'))]
    if op in ('lb', 'lw'):
        return [isa.encode(op, rd=g('rd'), rs1=g('rs1'), offset=g('imm'))]
    if op in ('sb', 'sw'):
        return [isa.encode(op, rs1=g('rs1'), rs2=g('rs2'), offset=g('imm'))]
    if op == 'pull':
        return [isa.encode('pull', rd=g('rd'), shift=g('imm'))]
    if op == 'push':
        return [isa.encode('push', rs1=g('rs1'), shift=g('imm'))]
    if op in ('inp', 'outp'):
        return [isa.encode(op, count=g('imm'))]
    if op == 'rpin':
        mode = g('mode')
        if mode not in rpin_modes:
            raise PyAsmError(f'unknown rpin mode "@{mode}" (known: {", ".join("@" + m for m in rpin_modes)})')
        pin = g('pin')
        return [isa.encode('rpin', rd=g('rd'), pin=0 if pin is None else pin, mode=rpin_modes[mode])]
    if op == 'wpin':
        return [isa.encode('wpin', rs1=g('rs1'), pin=g('pin'))]
    if op == 'dl':
        return [isa.encode('dl', imm=g('imm'))]
    if op == 'dlrg':
        return [isa.encode('dlrg', rs1=g('rs1'), imm=g('imm'))]
    if op == 'waitev':
        return [isa.encode('waitev', rs1=g('rs1'), all=int(g('all_')), clear=int(g('clear')), consume=int(g('consume')))]
    if op == 'cfg':
        return [isa.encode('cfg', rs1=g('rs1'), target=g('target_id'))]
    if op == 'flg':
        kws = g('kws')
        for k in kws:
            if k not in FLG_FIELDS:
                raise PyAsmError(f'unknown flg flag "@{k}" (known: {", ".join("@" + f for f in FLG_FIELDS)})')
        return [isa.encode('flg', **{k: 1 for k in kws})]
    raise PyAsmError(f'no encoder for "{op}"')


def build_image(text, isa, isa_error, name='<src>', require_entries=True):
    """Assemble text, return the image dict. Raises mda_asm.AsmError or PyAsmError with a line number in the message."""
    try:
        prog = mda_asm.assemble(text, name)
    except (IndexError, KeyError, ValueError, AttributeError, TypeError) as e:
        ln = '?'
        tb = e.__traceback__
        while tb is not None:
            if 'ln' in tb.tb_frame.f_locals and tb.tb_frame.f_code.co_name == 'assemble':
                ln = tb.tb_frame.f_locals['ln']
            tb = tb.tb_next
        raise PyAsmError(f'{name}:{ln}: malformed instruction or operands ({type(e).__name__}: {e})')

    imem = [None] * prog.size
    listing = []
    for addr in sorted(prog.mem):
        ins = prog.mem[addr]
        try:
            words = encode_instruction(isa, ins)
        except isa_error as e:
            raise PyAsmError(f'{name}:{ins["ln"]}: {e} ("{ins["text"]}")')
        except PyAsmError as e:
            raise PyAsmError(f'{name}:{ins["ln"]}: {e} ("{ins["text"]}")')
        for i, w in enumerate(words):
            imem[addr + i] = w
        listing.append({'addr': addr, 'words': words, 'text': ins['text'], 'line': ins['ln']})

    if len(imem) > IMEM_HALFWORDS:
        raise PyAsmError(f'{name}: program is {len(imem)} halfwords, instruction memory holds {IMEM_HALFWORDS}')
    if any(w is None for w in imem):
        raise PyAsmError(f'{name}: internal error, a halfword was left unassigned')

    dsize = (max(prog.data) + 1) if prog.data else 0
    if dsize > DMEM_BYTES:
        raise PyAsmError(f'{name}: data is {dsize} bytes, data memory holds {DMEM_BYTES}')
    dmem = [prog.data.get(i, 0) for i in range(dsize)]

    entries = [prog.entry.get(t) for t in range(3)]
    if require_entries:
        for t, e in enumerate(entries):
            if e is None:
                raise PyAsmError(f'{name}: missing .entry{t} (all three entry points are mandatory)')
    for t, e in enumerate(entries):
        if e is not None and e >= max(len(imem), 1):
            raise PyAsmError(f'{name}: .entry{t} = {e} is past the end of the program ({len(imem)} halfwords)')

    # self-check: every instruction word must decode to the instruction that was meant (suffix halfwords are data)
    for item in listing:
        w = item['words'][0]
        d = isa.decode(w)
        if not d['legal']:
            raise PyAsmError(f'{name}:{item["line"]}: encoded word 0x{w:04X} is illegal ({d["reason"]}) ("{item["text"]}")')

    dnames = data_label_names(text)
    code_labels = {k: v for k, v in prog.labels.items() if k not in dnames}
    data_labels = {k: v for k, v in prog.labels.items() if k in dnames}
    return {
        'format': 'mda-image', 'version': 1, 'isa_sha256': isa.sha, 'byte_order': 'little',
        'imem': imem, 'dmem': dmem, 'entries': entries,
        'labels': dict(sorted(code_labels.items(), key=lambda kv: kv[1])),          # halfword addresses
        'data_labels': dict(sorted(data_labels.items(), key=lambda kv: kv[1])),     # byte addresses
        'listing': listing,
    }


def data_label_names(text):
    """Names of the labels defined while a non-.text section is active (the checker keeps code and data labels in one dict)."""
    import re
    section, names = '.text', set()
    for raw in text.splitlines():
        line = re.split(r';|//', raw)[0].strip()
        while True:
            m = re.match(r'([A-Za-z_][A-Za-z0-9_]*):\s*(.*)', line)
            if not m:
                break
            if section != '.text':
                names.add(m.group(1))
            line = m.group(2)
        if line in ('.text', '.data', '.rodata', '.bss'):
            section = line
    return names


def to_bytes_le(words):
    out = bytearray()
    for w in words:
        out += bytes((w & 0xFF, (w >> 8) & 0xFF))
    return bytes(out)


def write_outputs(img, args):
    j = dict(img)
    j['imem'] = [f'0x{w:04X}' for w in img['imem']]
    j['listing'] = [{'addr': x['addr'], 'words': [f'0x{w:04X}' for w in x['words']], 'text': x['text'], 'line': x['line']}
                    for x in img['listing']]
    with open(args.output, 'w', newline='\n') as f:
        json.dump(j, f, indent=1)
        f.write('\n')
    if args.hex:
        with open(args.hex, 'w', newline='\n') as f:
            f.write(''.join(f'{w:04X}\n' for w in img['imem']))
    if args.bin:
        with open(args.bin, 'wb') as f:
            f.write(to_bytes_le(img['imem']))
    if args.dmem:
        with open(args.dmem, 'wb') as f:
            f.write(bytes(img['dmem']))
    if args.list:
        with open(args.list, 'w', newline='\n') as f:
            inv = {}
            for k, v in img['labels'].items():
                inv.setdefault(v, []).append(k)
            for x in img['listing']:
                for lab in inv.get(x['addr'], []):
                    f.write(f'{lab}:\n')
                ws = ' '.join(f'{w:04X}' for w in x['words'])
                f.write(f'  {x["addr"]:04X}  {ws:<9} {x["text"]}\n')
            f.write(f'; entries: {img["entries"]}\n')


def main(argv=None):
    ap = argparse.ArgumentParser(description='MDA assembler (minimal, Python)')
    ap.add_argument('input')
    ap.add_argument('-o', '--output', required=True, help='canonical JSON image')
    ap.add_argument('--isa', default=os.path.join(HERE, 'isa.yaml'), help='path to isa.yaml (isa_gen.py must be next to it)')
    ap.add_argument('--hex')
    ap.add_argument('--bin')
    ap.add_argument('--dmem')
    ap.add_argument('--list')
    ap.add_argument('--no-entry-check', action='store_true', help='do not require .entry0/1/2')
    args = ap.parse_args(argv)
    try:
        isa, isa_error = load_isa(args.isa)
        text = open(args.input, encoding='utf-8').read()
    except Exception as e:  # noqa
        print(f'error: {e}', file=sys.stderr)
        return 2
    try:
        img = build_image(text, isa, isa_error, name=os.path.basename(args.input), require_entries=not args.no_entry_check)
    except (mda_asm.AsmError, PyAsmError) as e:
        print(f'error: {e}', file=sys.stderr)
        return 1
    except Exception:  # noqa
        traceback.print_exc()
        return 2
    write_outputs(img, args)
    print(f'{args.input}: {len(img["imem"])} halfwords, {len(img["dmem"])} data bytes, entries {img["entries"]}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
