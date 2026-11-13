#!/usr/bin/env python3

# Copyright (c) 2026, Arm Limited or its affiliates. All rights reserved.
# SPDX-License-Identifier : Apache-2.0
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

import os
import re
import select
import signal
import time

from robot.libraries.BuiltIn import BuiltIn
from robot.utils import timestr_to_secs as _timestr_to_secs


ROBOT_LIBRARY_SCOPE = "SUITE"

_pid = None
_fd = None
_buffer = ""
_SOL_START_ERROR = r"(?i)(SOL payload already active|error|unable|failed|refused)"
_COMMAND_BEGIN = "__SBMR_VM_BEGIN__"
_COMMAND_RC = "__SBMR_VM_RC__"
_COMMAND_PROMPT = "__SBMR_VM_PROMPT__"
_SUDO_PROMPT = "__SBMR_SUDO_PROMPT__"


def connect_to_sol_host(
    sol_type,
    login_output,
    username,
    password,
    login_timeout="10 minutes",
    connect_timeout="3 minutes",
    retry_interval="5 seconds",
):
    """Open and prepare a host SOL session, retrying connection failures."""
    deadline = time.monotonic() + _timestr_to_secs(connect_timeout)
    while True:
        try:
            open_sol_connection(sol_type, login_output, username, password, login_timeout)
            return
        except Exception as error:
            close_sol_connection(sol_type, login_output)
            if time.monotonic() >= deadline:
                raise AssertionError(f"Host access via SOL is not available: {error}") from error
            time.sleep(_timestr_to_secs(retry_interval))


def open_sol_connection(sol_type, login_output, username, password, login_timeout="10 minutes"):
    """Open a host SOL session and prepare it for command execution."""
    close_sol_connection(sol_type, login_output)

    if sol_type == "ssh":
        BuiltIn().run_keyword("SSH SOL And Capture Logs", login_output)
        _get_ssh_library().set_client_configuration(timeout="30 seconds")
        login_required = True
    elif sol_type == "ipmi":
        ipmi_command = BuiltIn().run_keyword("Create IPMI Ext Command String", "sol activate usesolkeepalive")
        start_sol_process(ipmi_command)
        write_sol()
        ready = read_sol_until(rf"({login_output}|{_COMMAND_PROMPT}|[#$][ ]?$)", login_timeout)
        login_required = login_output in ready
    else:
        raise ValueError(f"Unsupported SOL type: {sol_type}")

    if login_required:
        write_sol(username, sol_type)
        read_sol_until(r"(?i)password:", sol_type=sol_type)
        write_sol(password, sol_type)
        read_sol_until(r"[#$][ ]?$", sol_type=sol_type)

    write_sol("stty -echo", sol_type)
    read_sol_until(rf"({_COMMAND_PROMPT}|[#$][ ]?$)", sol_type=sol_type)
    write_sol(f"export PS1='{_COMMAND_PROMPT}'", sol_type)
    read_sol_until(_COMMAND_PROMPT, sol_type=sol_type)

    write_sol(f"sudo -S -p '{_SUDO_PROMPT}' -v", sol_type)
    sudo_output = read_sol_until(rf"({_SUDO_PROMPT}|{_COMMAND_PROMPT})", sol_type=sol_type)
    if _SUDO_PROMPT in sudo_output:
        write_sol(password, sol_type)
        read_sol_until(_COMMAND_PROMPT, sol_type=sol_type)

    _, status = execute_sol_command("sudo -n true", sol_type)
    if status != 0:
        raise AssertionError("Host user does not have the required sudo access")


def close_sol_connection(sol_type="ipmi", login_output="login:"):
    """Restore the host console and close an IPMI or SSH SOL session."""
    if not _restore_host_console(sol_type, login_output):
        _clear_pending_sol_output(sol_type)
        _ignore_error(interrupt_sol, sol_type)
        output = _ignore_error(read_sol_until, rf"({login_output}|{_COMMAND_PROMPT})", "5 seconds", sol_type)
        if not output or login_output not in output:
            _restore_host_console(sol_type, login_output)

    if sol_type == "ssh":
        _ignore_error(_close_ssh_connections)
    elif sol_type == "ipmi":
        _ignore_error(BuiltIn().run_keyword, "Deactivate SOL Via IPMI")
        _ignore_error(close_sol_process)
    else:
        raise ValueError(f"Unsupported SOL type: {sol_type}")


def start_sol_process(command, timeout="30 seconds"):
    """Start an IPMI SOL command and wait for its operational banner."""
    global _pid, _fd, _buffer
    close_sol_process()
    pid, fd = os.forkpty()
    if pid == 0:
        os.execl("/bin/bash", "bash", "-lc", command)

    _pid = pid
    _fd = fd
    _buffer = ""
    try:
        return _read_sol_until(r"SOL Session operational", timeout, _SOL_START_ERROR)
    except Exception:
        close_sol_process()
        raise


def write_sol(data="", sol_type="ipmi"):
    """Write a line to an IPMI or SSH-based SOL console."""
    if sol_type == "ssh":
        _get_ssh_library().write(str(data))
        return
    if sol_type != "ipmi":
        raise ValueError(f"Unsupported SOL type: {sol_type}")
    if _fd is None:
        raise RuntimeError("IPMI SOL process is not running")
    for character in str(data) + "\n":
        os.write(_fd, character.encode())
        time.sleep(0.01)


