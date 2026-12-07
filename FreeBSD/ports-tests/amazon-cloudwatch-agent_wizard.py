#!/usr/bin/env python3
"""Drive amazon-cloudwatch-agent-config-wizard over pipes, print each question.

usage: amazon-cloudwatch-agent_wizard.py <wizard-binary> [<os-answer>]

Answers by question text (SSM upload is always declined), takes the default
for anything else, and prints one "Q|<question>|<default>|<answer>" line per
prompt, then "EXIT|<code>". Used by amazon-cloudwatch-agent_test.sh.
"""
import os
import re
import select
import subprocess
import sys
import time

wizard = sys.argv[1]
os_answer = sys.argv[2] if len(sys.argv) > 2 else ""

# First match wins. In yes/no prompts "1" = yes, "2" = no.
ANSWERS = [
    (r"On which OS", os_answer),
    (r"store the config in the SSM", "2"),
    (r"monitor any log files\?", "1"),
    (r"Log file path:", "/var/log/messages"),
    (r"additional log files", "2"),
    (r"X-ray traces\?", "2"),
]

p = subprocess.Popen([wizard], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.STDOUT)
buf = b""
deadline = time.time() + 180
while time.time() < deadline:
    ready, _, _ = select.select([p.stdout], [], [], 30)
    if not ready:
        if p.poll() is not None:
            break
        print("TIMEOUT|" + buf[-200:].decode(errors="replace").replace("\n", " "))
        p.kill()
        sys.exit(2)
    chunk = os.read(p.stdout.fileno(), 65536)
    if not chunk:
        break
    buf += chunk
    text = buf.decode(errors="replace")
    if not text.endswith("\n\r"):  # util.Choice/Ask prompts end with "\n\r"
        continue
    lines = [l for l in text.replace("\r", "").split("\n") if l.strip()]
    # The question is the line before the numbered options, or before the
    # "default choice" line for free-text prompts.
    opt = next((i for i, l in enumerate(lines) if re.match(r"^\d+\. ", l)), None)
    dft = next((i for i, l in enumerate(lines) if l.startswith("default choice")), None)
    qi = (opt if opt is not None else dft if dft is not None else len(lines)) - 1
    q = lines[max(qi, 0)]
    q = re.sub(r"^.*?context deadline exceeded", "", q)  # IMDS warning off EC2
    default = ""
    if dft is not None:
        m = re.search(r"\[(.*)\]", lines[dft])
        default = m.group(1) if m else ""
    answer = next((a for pat, a in ANSWERS if re.search(pat, q)), "")
    print(f"Q|{q}|{default}|{answer}", flush=True)
    p.stdin.write((answer + "\n").encode())
    p.stdin.flush()
    buf = b""

p.wait(timeout=30)
print(f"EXIT|{p.returncode}")
