#!/usr/bin/env python3
"""Tests for mda_pyasm.py.  Run from this folder:  python3 test_mda_pyasm.py [--isa path/to/isa.yaml] [-v]

Needs mda_asm.py, mda_pyasm.py, isa_gen.py and isa.yaml (default: next to this file).

Positive cases are tied to the 30 worked examples in isa.yaml (which came from the doc by hand), so the expected words are
never copied into this file: they are looked up from the yaml by example name and checked against what the assembler emits.
"""
import json
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ISA_PATH = os.path.join(HERE, 'isa.yaml')
for i, a in enumerate(sys.argv):
    if a == '--isa':
        ISA_PATH = os.path.abspath(sys.argv[i + 1])
        del sys.argv[i:i + 2]
        break
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.dirname(ISA_PATH))
import mda_asm  # noqa: E402
import mda_pyasm  # noqa: E402

ISA, ISA_ERR = mda_pyasm.load_isa(ISA_PATH)
MDA = '.mda\n'
ENTRIES = '.entry0\n.entry1\n.entry2\n'


def asm(src, entries=True):
    """Assemble and return the image dict. Entries are added at the top unless the test supplies its own."""
    text = MDA + (ENTRIES if entries else '') + src
    return mda_pyasm.build_image(text, ISA, ISA_ERR, name='t.s')


def words(src):
    return asm(src)['imem']


def branch_case(fmt, k):
    """A program where the instruction 'fmt' (with {L} for the label) is at some address and its offset field is k.
    Returns (source, address_of_instruction)."""
    # offset = target - (address + 1)
    ins = fmt.format(L='tgt')
    if k >= 0:
        return f'  {ins}\n' + '  $nop\n' * k + 'tgt: $nop\n', 0
    if k == -1:                         # jumps to itself
        return f'tgt: {ins}\n', 0
    return 'tgt: $nop\n' + '  $nop\n' * (-k - 2) + f'  {ins}\n', -k - 1


# example name -> (asm line or branch format, branch offset or None). Same 30 names as the examples block in isa.yaml.
CASES = [
    ('add',    'add r0, r5, r6', None),
    ('xori',   'xori @na, r7, -1', None),
    ('addi',   'addi r1, r2, -4', None),
    ('lw',     'lw r3, 3(r2)', None),
    ('jrg',    'jrg r1, r1, 0', None),
    ('lbi',    'lbi r1, 200', None),
    ('lli',    'lli r1, 0x123456', None),
    ('lui',    'lui r1, 0xAB', None),
    ('jmp',    'jmp r4, {L}', -2),
    ('pull',   'pull r2, 24', None),
    ('rpin',   'rpin r3, @pend_clr', None),
    ('rpin',   'rpin r3, #17, @level', None),
    ('inp',    'inp 8', None),
    ('jnl',    'jnl {L}', 0),
    ('jof',    'jof ERR, {L}', 5),
    ('jof_inv', 'jof ERR, @inv, {L}', 5),
    ('dl',     'dl 12', None),
    ('flg',    'flg @ack_err, @ack_ovr', None),
    ('joc_all', 'joc r2, @all, {L}', -3),
    ('joc_any', 'joc r2, @none, {L}', -3),
    ('joz',    'joz r2, {L}', -3),
    ('joz',    'joz r2, @inv, {L}', -3),
    ('push',   'push r5, 24', None),
    ('wpin',   'wpin r1, #3', None),
    ('dlrg',   'dlrg r2, 5', None),
    ('waitev', 'waitev r2, @any, @set, @consume', None),
    ('waitev', 'waitev r2, @any, @set, @consume, 3', None),
    ('cfg',    'cfg #TMR, r1', None),
    ('sb',     'sb r1, 5(r7)', None),
    ('sw',     'sw r1, 5(r7)', None),
]


