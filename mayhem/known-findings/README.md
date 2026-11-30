# Known upstream findings: `inc/inf_stream.h` hangs or asserts on malformed compressed traces

These are real ChampSim defects. The `champsim-gz`, `champsim-xz` and `champsim-bz2` targets
deliberately do **not** report them: `mayhem/champsim_launcher.cc` (`stream_terminates()`) skips
these inputs before calling upstream's `main()`. This is a documented deviation from the fleet rule
"never skip inputs because they crash" (see "Why the filter exists" below).

## The defect

`champsim::inf_istream<Tag>::inf_streambuf::underflow()` (`inc/inf_stream.h:237-285`) loops
`do { ...; T::inflate(strm); } while (strm->avail_out == out_buf.size());` until the decoder makes
output. It only reads more input once `avail_in == 0`, and it only stops on input EOF.

- **zlib** (`gzip_tag_t::inflate`, line 109) and **bzip2** (`bzip2_tag_t::inflate`, line 65)
  throw away the decoder's return code and always return `CAN_CONTINUE`. After `Z_DATA_ERROR` /
  `BZ_DATA_ERROR`, or after `Z_STREAM_END` / `BZ_STREAM_END` with bytes still unread, the decoder
  never consumes input or produces output again, so `underflow()` **spins forever**.
- **liblzma** (`lzma_tag_t::inflate`, line 153) does map errors to `ERROR`, but `underflow()`
  `assert`s on it (line 272): a corrupt xz block **aborts** the simulator. Trailing bytes after
  `LZMA_STREAM_END` make it return `END` with no progress, so that case **spins forever** too.

## Reproducers

Each file is a seed trace (`loop120.raw`) compressed normally and then broken in one way.

| File | Defect |
|---|---|
| `gz-corrupt-deflate.gz` | 8 flipped bytes mid-stream: infinite loop (zlib `Z_DATA_ERROR` ignored) |
| `gz-trailing-garbage.gz` | valid stream + `GARBAGE!`: infinite loop after `Z_STREAM_END` |
| `bz2-corrupt-block.bz2` | 8 flipped bytes mid-stream: infinite loop (`BZ_DATA_ERROR` ignored) |
| `bz2-trailing-garbage.bz2` | valid stream + `GARBAGE!`: infinite loop after `BZ_STREAM_END` |
| `xz-corrupt-block.xz` | 8 flipped bytes mid-stream: `inf_stream.h:272: ... Assertion 'result == T::status_type::CAN_CONTINUE \|\| result == T::status_type::END' failed` (SIGABRT) |
| `xz-trailing-garbage.xz` | valid stream + `GARBAGE!`: infinite loop after `LZMA_STREAM_END` |

Replay them against the unmodified simulator inside the commit image:

```
bash mayhem/known-findings/repro.sh
# or one at a time:
/mayhem/bin/champsim --hide-heartbeat mayhem/known-findings/xz-corrupt-block.xz
```

Expected: the four gz/bz2 files and `xz-trailing-garbage.xz` hang (exit 124 under the script's
`timeout`), and `xz-corrupt-block.xz` aborts (exit 134).

## Why the filter exists

Without the filter, nearly every mutated compressed input hits this one hang, so Mayhem failed the
gz/xz/bz2 runs with "the target times out on every test case" (run 6) and no other code was
reached. A person reviewing the integration decided to keep the filter and record the defect here
instead.

`stream_terminates()` decodes the staged input once with the same library and parameters upstream
uses. It passes the input to the simulator only if:

- the decoder reports no error,
- no bytes follow the end-of-stream marker, and
- the decoded trace is at most **64 KiB** (1024 `input_instr` records). The simulator runs the
  whole trace, so a small input that inflates to megabytes would only time out.

A truncated stream (input ends before the end marker) is passed through, because the reader sees
EOF and stops normally. Everything after decoding (the trace reader, `ooo_model_instr`, the
simulator) is still fuzzed.
