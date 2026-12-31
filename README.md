# MySQL semi-sync lab

One primary and two replicas on your Linux machine, and 24 experiments that break them on purpose.
Two of those use MariaDB, and start their own servers.
One more, experiment 30, is about reading a server's log from Python, and starts its own servers.
This is the lab behind the semi-sync series on [Nate's Notes](https://nathan.coffield.me/). Every claim
in the posts comes from a script here, so you can check it, or prove it wrong.

## Start here

You need 64-bit Linux, git, curl, xz, Python 3 and Go 1.21 or newer. The Orchestrator experiments also need gcc.
Ubuntu 24.04 also needs one package: `sudo apt install libaio1t64`. Nothing else needs root, and everything runs on
`127.0.0.1`.

**To follow post 101 by hand,** build a plain cluster with semi-sync off:

```bash
bash setup.sh --plain
```

**To run the experiments,** build the lossless one, and check that it works:

```bash
bash setup.sh
bash verify.sh
```

The first run downloads MySQL 8.4 and builds [dbdeployer](https://github.com/ProxySQL/dbdeployer) from source.
To switch from one cluster to the other, run `bash teardown.sh` first. It deletes the cluster and its data, and
keeps the downloads.

Open a MySQL session on any server with these:

```bash
sandboxes/rsandbox_8_4_*/p      # the primary
sandboxes/rsandbox_8_4_*/r1     # a replica
sandboxes/rsandbox_8_4_*/r2     # the other one
```

## Reading the output

Each experiment prints its question, its setup and its steps. Then every check says what it tested, why it
matters and what it measured:

```
   PASS  The commit is still waiting
         Why it matters: it did not give up and fall back to async
         Measured:       INSERT still running = yes (as expected)
```

**PASS means the lab did what the check describes.** Some checks describe a hazard. When one of those passes, you
have just reproduced the hazard.

## The experiments

Run one by name, or run everything behind a post, such as `bash run-all.sh 102`.
Most experiments delete and rebuild the cluster when they finish, so don't keep anything in it.
Run a script without a mode, and it lists the modes it has.

### Published posts

| Post | Script in `experiments/` | The question |
|---|---|---|
| [101](https://nathan.coffield.me/semi-sync-101/) | `../verify.sh` | Is this cluster really lossless? |
| [102](https://nathan.coffield.me/semi-sync-102/) | `13-waiting-commit.sh` | Who sees a waiting commit, and what cancels it? |
| | `1-crash-primary.sh` | If the client never got an answer, did the transaction happen? |
| [103](https://nathan.coffield.me/semi-sync-103/) | `14-commit-cost.sh` | What do distance, disk syncs and a second acknowledgment cost? |
| | `2-two-acks.sh` | What do you gain and lose by waiting for two replicas? |
| | `4-latency.sh` | What does waiting cost per commit, with no network delay? |
| | `5-relay-sync.sh` | What does `sync_relay_log=1` cost? |
| [ParserSQL comes to Python](https://nathan.coffield.me/parsersql-python/) | `30-parsersql.sh` | Does the package read every entry of a general log? |

### Posts still to come

| Group | Script in `experiments/` | The question |
|---|---|---|
| 201 | `15-crashed-primary.sh` | Can a crashed primary be plugged back in? |
| | `3-failover.sh` | What does the old primary hold after a manual failover? |
| 202 | `7-orc-lost-ack.sh` | Can a failover lose a transaction that a replica acknowledged? |
| | `12-orc-apply-guard.sh` | Can a hook stop that, and what happens after it says no? |
| 203 | `6-orc-failover.sh` | Is the new primary still protected? |
| | `8-orc-errant.sh` | What happens to a transaction only one server has? |
| | `9-orc-hook.sh` | Can a write get in before your failover hook has finished? |
| | `21-orc-backlog.sh` | Does the promotion script have to wait for the relay log? |
| 301 | `10-orc-raft.sh` | What does it cost to run Orchestrator on the database hosts? |
| | `11-orc-raft-fence.sh` | Can a primary that is cut off fence itself in time? |
| | `18-orc-timings.sh` | How much do those timings vary? Takes 20 minutes |
| 302 | `17-ratchet.sh` | Can you raise durability step by step, without failing a write? |
| 303 | `19-write-burst.sh` | What does the semi-sync brake do under a write burst? |
| | `20-batch-size.sh` | Can one large transaction switch semi-sync off? |
| the laptop story | `27-orc-who-has-the-row.sh` | After a failover, who still has the row a client was promised? Three versions of Orchestrator |
| | `28-mariadb-forgets.sh` | When does a MariaDB replica forget what it has received? No failover tool |
| | `31-mysql-remembers.sh` | Does a MySQL replica keep it, after the same steps? And after it changes its primary? |
| | `29-orc-mariadb-backlog.sh` | Do received rows survive a failover on MariaDB? |
| several | `16-evidence-gaps.sh` | Smaller claims, each tested by itself |

The scripts with `orc` in their name build and run [Orchestrator](https://github.com/percona/orchestrator) at
commit 63daf1c3. Experiment 27 also runs [ProxySQL's version](https://github.com/ProxySQL/orchestrator), 4.32.1, and the last
release of [the original](https://github.com/openark/orchestrator), 3.2.6. The original can't read MySQL 8.4, so give it 8.0. It also knows
only the older names of the semi-sync settings, so the script first rebuilds the servers with those:

```bash
bash teardown.sh
MYSQL_SERIES=8.0 bash setup.sh
MYSQL_SERIES=8.0 bash experiments/27-orc-who-has-the-row.sh broken openark
```

Experiments 28 and 29 download MariaDB 12.3 or 10.11, about 400 megabytes each, and need about 1 gigabyte of free memory.
With `BREAK=nofault`, experiments 27 and 29 leave the fault out. Nothing is lost then, so the run must end in `FAILURES`.

Experiment 30 doesn't use the cluster. It needs Python 3.11 or newer with `venv`, and downloads MySQL 8.4.8 or 9.7.1, Percona Server
8.0.45 or MariaDB 10.11.20, about 60 to 400 megabytes each. Its `typo` mode needs no server, only git and g++. `archive.mariadb.org` can forward the MariaDB
download to a mirror, such as `hasky.mariadb.org`, so a firewall has to allow that too. Or put the file in `downloads/` yourself: the script
checks it either way. Run one server at a time:

```bash
bash experiments/30-parsersql.sh typo
bash experiments/30-parsersql.sh mysql-8.4
```

## A log tailer for the multi-region experiments

[`binlogsrv/`](binlogsrv/) holds four patches for PlanetScale's archived binlog server, and a script that builds it with and
without them. Nobody maintains them. The experiments that use it aren't in this repo yet.

## What this lab can't tell you

- Everything runs on one machine. Killing a process is not a power cut, and `netsim.py` and `delay.py` are
  not a real network.
- Timings depend on your machine. Compare them with each other, not with the posts.
- `hooks/` holds small examples that show one idea each. **Don't use them in production.**
- The accounts and passwords are for a throwaway cluster on `127.0.0.1`. Don't expose it.

Tested with MySQL 8.4.2 and 8.4.8 on Ubuntu 24.04 and Pop!_OS 24.04.

## Settings

| Variable | What it does |
|---|---|
| `MYSQL_VERSION` | use a version you already unpacked in `mysql/`, instead of the newest 8.4 |
| `REPO`, `ORC_REPO` | folders that already hold dbdeployer and Orchestrator |
| `MYSQL_SERIES` | which MySQL to download and use: 8.4 (the default) or 8.0. You get the newest release that dbdeployer knows, and for 8.0 that is 8.0.33 |
| `LOG_DIR` | where every run is logged. The default is `logs/` |

To keep them, put them in a file named `local.env`, one `NAME=value` per line.

## Found something wrong?

Open an issue with the log of your run. If it shows that a post is wrong, the post gets corrected.

Everything here is my own opinion, and is not associated with any current or former employer.
MySQL is a trademark of Oracle. This project isn't affiliated with Oracle.

[MIT license](LICENSE), except the patches in `binlogsrv/`, which are under the [Apache License 2.0](binlogsrv/LICENSE)
