# SPDX-License-Identifier: Apache-2.0
# MDA smoke test.
#
# The program is loaded through the firmware loader, an SPI slave on ui_in[0] SCLK, ui_in[1] MOSI and ui_in[2] CS_N, with the
# error level on uo_out[0] (pin #8). The test sends ENTRY0-2 (all three threads start at address 0, so the same program runs
# on every thread), WRITE_I with the program, and GO with the CRC-16/CCITT-FALSE of everything sent before the checksum.
# The program sums 10..1, builds a 24-bit constant with lli, stores and reloads words and bytes, makes a call and a return,
# and runs unsigned and signed compares (less than gives all ones, which is what the converted Verilog must get right). All
# three threads write the same values, so the data memory after the run is fixed; it was computed with the independent eval
# simulator and with the elaborated RTL (tools verif/mda_e2e.py). The whole data memory is compared.
#
# Gate-level run (GATES=yes): the hierarchy is flattened, so the memories cannot be reached by name. The load still runs
# through the pins, and the invariants that do not depend on memory content are checked: the error pin stays low, the
# program drives no pins, and the bidirectional pins stay inputs and low.

import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles

SPI_HALF = 4                    # system clock cycles per SCLK half period (the loader needs SCLK well below the clock)
CMD_WRITE_I, CMD_ENTRY0, CMD_ENTRY1, CMD_ENTRY2, CMD_GO = 0xA55A, 0xC33C, 0x3CC3, 0x9696, 0x6969

GATES = os.environ.get("GATES", "no") == "yes"

# instruction memory, word address: halfword
PROGRAM = {0: 0x200E, 1: 0x414E, 2: 0x2540, 3: 0x4BE2, 4: 0x0F79, 5: 0x800E, 6: 0x108C, 7: 0xB57E, 8: 0xCDEF, 9: 0x12AC, 10: 0xD02B, 11: 0xF952, 12: 0x6568, 13: 0x6FEA, 14: 0x11CC, 15: 0xC227, 16: 0x13EC, 17: 0x5083, 18: 0x2540, 19: 0xA0AE, 20: 0x1495, 21: 0xC02E, 22: 0x0051, 23: 0xC04E, 24: 0x330C, 25: 0x68E0, 26: 0x31AC, 27: 0xE7EA, 28: 0xBCE8, 29: 0x32CC, 30: 0xDCE0, 31: 0x336C, 32: 0xFFD1, 33: 0xFCE2, 34: 0xB813}

# data memory after the program, word index: value (all other words are 0)
EXPECTED = {0: 0x00000037, 1: 0x00ABCDEF, 2: 0xFFFFFFFE, 3: 0x0ABCDEF3, 4: 0x00000001, 5: 0xFFFFFFFF, 6: 0xFFFFFFFF, 7: 0x00000001}

RUN_CYCLES = 1500


def crc16(data):
    """CRC-16/CCITT-FALSE: polynomial 0x1021, initial value 0xFFFF, no reflection, no final XOR"""
    crc = 0xFFFF
    for b in data:
        crc ^= b << 8
        for _ in range(8):
            crc = ((crc << 1) ^ 0x1021) & 0xFFFF if crc & 0x8000 else (crc << 1) & 0xFFFF
    return crc


def load_commands():
    """the loader commands, one list of halfwords per CS_N frame"""
    last = max(PROGRAM)
    cmds = [[CMD_ENTRY0, 0], [CMD_ENTRY1, 0], [CMD_ENTRY2, 0],
            [CMD_WRITE_I, 0, last + 1] + [PROGRAM.get(a, 0) for a in range(last + 1)]]
    stream = [b for c in cmds for h in c for b in (h >> 8, h & 0xFF)] + [CMD_GO >> 8, CMD_GO & 0xFF]
    cmds.append([CMD_GO, crc16(stream)])
    return cmds


async def spi_send(dut, cmds):
    """mode 0 SPI master, MSB first, CS_N low for each command"""
    for cmd in cmds:
        dut.ui_in.value = 0b000
        await ClockCycles(dut.clk, 2 * SPI_HALF)
        for h in cmd:
            for i in range(15, -1, -1):
                bit = (h >> i) & 1
                dut.ui_in.value = bit << 1
                await ClockCycles(dut.clk, SPI_HALF)
                dut.ui_in.value = (bit << 1) | 1
                await ClockCycles(dut.clk, SPI_HALF)
        dut.ui_in.value = 0b000
        await ClockCycles(dut.clk, SPI_HALF)
        dut.ui_in.value = 0b100
        await ClockCycles(dut.clk, 2 * SPI_HALF)
        assert int(dut.uo_out.value) & 1 == 0, f"load error pin set after command {cmd[0]:#06x}"


@cocotb.test()
async def test_mda_smoke(dut):
    dut._log.info("Start")
    cocotb.start_soon(Clock(dut.clk, 20, unit="ns").start())

    dut.ena.value = 1
    dut.ui_in.value = 0b100         # CS_N high
    dut.uio_in.value = 0
    dut.rst_n.value = 0

    if not GATES:
        dmem = dut.user_project.u_top.u_dmem.u_sram.mem
        for i in range(256):
            dmem[i].value = 0

    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 10)

    await spi_send(dut, load_commands())
    await ClockCycles(dut.clk, RUN_CYCLES)

    assert int(dut.uo_out.value) == 0, f"uo_out = {dut.uo_out.value}"
    assert int(dut.uio_oe.value) == 0, f"uio_oe = {dut.uio_oe.value}"
    assert int(dut.uio_out.value) == 0, f"uio_out = {dut.uio_out.value}"

    if GATES:
        dut._log.info("gate level: load through the pins and pin invariants checked")
        return

    bad = []
    for i in range(256):
        got = int(dmem[i].value)
        want = EXPECTED.get(i, 0)
        if got != want:
            bad.append(f"word {i}: got 0x{got:08X}, expected 0x{want:08X}")
    assert not bad, "data memory differs: " + "; ".join(bad[:8])
    dut._log.info("data memory image matches the reference")
