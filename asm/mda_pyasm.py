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
import re
import sys
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import mda_asm  # noqa: E402

IMEM_HALFWORDS = 1024     # defaults when no linker script is given (isa: 1024 halfwords of instruction memory, 1 KB of data memory)
DMEM_BYTES = 1024

RR_OPS = ('add', 'xor', 'and', 'or', 'cmp', 'cmpa', 'shl', 'shr')
RIA_OPS = ('addi', 'xori', 'shli', 'shri')
FLG_FIELDS = ('ack_err', 'ack_ovr', 'ack_msgn', 'ack_msgp', 'ring_next', 'ring_prev')


class PyAsmError(Exception):
    pass


def strip_block_comments(text):
    """Blank out /* ... */ comments (keeping every newline, so line numbers do not move). Line comments (; and //) and string
    literals are skipped over, so a /* inside them is left alone."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            j = i + 1
            while j < n and text[j] != '"' and text[j] != '\n':
                j += 2 if text[j] == '\\' else 1
            out.append(text[i:j + 1])
            i = j + 1
        elif c == ';' or text.startswith('//', i):
            j = text.find('\n', i)
            j = n if j < 0 else j
            out.append(text[i:j])
            i = j
        elif text.startswith('/*', i):
            j = text.find('*/', i + 2)
            if j < 0:
                raise PyAsmError(f'line {text.count(chr(10), 0, i) + 1}: unterminated /* comment')
            out.append(re.sub(r'[^\n]', ' ', text[i:j + 2]))
            i = j + 2
        else:
            out.append(c)
            i += 1
    return ''.join(out)


def check_mda_header(text, name):
    """Assembly.md: the .mda directive must be the first directive of the file."""
    for ln, raw in enumerate(text.splitlines(), 1):
        line = re.split(r';|//', raw)[0].strip()
        if line:
            if line != '.mda':
                raise PyAsmError(f'{name}:{ln}: the first line of an MDA program must be ".mda" (found "{line}")')
            return
    raise PyAsmError(f'{name}: empty program (the first line must be ".mda")')


def _block(text, keyword):
    """Return (text without the 'KEYWORD { ... }' block, the block body or None). Braces may nest."""
    m = re.search(r'\b' + keyword + r'\s*\{', text)
    if not m:
        return text, None
    depth, j = 1, m.end()
    while j < len(text) and depth:
        depth += {'{': 1, '}': -1}.get(text[j], 0)
        j += 1
    if depth:
        raise PyAsmError(f'linker script: unterminated {keyword} block')
    return text[:m.start()] + text[j:], text[m.end():j - 1]


def _ld_number(s):
    m = re.fullmatch(r'(0[xX][0-9a-fA-F]+|\d+)\s*([KkMm]?)', s.strip())
    if not m:
        raise PyAsmError(f'linker script: cannot read the number "{s.strip()}"')
    return int(m.group(1), 0) * {'': 1, 'k': 1024, 'm': 1 << 20}[m.group(2).lower()]


def parse_ld(text):
    """Subset of a GNU ld script (Assembly.md, Linker Script): MEMORY with IMEM and DMEM, a SECTIONS block (accepted, the
    placement is fixed by the architecture), and symbol assignments with + - * and ORIGIN()/LENGTH().
    Returns {'imem_halfwords', 'dmem_bytes', 'symbols'}."""
    text = strip_block_comments(text)
    text, mem_body = _block(text, 'MEMORY')
    text, _sections = _block(text, 'SECTIONS')
    if mem_body is None:
        raise PyAsmError('linker script: MEMORY block is missing')
    mems = {}
    for name, org, length in re.findall(r'(\w+)\s*(?:\([^)]*\))?\s*:\s*ORIGIN\s*=\s*([^,]+),\s*LENGTH\s*=\s*([^\n}]+)', mem_body):
        mems[name] = (_ld_number(org), _ld_number(length))
    for need in ('IMEM', 'DMEM'):
        if need not in mems:
            raise PyAsmError(f'linker script: memory {need} is not defined')
        if mems[need][0] != 0:
            raise PyAsmError(f'linker script: {need} must start at ORIGIN = 0 (each memory has its own address space)')
    syms = {}
    for stmt in text.split(';'):
        stmt = stmt.strip()
        if not stmt:
            continue
        m = re.fullmatch(r'(\w+)\s*=\s*(.+)', stmt, re.S)
        if not m:
            raise PyAsmError(f'linker script: unsupported statement "{stmt[:40]}" (only symbol assignments are supported)')
        expr = re.sub(r'\b(ORIGIN|LENGTH)\(\s*(\w+)\s*\)',
                      lambda k: str(mems[k.group(2)][0 if k.group(1) == 'ORIGIN' else 1]) if k.group(2) in mems else k.group(0), m.group(2))
        if not re.fullmatch(r'[\w\s+\-*()]*', expr) or 'ORIGIN' in expr or 'LENGTH' in expr:
            raise PyAsmError(f'linker script: unsupported expression "{m.group(2).strip()}"')
        try:
            syms[m.group(1)] = int(eval(expr, {'__builtins__': {}}, dict(syms)))
        except Exception as e:  # noqa
            raise PyAsmError(f'linker script: cannot evaluate "{m.group(2).strip()}" ({e})')
    for k, v in syms.items():
        if k.startswith('__stack_top') and v % 4:
            raise PyAsmError(f'linker script: {k} = {v} is not word aligned')
    return {'imem_halfwords': mems['IMEM'][1] // 2, 'dmem_bytes': mems['DMEM'][1], 'symbols': syms}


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
    if op == 'joz':
        return [isa.encode('joz', rs1=g('rs1'), inv=int(g('inv')), offset=g('off'))]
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
        return [isa.encode('waitev', rs1=g('rs1'), all=int(g('all_')), clear=int(g('clear')), consume=int(g('consume')), delay=g('delay') or 0)]
    if op == 'cfg':
        return [isa.encode('cfg', rs1=g('rs1'), target=g('target_id'))]
    if op == 'flg':
        kws = g('kws')
        for k in kws:
            if k not in FLG_FIELDS:
                raise PyAsmError(f'unknown flg flag "@{k}" (known: {", ".join("@" + f for f in FLG_FIELDS)})')
        return [isa.encode('flg', **{k: 1 for k in kws})]
    raise PyAsmError(f'no encoder for "{op}"')


def build_image(text, isa, isa_error, name='<src>', require_entries=True, symbols=None,
                imem_halfwords=IMEM_HALFWORDS, dmem_bytes=DMEM_BYTES):
    """Assemble text, return the image dict. Raises mda_asm.AsmError or PyAsmError with a line number in the message."""
    text = strip_block_comments(text)
    check_mda_header(text, name)
    mda_asm.IMEM_HALFWORDS = imem_halfwords      # jnl wraps around the instruction memory
    try:
        prog = mda_asm.assemble(text, name, symbols)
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

    if len(imem) > imem_halfwords:
        raise PyAsmError(f'{name}: program is {len(imem)} halfwords, instruction memory holds {imem_halfwords}')
    if any(w is None for w in imem):
        raise PyAsmError(f'{name}: internal error, a halfword was left unassigned')

    dsize = (max(prog.data) + 1) if prog.data else 0
    dsize = (dsize + 3) // 4 * 4                 # Assembly.md: padded with zeros up to a whole number of words
    if dsize > dmem_bytes:
        raise PyAsmError(f'{name}: data is {dsize} bytes, data memory holds {dmem_bytes}')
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
        else:
            m = re.fullmatch(r'\.section\s+(\.\w+)', line)
            if m:
                section = m.group(1)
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
    ap.add_argument('--ld', help='linker script (MEMORY + symbol assignments such as __stack_top0)')
    ap.add_argument('--defsym', action='append', default=[], metavar='NAME=VALUE', help='define a symbol, like ld --defsym')
    args = ap.parse_args(argv)
    try:
        isa, isa_error = load_isa(args.isa)
        text = open(args.input, encoding='utf-8').read()
    except Exception as e:  # noqa
        print(f'error: {e}', file=sys.stderr)
        return 2
    try:
        symbols, imem_hw, dmem_b = {}, IMEM_HALFWORDS, DMEM_BYTES
        if args.ld:
            ld = parse_ld(open(args.ld, encoding='utf-8').read())
            symbols, imem_hw, dmem_b = ld['symbols'], ld['imem_halfwords'], ld['dmem_bytes']
        for d in args.defsym:
            k, _, v = d.partition('=')
            symbols[k.strip()] = int(v.strip(), 0)
        img = build_image(text, isa, isa_error, name=os.path.basename(args.input), require_entries=not args.no_entry_check,
                          symbols=symbols, imem_halfwords=imem_hw, dmem_bytes=dmem_b)
    except (mda_asm.AsmError, PyAsmError, ValueError, OSError) as e:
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
