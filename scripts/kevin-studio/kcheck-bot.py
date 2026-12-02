#!/usr/bin/env python3
"""kcheck: a swarm room member that compiles a commit on a Studio when asked.

A seat posts "compile-check <commit>" to kcheck; the bot runs compile-check.sh (Latch batch work beside a Studio's live
server) and replies to the sender with the exit code and the compiler errors. Up to three checks run at once; each
picks the Studio with the most free memory, and checks on one box queue behind its lock.
Usage: kcheck-bot.py --room heeler-cmux [--hours 8]
"""
import argparse, json, os, re, subprocess, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
ASK = re.compile(r"compile-check\s+([0-9a-f]{7,40})")

def send(room, to, body, reply_to=None):
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "body.txt")
        with open(path, "w") as f:
            f.write(body)
        cmd = ["swarm", "--room", room, "send", "--from", "kcheck", "--to", to, "--body-file", "body.txt"]
        if reply_to:
            cmd += ["--reply-to", reply_to]
        subprocess.run(cmd, cwd=d, check=False, capture_output=True, timeout=60)

def check(room, sender, msg_id, sha, slots):
    try:
        out = subprocess.run(["bash", os.path.join(HERE, "compile-check.sh"), sha], stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, timeout=2400).stdout
        lines = [l for l in out.splitlines() if l.strip()][-30:]
        verdict = "PASS" if "KCHECK-EXIT 0" in out else "FAIL"
        send(room, sender, f"compile-check {sha}: {verdict}\n" + "\n".join(lines), msg_id)
    except subprocess.TimeoutExpired:
        send(room, sender, f"compile-check {sha}: TIMEOUT after 40 min", msg_id)
    finally:
        slots.release()

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--room", required=True)
    p.add_argument("--hours", type=float, default=8)
    a = p.parse_args()
    subprocess.run(["swarm", "--room", a.room, "join", "--as", "kcheck", "--role", "compile checks on the Studios",
                    "--harness", "script"], check=False, capture_output=True, timeout=60)
    slots, seen, end = threading.Semaphore(3), set(), time.time() + a.hours * 3600
    while time.time() < end:
        r = subprocess.run(["swarm", "--room", a.room, "--json", "wait", "--as", "kcheck", "--timeout", "60"],
                           capture_output=True, text=True, timeout=120)
        for line in r.stdout.splitlines():
            if not line.startswith("{"):
                continue
            m = json.loads(line)
            to = m.get("to") or ""
            if m.get("id") in seen or m.get("from") == "kcheck" or "kcheck" not in to:
                continue
            seen.add(m.get("id"))
            for sha in dict.fromkeys(ASK.findall(m.get("body") or "")):
                slots.acquire()
                threading.Thread(target=check, args=(a.room, m.get("from"), m.get("id"), sha, slots), daemon=True).start()

if __name__ == "__main__":
    main()
