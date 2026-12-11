#!/usr/bin/env python3
"""mda_stage_b.py: directed tests of the Stage B RTL (pins, watchers, shift engines, timers, sleep, waitev, doorbells, faults
and the SPI firmware loader) on the elaborated SystemVerilog (verif/svflat.py).

Programs are written in the assembly of the eval assembler (tools/eval_model/mda_asm.py) and encoded with tools/isa/isa_gen.py.
mda_top is driven directly (backdoor memory load, go), except the loader tests, which run tt_um_mda and load through the pins.
Pin stimulus comes from small device models that see the pads every cycle. The checks are self-contained: each test states the
cycle-level behaviour it expects (I-O_Interface.md, Events.md, Threading.md and the Stage B notes of the RTL).

  python3 verif/mda_stage_b.py            all tests
  python3 verif/mda_stage_b.py NAME ...   only the named tests (see TESTS at the bottom)

Exit code 1 on any failure."""
import os, random, re, sys, time
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.environ.get('MDA_ROOT') or os.path.abspath(os.path.join(HERE, '..'))
SRC = os.path.join(ROOT, 'src')
for p in (HERE, os.path.join(ROOT, 'tools', 'isa'), os.path.join(ROOT, 'tools', 'eval_model')):
    if os.path.isdir(p): sys.path.insert(0, p)
from svflat import package_consts, package_types, parse_module, elaborate, Sim
from isa_gen import Isa
from mda_asm import assemble, FLAG
import glob

isa = Isa(os.path.join(ROOT, 'tools', 'isa', 'isa.yaml')); enc = isa.encode
C = package_consts(os.path.join(SRC, 'mda_pkg.sv'), os.path.join(SRC, 'mda_isa_pkg.sv'))
T = package_types(C, os.path.join(SRC, 'mda_pkg.sv'), os.path.join(SRC, 'mda_isa_pkg.sv'))
DEFS = {}
for f in glob.glob(os.path.join(SRC, 'mda_*.sv')):
    if 'pkg' in f: continue
    md = parse_module(f); DEFS[md.name] = md
FL_TOP = elaborate(DEFS, 'mda_top', C, T)
FL_TT = None
SCOMP = 2                               # SAMPLE_COMP of the build
M = {k: 1 << v for k, v in FLAG.items()}

# ------------------------------------------------------------------ encoding (Stage A and Stage B)
RR = ('add','xor','and','or','cmp','cmpa','shl','shr'); RIA = ('addi','xori','shli','shri')
RPIN_MODE = dict(level=0, event=1, event_clr=2, pend=3, pend_clr=4)
def encode_prog(prog, delays):
    words = {}
    for addr, i in prog.mem.items():
        op = i['op']
        if op in RR:      w = enc(op, rd=i['rd'] or 0, rs1=i['rs1'], rs2=i['rs2'], wb=int(i['rd'] is not None))
        elif op in RIA:   w = enc(op, rd=i['rd'] or 0, rs1=i['rs1'], imm=i['imm'], wb=int(i['rd'] is not None))
        elif op in ('lb','lw'): w = enc(op, rd=i['rd'], rs1=i['rs1'], offset=i['imm'])
        elif op in ('sb','sw'): w = enc(op, rs1=i['rs1'], rs2=i['rs2'], offset=i['imm'])
        elif op in ('lbi','lui'): w = enc(op, rd=i['rd'], imm=i['imm'])
        elif op == 'lli':
            words[addr + 1] = i['imm'] & 0xFFFF; w = enc('lli', rd=i['rd'], imm=(i['imm'] >> 16) & 0xFF)
        elif op == 'jmp': w = enc('jmp', rd=i['rd'], offset=i['off'])
        elif op == 'jnl': w = enc('jnl', offset=i['off'])
        elif op == 'jof': w = enc('jof_inv' if i['inv'] else 'jof', flag=i['flag'], offset=i['off'])
        elif op == 'joc':
            name, inv = {'all': ('joc_all', 0), 'notall': ('joc_all', 1), 'any': ('joc_any', 0), 'none': ('joc_any', 1)}[i['mode']]
            w = enc(name, rs1=i['rs1'], inv=inv, offset=i['off'])
        elif op == 'joz': w = enc('joz', rs1=i['rs1'], inv=int(i['inv']), offset=i['off'])
        elif op == 'jrg': w = enc('jrg', rd=i['rd'], rs1=i['rs1'], imm=i['imm'])
        elif op == 'pull': w = enc('pull', rd=i['rd'], shift=i['imm'])
        elif op == 'push': w = enc('push', rs1=i['rs1'], shift=i['imm'])
        elif op in ('inp', 'outp'): w = enc(op, count=i['imm'])
        elif op == 'rpin': w = enc('rpin', rd=i['rd'], pin=i['pin'] or 0, mode=RPIN_MODE[i['mode']])
        elif op == 'wpin': w = enc('wpin', rs1=i['rs1'], pin=i['pin'])
        elif op == 'dl': w = enc('dl', imm=i['imm'])
        elif op == 'dlrg': w = enc('dlrg', rs1=i['rs1'], imm=i['imm'])
        elif op == 'waitev': w = enc('waitev', rs1=i['rs1'], all=int(i['all_']), clear=int(i['clear']), consume=int(i['consume']), delay=delays.get(i['ln'], 0))
        elif op == 'cfg': w = enc('cfg', rs1=i['rs1'], target=i['target_id'])
        elif op == 'flg': w = enc('flg', **{k: 1 for k in i['kws']})
        else: raise ValueError(op)
        words[addr] = (w[0] if isinstance(w, (list, tuple)) else w) & 0xFFFF
    return words