class ExamplesFromYaml(unittest.TestCase):
    def test_every_yaml_example_has_a_case(self):
        yaml_words = sorted(e['word'] for e in ISA.y['examples'])
        self.assertEqual(len(CASES), len(yaml_words), 'CASES and isa.yaml examples differ in count')

    def test_cases_match_yaml_words(self):
        want = {}
        for e in ISA.y['examples']:
            want.setdefault(e['name'], []).append(e['word'])
        seen = {}
        for name, line, k in CASES:
            idx = seen.get(name, 0)
            seen[name] = idx + 1
            with self.subTest(asm=line):
                if k is None:
                    src, at = line + '\n', 0
                else:
                    src, at = branch_case(line, k)
                got = words(src)[at]
                self.assertEqual(got, want[name][idx], f'0x{got:04X} vs yaml 0x{want[name][idx]:04X}')

    def test_lli_suffix_halfword(self):
        # lli r1, 0x123456: first halfword carries imm[23:16] (0x225E in the yaml), the second is the low 16 bits
        self.assertEqual(words('lli r1, 0x123456\n'), [0x225E, 0x3456])


class Pseudos(unittest.TestCase):
    def test_nop_is_jnl_0(self):
        self.assertEqual(words('$nop\n'), [0x0011])

    def test_li_small_and_large(self):
        self.assertEqual(len(words('$li r1, 200\n')), 1)
        w = words('$li r1, 0x123456\n')
        self.assertEqual(len(w), 2)
        w = words('$li r1, 0x12345678\n')   # lli (2 halfwords) + lui
        self.assertEqual(len(w), 3)
        self.assertEqual(w[1], 0x5678)   # low 16 bits sit in the suffix
        self.assertEqual(w[2], ISA.encode('lui', rd=1, imm=0x12))

    def test_mv_not_ret_call(self):
        self.assertEqual(words('$mv r1, r2\n'), words('addi r1, r2, 0\n'))
        self.assertEqual(words('$not r1, r2\n'), words('xori r1, r2, -1\n'))
        self.assertEqual(words('$ret\n'), words('jrg r1, r1, 0\n'))

    def test_labels_count_lli_as_two(self):
        r = asm('lli r1, 0x10000\nL: $nop\n')
        self.assertEqual(r['labels']['L'], 2)


class ImageShape(unittest.TestCase):
    def test_entries_and_data(self):
        r = mda_pyasm.build_image('.mda\n.entry0\n$nop\n.entry1\n$nop\n.entry2\n$nop\n.data\n.word 0x01020304\n.byte 5\n', ISA, ISA_ERR)
        self.assertEqual(r['entries'], [0, 1, 2])
        self.assertEqual(r['dmem'], [4, 3, 2, 1, 5, 0, 0, 0])   # little endian, padded to a whole word

    def test_code_and_data_labels_are_separate(self):
        r = mda_pyasm.build_image('.mda\n.entry0\n$nop\n.entry1\n$nop\n.entry2\ncode: $nop\n.data\nd0: .byte 1\nd1: .byte 2\n', ISA, ISA_ERR)
        self.assertEqual(r['labels'], {'code': 2})
        self.assertEqual(r['data_labels'], {'d0': 0, 'd1': 1})

    def test_bytes_low_first(self):
        self.assertEqual(mda_pyasm.to_bytes_le([0x1740, 0x0011]), bytes([0x40, 0x17, 0x11, 0x00]))

    def test_all_legal(self):
        for item in asm('add r0, r5, r6\n$nop\n')['listing']:
            self.assertTrue(ISA.decode(item['words'][0])['legal'])


