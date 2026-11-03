"""Bounded argv subprocesses; output and stderr are never included in diagnostics."""

import json
import os
import selectors
import signal
import subprocess
import time

from myrss.browser_security import BrowserExecutionError


def terminate_group(process, *, abort=False, grace=0.2):
    if abort and process.poll() is None:
        try:
            os.write(process.stdin.fileno(), b'{"type":"abort","id":"runner-abort"}\n')
        except (BrokenPipeError, OSError):
            pass
        time.sleep(grace)
    # Kill descendants even when the process leader already exited.
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            pass
        if sig == signal.SIGTERM:
            try:
                process.wait(timeout=grace)
            except subprocess.TimeoutExpired:
                pass
    process.wait()
    for pipe in (process.stdin, process.stdout):
        if pipe:
            pipe.close()


def send_record(process, record, budget):
    """Bounded writes also enforce the deadline when the child stops reading stdin."""
    pending = memoryview(json.dumps(record, ensure_ascii=False).encode() + b"\n")
    with selectors.DefaultSelector() as selector:
        selector.register(process.stdin, selectors.EVENT_WRITE)
        while pending:
            remaining = budget.remaining()
            if not selector.select(min(remaining, 0.05)):
                continue
            try:
                pending = pending[os.write(process.stdin.fileno(), pending):]
            except BlockingIOError:
                continue
            except BrokenPipeError:
                raise BrowserExecutionError("execution_error", "Agent closed its control channel") from None


def records(process, budget, *, frame_limit, total_limit=16_777_216):
    """Binary LF reader bounds unterminated lines and checks idle processes too."""
    buffer = bytearray()
    total = 0
    with selectors.DefaultSelector() as selector:
        selector.register(process.stdout, selectors.EVENT_READ)
        while True:
            remaining = budget.remaining()
            if not selector.select(min(remaining, 0.05)):
                continue
            chunk = os.read(process.stdout.fileno(), 65536)
            if not chunk:
                if buffer:
                    raise BrowserExecutionError("execution_error", "Unterminated subprocess record")
                return
            total += len(chunk)
            if total > total_limit:
                budget.fail(message="Subprocess stream byte budget exhausted")
            buffer.extend(chunk)
            while b"\n" in buffer:
                line, _, tail = buffer.partition(b"\n")
                if len(line) > frame_limit:
                    budget.fail(message="Subprocess record byte budget exhausted")
                buffer = bytearray(tail)
                yield bytes(line).removesuffix(b"\r")
            if len(buffer) > frame_limit:
                budget.fail(message="Subprocess record byte budget exhausted")


def spawn(argv, *, cwd, env):
    try:
        process = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            cwd=cwd, env=env, start_new_session=True, shell=False,
        )
        os.set_blocking(process.stdin.fileno(), False)
        return process
    except OSError:
        raise BrowserExecutionError("execution_error", "Trusted executable could not start") from None


def run_json_command(argv, budget, *, cwd, env):
    process = spawn(argv, cwd=cwd, env=env)
    try:
        lines = list(records(process, budget, frame_limit=262_144, total_limit=262_144))
        if process.wait(timeout=budget.remaining()) != 0 or len(lines) != 1:
            raise BrowserExecutionError("tool_error", "OpenCLI command failed")
        try:
            envelope = json.loads(lines[0])
            if envelope.get("ok") is not True:
                raise ValueError()
            return envelope["data"]
        except (ValueError, KeyError, AttributeError):
            raise BrowserExecutionError("tool_error", "Invalid OpenCLI response") from None
    finally:
        terminate_group(process)
