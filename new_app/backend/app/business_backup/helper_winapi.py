"""Small, dependency-free Windows helpers for the restore helper pipe.

Uses only ``ctypes`` (no pywin32) so the helper runs in the shipped
backend virtual environment.  Every function fails closed with a clear
``OSError``/``ValueError`` when a Win32 call does not succeed.
"""

from __future__ import annotations

import ctypes
import os
import struct
import sys
import time
from ctypes import wintypes

IS_WINDOWS = sys.platform == "win32"

GENERIC_READ = 0x80000000
GENERIC_WRITE = 0x40000000
OPEN_EXISTING = 3
FILE_ATTRIBUTE_NORMAL = 0x80
ERROR_FILE_NOT_FOUND = 2
ERROR_PIPE_BUSY = 231
ERROR_PIPE_CONNECTED = 535
ERROR_SEM_TIMEOUT = 121
ERROR_BROKEN_PIPE = 109
ERROR_NO_DATA = 232
ERROR_MORE_DATA = 234

PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
TOKEN_QUERY = 0x8
TokenUser = 1

PIPE_ACCESS_DUPLEX = 0x3
FILE_FLAG_FIRST_PIPE_INSTANCE = 0x00080000
PIPE_TYPE_BYTE = 0x0
PIPE_READMODE_BYTE = 0x0
PIPE_WAIT = 0x0
PIPE_REJECT_REMOTE_CLIENTS = 0x8

MAX_MESSAGE_BYTES = 16 * 1024


if IS_WINDOWS:
    _kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    _advapi32 = ctypes.WinDLL("advapi32", use_last_error=True)

    class SECURITY_ATTRIBUTES(ctypes.Structure):
        _fields_ = [
            ("nLength", wintypes.DWORD),
            ("lpSecurityDescriptor", wintypes.LPVOID),
            ("bInheritHandle", wintypes.BOOL),
        ]

    _kernel32.CreateNamedPipeW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.DWORD,
        ctypes.POINTER(SECURITY_ATTRIBUTES),
    ]
    _kernel32.CreateNamedPipeW.restype = wintypes.HANDLE
    _kernel32.ConnectNamedPipe.argtypes = [wintypes.HANDLE, wintypes.LPVOID]
    _kernel32.ConnectNamedPipe.restype = wintypes.BOOL
    _kernel32.DisconnectNamedPipe.argtypes = [wintypes.HANDLE]
    _kernel32.DisconnectNamedPipe.restype = wintypes.BOOL
    _kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    _kernel32.CloseHandle.restype = wintypes.BOOL
    _kernel32.CreateFileW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    _kernel32.CreateFileW.restype = wintypes.HANDLE
    _kernel32.WaitNamedPipeW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD]
    _kernel32.WaitNamedPipeW.restype = wintypes.BOOL
    _kernel32.ReadFile.argtypes = [
        wintypes.HANDLE,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPVOID,
    ]
    _kernel32.ReadFile.restype = wintypes.BOOL
    _kernel32.WriteFile.argtypes = [
        wintypes.HANDLE,
        wintypes.LPCVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPVOID,
    ]
    _kernel32.WriteFile.restype = wintypes.BOOL
    _kernel32.PeekNamedPipe.argtypes = [
        wintypes.HANDLE,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
    ]
    _kernel32.PeekNamedPipe.restype = wintypes.BOOL
    _kernel32.FlushFileBuffers.argtypes = [wintypes.HANDLE]
    _kernel32.FlushFileBuffers.restype = wintypes.BOOL
    _kernel32.GetNamedPipeClientProcessId.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(wintypes.ULONG),
    ]
    _kernel32.GetNamedPipeClientProcessId.restype = wintypes.BOOL
    _kernel32.GetNamedPipeServerProcessId.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(wintypes.ULONG),
    ]
    _kernel32.GetNamedPipeServerProcessId.restype = wintypes.BOOL
    _kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    _kernel32.OpenProcess.restype = wintypes.HANDLE
    _kernel32.OpenProcessToken.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.HANDLE),
    ]
    _kernel32.OpenProcessToken.restype = wintypes.BOOL
    _kernel32.QueryFullProcessImageNameW.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
    ]
    _kernel32.QueryFullProcessImageNameW.restype = wintypes.BOOL
    _kernel32.LocalFree.argtypes = [wintypes.HLOCAL]
    _kernel32.LocalFree.restype = wintypes.HLOCAL
    _kernel32.GetCurrentThread.argtypes = []
    _kernel32.GetCurrentThread.restype = wintypes.HANDLE
    _kernel32.OpenThreadToken.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        wintypes.BOOL,
        ctypes.POINTER(wintypes.HANDLE),
    ]
    _kernel32.OpenThreadToken.restype = wintypes.BOOL
    _advapi32.ImpersonateNamedPipeClient.argtypes = [wintypes.HANDLE]
    _advapi32.ImpersonateNamedPipeClient.restype = wintypes.BOOL
    _advapi32.RevertToSelf.argtypes = []
    _advapi32.RevertToSelf.restype = wintypes.BOOL

    _advapi32.GetTokenInformation.argtypes = [
        wintypes.HANDLE,
        ctypes.c_int,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
    ]
    _advapi32.GetTokenInformation.restype = wintypes.BOOL
    _advapi32.ConvertSidToStringSidW.argtypes = [
        wintypes.LPVOID,
        ctypes.POINTER(wintypes.LPWSTR),
    ]
    _advapi32.ConvertSidToStringSidW.restype = wintypes.BOOL
    _advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.LPVOID),
        ctypes.POINTER(wintypes.ULONG),
    ]
    _advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW.restype = (
        wintypes.BOOL
    )
    _advapi32.ConvertStringSidToSidW.argtypes = [
        wintypes.LPCWSTR,
        ctypes.POINTER(wintypes.LPVOID),
    ]
    _advapi32.ConvertStringSidToSidW.restype = wintypes.BOOL
    _advapi32.LookupAccountNameW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.LPCWSTR,
        wintypes.LPVOID,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
    ]
    _advapi32.LookupAccountNameW.restype = wintypes.BOOL
    _advapi32.LookupAccountSidW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.LPVOID,
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
    ]
    _advapi32.LookupAccountSidW.restype = wintypes.BOOL


