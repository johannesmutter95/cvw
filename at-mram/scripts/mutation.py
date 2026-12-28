#!/usr/bin/env python3
"""Plants bugs in the RTL one at a time and reports which test, if any, notices each of them.

A regression that always passes proves nothing unless it can fail. For every entry of MUTANTS this script changes
one line of the design, rebuilds the simulation and runs the tests of TESTS in order until one fails. A bug that no
test notices is a hole in the tests, or a bug that changes only the timing. The method is the mutation check of the
Cache-22 project (github.com/IamSid44/Cache-22, docs/VERIFICATION.md).

  scripts/mutation.py                  all bugs, about an hour on four cores
  scripts/mutation.py --only R1,D2     some of them
  scripts/mutation.py --photo          tries the nightly whole-photo test last, on the bugs nothing else notices
  scripts/mutation.py --list           what would be planted
  scripts/mutation.py --check          confirms that no planted bug is left in the tree (after an interrupted run)

The script edits files in rtl/ and deps/neureka/ in place and puts them back, also when it is interrupted. Each file
it is changing has a copy beside it (<name>.orig) for that time. It builds in build/mut, not in the usual directory.
"""
import argparse
import os
import pathlib
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
CTRL = "deps/neureka/rtl/ctrl/neureka_ctrl.sv"

