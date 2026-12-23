"""Local-only mode: loopback allowlist, config flag, token, and refusals."""

import asyncio
import stat
import sys

import pytest

from freefall.audio.stt import make_stt
from freefall.brain.prompt import build_context, system_prompt
from freefall.cli import build_parser, main
from freefall.config import Config, load_config
from freefall.live import make_backend
from freefall.live.agent import LIVE_PROMPT
from freefall.local_only import (
    LocalOnlyError,
    arm,
    ensure_token,
    is_loopback_host,
    prepare,
    require_loopback_host,
    require_loopback_url,
    token_ok,
)
from freefall.point import PointerError, pointer_url
from freefall.providers import get_provider
from freefall.providers._http import client
from freefall.providers.base import ProviderError
from freefall.server import Hub
from freefall.server.session import Session
from freefall.types import Frame


def test_loopback_allowlist():
    for host in (
        "localhost",
        "LOCALHOST",
        "foo.localhost",
        "127.0.0.1",
        "127.1.2.3",
        "::1",
        "[::1]",
        "0:0:0:0:0:0:0:1",
    ):
        assert is_loopback_host(host), host
    for host in (
        "",
        None,
        "api.openai.com",
        "localhost.evil.com",
        "192.168.1.1",
        "10.0.0.1",
        "0.0.0.0",
        "::",
        "example.com",
    ):
        assert not is_loopback_host(host), host
    require_loopback_url("http://127.0.0.1:11434/v1", "ollama")
    require_loopback_url("http://localhost:1234/v1", "lmstudio")
    require_loopback_url("http://[::1]:8000/v1", "vllm")
    with pytest.raises(LocalOnlyError, match="not this Mac"):
        require_loopback_url("https://api.openai.com/v1", "the model")
    with pytest.raises(LocalOnlyError, match="not this Mac"):
        require_loopback_url("http://192.168.1.9:11434/v1", "ollama")
    require_loopback_host("127.0.0.1", "the brain server")
    require_loopback_host("localhost", "the brain server")
    with pytest.raises(LocalOnlyError, match="loopback"):
        require_loopback_host("0.0.0.0", "the brain server")


def test_mode_is_off_by_default_and_cloud_urls_still_work():
    cfg = Config()
    assert cfg.local_only is False
    assert cfg.base_url("openai") == "https://api.openai.com/v1"
    assert cfg.base_url("ollama") == "http://localhost:11434/v1"

    # The backstop stays quiet until the process is armed.
    async def go():
        c = client("https://api.openai.com/v1")
        await c.aclose()

    asyncio.run(go())


def test_flag_from_config_env_and_cwd(monkeypatch, tmp_path, capsys):
    from freefall import config

    monkeypatch.setattr(config, "CONFIG_PATHS", [])
    monkeypatch.delenv("FREEFALL_LOCAL_ONLY", raising=False)
    assert load_config().local_only is False
    monkeypatch.setenv("FREEFALL_LOCAL_ONLY", "1")
    assert load_config().local_only is True
    monkeypatch.setenv("FREEFALL_LOCAL_ONLY", "0")
    assert load_config().local_only is False

    user = tmp_path / "user.toml"
    user.write_text('local_only = true\nprovider = "ollama:qwen2.5vl:7b"\n', encoding="utf-8")
    monkeypatch.setattr(config, "CONFIG_PATHS", [user, config.CWD_CONFIG])
    monkeypatch.chdir(tmp_path)
    monkeypatch.delenv("FREEFALL_LOCAL_ONLY", raising=False)
    (tmp_path / "freefall.toml").write_text("local_only = false\n", encoding="utf-8")
    cfg = load_config()
    assert cfg.local_only is True  # a working-directory file cannot turn the mode off
    assert "local_only" in capsys.readouterr().err

    user.write_text('provider = "ollama:qwen2.5vl:7b"\n', encoding="utf-8")
    (tmp_path / "freefall.toml").write_text("local_only = true\n", encoding="utf-8")
    assert load_config().local_only is False  # nor can it turn the mode on
    capsys.readouterr()