class Negative(unittest.TestCase):
    def bad(self, src, entries=True, needle=None):
        with self.assertRaises((mda_asm.AsmError, mda_pyasm.PyAsmError, ISA_ERR)) as cm:
            asm(src, entries=entries)
        if needle:
            self.assertIn(needle, str(cm.exception))

    def test_immediate_out_of_range(self):
        self.bad('addi r1, r2, 8\n', needle='out of range')
        self.bad('addi r1, r2, -9\n', needle='out of range')
        self.bad('shli r1, r2, 16\n', needle='out of range')
        self.bad('lbi r1, 256\n', needle='out of range')
        self.bad('inp 0\n', needle='out of range')
        self.bad('inp 33\n', needle='out of range')

    def test_bad_register(self):
        self.bad('add r8, r1, r2\n', needle='bad register')

    def test_unknown_mnemonic_and_directive(self):
        self.bad('frob r1\n', needle='unknown mnemonic')
        self.bad('.frob 3\n', needle='unknown directive')

    def test_undefined_label(self):
        self.bad('jnl nowhere\n', needle='undefined symbol')

    def test_branch_too_far(self):
        self.bad('jof ERR, far\n' + '$nop\n' * 40 + 'far: $nop\n', needle='out of range')

    def test_missing_entry(self):
        self.bad('$nop\n', entries=False, needle='missing .entry')

    def test_unknown_modes_and_flags(self):
        self.bad('rpin r1, #3, @bogus\n', needle='unknown rpin mode')
        self.bad('flg @bogus\n', needle='unknown flg flag')

    def test_pin_out_of_range(self):
        self.bad('wpin r1, #24\n', needle='pin out of range')

    def test_missing_operand_reports_a_line(self):
        self.bad('$nop\nadd r1, r2\n', needle='t.s:')

    def test_imem_overflow(self):
        self.bad('$nop\n' * 1025, needle='instruction memory holds')

    def test_lli_at_last_address_overflows(self):
        self.bad('$nop\n' * 1023 + 'lli r1, 0x100000\n', needle='instruction memory holds')

    def test_dmem_overflow(self):
        self.bad('$nop\n.data\n.skip 1025\n.byte 1\n', needle='data memory holds')

    def test_instruction_in_data_section(self):
        self.bad('.data\nadd r1, r2, r3\n', needle='only allowed in .text')

    def test_entry_past_end(self):
        with self.assertRaises(mda_pyasm.PyAsmError):
            mda_pyasm.build_image('.mda\n.entry0\n$nop\n.entry1\n$nop\n.entry2\n', ISA, ISA_ERR)