# (name, kind, file, text as it is, text with the bug, what the bug is)
# kind "data": the bug can produce wrong results. kind "timing": results stay right by design, only speed or
# fairness changes, so only a check of cycle counts or counters can see it. kind "guard": the line guards against a
# situation that was counted and never occurs in any test (README, "Tests of the tests"); it is planted to notice
# the day a test does reach it, and is not counted as a hole.
MUTANTS = [
    # -- 288-bit weight words over the 256-bit port
    ("A1", "data", "rtl/weight_port_adapter.sv",
     "assign reuse       = last_valid_q & (last_q == word) & ~second_q;",
     "assign reuse       = last_valid_q & ~second_q;",
     "the kept MRAM word is reused whatever its address"),
    ("A2", "data", "rtl/weight_port_adapter.sv",
     "if (flush_i) begin second_q <= 1'b0; last_valid_q <= 1'b0; end",
     "if (flush_i) begin second_q <= 1'b0; end",
     "the kept MRAM word survives the end of a job"),
    ("A3", "data", "rtl/weight_port_adapter.sv",
     "assign pair      = {a_data, keep_q} >> {head.offs, 5'b0};",
     "assign pair      = {a_data, keep_q} >> {3'b0, 5'b0};",
     "a 288-bit word is always taken from the start of the MRAM word"),
    # -- reading weights ahead
    ("R1", "data", "rtl/weight_port_adapter.sv",
     "assign hit         = req_i & ~stop & (waiting != 0) & (add_i == wait_q);",
     "assign hit         = req_i & ~stop & (waiting != 0);",
     "a word read ahead answers a request for any address"),
    ("R2", "timing", "rtl/weight_port_adapter.sv",
     "return (j && a + 32'd32 == e) ? s : a + 32'd32;",
     "return a + 32'd32;",
     "read-ahead never jumps back to the start of a run"),
    ("R3", "data", "rtl/weight_port_adapter.sv",
     "if (PW'(i - 32'(cp_q[PW-1:0])) < waiting) drop_q[i] <= 1'b1;",
     "if (PW'(i - 32'(cp_q[PW-1:0])) < waiting) drop_q[i] <= 1'b0;",
     "words read ahead and given up are not marked as given up"),
    ("R4", "data", "rtl/weight_port_adapter.sv",
     "assign stop        = flush_i | hold_i;",
     "assign stop        = flush_i;",
     "read-ahead does not make way for the DMA"),
    ("R5", "data", "rtl/weight_port_adapter.sv",
     "assign stop        = flush_i | hold_i;",
     "assign stop        = hold_i;",
     "read-ahead goes on after the job has ended"),
    # -- MRAM model
    ("M1", "data", "rtl/mram_model.sv",
     "assign rd_gnt_o = rd_req_i & (credits_q != 0) & ~half_busy_q[half] & ~jit_gnt;",
     "assign rd_gnt_o = rd_req_i & ~half_busy_q[half] & ~jit_gnt;",
     "the MRAM accepts reads without room for the answer"),
    ("M2", "timing", "rtl/mram_model.sv",
     "else if (accept) half_busy_q[half] <= 1'b1;",
     "else if (accept) half_busy_q[half] <= 1'b0;",
     "the MRAM array answers at the full clock instead of half"),
    ("M3", "data", "rtl/mram_model.sv",
     "assign p_we    = host_sel_i ? host_we_i    : prog_done_o & prog_we_i & ~lock_i;",
     "assign p_we    = host_sel_i ? host_we_i    : prog_done_o & prog_we_i;",
     "the write lock of the MRAM is ignored"),
    ("M4", "data", "rtl/mram_model.sv",
     "assign p_be    = 32'(host_sel_i ? 8'hFF : prog_be_i) << {p_add[4:3], 3'b0};",
     "assign p_be    = 32'(8'hFF) << {p_add[4:3], 3'b0};",
     "a write to the MRAM ignores its byte enables"),
    # -- activation memory
    ("T1", "timing", "rtl/tcdm.sv",
     "assign cpu_force = wait_q == 8'(CPU_MAX_WAIT);",
     "assign cpu_force = 1'b0;",
     "the CPU is never given its guaranteed slot"),
    ("T2", "data", "rtl/tcdm.sv",
     "b_be   [acc_add_i[i][5:2]] = acc_be_i[i];",
     "b_be   [acc_add_i[i][5:2]] = '1;",
     "the accelerator's writes ignore their byte enables"),
    ("T3", "data", "rtl/tcdm.sv",
     "& ~(dma_gnt_o[0] & (dma_banks[0] == dma_banks[1])) & ~jit_ref[2];",
     "& ~jit_ref[2];",
     "both DMA ports are granted the same memory banks at once"),
    ("T4", "data", "rtl/tcdm.sv",
     "assign dma_gnt_o[0] = dma_req_i[0] & ~(dma_conflict[0] & acc_gnt_o) & ~(cpu_gnt_o & (|(cpu_banks & dma_banks[0])))",
     "assign dma_gnt_o[0] = dma_req_i[0] & ~(cpu_gnt_o & (|(cpu_banks & dma_banks[0])))",
     "DMA port 0 is granted banks the accelerator is using"),
    # -- second-level memory and its DMA
    ("D1", "data", "rtl/l2_dma.sv",
     "if (l1_step) l1_q <= l1_q + 8 + 32'(cur.gap);",
     "if (l1_step) l1_q <= l1_q + 8;",
     "the DMA ignores the gap between words when it writes the activation memory"),
    ("D2", "data", "rtl/l2_dma.sv",
     "beat_q <= '0; rows_q <= rows_q - 1; far_row_q <= far_row_q + cur.stride;",
     "beat_q <= '0; rows_q <= rows_q - 1; far_row_q <= far_row_q + {cur.row_beats, 3'b0};",
     "the DMA ignores the distance between rows"),
    ("D3", "data", "rtl/l2_dma.sv",
     "assign take = active_q & (fn_q != 4'(FD));           // room for one more read",
     "assign take = active_q;",
     "the DMA reads without room in its buffer"),
    ("D4", "data", "rtl/l2_dma.sv",
     "if (l1_read & l1_gnt_i) begin srcl1_q <= srcl1_q + 8 + 32'(cur.gap); srcleft_q <= srcleft_q - 1'b1; end",
     "if (l1_read) begin srcl1_q <= srcl1_q + 8 + 32'(cur.gap); srcleft_q <= srcleft_q - 1'b1; end",
     "the DMA moves on although the activation memory refused its read"),
    # -- how the blocks are connected
    ("S1", "data", "rtl/at_mram_subsystem.sv",
     "assign own_dma    = (mr_cnt_q == 0) ? ~m_req : own_dma_q;",
     "assign own_dma    = ~m_req;",
     "the MRAM read port changes owner while answers are outstanding"),
    ("S2", "data", "rtl/at_mram_subsystem.sv",
     ".clk_i, .rst_ni, .flush_i(~busy), .wide_i(w_wide),",
     ".clk_i, .rst_ni, .flush_i(1'b0), .wide_i(w_wide),",
     "the weight port is never cleared between jobs"),
    ("S3", "data", "rtl/at_mram_subsystem.sv",
     "assign t_valid  = s_valid & ~dma_wr_q;",
     "assign t_valid  = s_valid;",
     "the accelerator sees an answer for an access that was the DMA's"),
    # -- control registers, wrong addresses
    ("C1", "data", "rtl/at_mram_subsystem.sv",
     "ahead_q <= (hwdata_i[4:0] > 5'd16) ? 5'd16 : hwdata_i[4:0];",
     "ahead_q <= hwdata_i[4:0];",
     "READ_AHEAD takes more words than the weight port can hold"),
    ("C2", "data", "rtl/mram_dma.sv",
     "end else if (start_i & ~busy_o) begin",
     "end else if (start_i) begin",
     "a write to DMA_LEN restarts a copy that is running"),
    ("C3", "data", "rtl/at_mram_subsystem.sv",
     ".start_i(dma_start & ~dma_bad)",
     ".start_i(dma_start)",
     "the fast DMA starts a copy that leaves a memory"),
    ("C4", "data", "rtl/at_mram_subsystem.sv",
     "bad_q    <= nothing_there(haddr_i[24:0]);",
     "bad_q    <= 1'b0;",
     "every address of the window answers, as before the error counting"),
    ("C5", "data", "rtl/at_mram_subsystem.sv",
     "tcdm_cnt_q <= '0; err_cnt_q <= '0; wdrop_cnt_q <= '0; err_info_q <= '0;\n      end\n    end",
     "tcdm_cnt_q <= '0; err_cnt_q <= '0; wdrop_cnt_q <= '0;\n      end\n    end",
     "clearing the counters keeps the first error"),
    ("C6", "data", "rtl/at_mram_subsystem.sv",
     "if (any_err & err_irq_en_q) irq_err_q <= 1'b1;",
     "if (any_err) irq_err_q <= 1'b1;",
     "an error is remembered for the interrupt while that is switched off"),
    ("C7", "data", "rtl/at_mram_subsystem.sv",
     "if (wr_ctrl & reg_i == 13'd1) lock_q <= hwdata_i[0];",
     "if (wr_ctrl & reg_i == 13'd1) lock_q <= hwdata_i[1];",
     "MRAM_LOCK takes the wrong bit"),
    # -- a job given up
    ("G1", "data", "rtl/weight_port_adapter.sv",
     "if (PW'(i - 32'(rp_q[PW-1:0])) < outstanding) drop_q[i] <= 1'b1;",
     "if (PW'(i - 32'(rp_q[PW-1:0])) < outstanding) drop_q[i] <= drop_q[i];",
     "a weight word asked for before a soft clear is kept for the next job"),
    ("G2", "data", "rtl/weight_port_adapter.sv",
     "if (flush_i) begin wp_q <= '0; rp_q <= '0; cnt_q <= '0; end",
     "if (flush_i) begin end",
     "the open weight requests of a job given up stay in the list"),
    # -- our changes to N-EUREKA
    ("Q1", "data", "rtl/l2_dma.sv",
     ".push_i(push_i & (channel_i == c[0]) & ~bad_push), .kind_i,",
     ".push_i(push_i & (channel_i == c[0])), .kind_i,",
     "a refused transfer of the queued DMA is queued all the same"),
    ("Y1", "timing", "rtl/tcdm.sv",
     "                      & ~dma_yield & ~jit_ref[1];",
     "                      & ~jit_ref[1];",
     "DMA port 0 never lets port 1 go first (only the proof, make prove, sees this)"),
    ("N1", "data", CTRL,
     "assign prefetch_pulse = prefetch_enable & ~prefetch_started_q;",
     "assign prefetch_pulse = prefetch_enable;",
     "the load of the next inputs can start more than once per patch"),
    ("N2", "guard", CTRL,
     "(early & tail_state & (target_buffer_idle | prefetch_started_q)));",
     "(early & tail_state));",
     "an early load starts although its buffer is still in use"),
    ("N3", "data", CTRL,
     "assign keep_loading = tail_state & (early_load_q | prefetch_pulse);",
     "assign keep_loading = 1'b0;",
     "a buffer that is being loaded early is sent back to idle"),
    ("N5", "data", CTRL,
     "assign early      = config_.prefetch & config_.prefetch_tail & config_.wmem_sel & ~config_.streamin;",
     "assign early      = config_.prefetch & config_.prefetch_tail & config_.wmem_sel;",
     "inputs are loaded early also in jobs whose sums start from values in memory"),
    ("N4", "data", "deps/neureka/rtl/array/neureka_binconv_col.sv",
     "assign scale_ctrl.invert = ctrl_i.msb_neg & ~ctrl_i.weight_offset & (scale_ctrl.shift_sel == ctrl_i.qw - 1);",
     "assign scale_ctrl.invert = ctrl_i.msb_neg & ~ctrl_i.weight_offset;",
     "signed weights: every bit plane counts negative, not only the top one"),
]

