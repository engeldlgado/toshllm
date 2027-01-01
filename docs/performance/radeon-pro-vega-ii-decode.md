# Radeon Pro Vega II: several tokens a pass

Measurements for patches 0400 to 0407, on one Radeon Pro Vega II. They make a pass that carries
several tokens cheaper on cards that run 64 lanes a wave (GCN and Vega). That is the pass the
engine makes when several answers are written at once and when a draft is checked, and on this
card it used to cost nearly as much per extra token as a whole pass of its own.

**Made for one card.** The kernels sit in `mul_mv_w64.metal` and are picked only when the card
reports 64 lanes, so RDNA cards and Apple silicon never load them. Every shape in them was chosen
by timing this one card. Other 64-lane cards (Vega 56/64, Radeon VII, RX 400/500) take the same
code path and are untested: they may not work or may not help there. The two measurements below
are the part that carries over to any card.

Two parts are not tied to the card. 0402 builds two spots of Qwen4's graph another way on every
backend: the same values in another order, run here only, and `TOSH_PLE_CONV_MUL_MAT=1
TOSH_HC_SPLIT_SCALE_DISABLE=1` brings the old graph back. The server switches of 0403, 0406 and
0407 do nothing unless they are set.

## What was found, and how to check your own card

Both measurements use tools the engine already builds.

**1. How fast a kernel streams the weights.** With one token a pass, decode speed is the rate at
which the GPU reads the model's weights. Time one matrix product alone and divide the bytes of
the matrix by the time. One column against Glimmer's largest matrix (19,968 x 6,656, 74.8 MB as
Q4_K):

| Kernel | Time | Weights read |
|---|---|---|
| F32, a plain read: what a kernel reaches on this card | 763 us | 696 GB/s |
| Q4_K, a test kernel that reads and does not unpack | | 643 GB/s |
| Q4_K, 0.89.0 | 170 us | 441 GB/s |
| Q4_K, patched (0400) | 149 us | 501 GB/s |
| Q4_K, `TOSH_Q4K_RW=0` (0404) | 129 us | 579 GB/s |

The card's memory was not the limit: the 0.89.0 kernel used 63% of what a plain read reaches, and
reading the same 4-bit blocks without unpacking them reaches 92%. The time went into unpacking.
0404 gets to 83% by writing the activations in the order the lanes read them and giving every lane
32 weights in one read. (Measured on 31 December 2026; the F32 and read-only rows with test cases
that are not in these patches. A clean build of the series repeats the three Q4_K times within
1.5%: 168, 148 and 127 us.)

To repeat it on another card, this case is in every build, 0.89.0 included:

```bash
./test-backend-ops perf -b MTL0 -o MUL_MAT -p "type_b=f32,m=4096,n=1,k=14336,"
```

It prints the time of one product for every weight format against a 4,096 x 14,336 matrix. The
bytes read are 58,720,256 weights times the bits a weight takes (F32 32, Q8_0 8.5, Q4_K 4.5),
divided by 8. On this card, median of three runs on 1 January 2027:

| Format | Build | Time | Weights read | Of the F32 rate |
|---|---|---|---|---|
| F32 | either | 345 us | 680 GB/s | |
| Q8_0 | either | 96.1 us | 650 GB/s | 96% |
| Q4_K | 0.89.0 | 81.4 us | 406 GB/s | 60% |
| Q4_K | patched | 69.8 us | 473 GB/s | 70% |
| Q4_K | patched, `TOSH_Q4K_RW=0` | 62.0 us | 533 GB/s | 78% |

**2. What an extra token in a pass costs.** `llama-bench -p N` times a pass that carries N tokens:
the pass takes 1000 x N / (tokens per second) ms. Glimmer, ms a pass:

| Tokens in the pass | 1 | 2 | 3 | 4 | 8 |
|---|---|---|---|---|---|
| 0.89.0 | 42.1 | 70.1 | 93.8 | 105.7 | 190.4 |
| Patched | 38.3 | 47.7 | 54.9 | 61.6 | 94.6 |
| Patched, `TOSH_Q4K_RW=0 TOSH_Q4K_HS=0` | 34.1 | 38.5 | 44.5 | 50.7 | 94.3 |

On 0.89.0 a second token adds 28 ms to a 42 ms pass and every added token about 21 ms on average,
so a pass with two tokens delivers 28.5 tokens per second where a pass with one delivers 23.8. A
draft that is checked in the same pass pays the same price, which is why drafting was slower
than plain decode on 0.89.0 (19.9 against 20.9 on Glimmer). With the patches a token up to the
fourth adds 7 to 9 ms, and 4 to 6 ms with the two opt-in kernels. The kernels unpack a block of
weights once for every token of the pass (0400), and for 2 to 4 tokens keep weights and
activations as halves so one read feeds a lane (0405).