class AssemblyMdDirectives(unittest.TestCase):
    """Rules taken from Assembly.md (the sections, data allocation, entries and comments)."""

    def bad(self, text, needle):
        with self.assertRaises((mda_asm.AsmError, mda_pyasm.PyAsmError)) as cm:
            mda_pyasm.build_image(text, ISA, ISA_ERR, name='t.s')
        self.assertIn(needle, str(cm.exception))

    def test_mda_must_be_first(self):
        self.bad(ENTRIES + '$nop\n', 'must be ".mda"')
        self.bad('', 'empty program')
        self.bad('; comment only\n', 'empty program')

    def test_comments_before_mda_are_fine(self):
        mda_pyasm.build_image('; header\n/* block */\n.mda\n' + ENTRIES + '$nop\n', ISA, ISA_ERR)

    def test_block_comments_keep_line_numbers(self):
        self.bad(MDA + ENTRIES + '/* a\nb\nc */ addi r1, r2, 99\n', 't.s:7:')

    def test_block_comment_inside_string_and_line_comment(self):
        r = mda_pyasm.build_image(MDA + ENTRIES + '$nop ; see /* not a comment\n$nop\n.data\n.asciz "/*"\n', ISA, ISA_ERR)
        self.assertEqual(len(r['imem']), 2)
        self.assertEqual(r['dmem'][:3], [0x2F, 0x2A, 0])

    def test_unterminated_block_comment(self):
        self.bad(MDA + '/* never closed\n', 'unterminated')

    def test_section_directive_form(self):
        r = asm('$nop\n.section .data\nx: .byte 7\n.section .text\ny: $nop\n')
        self.assertEqual(r['dmem'][0], 7)
        self.assertEqual(r['labels']['y'], 1)
        self.bad(MDA + ENTRIES + '.section .custom\n', 'custom sections are not supported')

    def test_section_form_data_labels(self):
        r = asm('code: $nop\n.section .data\nd: .byte 1\n')
        self.assertEqual((r['labels'], r['data_labels']), ({'code': 0}, {'d': 0}))

    def test_short_and_hword(self):
        r = asm('$nop\n.data\n.short 0x0102\n.hword 3\n')
        self.assertEqual(r['dmem'][:4], [2, 1, 3, 0])

    def test_data_directives_not_in_text(self):
        for d in ('.word 1', '.byte 1', '.short 1', '.asciz "a"', '.skip 4', '.align 4'):
            with self.subTest(d=d):
                self.bad(MDA + ENTRIES + d + '\n', 'only allowed in the data sections')

    def test_duplicate_entry(self):
        self.bad(MDA + '.entry0\n$nop\n.entry0\n$nop\n', 'appears more than once')

    def test_entry_in_data_section(self):
        self.bad(MDA + '.data\n.entry0\n', 'only allowed in .text')

    def test_data_padded_to_word(self):
        self.assertEqual(len(asm('$nop\n.data\n.byte 1\n')['dmem']), 4)
        self.assertEqual(len(asm('$nop\n.data\n.byte 1,2,3,4\n')['dmem']), 4)

    def test_li_label_always_lli(self):
        # a backward label with a small value would fit lbi, but the doc says a label operand always takes lli
        r = asm('back: $nop\n$li r1, back\n')
        self.assertEqual(len(r['imem']), 1 + 2)
        self.assertEqual(len(asm('$li r1, 5\n')['imem']), 1)       # a plain constant still gets the short form
        self.assertEqual(len(asm('.equ K, 5\n$li r1, K\n')['imem']), 1)

    def test_li_32_bit_limit(self):
        self.bad(MDA + ENTRIES + '$li r1, 0x100000000\n', 'does not fit in 32 bits')
        self.bad(MDA + ENTRIES + '$li r1, -2147483649\n', 'does not fit in 32 bits')
        self.assertEqual(len(asm('$li r1, -1\n')['imem']), 3)       # doc: a negative constant takes 3 slots

    def test_neg_spush_spop(self):
        self.assertEqual(words('$neg r1, r2\n'), words('xori r1, r2, -1\naddi r1, r1, 1\n'))
        self.assertEqual(words('$spush r3\n'), words('addi rsp, rsp, -4\nsw r3, 0(rsp)\n'))
        self.assertEqual(words('$spop r3\n'), words('lw r3, 0(rsp)\naddi rsp, rsp, 4\n'))

    def test_waitev_keywords_validated(self):
        self.bad(MDA + ENTRIES + 'waitev r1, @bogus\n', 'unknown waitev keyword')
        self.bad(MDA + ENTRIES + 'waitev r1, @any, @all\n', '@any and @all')
        self.bad(MDA + ENTRIES + 'waitev r1, @set, @clear\n', '@set and @clear')

    def test_jnl_wraps_around_instruction_memory(self):
        # from address 900 back to address 10 the plain offset is -891, the wrapped one is +133
        src = '$nop\n' * 10 + 'tgt: $nop\n' + '$nop\n' * 889 + 'jnl tgt\n'
        w = words(src)
        self.assertEqual(w[900], ISA.encode('jnl', offset=133))

    def test_joz_forms_and_range(self):
        self.assertEqual(words('t: joz r1, t\n'), words('t: joz r1, @noinv, t\n'))       # @noinv is the default
        self.assertNotEqual(words('t: joz r1, t\n'), words('t: joz r1, @inv, t\n'))
        self.bad(MDA + ENTRIES + 'joz r1, @inv, @noinv, L\nL: $nop\n', 'joz takes')
        self.bad(MDA + ENTRIES + 'joz r1\n', 'joz takes')
        self.bad(MDA + ENTRIES + 'joz r1, far\n' + '$nop\n' * 40 + 'far: $nop\n', 'out of range')
        self.bad(MDA + ENTRIES + '$joz r1, @inv, L\nL: $nop\n', 'not implemented')

    def test_beqz_bnez_use_joz(self):
        # one slot, and no flag is written: the old two-instruction form used addi @na, rs, 0
        self.assertEqual(words('t: $beqz r3, t\n'), words('t: joz r3, @noinv, t\n'))
        self.assertEqual(words('t: $bnez r3, t\n'), words('t: joz r3, @inv, t\n'))
        self.assertEqual(len(words('t: $beqz r3, t\n')), 1)

    def test_waitev_delay(self):
        base = words('waitev r2, @any, @set, @consume\n')[0]
        for d in (0, 1, 2, 4, 8, 15):
            w = words(f'waitev r2, @any, @set, @consume, {d}\n')[0]
            # the delay is word bits {15:13, 9}, bit 15 the most significant
            got = ((w >> 12) & 0b1110) | ((w >> 9) & 1)
            self.assertEqual(got, d, f'delay {d}: 0x{w:04X}')
            self.assertEqual(w & ~0xE200, base & ~0xE200)           # nothing else moves
        self.assertEqual(words('waitev r2, @any, @set, @consume, 0\n')[0], base)
        self.bad(MDA + ENTRIES + 'waitev r2, @any, 16\n', 'out of range')
        self.bad(MDA + ENTRIES + 'waitev r2, @any, -1\n', 'out of range')
        self.bad(MDA + ENTRIES + 'waitev r2, @any, 1, 2\n', 'more than one delay')

    def test_na_only_with_wb_instructions(self):
        self.bad(MDA + ENTRIES + 'lbi @na, 1\n', 'bad register')
        self.bad(MDA + ENTRIES + 'lw @na, 0(r1)\n', 'bad register')