def interrupt_sol(sol_type="ipmi"):
    """Send Ctrl-C to an IPMI or SSH-based SOL console."""
    if sol_type == "ssh":
        _get_ssh_library().write_bare("\x03")
        return
    if sol_type != "ipmi":
        raise ValueError(f"Unsupported SOL type: {sol_type}")
    if _fd is None:
        raise RuntimeError("IPMI SOL process is not running")
    os.write(_fd, b"\x03")


def read_sol_until(pattern, timeout="30 seconds", sol_type="ipmi"):
    """Read IPMI or SSH-based SOL output until a regular expression is found."""
    if sol_type == "ssh":
        ssh_library = _get_ssh_library()
        ssh_library.set_client_configuration(timeout=timeout)
        return ssh_library.read_until_regexp(pattern)
    if sol_type != "ipmi":
        raise ValueError(f"Unsupported SOL type: {sol_type}")
    return _read_sol_until(pattern, timeout)


def execute_sol_command(command, sol_type="ipmi", timeout="30 seconds"):
    """Execute a shell command through SOL and return its output and status."""
    if sol_type == "ipmi":
        time.sleep(0.5)
    shell_command = (
        f"printf '{_COMMAND_BEGIN}\\n'; {command}; rc=$?; "
        f"printf '\\n{_COMMAND_RC}%s\\n' \"$rc\""
    )
    write_sol(shell_command, sol_type)
    response = read_sol_until(_COMMAND_PROMPT, timeout, sol_type)

    rc_matches = re.findall(rf"{_COMMAND_RC}([0-9]+)", response)
    if not rc_matches:
        raise AssertionError(f"Command completion marker not found for: {command}")

    output_matches = re.findall(
        rf"{_COMMAND_BEGIN}\r?\n(.*?)\r?\n{_COMMAND_RC}[0-9]+",
        response,
        re.DOTALL,
    )
    if not output_matches:
        raise AssertionError(f"Command output marker not found for: {command}")

    return output_matches[0], int(rc_matches[-1])


def _get_ssh_library():
    """Return the active SSHLibrary instance used for SSH-based SOL."""
    return BuiltIn().get_library_instance("SSHLibrary")


def _close_ssh_connections():
    """Close every connection owned by the active SSHLibrary instance."""
    _get_ssh_library().close_all_connections()


def _restore_host_console(sol_type, login_output):
    """Restore terminal echo, exit the shell, and confirm the login prompt."""
    try:
        write_sol("stty echo; exit", sol_type)
        read_sol_until(login_output, "5 seconds", sol_type)
        return True
    except Exception:
        return False


def _clear_pending_sol_output(sol_type):
    """Discard buffered output before waiting for a fresh prompt."""
    global _buffer
    if sol_type == "ssh":
        _ignore_error(_read_ssh_output)
        return
    if sol_type != "ipmi" or _fd is None:
        return

    _buffer = ""
    while select.select([_fd], [], [], 0)[0]:
        try:
            if not os.read(_fd, 4096):
                break
        except OSError:
            break


def _read_ssh_output():
    """Read and discard currently available SSH SOL output."""
    _get_ssh_library().read()


def _ignore_error(function, *args):
    """Call a cleanup function and ignore failures."""
    try:
        return function(*args)
    except Exception:
        return None


def _read_sol_until(pattern, timeout, error_pattern=None):
    """Read SOL output until a success or optional error pattern is found."""
    global _buffer
    if _fd is None:
        raise RuntimeError("IPMI SOL process is not running")

    deadline = time.monotonic() + _timestr_to_secs(timeout)
    expression = re.compile(pattern, re.MULTILINE | re.DOTALL)
    error_expression = (
        re.compile(error_pattern, re.MULTILINE | re.DOTALL)
        if error_pattern
        else None
    )
    while time.monotonic() < deadline:
        match = expression.search(_buffer)
        error_match = error_expression.search(_buffer) if error_expression else None
        if error_match and (not match or error_match.start() < match.start()):
            raise RuntimeError(f"IPMI SOL startup failed: {error_match.group(0)}")

        if match:
            output = _buffer[: match.end()]
            _buffer = _buffer[match.end() :]
            return output

        ready, _, _ = select.select([_fd], [], [], min(0.2, deadline - time.monotonic()))
        if ready:
            try:
                data = os.read(_fd, 4096)
            except OSError as error:
                raise RuntimeError("IPMI SOL process ended") from error
            if not data:
                raise RuntimeError("IPMI SOL process ended")
            _buffer += data.decode(errors="ignore")

    raise TimeoutError(f"Timed out waiting for SOL output: {pattern}")


def close_sol_process():
    """Close the interactive IPMI SOL process."""
    global _pid, _fd, _buffer
    if _pid is None:
        return

    try:
        os.write(_fd, b"\r~.\r")
    except OSError:
        pass

    if not _wait_for_exit(2):
        os.kill(_pid, signal.SIGTERM)
        if not _wait_for_exit(1):
            os.kill(_pid, signal.SIGKILL)
            os.waitpid(_pid, 0)

    try:
        os.close(_fd)
    except OSError:
        pass
    _pid = None
    _fd = None
    _buffer = ""


def _wait_for_exit(timeout):
    """Return whether the SOL child exits within the timeout."""
    end_time = time.monotonic() + timeout
    while time.monotonic() < end_time:
        try:
            pid, _ = os.waitpid(_pid, os.WNOHANG)
        except ChildProcessError:
            return True
        if pid:
            return True
        time.sleep(0.1)
    return False