def _require_windows() -> None:
    if not IS_WINDOWS:
        raise OSError("Windows named pipes are unavailable on this platform")


def pipe_path(name: str) -> str:
    return rf"\\.\pipe\{name}"


def _win_error() -> OSError:
    code = ctypes.get_last_error()
    return OSError(code, ctypes.FormatError(code).strip())


def _token_user_sid(token: int) -> str:
    size = wintypes.DWORD(0)
    _advapi32.GetTokenInformation(token, TokenUser, None, 0, ctypes.byref(size))
    if size.value == 0:
        raise _win_error()
    buffer = ctypes.create_string_buffer(size.value)
    if not _advapi32.GetTokenInformation(
        token, TokenUser, buffer, size.value, ctypes.byref(size)
    ):
        raise _win_error()
    sid_pointer = ctypes.cast(buffer, ctypes.POINTER(ctypes.c_void_p)).contents.value
    text = wintypes.LPWSTR()
    if not _advapi32.ConvertSidToStringSidW(sid_pointer, ctypes.byref(text)):
        raise _win_error()
    try:
        return str(text.value)
    finally:
        _kernel32.LocalFree(text)


def process_sid(pid: int) -> str:
    """String SID of the user token owning process ``pid``."""
    _require_windows()
    process = _kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not process:
        raise _win_error()
    try:
        token = wintypes.HANDLE()
        if not _kernel32.OpenProcessToken(process, TOKEN_QUERY, ctypes.byref(token)):
            raise _win_error()
        try:
            return _token_user_sid(token)
        finally:
            _kernel32.CloseHandle(token)
    finally:
        _kernel32.CloseHandle(process)


def _query_process_image(pid: int) -> str:
    process = _kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, False, pid)
    if not process:
        raise _win_error()
    try:
        size = wintypes.DWORD(32768)
        buffer = ctypes.create_unicode_buffer(size.value)
        if not _kernel32.QueryFullProcessImageNameW(
            process, 0, buffer, ctypes.byref(size)
        ):
            raise _win_error()
        return buffer.value
    finally:
        _kernel32.CloseHandle(process)


def process_image(pid: int) -> str:
    """Full executable path of process ``pid``."""
    _require_windows()
    return _query_process_image(pid)