def build(src):
    """Assemble. A waitev may end with ', delay=N' (the eval assembler does not take the delay; it is patched in)."""
    delays, lines = {}, []
    for n, line in enumerate(src.split('\n'), 1):
        m = re.search(r',\s*delay=(\d+)', line)
        if m: delays[n] = int(m.group(1)); line = line[:m.start()] + line[m.end():]
        lines.append(line)
    prog = assemble('\n'.join(lines))
    return prog, encode_prog(prog, delays)

def pin_value(pin, watch=0, osrc=0, din=0, cin=0, gate=0, od=0, idle=0, owner=0, inv=0):
    return pin | watch << 5 | osrc << 8 | din << 10 | cin << 11 | gate << 12 | od << 13 | idle << 14 | owner << 15 | inv << 17

# ------------------------------------------------------------------ running mda_top
class Run:
    """Runs a program on mda_top. device(cycle, pad_out, pad_oe) returns the pad_in value of that cycle. Cycle 0 is the first
    cycle after go (thread t fetches at cycles t, t+3, ... and executes two cycles later)."""
    def __init__(self, src, cycles, device=None, dmem=None, seed=1, patch=None):
        self.prog, words = build(src)
        if patch: words = patch(self.prog, words)
        sim = Sim(FL_TOP, random.Random(seed)); self.sim = sim
        idle = dict(rst_n=1, go=0, entry_pc0=0, entry_pc1=0, entry_pc2=0, imem_ld_we=0, imem_ld_addr=0, imem_ld_data=0,
                    dmem_ld_we=0, dmem_ld_addr=0, dmem_ld_data=0, pad_in=0)
        for _ in range(3): sim.step({**idle, 'rst_n': 0})
        for a, wd in sorted(words.items()): sim.step({**idle, 'imem_ld_we': 1, 'imem_ld_addr': a, 'imem_ld_data': wd})
        for a, v in (dmem or {}).items(): sim.step({**idle, 'dmem_ld_we': 1, 'dmem_ld_addr': a, 'dmem_ld_data': v})
        ent = {f'entry_pc{t}': (self.prog.entry.get(t) or 0) for t in range(3)}
        sim.step({**idle, 'go': 1, **ent})
        self.pad_out, self.pad_oe, self.pad_in, self.ex, self.wdata = [], [], [], [], []
        for c in range(cycles):
            po, pe = sim.get('pad_out'), sim.get('pad_oe')
            pi = device(c, po, pe) if device else 0
            self.pad_out.append(po); self.pad_oe.append(pe); self.pad_in.append(pi)
            self.ex.append((sim.get('tr_thread'), sim.get('tr_pc')) if sim.get('tr_valid') else None)
            self.wdata.append(sim.get('tr_wdata') if sim.get('tr_rd_we') else None)
            sim.step({**idle, 'pad_in': pi})
        self.regs = [list(sim.env[f'u_core__u_regbank__u_bank{t}__register_file'][0]) for t in range(3)]
        self.flags = [sim.get(f'u_core__flags_view{t}') for t in range(3)]
        self.dmem = list(sim.env['u_dmem__u_sram__mem'][0])

    def label(self, name):
        return self.prog.labels[name]

    def exec_cycles(self, thread, pc):
        return [c for c, e in enumerate(self.ex) if e == (thread, pc)]

    def pin(self, n, c):
        return (self.pad_out[c] >> n) & 1

def cause(flags):
    return (flags >> 4) & 7

