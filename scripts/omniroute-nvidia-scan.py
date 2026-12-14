#!/usr/bin/env python3
"""
omniroute-nvidia-scan.py — token-free NVIDIA Build / OmniRoute qualifying-model scanner.

What it does (no LLM involvement, deterministic):
  1. Decrypts the local OmniRoute NVIDIA Build credential from the on-disk
     SQLite store (/config/.omniroute/storage.sqlite, field-encrypted with
     STORAGE_ENCRYPTION_KEY from /config/.omniroute/.env). The key is never
     printed; only its shape (nvapi- prefix, length) is reported.
  2. Fetches the NVIDIA Build model list from
     https://integrate.api.nvidia.com/v1/models (authenticated).
  3. Cross-checks the live build.nvidia.com model catalog: fetches the
     paginated /models list pages and, for API-listed models present on the
     website, the detail-page specs embedded in the page payload
     (contextLength, inputModalities).
  4. Fetches OmniRoute's own model list (default http://localhost:20128/v1/models).
  5. Filters to models with context_length > 262144 (256k) AND image input
     support.
  6. Optionally smoke-tests each qualifying model with ONE tiny completion
     request through OmniRoute (default on; --no-smoke disables).
  7. Writes a JSON file + a markdown table report.

Exit code: 0 = healthy. Non-zero if any qualifying model is broken, or any
source (NVIDIA API / website / OmniRoute models / credential store) is
unreachable. Suitable as a cron/CI gate.

Usage:
  scripts/omniroute-nvidia-scan.py [--out-json PATH] [--out-md PATH]
      [--no-smoke] [--quiet] [--omniroute-base URL] [--data-dir PATH]
      [--website-pages N] [--timeout SECONDS]

Env overrides: OMNIROUTE_NVIDIA_SCAN_JSON, OMNIROUTE_NVIDIA_SCAN_MD,
OMNIROUTE_BASE_URL, OMNIROUTE_DATA_DIR.

Progress: stage lines (and, on a tty, an animated dot heartbeat while a
slow fetch is in flight) go to stderr, so stdout/files stay parseable.
Pass --quiet to suppress progress.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sqlite3
import sys
import threading
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from datetime import datetime, timezone
from pathlib import Path

STATIC_SALT = b"omniroute-field-encryption-v1"
CONTEXT_THRESHOLD = 262144  # strictly greater than 256k tokens
NVIDIA_API_BASE = "https://integrate.api.nvidia.com"
NVIDIA_WEB_BASE = "https://build.nvidia.com"
USER_AGENT = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36"
)
PNG_1X1_B64 = (
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk"
    "YAAAAAYAAjCB0C8AAAAASUVORK5CYII="
)


def now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


_QUIET = False


def log_progress(msg: str) -> None:
    """Stage line to stderr (stdout stays parseable); suppressed by --quiet."""
    if not _QUIET:
        print(msg, file=sys.stderr, flush=True)


@contextmanager
def heartbeat(label: str):
    """Print '<label>…' then, on a tty only, dots while the block runs.

    Off-tty this is a single plain stage line (no log spam); the caller
    follows it with a completion line via log_progress().
    """
    if _QUIET:
        yield
        return
    is_tty = sys.stderr.isatty()
    sys.stderr.write(f"{label}\u2026")
    sys.stderr.flush()
    stop = threading.Event()
    thread = None
    if is_tty:
        def _pulse() -> None:
            while not stop.wait(0.4):
                sys.stderr.write(".")
                sys.stderr.flush()
        thread = threading.Thread(target=_pulse, daemon=True)
        thread.start()
    try:
        yield
    finally:
        stop.set()
        if thread is not None:
            thread.join(timeout=1)
        sys.stderr.write("\n")
        sys.stderr.flush()


def redact_shape(key: str) -> dict:
    return {
        "prefix": "nvapi-" if key.startswith("nvapi-") else key[:6] + "…",
        "length": len(key),
        "redacted": f"nvapi-…(len {len(key)})" if key.startswith("nvapi-") else "…(len %d)" % len(key),
    }


def read_env_value(path: Path, name: str) -> str | None:
    """Parse KEY=value from a .env file (mirrors OmniRoute's reader)."""
    if not path.is_file():
        return None
    for raw in path.read_text(errors="replace").splitlines():
        line = raw.strip()
        if line.startswith(name + "="):
            val = line.split("=", 1)[1].strip()
            m = re.match(r"^(['\"])(.*)\1\s*(?:#.*)?$", val)
            if m:
                return m.group(2)
            idx = val.find(" #")
            if idx >= 0:
                val = val[:idx].strip()
            return val
    return None


def derive_key(secret: str, salt: bytes) -> bytes:
    return hashlib.scrypt(secret.encode(), salt=salt, n=16384, r=8, p=1, dklen=32)


def decrypt_field(val: str, keys: list[bytes]) -> str | None:
    if not val.startswith("enc:v1:"):
        return val
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM

    parts = val[len("enc:v1:"):].split(":")
    if len(parts) != 3:
        return None
    try:
        iv = bytes.fromhex(parts[0])
        ct = bytes.fromhex(parts[1])
        tag = bytes.fromhex(parts[2])
    except ValueError:
        return None
    for key in keys:
        try:
            return AESGCM(key).decrypt(iv, ct + tag, None).decode("utf-8")
        except Exception:
            continue
    return None


def locate_nvidia_key(data_dir: Path) -> dict:
    """Return {'ok': bool, 'shape': {...}, 'connections': [...], 'error': str}."""
    db_path = data_dir / "storage.sqlite"
    env_path = data_dir / ".env"
    result: dict = {
        "ok": False,
        "shape": None,
        "connections": [],
        "key": None,
        "db": str(db_path),
        "env": str(env_path),
        "error": "",
    }
    if not db_path.is_file():
        result["error"] = f"credential store not found: {db_path}"
        return result
    secret = read_env_value(env_path, "STORAGE_ENCRYPTION_KEY") or os.environ.get(
        "STORAGE_ENCRYPTION_KEY"
    )
    if not secret:
        result["error"] = f"STORAGE_ENCRYPTION_KEY not set (checked {env_path} and environment)"
        return result
    keys = [
        derive_key(secret, STATIC_SALT),
        derive_key(secret, hashlib.sha256(secret.encode()).digest()[:16]),
    ]
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
        rows = conn.execute(
            "SELECT id, name, api_key FROM provider_connections WHERE provider='nvidia'"
        ).fetchall()
        conn.close()
    except Exception as e:  # noqa: BLE001
        result["error"] = f"database read failed: {e}"
        return result
    decrypted = []
    for _cid, name, enc in rows:
        if not enc:
            continue
        pt = decrypt_field(enc, keys)
        if pt:
            decrypted.append((name, pt))
    if not decrypted:
        result["error"] = "no decryptable NVIDIA api_key rows found"
        return result
    result["ok"] = True
    result["key"] = decrypted[0][1]
    result["shape"] = redact_shape(decrypted[0][1])
    result["connections"] = [
        {"name": name, **redact_shape(k)} for name, k in decrypted
    ]
    return result


def http_get(url: str, headers: dict | None = None, timeout: int = 60):
    req = urllib.request.Request(
        url,
        headers={"Accept": "application/json", "User-Agent": USER_AGENT, **(headers or {})},
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.read().decode("utf-8", "replace")


def fetch_nvidia_api(key: str, timeout: int):
    raw = http_get(
        f"{NVIDIA_API_BASE}/v1/models",
        headers={"Authorization": f"Bearer {key}"},
        timeout=timeout,
    )
    d = json.loads(raw)
    return d.get("data", [])


def slug_canon(href: str) -> str:
    s = href.strip().lstrip("/")
    return s.replace("_", ".")


def slug_key(s: str) -> str:
    """Loose key for matching API ids to website slugs (dot/dash tolerant)."""
    return re.sub(r"[._-]+", "-", s.strip().lstrip("/")).lower()


HREF_RE = re.compile(r'href="/([a-z0-9_.-]+/[a-z0-9_.-]+)"', re.I)
SKIP_PREFIXES = ("models", "explore", "blueprints", "playbooks", "gpus", "agentic-tools")


def fetch_website_catalog(timeout: int, pages: int) -> dict:
    hrefs: set[str] = set()
    errors: list[str] = []
    for pg in range(1, pages + 1):
        url = f"{NVIDIA_WEB_BASE}/models" if pg == 1 else f"{NVIDIA_WEB_BASE}/models?page={pg}"
        try:
            html = http_get(url, headers={"Accept": "text/html"}, timeout=timeout)
        except Exception as e:  # noqa: BLE001
            errors.append(f"page {pg}: {type(e).__name__}: {e}")
            continue
        for m in HREF_RE.finditer(html):
            path = m.group(1)
            if path.split("/")[0] in SKIP_PREFIXES:
                continue
            hrefs.add("/" + path)
    return {"ok": not errors, "hrefs": sorted(hrefs), "errors": errors}


SPEC_CTX_RE = re.compile(r'"contextLength"\s*:\s*(\d+)')
SPEC_MOD_RE = re.compile(r'"inputModalities"\s*:\s*\[([^\]]*)\]')
TITLE_RE = re.compile(r"<title>([^<]+)</title>")


def fetch_website_specs(slug: str, timeout: int) -> dict:
    """Fetch one detail page and parse embedded specs. Returns dict or {'error': ...}."""
    url = f"{NVIDIA_WEB_BASE}/{slug}"
    try:
        html = http_get(url, headers={"Accept": "text/html"}, timeout=timeout)
    except Exception as e:  # noqa: BLE001
        return {"error": f"{type(e).__name__}: {e}"}
    demoted = html.replace('\\"', '"')
    ctx_m = SPEC_CTX_RE.search(demoted)
    mod_m = SPEC_MOD_RE.search(demoted)
    title_m = TITLE_RE.search(html)
    mods = []
    if mod_m:
        mods = [x.strip().strip('"') for x in mod_m.group(1).split(",") if x.strip()]
    return {
        "present": True,
        "title": title_m.group(1) if title_m else "",
        "context_length": int(ctx_m.group(1)) if ctx_m else None,
        "input_modalities": mods,
    }


def fetch_omniroute_models(base: str, timeout: int) -> list:
    raw = http_get(f"{base.rstrip('/')}/v1/models", timeout=timeout)
    return json.loads(raw).get("data", [])


def slug_variants(model_id: str) -> list[str]:
    """Candidate OmniRoute root ids for a Build model id."""
    out = [model_id]
    base = model_id.split("/", 1)[-1] if "/" in model_id else model_id
    if base not in out:
        out.append(base)
    dashed = model_id.replace(".", "-")
    if dashed not in out:
        out.append(dashed)
    return out


def smoke_test_once(base: str, model_id: str, timeout: int) -> dict:
    body = json.dumps(
        {
            "model": model_id,
            "messages": [{"role": "user", "content": "hi"}],
            "max_tokens": 3,
            "temperature": 0.0,
        }
    ).encode()
    req = urllib.request.Request(
        f"{base.rstrip('/')}/v1/chat/completions",
        data=body,
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as r:
        d = json.loads(r.read().decode())
        msg = {}
        try:
            msg = d["choices"][0]["message"]
        except Exception:
            pass
        content = msg.get("content")
        return {
            "verdict": "working",
            "status": r.status,
            "error": "",
            "note": "upstream returned HTTP 200 (reasoning models may leave content null at tiny budgets)"
            if content is None
            else f"content: {str(content)[:120]!r}",
        }


def smoke_test(base: str, model_id: str, timeout: int) -> dict:
    """One tiny request; retry once on timeout (upstream latency is flaky)."""
    last_exc: Exception | None = None
    for attempt in (1, 2):
        try:
            return smoke_test_once(base, model_id, timeout)
        except urllib.error.HTTPError as e:
            return {
                "verdict": "broken",
                "status": e.code,
                "error": e.read().decode("utf-8", "replace")[:350],
                "note": "",
            }
        except Exception as e:  # noqa: BLE001
            last_exc = e
            if attempt == 1:
                continue
    return {
        "verdict": "blocked",
        "status": None,
        "error": f"{type(last_exc).__name__}: {last_exc} (after 2 attempts)"[:350],
        "note": "",
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out-json", default=os.environ.get("OMNIROUTE_NVIDIA_SCAN_JSON", "data/omniroute-nvidia-scan.json"))
    ap.add_argument("--out-md", default=os.environ.get("OMNIROUTE_NVIDIA_SCAN_MD", "data/omniroute-nvidia-scan.md"))
    ap.add_argument("--no-smoke", action="store_true", help="skip live smoke tests")
    ap.add_argument("--quiet", action="store_true", help="suppress progress output on stderr")
    ap.add_argument("--omniroute-base", default=os.environ.get("OMNIROUTE_BASE_URL", "http://localhost:20128"))
    ap.add_argument("--data-dir", default=os.environ.get("OMNIROUTE_DATA_DIR", str(Path.home() / ".omniroute")))
    ap.add_argument("--website-pages", type=int, default=4)
    ap.add_argument("--timeout", type=int, default=120)
    args = ap.parse_args()
    global _QUIET
    _QUIET = bool(args.quiet)

    checked_at = now_iso()
    log_progress("scanning\u2026")
    sources: dict = {}
    failures: list[str] = []

    # (a) credential
    with heartbeat("locating NVIDIA credential"):
        cred = locate_nvidia_key(Path(args.data_dir).expanduser())
    log_progress(f"credential: {'ok' if cred['ok'] else 'FAILED'} (shape only, never printed)")
    sources["credential"] = {
        "ok": cred["ok"],
        "db": cred["db"],
        "env": cred["env"],
        "shape": cred["shape"],
        "connections": cred["connections"],
        "error": cred["error"],
    }
    if not cred["ok"]:
        failures.append(f"credential: {cred['error']}")
    key = cred.get("key") or ""

    # (b1) NVIDIA API
    api_models: list = []
    api_detail: dict = {}
    if key:
        try:
            with heartbeat("fetching NVIDIA API models"):
                api_models = fetch_nvidia_api(key, args.timeout)
            log_progress(f"fetched {len(api_models)} NVIDIA API models")
            api_detail = {m.get("id"): m for m in api_models if m.get("id")}
            sources["nvidia_api"] = {"ok": True, "count": len(api_models), "error": ""}
        except Exception as e:  # noqa: BLE001
            sources["nvidia_api"] = {"ok": False, "count": 0, "error": f"{type(e).__name__}: {e}"}
            failures.append(f"nvidia_api: {sources['nvidia_api']['error']}")
    else:
        sources["nvidia_api"] = {"ok": False, "count": 0, "error": "no credential"}
        failures.append("nvidia_api: no credential")

    # (b2) website catalog
    with heartbeat(f"fetching build.nvidia.com catalog ({args.website_pages} page(s))"):
        web = fetch_website_catalog(args.timeout, args.website_pages)
    log_progress(f"fetched {len(web['hrefs'])} website catalog hrefs")
    web_hrefs_canon = {slug_key(h): h.lstrip("/") for h in web["hrefs"]}
    sources["website"] = {
        "ok": web["ok"],
        "count": len(web["hrefs"]),
        "errors": web["errors"],
        "pages": args.website_pages,
    }
    if not web["ok"]:
        failures.append(f"website: {'; '.join(web['errors'])[:300]}")

    # (c) OmniRoute models
    omni_models: list = []
    try:
        with heartbeat("fetching OmniRoute models"):
            omni_models = fetch_omniroute_models(args.omniroute_base, args.timeout)
        log_progress(f"fetched {len(omni_models)} OmniRoute models")
        sources["omniroute"] = {"ok": True, "count": len(omni_models), "error": ""}
    except Exception as e:  # noqa: BLE001
        sources["omniroute"] = {"ok": False, "count": 0, "error": f"{type(e).__name__}: {e}"}
        failures.append(f"omniroute: {sources['omniroute']['error']}")

    omni_by_root: dict = {}
    omni_nvidia_routes: dict = {}
    for m in omni_models:
        root = m.get("root") or m.get("id")
        if root and root not in omni_by_root:
            omni_by_root[root] = m
        if (m.get("owned_by") == "nvidia") and m.get("id"):
            omni_nvidia_routes[m["id"]] = m

    # Fetch website specs for API models present on the website (slug match).
    specs: dict = {}
    _spec_candidates = [mid for mid in api_detail if web_hrefs_canon.get(slug_key(mid))]
    log_progress(f"fetching website specs for {len(_spec_candidates)} model(s)\u2026")
    for _i, mid in enumerate(_spec_candidates, 1):
        slug = web_hrefs_canon.get(slug_key(mid))
        log_progress(f"  website spec {_i}/{len(_spec_candidates)}: {slug}")
        sp = fetch_website_specs(slug, args.timeout)
        if "error" not in sp:
            specs[mid] = sp
    log_progress(f"fetched {len(specs)} website spec(s)")

    # (d) qualify: website specs context > threshold AND image input.
    log_progress(f"filtering: context > {CONTEXT_THRESHOLD} AND image input\u2026")
    models_out: list = []
    for mid, sp in sorted(specs.items()):
        ctx = sp.get("context_length")
        mods = sp.get("input_modalities") or []
        has_image = any(str(x).lower() == "image" for x in mods)
        if not (isinstance(ctx, int) and ctx > CONTEXT_THRESHOLD and has_image):
            continue
        # find OmniRoute route: canonical nvidia/<id> first, then alias roots
        route_id = None
        route_meta = None
        for cand in [f"nvidia/{mid}"] + [f"nvidia/{v}" for v in slug_variants(mid)]:
            if cand in omni_nvidia_routes:
                route_id, route_meta = cand, omni_nvidia_routes[cand]
                break
        if route_id is None:
            for v in slug_variants(mid):
                if v in omni_by_root and omni_by_root[v].get("owned_by") == "nvidia":
                    route_id = omni_by_root[v].get("id")
                    route_meta = omni_by_root[v]
                    break
        entry = {
            "id": mid,
            "name": (sp.get("title") or "").replace(" Model by ", " — ").replace(" | NVIDIA NIM", ""),
            "context_length": ctx,
            "input_modalities": mods,
            "image_support": {
                "evidence": f"website specs inputModalities={mods}",
                "source": "build.nvidia.com detail page",
            },
            "source_website_present": True,
            "source_api_present": mid in api_detail,
            "api_detail": {
                "context_window": api_detail.get(mid, {}).get("context_window"),
                "model_type": api_detail.get(mid, {}).get("model_type"),
            },
            "in_omniroute": route_id is not None,
            "omniroute_route": route_id,
            "omniroute_context_length": route_meta.get("context_length") if route_meta else None,
            "omniroute_input_modalities": route_meta.get("input_modalities") if route_meta else None,
            "smoke": {"verdict": "not-run", "status": None, "error": "", "note": ""},
            "checked_at": checked_at,
        }
        if route_id and not args.no_smoke:
            with heartbeat(f"smoke-testing {route_id}"):
                entry["smoke"] = smoke_test(args.omniroute_base, route_id, args.timeout)
            log_progress(f"smoke-testing {route_id}: {entry['smoke']['verdict']}")
        elif not route_id:
            entry["smoke"] = {"verdict": "blocked", "status": None, "error": "no OmniRoute route", "note": ""}
        models_out.append(entry)

    broken = [m for m in models_out if m["smoke"]["verdict"] == "broken"]
    blocked = [m for m in models_out if m["smoke"]["verdict"] == "blocked"]

    payload = {
        "checked_at": checked_at,
        "threshold_context_gt": CONTEXT_THRESHOLD,
        "credential_shape": (cred.get("shape") or {}),
        "sources": sources,
        "models": models_out,
        "summary": {
            "qualifying": len(models_out),
            "working": sum(1 for m in models_out if m["smoke"]["verdict"] == "working"),
            "broken": len(broken),
            "blocked": len(blocked),
            "not_run": sum(1 for m in models_out if m["smoke"]["verdict"] == "not-run"),
            "in_omniroute": sum(1 for m in models_out if m["in_omniroute"]),
        },
        "failures": failures,
    }

    out_json = Path(args.out_json)
    out_md = Path(args.out_md)
    out_json.parent.mkdir(parents=True, exist_ok=True)
    out_md.parent.mkdir(parents=True, exist_ok=True)
    log_progress(f"qualifying models: {len(models_out)}\u2026 writing outputs")
    out_json.write_text(json.dumps(payload, indent=1) + "\n")

    def md_escape(s: str) -> str:
        return (s or "").replace("|", "\\|").replace("\n", " ")[:220]

    lines = [
        "# OmniRoute × NVIDIA Build qualifying-model scan",
        "",
        f"- Checked at (UTC): `{checked_at}`",
        f"- Criterion: website `contextLength` > {CONTEXT_THRESHOLD} AND image input support",
        f"- Credential (shape only): `{payload['credential_shape'].get('redacted', '')}` — never printed in full",
        f"- Sources: NVIDIA API ok={sources['nvidia_api']['ok']} (n={sources['nvidia_api']['count']}); "
        f"website ok={sources['website']['ok']} (n={sources['website']['count']}); "
        f"OmniRoute ok={sources['omniroute']['ok']} (n={sources['omniroute']['count']})",
        "",
        "| Model id | Context | Modalities | On website | In OmniRoute (route) | Smoke |",
        "|---|---:|---|---|---|---|",
    ]
    for m in models_out:
        lines.append(
            "| {id} | {ctx} | {mods} | {web} | {route} | {verdict} |".format(
                id=m["id"],
                ctx=m["context_length"],
                mods=",".join(m["input_modalities"]),
                web="yes" if m["source_website_present"] else "no",
                route=m["omniroute_route"] or "—",
                verdict=m["smoke"]["verdict"],
            )
        )
    lines += ["", "## Smoke errors", ""]
    for m in models_out:
        if m["smoke"]["error"]:
            lines.append(f"- `{m['id']}` via `{m['omniroute_route']}`: {md_escape(m['smoke']['error'])}")
    if failures:
        lines += ["", "## Source failures", ""]
        for f in failures:
            lines.append(f"- {md_escape(f)}")
    out_md.write_text("\n".join(lines) + "\n")

    print(f"checked_at={checked_at}")
    print(f"qualifying={len(models_out)} working={payload['summary']['working']} "
          f"broken={len(broken)} blocked={len(blocked)}")
    print(f"json={out_json} md={out_md}")
    for f in failures:
        print(f"source-failure: {f}", file=sys.stderr)

    if failures or broken:
        return 1
    if blocked and not args.no_smoke:
        # blocked = no route / unreachable target: also a gate failure
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