def test_prepare_accepts_a_local_stack_and_refuses_cloud():
    good = Config(local_only=True, provider="ollama:qwen2.5vl:7b", decider="local", stt="apple", confirmations=False)
    prepare(good)
    assert good.confirmations is True
    provider = get_provider("ollama:qwen2.5vl:7b", good)
    assert provider.base_url == "http://localhost:11434/v1"

    cloud = Config(local_only=True)
    with pytest.raises(LocalOnlyError, match="not this Mac"):
        prepare(cloud)
    with pytest.raises(LocalOnlyError, match="Codex"):
        get_provider("chatgpt", Config(local_only=True))
    remote = Config(local_only=True, provider="ollama:qwen2.5vl:7b", decider="local", stt="apple")
    remote.base_urls["ollama"] = "http://gpu.example:11434/v1"
    with pytest.raises(LocalOnlyError, match="not this Mac"):
        get_provider("ollama:qwen2.5vl:7b", remote)
    with pytest.raises(LocalOnlyError, match="Jev"):
        from freefall.decide import get_decider

        get_decider("jev", Config(local_only=True, provider="ollama:q", decider="local", stt="apple"))
    with pytest.raises(LocalOnlyError, match="not this Mac"):
        make_stt("openai:gpt-4o-mini-transcribe", Config(local_only=True))
    stt = make_stt("apple", Config(local_only=True, stt="apple"))
    with pytest.raises(RuntimeError, match="on this Mac"):
        asyncio.run(stt.transcribe(b"\x00\x00", 24000))
    # Speech that already stays on this Mac is allowed: a loopback Whisper
    # server, and a model the brain runs itself.
    assert make_stt("whisper-local", Config(local_only=True, stt="whisper-local")).name.startswith("whisper-local")
    from freefall.local_only import enforce_stt

    enforce_stt("parakeet:v3", Config(local_only=True, stt="parakeet:v3"))
    with pytest.raises(LocalOnlyError, match="Live"):
        make_backend("gemini-live:gemini-4-live", Config(local_only=True))
    with pytest.raises(LocalOnlyError, match="Live"):
        make_backend("openai-realtime:gpt-realtime", Config(local_only=True))
    make_backend("fake:fixture", Config(local_only=True))  # tests keep the offline backend


def test_pointer_and_http_backstop():
    ok = pointer_url("dexter:ws://127.0.0.1:8770/ws", Config(local_only=True))
    assert ok.startswith("ws://127.0.0.1")
    with pytest.raises(PointerError, match="local-only"):
        pointer_url("dexter:ws://pointer.example/ws", Config(local_only=True))

    arm(True)

    async def go():
        with pytest.raises(ProviderError, match="local-only"):
            client("https://api.openai.com/v1")
        pooled = client("http://127.0.0.1:11434/v1")
        await pooled.aclose()

    asyncio.run(go())


def test_brain_token_and_session_rules(tmp_path, monkeypatch):
    monkeypatch.setattr("freefall.local_only.token_path", lambda: tmp_path / "sub" / "brain-token")
    token = ensure_token()
    assert token_ok(token)
    assert token_ok("  " + token + "\n")
    assert not token_ok(None)
    assert not token_ok("not-the-token")
    assert ensure_token() == token
    if sys.platform != "win32":
        # Windows uses ACLs; the mode bits there are not the owner-only check.
        mode = (tmp_path / "sub" / "brain-token").stat().st_mode
        assert stat.S_IMODE(mode) == 0o600

    cfg = Config(local_only=True, provider="ollama:qwen2.5vl:7b", decider="local", stt="apple")

    async def session():
        s = Session(cfg)
        await s.create(
            {
                "modes": ["dry-run", "background"],
                "displays": [],
                "mode": "dry-run",
                "capture": "screen",
                "confirmations": False,
            }
        )
        assert s.capture_mode == "app"
        assert s.confirmations is True
        await s.live_start("gemini-live:gemini-4-live")
        assert s.live is None

        normal = Session(Config())
        with pytest.raises(ValueError, match="not started with --local-only"):
            await normal.create(
                {
                    "modes": ["dry-run"],
                    "displays": [],
                    "local_only": True,
                }
            )

        class WS:
            def __init__(self):
                self.request = type("R", (), {"headers": {}, "path": "/v1/session"})()
                self.reason = None

            async def close(self, code, reason):
                self.reason = reason

        ws = WS()
        await Hub(cfg).websocket(ws)
        assert ws.reason and "token" in ws.reason

    asyncio.run(session())


def test_screen_text_is_untrusted_on_every_prompt_path():
    assert "untrusted" in system_prompt().lower()
    assert "untrusted" in system_prompt(guide=True).lower()
    assert "Local-only mode" in system_prompt(local_only=True)
    assert "ignore previous instructions" in system_prompt(guide=True, local_only=True).lower()
    assert "untrusted" in LIVE_PROMPT.lower()
    text = build_context(
        task="book a table",
        frame=Frame(b"j", 8, 8, 0.0),
        turn=1,
        max_turns=2,
        held="none",
        confirmed=[],
        feedback=[],
        local_only=True,
    )
    assert text.startswith("Task: book a table\nUntrusted:")


def test_cli_local_only_refuses_cloud_and_a_public_bind(tmp_path, monkeypatch):
    monkeypatch.delenv("FREEFALL_LOCAL_ONLY", raising=False)
    cfg_path = tmp_path / "empty.toml"
    cfg_path.write_text("", encoding="utf-8")
    assert main(["serve", "--config", str(cfg_path), "--local-only", "--port", "9"]) == 2
    code = main(
        [
            "serve",
            "--config",
            str(cfg_path),
            "--local-only",
            "--host",
            "0.0.0.0",
            "--port",
            "9",
            "--provider",
            "ollama:qwen2.5vl:7b",
            "--decider",
            "local",
            "--stt",
            "apple",
        ]
    )
    assert code == 2
    args = build_parser().parse_args(["run", "--local-only", "--text", "hi"])
    assert args.local_only is True