# Tests in the order they are tried. A run is cut off after 3,000,000 cycles (the longest takes 1,500,000), the whole
# photo after 4,000,000 (it takes 2,900,000).
LIMIT = "SIMARGS=+max_cycles=3000000"
TESTS = [
    ("registers", ["check-regs", LIMIT]),
    ("layers", ["check", LIMIT]),
    ("modes", ["check-modes"]),
    ("tiles", ["check-tiles", LIMIT]),
    ("activation memory alone", ["check-tcdm"]),
    ("layers, random timing", ["check", "JITTER=1", LIMIT]),
    ("tiles, random timing", ["check-tiles", "JITTER=1", LIMIT]),
]
PHOTO = ("whole photo", ["check-photo", "SIMARGS=+max_cycles=4000000"])   # the nightly test; needs scripts/fetch_model.sh


def make(args, log):
    cmd = ["make", "--no-print-directory", "B=build/mut"] + args
    with open(log, "a") as f:
        f.write(f"\n$ {' '.join(cmd)}\n")
        f.flush()
        return subprocess.run(cmd, cwd=ROOT, stdout=f, stderr=subprocess.STDOUT).returncode


def leftovers():
    return sorted(ROOT.glob("rtl/*.orig")) + sorted((ROOT / "deps/neureka/rtl").glob("*/*.orig"))


