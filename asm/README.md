# mda_pyasm: minimal MDA assembler (Python)

Stopgap assembler so firmware, verification and RTL work can use real binaries while SkalaV2 (C++) is being built.
Follows `Assembly.md`; the gaps against it are listed at the bottom.

## Files
| file | role |
|---|---|
| `mda_pyasm.py` | this assembler: `.mda` check, block comments, linker script, encoding with `isa_gen.Isa.encode` (bit layouts come from `isa.yaml` only), then decodes every word again as a self-check |
| `mda_asm.py` | your checker (parser, pseudoinstructions, labels, range checks). Patched, every change is marked `# NEW:` |
| `test_mda_pyasm.py` | 54 tests: the 30 yaml examples, pseudoinstructions, the Assembly.md rules, linker script, errors, CLI |
| `isa.yaml`, `isa_gen.py` (yours, unchanged) | the ISA |

Keep all five in one folder (or pass `--isa path/to/isa.yaml`; `isa_gen.py` must sit next to it). Needs PyYAML.

## Use
```
python3 mda_pyasm.py prog.s -o prog.json [--ld link.ld] [--defsym NAME=VALUE] [--hex f] [--bin f] [--dmem f] [--list f] [--isa isa.yaml]
python3 test_mda_pyasm.py [-v] [--isa isa.yaml]
```
Exit codes: 0 ok, 1 program error (nothing is written), 2 usage or internal failure.
Without `--ld` the memories are 1024 halfwords (IMEM) and 1024 bytes (DMEM) and there are no `__stack_topN` symbols.

## Output
- `prog.json`: `imem` (hex words), `dmem` (byte values, padded to whole words), `entries` (halfword addresses), `labels` (code, halfwords),
  `data_labels` (bytes), `listing`, `isa_sha256`.
- `--bin`: instruction words low byte first (isa.yaml `byte_order: little`).
- The loader stream (WRITE_I / WRITE_D / ENTRY / GO, CRC-16) is not produced. That belongs to the host packer.

## What changed in mda_asm.py (all marked `# NEW:`)
- `.short` / `.hword`, and the `.section .data` form (custom sections are an error)
- data directives are an error in `.text`; each `.entryN` must appear once and only in `.text`
- `$li` with a label operand always uses `lli`; a constant must fit 32 bits
- `$neg`, `$spush`, `$spop`
- `waitev` rejects unknown keywords and contradicting pairs
- `joz rs1, [@inv|@noinv,] label` (decision N24), and `$beqz` / `$bnez` now expand to one `joz` (1 slot, flags untouched)
- `waitev` takes an optional last operand, the post-event delay 0 to 15 (decision N23, assembler syntax TENTATIVE). The evaluation simulator in `tools/eval_model` does not model the delay and rejects it
- `jnl` wraps around the instruction memory (offset taken the short way round)
- `assemble(..., extra_syms)` for linker symbols

## Gaps against Assembly.md (left on purpose, this is the minimal assembler)
- **No far forms and no relaxation.** `$jof`, `$joc`, `$joz`, far `$call` and the far versions of the compare-and-branch pseudoinstructions are
  not implemented. A plain `jof`/`joc`/`$bxx` that is out of range (-32 to 31) is an error. This is the gap most likely to hurt on
  real firmware, and the main thing SkalaV2's layout loop is for.
- `$waitp`, `.macro` / `.endm`, multi-file features, the `.entry` fall-through warning and the cycle listing are not implemented.
- The linker script is a subset: `MEMORY` (IMEM, DMEM at origin 0), a `SECTIONS` block that is accepted and ignored, and symbol
  assignments with `+ - *` and `ORIGIN()` / `LENGTH()`. Anything else is an error.
- `.data`, `.rodata` and `.bss` share one data space starting at byte 0, in source order, with padding only at the very end.
- A `;` or `//` inside a string literal starts a comment (checker behaviour).
- Operands of `lw`/`sw` are the raw field value (address = rs1 + 4 * operand), as in the yaml example `lw r3, 3(r2)`.