```bash
./llama-bench -m MODEL.gguf -ngl 99 -fa on -p 1,2,3,4,8 -n 128 -r 5
```

If the Q4_K rate on your card is already close to its F32 rate and the pass time hardly grows with
the tokens, there is nothing of this kind to win. If it looks like the 0.89.0 rows above, the same
two ideas should apply, but the shapes will not: the lanes a wave runs, the rows a wave takes and
the weights a lane reads were all picked by timing on this card.

## How this was measured

A Mac Pro (2019), Xeon W-3235, 48 GB, one Radeon Pro Vega II 32 GB, macOS 26.7.3. The baseline is
0.89.0 built from source with `scripts/build-engines.sh`, the other columns are the same source
with these patches.

Everything is `llama-server` with its own timings, run the way the app runs it (`TOSH_FA_AMD=1`,
`GGML_METAL_CONCURRENCY_DISABLE=1`, flash attention on, f16 cache, 8 threads, `-b 2048`,
`--cache-ram 0`, `--load-mode none`), temperature 0, answers capped at 768 tokens. Each figure is
the median of three rounds on a warm server, and the three columns of a row were measured in the
same session. Rounds repeat within 2%.

"Several answers" is the total of tokens written per second while all requests are writing, each
with its own prompt of 4,154 tokens in its own slot (`-np N --no-kv-unified`).

Three columns:

- **0.89.0**: no patch from this series.
- **Patched**: the series as it builds. 0400 to 0403 are on without any setting.
- **Opt-in**: the same build with `TOSH_Q4K_RW=0 TOSH_Q4K_HS=0`, which turns on the two Q4_K
  kernels of 0404 and 0405.

Models: Muse-Glimmer-1.5-30B-INT4-Q4_K (dense, Q4_K, `-ub 1024`), Qwen3.8-27B-UD-Q4_K_M (dense,
27% of its weights Q4_K, the rest mostly IQ4_XS and Q5_K, `-ub 512`) and Qwen4-35B-A3B-UD-Q4_K_M
(experts, `--dynamic-moe on`, `-ub 512`, windows of 64K).

## Several answers at once

No drafting. Tokens per second, all answers together.

| Model | Answers | 0.89.0 | Patched | Opt-in | Opt-in against 0.89.0 |
|---|---|---|---|---|---|
| Glimmer 30B | 2 | 25.95 | 37.49 | **45.65** | +76% |
| Glimmer 30B | 3 | 28.28 | 45.81 | **54.87** | +94% |
| Glimmer 30B | 4 | 33.44 | 54.55 | **64.50** | +93% |
| Qwen3.8 27B | 4 | 27.15 | 43.51 | **45.01** | +66% |
| Qwen4 35B | 2 | 72.19 | **78.43** | 78.20 | +8% |

Qwen4's Q4_K tensors are all expert tensors, which 0404 and 0405 do not touch, so its two patched
columns are the same engine.

The patched Qwen3.8 columns ran with the MTP head loaded and `TOSH_SPEC_MAX_STREAMS=2`, which
holds drafting back while more than two requests are in flight, so the four answers are written
without drafts. With two requests, where both still draft, it writes 39.9 tokens per second
against 23.85 on 0.89.0.

## One answer

Tokens per second. Drafting is shown for the two dense models because a draft is checked in a pass
of several tokens, which is where these kernels work. On 0.89.0 drafting is slower than no
drafting on this card, so the fair baseline for a drafting row is the plain row above it.

| Model | Prompt | Drafting | 0.89.0 | Patched | Opt-in |
|---|---|---|---|---|---|
| Glimmer 30B | 8K | none | 20.92 | 22.69 | **25.07** |
| Glimmer 30B | 8K | DFlash, 2 tokens | 19.90 | 27.72 | **32.39** |
| Qwen3.8 27B | 8K | none | 19.40 | 20.81 | **21.13** |
| Qwen3.8 27B | 8K | MTP, 2 tokens | 18.79 | 27.24 | **27.93** |
| Qwen4 35B | 4K | none | 49.73 | **54.04** | 53.98 |

Against the best 0.89.0 can do for one answer, that is +55% on Glimmer, +44% on Qwen3.8 and +9%
on Qwen4. The Glimmer drafting rows are five rounds with the model's DFlash draft file
(`--spec-type draft-dflash2 --spec-draft-n-max 2`), and `TOSH_DFLASH_ACC_MIN=0.45
TOSH_DFLASH_EWMA=0.9` on the patched columns. Qwen3.8 drafts with `--spec-type draft-mtp
--spec-draft-n-max 2`. The opt-in Qwen columns also had `TOSH_LOGIT_GUARD=2` and
`TOSH_LOGIT_CHECK=1` set.

Reading a prompt is not faster: about 210 tokens per second on Glimmer, 168 on Qwen3.8 and 620 on
Qwen4, before and after.