def pipe_client_identity(handle: int, pid: int) -> tuple[str, str]:
    """Kernel identity of the connected pipe client: (SID, full image path).

    The helper service account (LocalService) legitimately cannot open a
    LocalSystem process with its own token.  Impersonating the named-pipe
    client gives the worker thread the caller's restricted token; while
    impersonating, the caller's own process can be opened and queried for
    its image path.  The SID and path still come from the kernel, never
    from client-supplied data.  Impersonation is always reverted before
    the worker returns to service code.
    """
    _require_windows()
    if not _advapi32.ImpersonateNamedPipeClient(handle):
        raise _win_error()
    try:
        token = wintypes.HANDLE()
        if not _kernel32.OpenThreadToken(
            _kernel32.GetCurrentThread(),
            TOKEN_QUERY,
            True,
            ctypes.byref(token),
        ):
            raise _win_error()
        try:
            sid = _token_user_sid(token)
        finally:
            _kernel32.CloseHandle(token)
        image = _query_process_image(pid)
        return sid, image
    finally:
        _advapi32.RevertToSelf()


def account_sid(account: str) -> str:
    """Resolve ``DOMAIN\\name`` (or a literal SID) to a string SID."""
    _require_windows()
    if account.startswith("S-1-"):
        return account
    sid_size = wintypes.DWORD(68)
    sid_buffer = ctypes.create_string_buffer(sid_size.value)
    domain_size = wintypes.DWORD(256)
    domain = ctypes.create_unicode_buffer(domain_size.value)
    sid_type = wintypes.DWORD(0)
    if not _advapi32.LookupAccountNameW(
        None,
        account,
        sid_buffer,
        ctypes.byref(sid_size),
        domain,
        ctypes.byref(domain_size),
        ctypes.byref(sid_type),
    ):
        raise _win_error()
    text = wintypes.LPWSTR()
    if not _advapi32.ConvertSidToStringSidW(sid_buffer, ctypes.byref(text)):
        raise _win_error()
    try:
        return str(text.value)
    finally:
        _kernel32.LocalFree(text)


def _make_sd(sddl: str):
    pointer = wintypes.LPVOID()
    if not _advapi32.ConvertStringSecurityDescriptorToSecurityDescriptorW(
        sddl, 1, ctypes.byref(pointer), None
    ):
        raise _win_error()
    return pointer


def create_pipe_instance(name: str, sddl: str, *, first: bool) -> int:
    """Create one duplex named-pipe instance with an explicit DACL."""
    _require_windows()
    sd = _make_sd(sddl)
    try:
        attributes = SECURITY_ATTRIBUTES()
        attributes.nLength = ctypes.sizeof(SECURITY_ATTRIBUTES)
        attributes.lpSecurityDescriptor = sd
        attributes.bInheritHandle = False
        mode = PIPE_ACCESS_DUPLEX
        if first:
            mode |= FILE_FLAG_FIRST_PIPE_INSTANCE
        handle = _kernel32.CreateNamedPipeW(
            pipe_path(name),
            mode,
            PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS,
            4,
            MAX_MESSAGE_BYTES * 2,
            MAX_MESSAGE_BYTES * 2,
            0,
            ctypes.byref(attributes),
        )
        if handle in (None, wintypes.HANDLE(-1).value, 0xFFFFFFFFFFFFFFFF):
            raise _win_error()
        return int(handle)
    finally:
        _kernel32.LocalFree(sd)


def connect_pipe(handle: int) -> bool:
    """Wait for a client.  Returns False on ERROR_PIPE_CONNECTED."""
    _require_windows()
    ok = _kernel32.ConnectNamedPipe(handle, None)
    if ok:
        return True
    code = ctypes.get_last_error()
    if code == ERROR_PIPE_CONNECTED:
        return True
    raise OSError(code, ctypes.FormatError(code).strip())


def close_handle(handle: int) -> None:
    if IS_WINDOWS and handle:
        try:
            _kernel32.CloseHandle(handle)
        except Exception:
            pass


def flush_pipe(handle: int) -> None:
    """Wait until the client has read everything written to the pipe."""
    if IS_WINDOWS and handle:
        _kernel32.FlushFileBuffers(handle)