LD = """
/* example from Assembly.md, with a bigger DMEM */
MEMORY {
    IMEM (rx) : ORIGIN = 0, LENGTH = 2K
    DMEM (rw) : ORIGIN = 0, LENGTH = 4K
}
SECTIONS {
    .text   : { *(.text) }   > IMEM
    .data   : { *(.data) }   > DMEM
    .rodata : { *(.rodata) } > DMEM
    .bss    : { *(.bss) }    > DMEM
}
__stack_top0 = ORIGIN(DMEM) + LENGTH(DMEM);
__stack_top1 = __stack_top0 - 0x400;
__stack_top2 = __stack_top1 - 0x400;
"""


class LinkerScript(unittest.TestCase):
    def test_parse_example(self):
        ld = mda_pyasm.parse_ld(LD)
        self.assertEqual(ld['imem_halfwords'], 1024)
        self.assertEqual(ld['dmem_bytes'], 4096)
        self.assertEqual(ld['symbols'], {'__stack_top0': 4096, '__stack_top1': 3072, '__stack_top2': 2048})

    def bad(self, text, needle):
        with self.assertRaises(mda_pyasm.PyAsmError) as cm:
            mda_pyasm.parse_ld(text)
        self.assertIn(needle, str(cm.exception))

    def test_rejections(self):
        self.bad('SECTIONS { }', 'MEMORY block is missing')
        self.bad('MEMORY { IMEM : ORIGIN = 0, LENGTH = 2K }', 'DMEM is not defined')
        self.bad(LD.replace('IMEM (rx) : ORIGIN = 0', 'IMEM (rx) : ORIGIN = 4'), 'must start at ORIGIN = 0')
        self.bad(LD + 'ENTRY(start);', 'unsupported')
        self.bad(LD + '__stack_top3 = 0x1002;', 'not word aligned')
        self.bad(LD + 'x = nope + 1;', 'cannot evaluate')

    def test_symbols_reach_the_program(self):
        ld = mda_pyasm.parse_ld(LD)
        r = mda_pyasm.build_image(MDA + ENTRIES + '$li rsp, __stack_top0\n', ISA, ISA_ERR, symbols=ld['symbols'],
                                  imem_halfwords=ld['imem_halfwords'], dmem_bytes=ld['dmem_bytes'])
        self.assertEqual(r['imem'], [ISA.encode('lli', rd=0, imm=0), 0x1000])

    def test_memory_sizes_come_from_the_script(self):
        small = LD.replace('LENGTH = 4K', 'LENGTH = 8')
        ld = mda_pyasm.parse_ld(small)
        with self.assertRaises(mda_pyasm.PyAsmError):
            mda_pyasm.build_image(MDA + ENTRIES + '$nop\n.data\n.skip 12\n.byte 1\n', ISA, ISA_ERR,
                                  imem_halfwords=ld['imem_halfwords'], dmem_bytes=ld['dmem_bytes'])

    def test_cli_ld_and_defsym(self):
        d = tempfile.mkdtemp()
        with open(os.path.join(d, 'a.ld'), 'w') as f:
            f.write(LD)
        with open(os.path.join(d, 'a.s'), 'w') as f:
            f.write(MDA + ENTRIES + '$li rsp, __stack_top1\n$li r1, EXTRA\n')
        out = os.path.join(d, 'a.json')
        r = subprocess.run([sys.executable, os.path.join(HERE, 'mda_pyasm.py'), os.path.join(d, 'a.s'), '-o', out, '--isa', ISA_PATH,
                            '--ld', os.path.join(d, 'a.ld'), '--defsym', 'EXTRA=0x42'], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        j = json.loads(slurp(out))
        self.assertEqual(j['imem'][-1], f'0x{ISA.encode("lbi", rd=1, imm=0x42):04X}')


def slurp(path, mode='r'):
    with open(path, mode) as f:
        return f.read()


class Cli(unittest.TestCase):
    def run_cli(self, src, *extra):
        d = tempfile.mkdtemp()
        p = os.path.join(d, 'p.s')
        with open(p, 'w') as f:
            f.write(src)
        out = os.path.join(d, 'p.json')
        r = subprocess.run([sys.executable, os.path.join(HERE, 'mda_pyasm.py'), p, '-o', out, '--isa', ISA_PATH, *extra],
                           capture_output=True, text=True)
        return r, d, out

    def test_ok_writes_every_output(self):
        o = tempfile.mkdtemp()
        r, _, out = self.run_cli(MDA + ENTRIES + 'add r0, r5, r6\n', '--hex', os.path.join(o, 'a.hex'), '--bin', os.path.join(o, 'a.bin'),
                                 '--list', os.path.join(o, 'a.lst'), '--dmem', os.path.join(o, 'a.dmem'))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(slurp(os.path.join(o, 'a.hex')), '1740\n')
        self.assertEqual(slurp(os.path.join(o, 'a.bin'), 'rb'), bytes([0x40, 0x17]))
        self.assertIn('add', slurp(os.path.join(o, 'a.lst')))
        j = json.loads(slurp(out))
        self.assertEqual(j['imem'], ['0x1740'])
        self.assertEqual(j['entries'], [0, 0, 0])

    def test_errors_exit_1_and_write_nothing(self):
        r, d, out = self.run_cli(MDA + ENTRIES + 'addi r1, r2, 99\n')
        self.assertEqual(r.returncode, 1)
        self.assertFalse(os.path.exists(out))
        self.assertIn('out of range', r.stderr)

    def test_missing_input_exit_2(self):
        r = subprocess.run([sys.executable, os.path.join(HERE, 'mda_pyasm.py'), 'nope.s', '-o', 'x.json', '--isa', ISA_PATH],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 2)


if __name__ == '__main__':
    unittest.main(verbosity=2 if '-v' in sys.argv else 1)