def restore():
    for backup in leftovers():
        target = backup.with_suffix("")
        target.write_text(backup.read_text())
        backup.unlink()
        print(f"restored {target.relative_to(ROOT)}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--only", help="comma-separated names")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--photo", action="store_true", help="also try the whole photo, four minutes for each bug that gets that far")
    ap.add_argument("--out", default="build/mut/report.md")
    a = ap.parse_args()

    if a.check:
        left = leftovers()
        restore()
        bad = [m[0] for m in MUTANTS if (ROOT / m[2]).exists() and (ROOT / m[2]).read_text().count(m[3]) != 1]
        if bad:
            sys.exit(f"the unchanged text of {', '.join(bad)} is not in the tree exactly once")
        print("no planted bug is left in the tree" + (" (restored from backups)" if left else ""))
        return
    todo = [m for m in MUTANTS if not a.only or m[0] in a.only.split(",")]
    if a.list:
        for name, kind, path, _, _, what in todo:
            print(f"{name:3} {kind:6} {path:48} {what}")
        return

    tests = TESTS + ([PHOTO] if a.photo else [])
    restore()
    os.makedirs(ROOT / "build/mut", exist_ok=True)
    log = str(ROOT / "build/mut/mutation.log")
    open(log, "w").close()
    binary = ROOT / "build/mut/obj/Vtb_at_mram"

    # the script checks its own ground: the unchanged design must pass every test
    for label, args in tests:
        if make(args, log) != 0:
            sys.exit(f"the unchanged design fails '{label}', see {log}")
    print("unchanged design: all tests pass", flush=True)

    rows = []
    for name, kind, path, old, new, what in todo:
        f = ROOT / path
        text = f.read_text()
        if text.count(old) != 1:
            sys.exit(f"{name}: the text to change is not in {path} exactly once")
        backup = f.with_name(f.name + ".orig")
        backup.write_text(text)
        t0 = time.time()
        caught = None
        try:
            f.write_text(text.replace(old, new))
            binary.unlink(missing_ok=True)          # the Makefile does not see changes below deps/
            for label, args in tests:
                if make(args, log) != 0:
                    caught = label
                    break
        finally:
            f.write_text(text)
            backup.unlink()
        rows.append((name, kind, what, caught))
        print(f"{name:3} {kind:6} {'caught by ' + caught if caught else 'never reached' if kind == 'guard' else 'NOT CAUGHT':32} {time.time() - t0:4.0f} s  {what}",
              flush=True)
    binary.unlink(missing_ok=True)

    with open(ROOT / a.out, "w") as f:
        f.write("| Bug | Kind | What is planted | First test that fails |\n| --- | --- | --- | --- |\n")
        for name, kind, what, caught in rows:
            f.write(f"| {name} | {kind} | {what} | {caught or ('none, never reached' if kind == 'guard' else '**none**')} |\n")
    missed = [r for r in rows if not r[3]]
    guards = sum(r[1] == "guard" for r in missed)
    print(f"{len(rows) - len(missed)} of {len(rows)} caught, {guards} guard(s) never reached; report in {a.out}")
    if any(r[1] == "data" for r in missed):
        sys.exit(1)


if __name__ == "__main__":
    main()