def first_slot(thread, at_least):
    """first EX cycle of the thread at or after a cycle (thread t executes at cycles 3k + t + 2)"""
    c = at_least
    while (c - 2 - thread) % 3: c += 1
    return c

# ------------------------------------------------------------------ tests
FAILS = []
def check(cond, msg):
    if not cond: FAILS.append(msg)
    return cond

HDR = '.mda\n.text\n'

def t_wpin():
    """cfg #PIN direct with idle 1, then wpin 0 and 1: each takes effect on the pad in the cycle after its EX (A1, A8)."""
    v = pin_value(9, osrc=1, idle=1)
    r = Run(HDR + f'.entry0\n  lli r1, {v}\nc0: cfg #PIN, r1\n  lbi r2, 0\nw0: wpin r2, #9\n  lbi r2, 1\nw1: wpin r2, #9\n  $halt\n'
            '.entry1\n  $halt\n.entry2\n  $halt\n', 40)
    for lab, level in (('c0', 1), ('w0', 0), ('w1', 1)):
        e = r.exec_cycles(0, r.label(lab))[0]
        check(r.pin(9, e) != level and r.pin(9, e + 1) == level, f'wpin: {lab} at cycle {e} should drive pin 9 to {level} from cycle {e + 1}')

def t_rpin_level():
    """rpin @level reads the pad value of 2 cycles earlier (A2), for any thread, and faults on a uo pin."""
    def dev(c, po, pe): return (1 << 3) if (c // 5) % 2 else 0                # pin 3 toggles every 5 cycles
    src = HDR + '.entry0\nl0: rpin r2, #3, @level\n  jnl l0\n.entry1\nl1: rpin r3, #3, @level\n  jnl l1\n.entry2\n  rpin r4, #9, @level\n  $halt\n'
    r = Run(src, 60, dev)
    n = 0
    for c in range(4, 60):
        if r.ex[c] in ((0, r.label('l0')), (1, r.label('l1'))):
            n += 1; check(r.wdata[c] == (r.pad_in[c - 2] >> 3) & 1, f'rpin level at cycle {c}: got {r.wdata[c]}, pad 2 cycles earlier {(r.pad_in[c - 2] >> 3) & 1}')
    check(n > 10, 'rpin level: too few reads')
    check(r.regs[2][4] == 0 and r.flags[2] & M['ERR'] and cause(r.flags[2]) == 3, 'rpin of a uo pin: bad pin access, result 0')

def t_watch_wait():
    """A NEG watcher, waitev on PE, then rpin @pend_clr. The edge sets the event bit 3 cycles after the pad edge (A2), and the
    next instruction runs at the first slot that fetches at least 4 cycles after the pad edge: 6 to 8 cycles after it."""
    for P in (40, 41, 42):
        def dev(c, po, pe, P=P): return 0 if c >= P else (1 << 3)
        src = HDR + (f'.entry0\n  lbi r0, 0\n  lbi r1, {pin_value(3, watch=6)}\n  cfg #WATCH, r1\n  lli r2, {M["PE"]}\n'
                     f'  waitev r2, @any\nrd: rpin r3, @pend_clr\n  rpin r4, @pend\n  sw r3, 0(r0)\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n')
        r = Run(src, 80, dev)
        e = r.exec_cycles(0, r.label('rd'))
        want = first_slot(0, P + 4 + 2)
        check(e and e[0] == want, f'watch/waitev P={P}: rpin ran at {e[:1]}, expected {want} ({want - P} cycles after the edge)')
        check(r.regs[0][3] == 1 << 3 and r.regs[0][4] == 0, f'watch: pending mask {r.regs[0][3]:#x}, after clear {r.regs[0][4]:#x}')
        check(not r.flags[0] & M['PE'], 'watch: PE stays set after the clear')

def t_uart_tx():
    """Divider mode, LSB first: bit i is on the pad during cycles [e+1+i*D, e+1+(i+1)*D), the last bit stays until the
    completion, e+1+n*D+SAMPLE_COMP, which returns the pin to its idle level and sets OSR_EMPTY. (Idle 0 here, so that the
    stop bit and the idle level differ and the completion cycle is visible on the pin.)"""
    D = 5; frame = (0xA5 << 1) | (1 << 9)
    src = HDR + (f'.entry0\n  lli r1, {pin_value(9, osrc=2, idle=0)}\n  cfg #PIN, r1\n  lbi r1, {D}\n  cfg #ENG_DIV, r1\n'
                 f'  lli r2, {frame}\n  push r2, 0\nst: outp 10\n  lli r3, {M["OSR_EMPTY"]}\n  waitev r3, @any\nnx: lbi r4, 1\n  $halt\n'
                 '.entry1\n  $halt\n.entry2\n  $halt\n')
    r = Run(src, 120, None)
    e = r.exec_cycles(0, r.label('st'))[0]; done = e + 1 + 10 * D + SCOMP
    for c in range(e - 2, done + 4):
        if c < e + 1: want = 0
        elif c < done: want = (frame >> min((c - e - 1) // D, 9)) & 1
        else: want = 0
        check(r.pin(9, c) == want, f'uart tx: pin 9 at cycle {c} (launch {e}) is {r.pin(9, c)}, expected {want}')
    n = r.exec_cycles(0, r.label('nx'))
    check(n and n[0] == first_slot(0, done + 1 + 1 + 2), f'uart tx: completion seen at {n[:1]}, done at {done}')

def uart_source(P, B, byte, pin):
    bits = [0] + [(byte >> i) & 1 for i in range(8)] + [1]
    def dev(c, po, pe):
        if c < P: return 1 << pin
        i = (c - P) // B
        return (bits[i] << pin) if i < len(bits) else (1 << pin)
    return dev

def t_uart_rx():
    """UART receiver: NEG watcher on the start bit, inp 8 right after the wake up with DIV = the bit time. The samples land
    inside the data bits, and pull r, 24 aligns the LSB-first byte."""
    B = 16
    for P, byte in ((50, 0x5C), (61, 0xA3), (70, 0x01)):
        src = HDR + (f'.entry0\n  lbi r0, 0\n  lli r1, {pin_value(3, watch=6, din=1)}\n  cfg #PIN, r1\n  lbi r1, {B}\n  cfg #ENG_DIV, r1\n'
                     f'  lli r2, {M["PE"]}\n  waitev r2, @any\n  inp 8\n  lbi r1, {pin_value(3)}\n  cfg #WATCH, r1\n'
                     f'  lli r3, {M["ISR_RDY"]}\n  waitev r3, @any\n  pull r5, 24\n  sw r5, 0(r0)\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n')
        r = Run(src, P + 11 * B + 40, uart_source(P, B, byte, 3))
        check(r.dmem[0] == byte, f'uart rx P={P}: got {r.dmem[0]:#x}, expected {byte:#x}')
        check(not r.flags[0] & M['ISR_RDY'], 'uart rx: ISR_RDY stays set after pull')

class SpiSlaveDev:
    """mode 0 SPI slave on the pads: samples MOSI on the rising SCLK edge, changes MISO after the falling edge, MSB first."""
    def __init__(self, sclk, mosi, miso, out_byte):
        self.sclk, self.mosi, self.miso, self.out, self.got, self.n, self.prev = sclk, mosi, miso, out_byte, 0, 0, 0
        self.level = (out_byte >> 7) & 1
    def __call__(self, c, po, pe):
        s = (po >> self.sclk) & 1
        if s and not self.prev: self.got = (self.got << 1) | ((po >> self.mosi) & 1); self.n += 1
        if not s and self.prev and self.n < 8: self.level = (self.out >> (7 - self.n)) & 1
        self.prev = s
        return self.level << self.miso

def t_spi_master():
    """Clock-out mode, phase 0, MSB first, duplex: 8 clocks of 2*DIV cycles, the slave sees the pushed byte and the ISR gets
    the slave's byte."""
    D = 4
    dev = SpiSlaveDev(12, 15, 6, 0x3C)
    src = HDR + (f'.entry0\n  lbi r0, 0\n  lli r1, {pin_value(12, osrc=3)}\n  cfg #PIN, r1\n  lli r1, {pin_value(15, osrc=2)}\n  cfg #PIN, r1\n'
                 f'  lli r1, {pin_value(6, din=1)}\n  cfg #PIN, r1\n  lbi r1, {D}\n  cfg #ENG_DIV, r1\n  lbi r1, 3\n  cfg #ENG_CTL, r1\n'
                 f'  lbi r2, 0x96\n  push r2, 24\nst: outp 8\n  lli r3, {M["ISR_RDY"]}\n  waitev r3, @any\n  pull r5, 0\n  sw r5, 0(r0)\n  $halt\n'
                 '.entry1\n  $halt\n.entry2\n  $halt\n')
    r = Run(src, 160, dev)
    check(dev.got == 0x96 and dev.n == 8, f'spi master: slave received {dev.got:#x} in {dev.n} clocks')
    check(r.dmem[0] & 0xFF == 0x3C, f'spi master: ISR got {r.dmem[0]:#x}')
    e = r.exec_cycles(0, r.label('st'))[0]
    edges = [c for c in range(e, e + 20 * D) if r.pin(12, c) != r.pin(12, c - 1)]
    check(edges[:4] == [e + 1 + D, e + 1 + 2 * D, e + 1 + 3 * D, e + 1 + 4 * D], f'spi master: clock edges {edges[:4]} (launch {e})')

class SpiMasterDev:
    """mode 0 SPI master: CS_N low from cycle P, 8 clocks of half period H, MOSI MSB first, samples MISO on the rising edge."""
    def __init__(self, P, H, sclk, mosi, cs, miso, byte):
        self.P, self.H, self.sclk, self.mosi, self.cs, self.miso, self.byte, self.got = P, H, sclk, mosi, cs, miso, byte, 0
    def __call__(self, c, po, pe):
        if c < self.P: return 1 << self.cs
        k = (c - self.P) // self.H          # half periods since CS fell
        if k >= 18: return 1 << self.cs
        bit = min(max(k - 1, 0) // 2, 7)
        clk = 1 if (k >= 1 and k <= 16 and k % 2 == 0) else 0
        if clk and (c - self.P) % self.H == 0: self.got = (self.got << 1) | ((po >> self.miso) & 1)
        return (clk << self.sclk) | (((self.byte >> (7 - bit)) & 1) << self.mosi)

def t_spi_slave():
    """Slave mode (clock-in pin, gate), phase 0, MSB first, duplex: the first bit is out at launch, then one per falling edge."""
    dev = SpiMasterDev(90, 10, 0, 3, 6, 9, 0x5A)
    src = HDR + (f'.entry0\n  lbi r0, 0\n  lli r1, {pin_value(0, cin=1)}\n  cfg #PIN, r1\n  lli r1, {pin_value(3, din=1)}\n  cfg #PIN, r1\n'
                 f'  lli r1, {pin_value(6, gate=1)}\n  cfg #PIN, r1\n  lli r1, {pin_value(9, osrc=2)}\n  cfg #PIN, r1\n'
                 f'  lbi r1, 3\n  cfg #ENG_CTL, r1\n  lbi r2, 0xC3\n  push r2, 24\n  inp 8\n  lli r3, {M["ISR_RDY"]}\n  waitev r3, @any\n'
                 '  pull r5, 0\n  sw r5, 0(r0)\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n')
    r = Run(src, 320, dev)
    check(dev.got == 0xC3, f'spi slave: master received {dev.got:#x}')
    check(r.dmem[0] & 0xFF == 0x5A, f'spi slave: ISR got {r.dmem[0]:#x}')
    check(r.flags[0] & M['OSR_EMPTY'], 'spi slave: OSR_EMPTY not set after the duplex transfer')

def t_dl():
    """dl N resumes at the first slot at or after N cycles, never before the next slot (A3); dlrg adds rs1."""
    ns = [0, 1, 2, 3, 4, 5, 6, 7, 9, 10, 100]
    body = ''.join(f'd{i}: dl {n}\n' for i, n in enumerate(ns))
    src = HDR + f'.entry1\n  lbi r1, 20\n{body}g0: dlrg r1, 5\ng1: lbi r2, 1\n  $halt\n.entry0\n  $halt\n.entry2\n  $halt\n'
    r = Run(src, 320)
    labs = [f'd{i}' for i in range(len(ns))] + ['g0', 'g1']
    ex = [r.exec_cycles(1, r.label(l))[0] for l in labs]
    for i, n in enumerate(ns + [25]):
        want = 3 * max(1, -(-n // 3))
        check(ex[i + 1] - ex[i] == want, f'dl {n}: next instruction after {ex[i + 1] - ex[i]} cycles, expected {want}')

def t_timer():
    """cfg #TMR N sets TMR N+2 cycles after the cfg; waitev @consume wakes and clears it; 0 disarms."""
    src = HDR + (f'.entry2\n  lbi r1, 50\nc0: cfg #TMR, r1\n  lli r2, {M["TMR"]}\n  waitev r2, @any, @consume\nnx: lbi r3, 1\n'
                 f'  lbi r1, 30\n  cfg #TMR, r1\n  lbi r1, 0\n  cfg #TMR, r1\n  dl 60\n  $halt\n.entry0\n  $halt\n.entry1\n  $halt\n')
    r = Run(src, 200)
    e = r.exec_cycles(2, r.label('c0'))[0]
    n = r.exec_cycles(2, r.label('nx'))[0]
    check(n == first_slot(2, e + 52 + 1 + 2), f'timer: woke at {n}, cfg at {e}, expected {first_slot(2, e + 55)}')
    check(not r.flags[2] & M['TMR'], 'timer: TMR set after consume and disarm')

def t_waitev_delay():
    """Thread 0 rings thread 1 (MSG_P visible the next cycle); thread 1 waits with a delay of 5 and consumes. It fetches again
    from (condition cycle) + delay + 1, so its next instruction runs at the first slot two cycles after that."""
    for delay in (0, 1, 2, 5, 9):
        src = HDR + (f'.entry0\n  dl 30\nrg: flg @ring_next\n  $halt\n.entry1\n  lli r2, {M["MSG_P"]}\n  waitev r2, @any, @consume, delay={delay}\n'
                     f'nx: lbi r3, 1\n  $halt\n.entry2\n  $halt\n')
        r = Run(src, 80)
        e = r.exec_cycles(0, r.label('rg'))[0]
        n = r.exec_cycles(1, r.label('nx'))[0]
        want = first_slot(1, e + 1 + delay + 1 + 2)
        check(n == want, f'waitev delay {delay}: woke at {n}, ring at {e}, expected {want}')
        check(not r.flags[1] & M['MSG_P'], f'waitev delay {delay}: MSG_P not consumed')

def t_doorbell():
    """Rings set the receiver's MSG_P (ring next) or MSG_N (ring prev); a ring while set gives OVR in the sender; flg acks."""
    src = HDR + ('.entry0\n  flg @ring_next\n  flg @ring_next\n  $halt\n.entry2\n  flg @ring_prev\n  dl 40\n  flg @ring_prev\n  $halt\n'
                 '.entry1\n  dl 20\n  flg @ack_msgp, @ack_msgn\n  $halt\n')
    r = Run(src, 80)
    check(r.flags[0] & M['OVR'], 'doorbell: no OVR in the sender of a second ring')
    check(not r.flags[2] & M['OVR'], 'doorbell: OVR in thread 2')
    check(r.flags[1] & M['MSG_N'] and not r.flags[1] & M['MSG_P'], f'doorbell: thread 1 flags {r.flags[1]:#x}')
    check(not r.flags[1] & M['OVR'], 'doorbell: OVR in the receiver')

def t_faults():
    """Each Stage B fault sets ERR with its cause, has no effect, and a second fault sets OVR. flg @ack_err clears ERR."""
    cases = [
        ('cfg of a pin of another thread', f'lli r1, {pin_value(1, osrc=1)}\n  cfg #PIN, r1', 2),
        ('cfg of pin 24', f'lli r1, {pin_value(24)}\n  cfg #PIN, r1', 2),
        ('output source on a ui pin', f'lli r1, {pin_value(3, osrc=1)}\n  cfg #PIN, r1', 2),
        ('input role on a uo pin', f'lli r1, {pin_value(9, din=1)}\n  cfg #PIN, r1', 2),
        ('open-drain on a uo pin', f'lli r1, {pin_value(9, osrc=1, od=1)}\n  cfg #PIN, r1', 2),
        ('watcher on a uo pin', f'lli r1, {pin_value(9, watch=5)}\n  cfg #WATCH, r1', 2),
        ('reserved PIN bit 18', f'lli r1, {pin_value(3) | 1 << 18}\n  cfg #PIN, r1', 2),
        ('owner code 3', f'lli r1, {pin_value(3, owner=3)}\n  cfg #PIN, r1', 2),
        ('divisor 0', 'lbi r1, 0\n  cfg #ENG_DIV, r1', 2),
        ('ENG_CTL bit 3', 'lbi r1, 8\n  cfg #ENG_CTL, r1', 2),
        ('wpin without direct source', 'lbi r1, 1\n  wpin r1, #9', 3),
        ('rpin event of a pin of another thread', 'rpin r1, #1, @event', 3),
        ('inp with no engine pins', 'inp 8', 4),
        ('waitev with an empty mask', 'lbi r1, 0\n  waitev r1, @any', 5),
    ]
    for name, code, cz in cases:
        r = Run(HDR + f'.entry0\n  {code}\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n', 40)
        check(r.flags[0] & M['ERR'] and cause(r.flags[0]) == cz and not r.flags[0] & M['OVR'],
              f'fault "{name}": flags {r.flags[0]:#06x}, expected cause {cz}')
    r = Run(HDR + f'.entry0\n  lbi r1, 0\n  waitev r1, @any\n  inp 4\n  flg @ack_err\n  lbi r1, 9\n  wpin r1, #9\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n', 50)
    check(r.flags[0] & M['OVR'] and r.flags[0] & M['ERR'] and cause(r.flags[0]) == 3, f'fault sequence: flags {r.flags[0]:#06x}')
    # a launch while busy, and a reserved cfg target
    src = HDR + (f'.entry0\n  lli r1, {pin_value(9, osrc=2)}\n  cfg #PIN, r1\n  lbi r1, 100\n  cfg #ENG_DIV, r1\n  outp 8\n  outp 8\n  $halt\n'
                 '.entry1\n  $halt\n.entry2\n  $halt\n')
    r = Run(src, 40)
    check(cause(r.flags[0]) == 4 and r.flags[0] & M['ERR'], f'outp while busy: flags {r.flags[0]:#06x}')
    # reserved cfg target 110: the cfg #TMR word with its target field changed
    def target6(prog, words):
        a = prog.labels['c']; words[a] = (words[a] & ~(7 << 6)) | (6 << 6); return words
    r = Run(HDR + '.entry0\n  lbi r1, 0\nc: cfg #TMR, r1\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n', 30, patch=target6)
    check(cause(r.flags[0]) == 2 and r.flags[0] & M['ERR'], f'reserved cfg target: flags {r.flags[0]:#06x}')

def t_transfer_od_inv():
    """Pin 18 (uio, thread 0) goes to thread 1. Thread 1 drives it open-drain, then inverted: invert first, then the release."""
    src = HDR + (f'.entry0\n  lli r1, {pin_value(18, owner=1)}\n  cfg #PIN, r1\n  dl 60\n  lbi r1, 0\n  wpin r1, #18\n  $halt\n'
                 f'.entry1\n  dl 12\n  lli r1, {pin_value(18, osrc=1, od=1, idle=1)}\na: cfg #PIN, r1\n  lbi r2, 0\nb: wpin r2, #18\n'
                 f'  lli r1, {pin_value(18, osrc=1, od=1, idle=1, inv=1)}\nc: cfg #PIN, r1\n  lbi r2, 0\nd: wpin r2, #18\n  $halt\n.entry2\n  $halt\n')
    r = Run(src, 100)
    oe = lambda c: (r.pad_oe[c] >> 18) & 1
    ea, eb, ec, ed = (r.exec_cycles(1, r.label(x))[0] for x in 'abcd')
    check(oe(ea + 1) == 0, 'od: idle 1 releases the pin')
    check(oe(eb + 1) == 1 and r.pin(18, eb + 1) == 0, 'od: wpin 0 pulls low')
    check(oe(ec + 1) == 1 and r.pin(18, ec + 1) == 0, 'od+inv: idle 1 inverted pulls low')
    check(oe(ed + 1) == 0, 'od+inv: wpin 0 inverted releases')
    check(cause(r.flags[0]) == 3, f'transfer: the old owner can still write the pin (flags {r.flags[0]:#06x})')

def t_qedge():
    """Mode 011: an edge of the data pin counts only while the owner's clock-in pin is high (I2C START/STOP)."""
    P = 60
    def dev(c, po, pe):
        scl = 1 if c >= P else 0
        sda = 1 if (c // 7) % 2 == 0 else 0     # SDA toggles every 7 cycles, with SCL low until P
        return scl << 0 | sda << 3
    src = HDR + (f'.entry0\n  lbi r0, 0\n  lli r1, {pin_value(0, cin=1)}\n  cfg #PIN, r1\n  lbi r1, {pin_value(3, watch=3)}\n  cfg #WATCH, r1\n'
                 f'  lli r2, {M["PE"]}\n  waitev r2, @any\nw: rpin r3, @pend_clr\n  sw r3, 0(r0)\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n')
    r = Run(src, 120, dev)
    e = r.exec_cycles(0, r.label('w'))
    first = next(c for c in range(P, 120) if (r.pad_in[c] >> 3) & 1 != (r.pad_in[c - 1] >> 3) & 1)
    check(e and e[0] == first_slot(0, first + 6), f'qedge: woke at {e[:1]}, first qualified edge at {first}')
    check(r.dmem[0] == 1 << 3, f'qedge: pending {r.dmem[0]:#x}')

# ------------------------------------------------------------------ loader (tt_um_mda)
def crc16(data):
    crc = 0xFFFF
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc

def load_commands(words, entries, dwords=None, bad_crc=False):
    cmds = [[0xC33C, entries[0]], [0x3CC3, entries[1]], [0x9696, entries[2]]]
    lo = min(words); hi = max(words)
    cmds.append([0xA55A, lo, hi - lo + 1] + [words.get(a, 0x0011) for a in range(lo, hi + 1)])
    if dwords:
        lo = min(dwords); hi = max(dwords); body = []
        for a in range(lo, hi + 1): v = dwords.get(a, 0); body += [v & 0xFFFF, v >> 16]
        cmds.append([0x5AA5, lo, hi - lo + 1] + body)
    stream = [b for c in cmds for h in c for b in (h >> 8, h & 0xFF)]
    crc = crc16(stream + [0x69, 0x69]) ^ (1 if bad_crc else 0)
    cmds.append([0x6969, crc])
    return cmds

def run_loader(cmds, cycles_after, half=4):
    global FL_TT
    if FL_TT is None: FL_TT = elaborate(DEFS, 'tt_um_mda', C, T)
    sim = Sim(FL_TT, random.Random(3))
    base = dict(ena=1, rst_n=1, ui_in=0b100, uio_in=0)
    for _ in range(4): sim.step({**base, 'rst_n': 0})
    for _ in range(8): sim.step(base)
    errs = []
    def tick(sclk, mosi, cs, n=1):
        for _ in range(n): sim.step({**base, 'ui_in': sclk | mosi << 1 | cs << 2})
    for cmd in cmds:
        tick(0, 0, 0, 2 * half)
        for h in cmd:
            for i in range(15, -1, -1):
                b = (h >> i) & 1
                tick(0, b, 0, half); tick(1, b, 0, half)
        tick(0, 0, 0, half); tick(0, 0, 1, 2 * half)
        errs.append(sim.get('uo_out') & 1)
    go_seen = 0
    for _ in range(cycles_after):
        tick(0, 0, 1); go_seen |= sim.get('u_top__u_core__run')
    return sim, errs, go_seen

def t_loader():
    """SPI load: entries, WRITE_I, WRITE_D, GO with the CRC. The threads start and run the program; pin #8 stays low."""
    src = HDR + '.entry0\n  lbi r0, 0\n  lw r1, 0(r0)\n  addi r1, r1, 5\n  sw r1, 1(r0)\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n'
    prog, words = build(src)
    cmds = load_commands(words, [prog.entry.get(t, 0) for t in range(3)], {0: 0x12345678})
    sim, errs, go = run_loader(cmds, 120)
    mem = sim.env['u_top__u_dmem__u_sram__mem'][0]
    check(go == 1 and not any(errs), f'loader: released {go}, error pin after each command {errs}')
    check(mem[0] == 0x12345678 and mem[1] == 0x1234567D, f'loader: data memory {mem[0]:#x} {mem[1]:#x}')

def t_loader_errors():
    """A bad CRC, an unknown command, and GO without the three entries: the error pin goes high and the threads stay held."""
    src = HDR + '.entry0\n  $halt\n.entry1\n  $halt\n.entry2\n  $halt\n'
    prog, words = build(src)
    good = load_commands(words, [prog.entry.get(t, 0) for t in range(3)])
    for name, cmds in (('bad CRC', load_commands(words, [prog.entry.get(t, 0) for t in range(3)], bad_crc=True)),
                       ('unknown command', [[0x1234]] + good),
                       ('missing entry', good[1:]),
                       ('offset past the end', [[0xA55A, 1023, 2, 0, 0]] + good)):
        sim, errs, go = run_loader(cmds, 40)
        check(go == 0 and sim.get('uo_out') & 1, f'loader {name}: released {go}, error pin {sim.get("uo_out") & 1}')

TESTS = dict(wpin=t_wpin, rpin_level=t_rpin_level, watch_wait=t_watch_wait, uart_tx=t_uart_tx, uart_rx=t_uart_rx,
             spi_master=t_spi_master, spi_slave=t_spi_slave, dl=t_dl, timer=t_timer, waitev_delay=t_waitev_delay,
             doorbell=t_doorbell, faults=t_faults, transfer_od_inv=t_transfer_od_inv, qedge=t_qedge,
             loader=t_loader, loader_errors=t_loader_errors)

if __name__ == '__main__':
    names = sys.argv[1:] or list(TESTS)
    bad = 0
    for n in names:
        t0 = time.time(); before = len(FAILS)
        try: TESTS[n]()
        except Exception as e:
            import traceback; traceback.print_exc(); FAILS.append(f'{n}: EXCEPTION {type(e).__name__}: {e}')
        new = FAILS[before:]
        print(f"{n:18s} {'PASS' if not new else 'FAIL'}  ({time.time() - t0:.0f}s)")
        for m in new[:8]: print('    ', m)
        bad += len(new)
    sys.exit(1 if bad else 0)