## Correctness

`test-backend-ops`: the MUL_MAT cases pass 2609 of 2609 against the CPU with the opt-in kernels on,
and the same with them off. The whole suite with the opt-in kernels on passes 18,167 of 18,177
cases on Metal. The ten that fail (six MUL_MAT_ID cases with repeated expert ids, four
TIMESTEP_EMBEDDING cases) are the same ten that fail on 0.89.0.

**Perplexity does not match digit for digit.** The kernels that take several tokens a pass keep
the activations as halves, so they round differently from the float kernels. Qwen3.8, 12 chunks of
256 tokens, against the same build at one token a pass (PPL 5.163436):

| Kernels | Tokens a pass | PPL | Mean KLD | Same top token |
|---|---|---|---|---|
| Patched | 2 | 5.163396 | 0.000000 | 100% |
| Patched | 3 | 5.162850 | 0.000002 | 100% |
| Patched | 4 | 5.162845 | 0.000002 | 100% |
| Opt-in | 1 | 5.163441 | 0.000000 | 100% |
| Opt-in | 2 | 5.163867 | 0.000009 | 99.934% |
| Opt-in | 3 | 5.163671 | 0.000007 | 99.934% |
| Opt-in | 4 | 5.163684 | 0.000007 | 99.934% |

On Glimmer the opt-in kernel for 2 to 4 tokens gave a mean KLD of 0.000015 and the same top token
on 761 of 762 positions. Answers at temperature 0 can therefore differ in wording from 0.89.0 once
a pass carries several tokens.

## Known problems

- **Rare one-off wrong answers, on 0.89.0 and patched alike.** In a night test of 164 prompt
  reads on Glimmer (8K and 16K tokens) two ended with every logit non-finite and a garbage answer:
  one on 0.89.0, one on the patched build with the opt-in kernels off. In a perplexity run, one
  chunk in about 200 came back with finite but wrong values. The cause is not known.
  `TOSH_LOGIT_GUARD=N` (0407, off unless set) reads the prompt again, up to N times, when the
  logits after a prompt are not finite; it cannot see the finite kind.
- **Qwen4 answers depend on what shares a pass,** on 0.89.0 too: the same request can give a
  different, equally valid answer when another request is read beside it, or with another `-ub`.
- The card runs hotter with the faster kernels: peaks of 95 to 102 C in these runs.

## Switches

All are environment variables of the engine.

| Variable | What it does |
|---|---|
| `TOSH_Q4K_RW=0` | Q4_K, one token a pass: the lane-ordered kernel of 0404. Off unless set. |
| `TOSH_Q4K_HS=0` | Q4_K, 2 to 4 tokens a pass: the kernel of 0405. Off unless set. |
| `TOSH_Q4K_HQ_DISABLE=1` | Turns off the half kernels of 0400, for all four K-quant types. |
| `TOSH_Q4K_DQ_DISABLE=1`, `TOSH_KQ_DQ_DISABLE=1` | Turn off the decode-once kernels of 0400 (Q4_K, and Q5_K, Q6_K, IQ4_XS). |
| `TOSH_SPEC_MAX_STREAMS=N` | No new draft while more than N requests are in flight. |
| `TOSH_PREFILL_SHARE_GEN=N` | Prompt tokens a step while another request is writing. |
| `TOSH_PREFILL_GEN_STEPS=N` | Writing-only steps between two prompt steps. |
| `TOSH_LOGIT_GUARD=N` | Repeat a prompt read that ends in non-finite logits, up to N times. |
| `TOSH_LOGIT_CHECK=1` | Log a fingerprint of the first logits of each answer. |
| `TOSH_PLE_CONV_MUL_MAT=1`, `TOSH_HC_SPLIT_SCALE_DISABLE=1` | Qwen4: build the graph as 0.89.0 does. |
| `TOSH_FA_AMD_SPARSE_ROWS=0` | Sparse attention: keep the dense kernels for several rows (0401). |

## Try it

```bash
SKIP_WHISPER=1 SKIP_IMAGE=1 ./scripts/build-engines.sh
cd vendor/llama.cpp/build-static/bin
export TOSH_FA_AMD=1 GGML_METAL_CONCURRENCY_DISABLE=1

# time of a pass that carries 1, 2, 3, 4 and 8 tokens
./llama-bench -m MODEL.gguf -ngl 99 -fa on -p 1,2,3,4,8 -n 128 -r 5
TOSH_Q4K_RW=0 TOSH_Q4K_HS=0 ./llama-bench -m MODEL.gguf -ngl 99 -fa on -p 1,2,3,4,8 -n 128 -r 5
```

The same two lines with the `llama-bench` of a released ToshLLM
(`/Applications/ToshLLM.app/Contents/Resources/bin`) give the baseline. A Q4_K file of a dense
model shows the most.
