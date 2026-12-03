#!/usr/bin/env python3
"""
sync_opencode_models.py

Queries a running LocalMgr API gateway (GET /v1/models) and generates an
opencode.json configuration file in the current working directory.

Usage:
  python3 testing/sync_opencode_models.py [--gateway-url http://127.0.0.1:4891] [--disable-mcp] [--force]
"""

from collections.abc import Mapping, Sequence
from typing import Any
import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request


def fetch_gateway_models(base_url: str) -> list[dict[str, Any]]:
    """Fetches registered model entries from a running LocalMgr gateway."""
    url = f"{base_url.rstrip('/')}/v1/models"
    req = urllib.request.Request(url, headers={"User-Agent": "LocalMgr-OpenCode-Sync"})
    try:
        with urllib.request.urlopen(req, timeout=5) as response:
            if response.status == 200:
                data = json.loads(response.read().decode("utf-8"))
                return data.get("data", [])
    except urllib.error.URLError as err:
        print(f"Error: Could not connect to LocalMgr gateway at {url}: {err}", file=sys.stderr)
        print("Ensure LocalMgr.app is running and the gateway is listening.", file=sys.stderr)
        sys.exit(1)
    except (json.JSONDecodeError, UnicodeDecodeError, ValueError) as err:
        print(f"Error parsing models from gateway: {err}", file=sys.stderr)
        sys.exit(1)
    return []


def filter_models(
    models: Sequence[Mapping[str, Any]], filter_vocab: bool = True
) -> list[str]:
    """Filters model IDs, optionally excluding vocabulary and vision sidecars."""
    filtered: list[str] = []
    for model in models:
        model_id = model.get("id", "")
        if not model_id:
            continue
        # Exclude utility/vocabulary files and vision projectors unless requested
        if filter_vocab:
            if model_id.startswith("ggml-vocab-") or model_id.startswith("mmproj-"):
                continue
        filtered.append(model_id)
    return filtered


def parse_jsonc(filepath: str) -> dict[str, Any]:
    """Parses a JSON or JSONC file by stripping comments and trailing commas."""
    if not os.path.exists(filepath):
        return {}
    try:
        with open(filepath, "r", encoding="utf-8") as f:
            content = f.read()

        # Tokenizer regex preserving quoted strings while removing C/C++ style comments
        tokenizer = re.compile(r'("(?:\\.|[^"\\])*")|//.*$|/\*[\s\S]*?\*/', re.MULTILINE)

        def replace(match: re.Match[str]) -> str:
            if match.group(1):
                return match.group(1)  # Preserve quoted string (e.g. URLs with https://)
            return ""  # Remove comment

        clean_comments = tokenizer.sub(replace, content)
        # Strip trailing commas in objects/arrays
        clean = re.sub(r",\s*([}\]])", r"\1", clean_comments)
        parsed = json.loads(clean)
        return parsed if isinstance(parsed, dict) else {}
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as err:
        print(f"Warning: Could not parse {filepath}: {err}", file=sys.stderr)
        return {}


def get_global_mcp_servers() -> list[str]:
    """Reads global MCP server names from ~/.config/opencode/opencode.jsonc or .json."""
    config_dir = os.path.expanduser("~/.config/opencode")
    possible_files = [
        os.path.join(config_dir, "opencode.jsonc"),
        os.path.join(config_dir, "opencode.json"),
    ]
    for filepath in possible_files:
        data = parse_jsonc(filepath)
        mcp = data.get("mcp", {})
        if isinstance(mcp, dict) and mcp:
            return list(mcp.keys())
    return []


def generate_config(
    models_list: Sequence[str], base_url: str, disable_mcp: bool
) -> dict[str, Any]:
    """Builds an OpenCode provider configuration dictionary for LocalMgr."""
    models_dict = {}
    for m in models_list:
        models_dict[m] = {
            "name": f"{m} (LocalMgr)"
        }

    config = {
        "$schema": "https://opencode.ai/config.json",
        "provider": {
            "localmgr": {
                "npm": "@ai-sdk/openai-compatible",
                "name": "LocalMgr (local)",
                "options": {
                    "baseURL": f"{base_url.rstrip('/')}/v1"
                },
                "models": models_dict
            }
        }
    }

    if disable_mcp:
        global_mcps = get_global_mcp_servers()
        if global_mcps:
            config["mcp"] = {server: {"enabled": False} for server in global_mcps}
        else:
            config["mcp"] = {}

    return config

def main():
    parser = argparse.ArgumentParser(
        description="Sync available LocalMgr models into an opencode.json file in the current directory."
    )
    parser.add_argument(
        "--gateway-url",
        default="http://127.0.0.1:4891",
        help="LocalMgr gateway base URL (default: http://127.0.0.1:4891)"
    )
    parser.add_argument(
        "--output",
        default=None,
        help="Output file path (default: opencode.json in current working directory)"
    )
    parser.add_argument(
        "--disable-mcp",
        action="store_true",
        help="Explicitly disable global MCP servers by setting 'enabled': false for each"
    )
    parser.add_argument(
        "--force",
        "-f",
        action="store_true",
        help="Force overwrite existing opencode.json file if present"
    )
    parser.add_argument(
        "--include-vocab",
        action="store_true",
        help="Include ggml-vocab-* and mmproj-* utility models in output"
    )

    args = parser.parse_args()

    # Default output path is opencode.json in current working directory
    out_path = args.output or os.path.join(os.getcwd(), "opencode.json")

    if os.path.exists(out_path) and not args.force:
        print(f"Error: Output file already exists at {out_path}")
        print("Use --force (or -f) to overwrite the existing file.")
        sys.exit(1)

    print(f"Connecting to LocalMgr gateway at {args.gateway_url}...")
    raw_models = fetch_gateway_models(args.gateway_url)
    model_ids = filter_models(raw_models, filter_vocab=not args.include_vocab)

    print(f"Found {len(model_ids)} available LLM models.")

    config_data = generate_config(model_ids, args.gateway_url, args.disable_mcp)

    out_dir = os.path.dirname(os.path.abspath(out_path))
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(config_data, f, indent=2)

    print(f"Successfully generated opencode.json at: {out_path}")

if __name__ == "__main__":
    main()
