# Four patches for binlogsrv

[`binlogsrv`](https://github.com/planetscale/binlogsrv) is a small server that downloads a MySQL source's binary log and serves
it to other replicas. It stores no tables. It can acknowledge semi-sync commits, so it can stand in for a full replica.
We use it as the log tailer in the multi-region experiments.

**Nobody maintains this.** PlanetScale archived `binlogsrv` on 2025-12-11, so it takes no issues or pull requests. These
patches are here so that you can repeat our results. We don't follow new versions or fix other problems. Don't use it in production.

## Build it

You need git, `patch` and Go 1.21 or newer. Go downloads the newer version that `binlogsrv` asks for.

```bash
bash binlogsrv/build.sh --test
```

This makes two programs in `build/binlogsrv/`: `binlogsrv`, as published, and `binlogsrv-patched`. It also runs the test that comes with each
patch. The tests need no MySQL server.

| Source | Pinned version |
|---|---|
| `github.com/planetscale/binlogsrv` | commit `7890b544bdba3d9627c282b4b6c74c4c9146f18b` |
| `vitess.io/vitess`, from its `go.mod` | `v0.10.3-0.20251112080019-f40197c2a59d` |

## What each patch changes

| Patch | The problem | The change |
|---|---|---|
| `1-vitess-semi-sync-ack-sequence.patch` | After an event that asks for an acknowledgment, MySQL restarts its packet numbers. `binlogsrv` reads in one goroutine and acknowledges in another. If the next event is read before the acknowledgment is sent, the read fails with "invalid sequence" and the connection drops | Vitess follows the restart where it reads the event |
| `2-binlogsrv-errant-gtid-owned.patch` | A transaction that waits for an acknowledgment isn't in `gtid_executed` yet. If `binlogsrv` reconnects at that moment, it takes that transaction for an errant one and stops for good | it also counts `gtid_owned`, as MySQL does |
| `2b-binlogsrv-answer-gtid-owned.patch` | patch 2 asks the source for `gtid_owned`. A `binlogsrv` that is the source answers "unsupported query", so a patched `binlogsrv` can't follow another one, and retries forever | it answers with an empty set, because it runs no transactions of its own |
| `3-binlogsrv-serve-bind-address.patch` | it serves replicas on `127.0.0.1` only | adds `--mysql_serve_bind_address`. The default stays `127.0.0.1` |

**The first two matter together.** The first problem drops the connection, and the second can turn that drop into a full stop. If no other
replica acknowledges, the source's commits then wait.

**If one `binlogsrv` follows another, use the patched build at both ends.** The one that follows asks the question from patch 2, and the one it follows needs
patch 2b to answer it. A `binlogsrv` that follows MySQL doesn't need 2b.

Patch 1 is for Vitess, because `binlogsrv` uses its MySQL client code. Vitess itself is maintained, and this patch only fits the version above.

**To apply them by hand,** use `patch -p1` in a copy of each source: patch 1 in Vitess, then 2, 2b and 3 in `binlogsrv`. Then point `binlogsrv` at your
copy with `go mod edit -replace vitess.io/vitess=PATH`.

## What was tested

`binlogsrv` has its own end-to-end tests. On MySQL 8.0.44, all 28 pass with patches 2, 2b and 3, one run each. Without 2b, 4 of the 28
fail, starting with the one where a `binlogsrv` follows another. Those runs didn't include patch 1, which has a unit test of its own.

## License

Unlike the rest of the lab, which is MIT, the patches change code under the [Apache License 2.0](LICENSE) and are under that license too.
`binlogsrv` is by PlanetScale. Vitess is copyright The Vitess Authors. The changes are by this lab, dated 2026-12-29, and neither project has
reviewed or endorsed them.
