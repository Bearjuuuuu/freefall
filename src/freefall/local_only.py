"""Opt-in local-only mode: nothing Freefall sends may leave this Mac.

Off unless ``local_only`` is set (config, ``FREEFALL_LOCAL_ONLY``, or
``--local-only``). While it is on, every outbound endpoint has to be a
loopback address, the ChatGPT-plan provider and cloud Live backends are
refused, the brain listens on loopback only and requires a per-install
token, and confirmations stay on. The macOS app transcribes and speaks
on device; this module is the brain-side half of that guarantee.

A ``freefall.toml`` in the working directory cannot turn the mode on or
off (see ``CWD_CONFIG_UNTRUSTED``).
"""

from __future__ import annotations

import hmac
import ipaddress
import os
import secrets
from pathlib import Path
from urllib.parse import urlsplit

from .config import Config, split_spec

# Brain vendors that talk to a cloud service themselves (the Codex CLI).
BLOCKED_VENDORS = frozenset({"chatgpt", "codex"})
# No base URL of their own: they never open a socket.
OFFLINE_VENDORS = frozenset({"fake", "local", "heuristic", "none", "apple"})


class LocalOnlyError(ValueError):
    """A local-only check failed. The message never includes the URL."""


_enabled = False


def enabled() -> bool:
    """True after ``prepare`` (or a session) armed the process."""
    return _enabled


def arm(on: bool) -> None:
    """Process-wide backstop for HTTP helpers that do not see the Config."""
    global _enabled
    _enabled = bool(on)


def is_loopback_host(host: str | None) -> bool:
    """True for localhost, ``*.localhost``, and loopback addresses (127.0.0.0/8, ::1)."""
    if not host:
        return False
    h = host.strip().strip("[]").lower()
    if h == "localhost" or h.endswith(".localhost"):
        return True
    if "%" in h:  # a zone id (fe80::1%lo0) is not a loopback address
        h = h.split("%", 1)[0]
    try:
        return ipaddress.ip_address(h).is_loopback
    except ValueError:
        return False


def require_loopback_url(url: str, what: str) -> None:
    """Raise unless ``url`` points at this Mac. The URL is never echoed."""
    try:
        host = urlsplit(url).hostname
    except ValueError:
        host = None
    if not is_loopback_host(host):
        raise LocalOnlyError(
            f"local-only mode: {what} points at a host that is not this Mac; "
            "only localhost, 127.0.0.1 and ::1 are allowed"
        )


def require_loopback_host(host: str, what: str) -> None:
    if not is_loopback_host(host):
        raise LocalOnlyError(
            f"local-only mode: {what} must listen on a loopback address (127.0.0.1, localhost or ::1), not {host!r}"
        )


def guard(url: str, what: str) -> None:
    """No-op until the process is armed. Then require a loopback URL."""
    if not enabled() or not url:
        return
    require_loopback_url(url, what)


def _endpoint(cfg: Config, vendor: str, what: str) -> None:
    """Require this vendor's base URL to be loopback. Empty means unset."""
    if vendor in OFFLINE_VENDORS:
        return
    if vendor in BLOCKED_VENDORS:
        raise LocalOnlyError(f"local-only mode: {what} uses the Codex CLI, which sends data to OpenAI")
    try:
        url = cfg.base_url(vendor)
    except ValueError as exc:
        raise LocalOnlyError(str(exc)) from None
    if not url:
        raise LocalOnlyError(
            f"local-only mode: {what} has no endpoint on this Mac. Point it at localhost, or pick a local model."
        )
    require_loopback_url(url, what)


def enforce_provider(spec: str, cfg: Config, *, what: str = "the model") -> None:
    if not cfg.local_only:
        return
    vendor, _ = split_spec(spec)
    if vendor in BLOCKED_VENDORS:
        raise LocalOnlyError(f"local-only mode: {what} {spec!r} uses the Codex CLI, which sends data to OpenAI")
    if vendor in OFFLINE_VENDORS:
        return
    _endpoint(cfg, vendor, f"{what} ({spec})")


def enforce_decider(spec: str, cfg: Config) -> None:
    if not cfg.local_only:
        return
    kind, rest = split_spec(spec)
    if kind in OFFLINE_VENDORS:
        return
    if kind == "structured":
        enforce_provider(rest, cfg, what="the safety checker")
        return
    if kind in {"jev", "typesafe"}:
        if rest.startswith("openrouter:"):
            _endpoint(cfg, "openrouter", "the Jev decision endpoint")
            return
        url = ""
        try:
            url = cfg.base_url("typesafe")
        except ValueError as exc:
            raise LocalOnlyError(str(exc)) from None
        require_loopback_url(url or "https://api.typesafe.ai/v1", "the Jev decision endpoint")
        return
    vendor = {"openai-decisions": "openai", "decisions": "openai", "claude": "anthropic", "google": "gemini"}.get(
        kind, kind
    )
    _endpoint(cfg, vendor, "the safety checker")


def enforce_stt(spec: str, cfg: Config) -> None:
    if not cfg.local_only:
        return
    vendor, _ = split_spec(spec)
    if vendor in {"apple", "fake"}:
        return
    from .audio.local_speech import is_local

    if is_local(spec):
        return  # a speech model the brain runs itself; no socket
    _endpoint(cfg, vendor, f"speech-to-text ({spec})")


def enforce_live(spec: str | None, cfg: Config) -> None:
    """Cloud Live backends stay off. ``fake`` remains available for tests."""
    if not cfg.local_only:
        return
    vendor, _ = split_spec(spec or "")
    if vendor == "fake":
        return
    raise LocalOnlyError(
        "local-only mode: cloud Live providers are off. Voice chat runs on this Mac "
        "(on-device speech, a local model, and the Mac voice)."
    )


def prepare(cfg: Config) -> None:
    """Arm the process and refuse a cloud provider, checker, speech service or pointer.

    Live is checked when a session starts it, not here: the saved live provider
    is unused until then, and voice chat does not use it. No-op when the mode is off.
    """
    if not cfg.local_only:
        arm(False)
        return
    arm(True)
    cfg.confirmations = True
    enforce_provider(cfg.provider, cfg)
    enforce_decider(cfg.decider, cfg)
    enforce_stt(cfg.stt, cfg)
    pointer = (cfg.pointer or "").strip().lower()
    if pointer and pointer not in {"off", "none"}:
        from .point import PointerError, pointer_url

        try:
            pointer_url(cfg.pointer, cfg)
        except PointerError as exc:
            raise LocalOnlyError(str(exc)) from None


# ------------------------------------------------------------------ brain token
def token_path() -> Path:
    """``~/.freefall/brain-token``. The app reads this same path."""
    return Path.home() / ".freefall" / "brain-token"


def ensure_token() -> str:
    """Return the brain token, creating it mode 0600 the first time."""
    path = token_path()
    path.parent.mkdir(mode=0o700, exist_ok=True)
    if not path.exists():
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(secrets.token_hex(32))
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    token = path.read_text(encoding="utf-8").strip()
    if not token:
        raise LocalOnlyError("local-only mode: the brain token file is empty")
    return token


def token_ok(presented: str | None) -> bool:
    if not presented:
        return False
    try:
        expected = ensure_token()
    except (OSError, LocalOnlyError):
        return False
    return bool(expected) and hmac.compare_digest(presented.strip(), expected)
