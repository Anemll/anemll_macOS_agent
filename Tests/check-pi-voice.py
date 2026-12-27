"""Exercise a real interactive Pi editor in a disposable PTY. Never press Enter on the draft."""
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import struct
import subprocess
import tempfile
import termios
import time

root = Path(__file__).resolve().parent.parent
client = root / "build/voice-checks"
if not client.exists():
    raise SystemExit("Run Tests/run-voice-checks.sh first.")

with tempfile.TemporaryDirectory(prefix="pi-voice-", dir="/private/tmp") as home:
    env = dict(HOME=home, PI_OFFLINE="1", PI_CODING_AGENT_DIR=home+"/.pi/agent",
               PATH=os.environ["PATH"], TERM="xterm-256color", LANG="en_US.UTF-8")
    subprocess.run([root/"install-skill.sh", "--pi"], cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 44, 145, 0, 0))
    pi = subprocess.Popen(["pi", "--no-session"], cwd=home, env=env, stdin=slave, stdout=slave,
                          stderr=slave, start_new_session=True)
    os.close(slave)
    def wait_for(pattern, seconds=12):
        end = time.monotonic()+seconds
        data = b""
        while time.monotonic()<end:
            if select.select([master],[],[],0.15)[0]:
                data += os.read(master,65536)
                match = re.search(pattern,data)
                if match:
                    return match
        raise RuntimeError("Pi did not show "+str(pattern)+" in test terminal. Last output: "+repr(data[-460:]))
    try:
        wait_for(rb"\x1b\]0;|\x1b\]2;")
        time.sleep(0.5)
        os.write(master,b"/mac voice\r")
        marker = wait_for(rb"CC-([a-f0-9]{16})").group(1).decode()
        assert (Path(home)/".pi"/"agent"/"voice"/(marker+".sock")).is_socket()
        # Drain redraws from the limited pseudo-terminal buffer.
        while select.select([master],[],[],0.2)[0]:
            os.read(master,65536)
        subprocess.run([client, "--draft-test", marker, home], cwd=root, check=True,timeout=6)
        wait_for(rb"status\b",seconds=4)
        print("Interactive Pi displayed the status draft. No input was submitted.")
    finally:
        pi.terminate()
        try:
            pi.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pi.kill()
            pi.wait()
        os.close(master)
