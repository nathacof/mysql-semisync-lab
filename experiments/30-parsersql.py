"""The load and the comparison for experiment 30. 30-parsersql.sh runs it; it needs parsersql-python.

load FOLDER COUNT       write SQL files for 8 clients. The same count always gives the same files
compare LOG TABLE       compare a general log with a dump of mysql.general_log (thread, command, text in hex)
damage LOG COPY         copy a log without one of its entries, and with one character changed in another
"""

import random
import sys
from collections import Counter, defaultdict
from pathlib import Path

import parsersql
from parsersql import sources

CLIENTS, PER_SESSION = 8, 500

SCHEMA = """CREATE DATABASE shop; USE shop;
CREATE TABLE users (id INT PRIMARY KEY AUTO_INCREMENT, email VARCHAR(200), note TEXT, KEY (email));
CREATE TABLE orders_2026 (id INT PRIMARY KEY AUTO_INCREMENT, user_id INT, total DECIMAL(10,2), state VARCHAR(20), KEY (user_id));
"""


def statement(r: random.Random) -> str:
    n = r.randrange(1, 100000)
    text = r.choice(
        [
            f"PLANTED {n}",
            f"it''s PLANTED {n}",
            f"it\\'s PLANTED; {n}",
            f"PLANTED\nsecond line {n}\n\n\tfourth line",
            f"PLANTED -- no comment {n}",
            f"PLANTED /* {n} */ # none",
            f"PLANTED caf\u00e9 \u65e5\u672c {n}",
            f'PLANTED "{n}" \\\\',
        ]
    )
    return r.choice(
        [
            f"SELECT id, note FROM users WHERE id = {n}",
            f"SELECT total FROM orders_2026 WHERE user_id = {n} AND state = '{text}'",
            f"SELECT u.id, SUM(o.total) FROM users u JOIN orders_2026 o ON o.user_id = u.id WHERE u.id < {n % 50}\n"
            f"  AND u.note <> '{text}'\n  GROUP BY u.id HAVING SUM(o.total) > {n}.5 ORDER BY 2 DESC LIMIT 10",
            f"SELECT /* from the web page */ id FROM users WHERE id IN ({n}, {n + 1}, {n + 2})",
            f"INSERT INTO users (email, note) VALUES ('PLANTED{n}@example.com', '{text}')",
            f"INSERT INTO orders_2026 (user_id, total, state) VALUES ({n}, {n % 900}.25, 'PLANTED'), ({n}, 1, 'PLANTED')",
            f"UPDATE users SET note = '{text}' WHERE id = {n}",
            f"DELETE FROM orders_2026 WHERE id = {n}",
            f"BEGIN;\nUPDATE orders_2026 SET state = 'PLANTED' WHERE id = {n};\nCOMMIT",
            f"PREPARE s FROM 'SELECT note FROM users WHERE id = ?';\nSET @a = {n};\nEXECUTE s USING @a;\nDEALLOCATE PREPARE s",
            "SHOW TABLES",
            f"SELEC {n}",
            f"SELECT * FROM no_such_table WHERE a = '{text}'",
        ]
    )


def load(folder: Path, count: int) -> None:
    folder.mkdir(parents=True)
    (folder / "schema.sql").write_text(SCHEMA)
    sessions = -(-count // (CLIENTS * PER_SESSION))
    for client in range(CLIENTS):
        for session in range(sessions):
            r = random.Random(client * 1000 + session)
            sql = "".join(statement(r) + ";\n" for _ in range(PER_SESSION))
            (folder / f"{client}-{session:03}.sql").write_text(sql, encoding="utf-8")


def compare(log: Path, table: Path) -> None:
    by_thread: dict[str, dict[int, list[tuple[str, bytes]]]] = {"file": defaultdict(list), "table": defaultdict(list)}
    leaks = read = refused = 0
    for entry in sources.general_log(log):
        by_thread["file"][entry.thread_id].append((entry.command, entry.argument.encode("utf-8", "surrogateescape")))
        if entry.sql is not None:
            leaks += "PLANTED" in parsersql.digest(entry.sql, dialect="mysql").text
            try:
                parsersql.parse(entry.sql, dialect="mysql")
                read += 1
            except parsersql.ParserSQLError:
                refused += 1
    with table.open() as lines:
        for line in lines:
            thread, command, argument = line.rstrip("\n").split("\t")
            by_thread["table"][int(thread)].append((command, bytes.fromhex(argument)))

    only_table: Counter = Counter()
    only_file: Counter = Counter()
    out_of_order = 0
    for thread in by_thread["file"].keys() | by_thread["table"].keys():
        ours, theirs = by_thread["file"][thread], by_thread["table"][thread]
        if ours == theirs:
            continue
        a, b = Counter(ours), Counter(theirs)
        only_file.update({(thread, *k): n for k, n in (a - b).items()})
        only_table.update({(thread, *k): n for k, n in (b - a).items()})
        # What both have must also come in the same order.
        both = a & b
        out_of_order += keep(ours, both) != keep(theirs, both)
    in_table = sum(map(len, by_thread["table"].values()))
    print(f"in_file={sum(map(len, by_thread['file'].values()))}")
    print(f"in_table={in_table}")
    print(f"connections={sum(1 for v in by_thread['table'].values() if v)}")
    print(f"matched={in_table - only_table.total()}")
    print(f"only_in_table={only_table.total()}")
    print(f"only_in_file={only_file.total()}")
    print(f"out_of_order={out_of_order}")
    print(f"leaks={leaks}")
    print(f"parsed={read}")
    print(f"not_parsed={refused}")
    for name, some in (("table", only_table), ("file", only_file)):
        for item in list(some)[:3]:
            print(f"example, only in the {name}: {item!r}"[:300])


def keep(entries: list, wanted: Counter) -> list:
    left, out = Counter(wanted), []
    for entry in entries:
        if left[entry] > 0:
            left[entry] -= 1
            out.append(entry)
    return out


def damage(log: Path, copy: Path) -> None:
    entries = list(sources.general_log(log))
    lines = log.read_bytes().split(b"\n")
    updates = [i for i, e in enumerate(entries[:-1]) if e.command == "Query" and e.argument.startswith("DELETE FROM orders_2026")]
    gone, changed = updates[len(updates) // 3], updates[len(updates) // 2]
    at = entries[changed].line - 1
    lines[at] = lines[at].replace(b"orders_2026", b"orders_2027")
    del lines[entries[gone].line - 1 : entries[gone + 1].line - 1]
    copy.write_bytes(b"\n".join(lines))
    print(f"   removed the entry at line {entries[gone].line}, changed one character in the entry at line {entries[changed].line}")


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["load", folder, count]:
            load(Path(folder), int(count))
        case ["compare", log, table]:
            compare(Path(log), Path(table))
        case ["damage", log, copy]:
            damage(Path(log), Path(copy))
        case _:
            sys.exit(__doc__)