def disconnect_pipe(handle: int) -> None:
    if IS_WINDOWS and handle:
        try:
            _kernel32.DisconnectNamedPipe(handle)
        except Exception:
            pass


def open_pipe_client(name: str, timeout_seconds: float) -> int:
    """Open the helper pipe, waiting up to ``timeout_seconds``."""
    _require_windows()
    path = pipe_path(name)
    deadline = time.monotonic() + timeout_seconds
    while True:
        remaining_ms = max(1, int((deadline - time.monotonic()) * 1000))
        if _kernel32.WaitNamedPipeW(path, min(remaining_ms, 250)):
            break
        code = ctypes.get_last_error()
        if code in (ERROR_PIPE_BUSY, ERROR_SEM_TIMEOUT):
            if time.monotonic() >= deadline:
                raise TimeoutError("helper pipe busy")
            continue
        if code == ERROR_FILE_NOT_FOUND:
            if time.monotonic() >= deadline:
                raise FileNotFoundError("helper pipe not available")
            time.sleep(0.05)
            continue
        raise OSError(code, ctypes.FormatError(code).strip())
    handle = _kernel32.CreateFileW(
        path,
        GENERIC_READ | GENERIC_WRITE,
        0,
        None,
        OPEN_EXISTING,
        FILE_ATTRIBUTE_NORMAL,
        None,
    )
    if handle in (None, wintypes.HANDLE(-1).value, 0xFFFFFFFFFFFFFFFF):
        raise _win_error()
    return int(handle)


def server_pid(handle: int) -> int:
    _require_windows()
    pid = wintypes.ULONG(0)
    if not _kernel32.GetNamedPipeServerProcessId(handle, ctypes.byref(pid)):
        raise _win_error()
    return int(pid.value)


def client_pid(handle: int) -> int:
    _require_windows()
    pid = wintypes.ULONG(0)
    if not _kernel32.GetNamedPipeClientProcessId(handle, ctypes.byref(pid)):
        raise _win_error()
    return int(pid.value)


def _write_all(handle: int, data: bytes) -> None:
    offset = 0
    while offset < len(data):
        chunk = data[offset:]
        written = wintypes.DWORD(0)
        if not _kernel32.WriteFile(
            handle, chunk, len(chunk), ctypes.byref(written), None
        ):
            raise _win_error()
        if written.value == 0:
            raise OSError(ERROR_BROKEN_PIPE, "pipe write failed")
        offset += written.value


def _read_exact(handle: int, length: int, deadline: float) -> bytes:
    buffer = bytearray()
    while len(buffer) < length:
        available = wintypes.DWORD(0)
        if not _kernel32.PeekNamedPipe(
            handle, None, 0, None, ctypes.byref(available), None
        ):
            code = ctypes.get_last_error()
            if code in (ERROR_BROKEN_PIPE, ERROR_NO_DATA):
                raise EOFError("pipe closed")
            raise OSError(code, ctypes.FormatError(code).strip())
        if available.value == 0:
            if time.monotonic() >= deadline:
                raise TimeoutError("pipe read timed out")
            time.sleep(0.01)
            continue
        want = min(available.value, length - len(buffer))
        chunk = ctypes.create_string_buffer(want)
        read = wintypes.DWORD(0)
        if not _kernel32.ReadFile(
            handle, chunk, want, ctypes.byref(read), None
        ):
            code = ctypes.get_last_error()
            if code in (ERROR_BROKEN_PIPE, ERROR_NO_DATA):
                raise EOFError("pipe closed")
            raise OSError(code, ctypes.FormatError(code).strip())
        if read.value == 0:
            raise EOFError("pipe closed")
        buffer.extend(chunk.raw[: read.value])
    return bytes(buffer)


def pipe_send(handle: int, payload: bytes) -> None:
    if len(payload) > MAX_MESSAGE_BYTES:
        raise ValueError("helper message too large")
    _write_all(handle, struct.pack(">I", len(payload)) + payload)


def pipe_receive(handle: int, timeout_seconds: float) -> bytes:
    deadline = time.monotonic() + timeout_seconds
    header = _read_exact(handle, 4, deadline)
    (length,) = struct.unpack(">I", header)
    if length <= 0 or length > MAX_MESSAGE_BYTES:
        raise ValueError("invalid helper message length")
    return _read_exact(handle, length, deadline)
