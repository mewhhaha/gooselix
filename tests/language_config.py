#!/usr/bin/env python3
"""Check language detection, LSP and debugger settings against Helix.

The Goose adapter reads only the inputs. With --reference-dir, compare
each resolved profile to the fork's typed loader before checking digests.
"""

import argparse
import hashlib
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

import language_cases as cases
from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use helix_core::syntax::config::Configuration;
use helix_loader::{config::default_lang_config, merge_toml_values};
use serde_json::{json, Value as Json};
use std::io::{self, BufRead};
use toml::Value;

// Restrict the compiled defaults to the language and optional server
// being tested. The editor uses these same three layers and depth limit.
fn check(
    defaults: &Value,
    name: &str,
    server: &str,
    files: &[String],
) -> Result<Json, toml::de::Error> {
    let mut typed = toml::Table::new();
    let languages = defaults["language"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|lang| lang.get("name").and_then(Value::as_str) == Some(name))
        .cloned()
        .collect();
    typed.insert("language".to_string(), Value::Array(languages));
    let mut servers = toml::Table::new();
    if let Some(s) = defaults["language-server"].get(server) {
        servers.insert(server.to_string(), s.clone());
    }
    typed.insert("language-server".to_string(), Value::Table(servers));
    let mut data = Value::Table(typed);
    for file in files {
        data = merge_toml_values(data, toml::from_str::<Value>(file)?, 3);
    }
    let config: Configuration = data.clone().try_into()?;
    let profile = config.language.iter().find(|l| l.language_id == name);
    let source = data["language"]
        .as_array()
        .unwrap()
        .iter()
        .find(|lang| lang.get("name").and_then(Value::as_str) == Some(name));
    let service = config.language_server.get(server);
    let mut result = json!({"profile":profile,"server":service,
        "settings":service.and_then(|s|s.config.as_ref())});
    if let Some(p) = profile {
        result["comments"] = json!(p.comment_tokens);
        result["blocks"] = json!(p.block_comment_tokens);
        result["pairs"] = json!(source.and_then(|entry| entry.get("auto-pairs")));
        result["regex"] = json!(source.and_then(|entry| entry.get("injection-regex")));
    }
    Ok(result)
}

fn main() {
    let defaults = default_lang_config();
    for line in io::stdin().lock().lines() {
        let (name, server, files): (String, String, Vec<String>) =
            serde_json::from_str(&line.unwrap()).unwrap();
        match check(&defaults, &name, &server, &files) {
            Ok(data) => println!("{data}"),
            Err(_) => println!("null"),
        }
    }
}
"""

FIELDS = "name scope extensions globs shebangs unit comments blocks formatter args pairs grammar regex indicator tab-width text-width soft-wrap wrap-at-text-width max-wrap max-indent-retain rainbow-brackets auto-format rulers".split()

SERVICE_FIELDS = "language-id roots workspace-lsp-roots words paths trigger severity persistent actions names filters".split()


def feature_set(raw):
    return sorted(set(raw.split("\0"))) if raw else []


def actual_services(g):
    d = dict(zip(SERVICE_FIELDS, g["services"], strict=True))
    d["filters"] = [[feature_set(a), feature_set(b)] for a, b in d["filters"]]
    service = g["server"]
    if service:
        service["environment"] = dict(item.split("=", 1) for item in service["environment"])
    d["server"] = service
    return d


def expected_services(ref):
    p = ref["profile"]
    words = p["word-completion"] or {}
    path = p["path-completion"]
    servers = p.get("language-servers", [])
    # The runtime selects feature restrictions by provider name.
    # Serde serializes each HashSet in an unspecified order.
    filters = {}
    names = []
    for spec in servers:
        if isinstance(spec, str):
            spec = {"name": spec}
        name = spec["name"]
        if name not in filters:
            filters[name] = [sorted(spec.get(key, [])) for key in ("only-features", "except-features")]
        names.append(name)
    d = dict(
        zip(
            SERVICE_FIELDS,
            [
                p["name"] if p["language-id"] is None else p["language-id"],
                p["roots"],
                p["workspace-lsp-roots"] or [],
                -1 if words.get("enable") is None else int(words["enable"]),
                -1 if path is None else int(path),
                words.get("trigger-length") or 0,
                1 + ["error", "warning", "info", "hint"].index(p["diagnostic-severity"]),
                "\0".join(p.get("persistent-diagnostic-sources") or []),
                "\0".join(p["code-actions-on-save"] or []),
                "\0".join(names),
                [filters[name] for name in names if name],
            ],
            strict=True,
        )
    )
    server = ref["server"]
    if server:
        server.setdefault("args", [])
        server.setdefault("environment", {})
        server["config"] = ref["settings"]
    d["server"] = server
    return d


def profile(g):
    if g is None:
        return
    if not g:
        return {}
    # Resolve equivalent storage conventions before comparing the two
    # loaders. Relative language globs acquire a prefix when compiled
    # and built-in debug templates omit default field values.
    d = dict(zip(FIELDS, g["syntax"], strict=True))
    d.update(actual_services(g))
    d["debugger"] = g["debugger"]
    if d["debugger"]:
        for template in d["debugger"]["templates"]:
            for option in template.setdefault("completion", []):
                if isinstance(option, dict):
                    for key in ("name", "completion", "default"):
                        option.setdefault(key, None)
    pairs = d["pairs"]
    if pairs not in ("inherit", "default"):
        d["pairs"] = dict(zip(pairs[::2], pairs[1::2], strict=True))
    d["globs"] = (
        "\n".join(x if x.startswith(("/", "*/")) else "*/" + x for x in d["globs"].split("\n"))
        if d["globs"]
        else ""
    )
    return d


def refprofile(ref):
    if ref is None:
        return
    p = ref["profile"]
    if not p:
        return {}
    regex = ref.get("regex") or ""
    # The raw TOML value represents dates as a private tagged object.
    if isinstance(regex, dict):
        regex = regex["$__toml_private_datetime"]
    wrap = p.get("soft-wrap") or {}
    indent = p.get("indent") or {}
    fmt = p.get("formatter", {})
    pairs = ref.get("pairs")
    # AutoPairConfig::Enable(false) deserializes as None, leaving
    # the editor-level map in effect. An empty table is a custom map.
    if pairs is True:
        pairs = "default"
    elif pairs is None or pairs is False:
        pairs = "inherit"

    def opt(x):
        return -1 if x is None else int(x)

    d = dict(
        zip(
            FIELDS,
            [
                p["name"],
                p["scope"],
                "\n".join(x for x in p["file-types"] if isinstance(x, str)),
                "\n".join(x["glob"] for x in p["file-types"] if isinstance(x, dict)),
                "\n".join(p.get("shebangs", [])),
                indent.get("unit", "\t"),
                ref["comments"],
                None if ref["blocks"] is None else [y for x in ref["blocks"] for y in (x["start"], x["end"])],
                fmt.get("command", ""),
                fmt.get("args", []),
                pairs,
                p["name"] if p.get("grammar") is None else p["grammar"],
                regex,
                "\0" if wrap.get("wrap-indicator") is None else wrap["wrap-indicator"],
                indent.get("tab-width", 4),
                opt(p.get("text-width")),
                opt(wrap.get("enable")),
                opt(wrap.get("wrap-at-text-width")),
                opt(wrap.get("max-wrap")),
                opt(wrap.get("max-indent-retain")),
                opt(p.get("rainbow-brackets")),
                p["auto-format"],
                p.get("rulers"),
            ],
            strict=True,
        )
    )
    d.update(expected_services(ref))
    d["debugger"] = p.get("debugger")
    return d


SUITES = {
    "defaults": (
        cases.defaults_cases,
        "690330e3afcce6ea5a110786f847209f85d9c959c2307a20a73cce9047d76ea3",
    ),
    "profiles": (cases.variants, "cf4ad9d4ad7b048ab0fa85f82b1ba2592b677d4c0e09fd67ce6fb8337da39507"),
    "services": (
        cases.service_variants,
        "06e8252c9cd1df2de02ddd0a2f23ae0b711ff7283871495ef55d4ee5ba1b0911",
    ),
    "debuggers": (
        cases.debugger_variants,
        "dededfbc332fc9ebbca095f8e996799168af9d9f4c73034acb8a4ac94f5d52bb",
    ),
}


def canonical(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode()


def run(command, data, count):
    lines = subprocess.check_output(command, input=data, timeout=120).splitlines()
    assert len(lines) == count, (command, len(lines), count)
    return [json.loads(line) for line in lines]


def check(name, binary, reference):
    generate, pinned = SUITES[name]
    rows = list(generate())
    requests = [canonical(case) + b"\n" for _, case in rows]
    data = b"".join(requests)
    actual = run([binary, "--"], data, len(rows))
    expected = run([reference], data, len(rows)) if reference else None
    digest = hashlib.sha256()
    for i, ((tag, case), request, output) in enumerate(zip(rows, requests, actual, strict=True)):
        value = canonical(profile(output))
        if expected is not None:
            want = canonical(refprofile(expected[i]))
            if value != want:
                raise AssertionError(
                    f"{name} case {i} {tag} {case!r}\nHelix {want.decode()}\nGooselix {value.decode()}"
                )
        digest.update(request)
        digest.update(value + b"\n")
    result = digest.hexdigest()
    if reference:
        print(f"Reference {name} digest {result}")
    assert result == pinned, f"{name} changed ({result}). Check with --reference-dir."
    print(f"{len(rows)} language configuration {name} cases passed")
    return len(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_language_config")
    parser.add_argument(
        "--reference-dir", type=Path, help="Cargo deps for helix_core, helix_loader, toml and serde_json"
    )
    parser.add_argument("--suite", choices=SUITES)
    args = parser.parse_args()
    with TemporaryDirectory() as work:
        ref = None
        if args.reference_dir:
            ref = compile_adapter(
                args.reference_dir.resolve(),
                Path(work),
                "reference",
                REFERENCE,
                ["helix_core", "helix_loader", "toml", "serde_json"],
            )
        names = [args.suite] if args.suite else SUITES
        count = sum(check(name, args.binary.resolve(), ref) for name in names)
        print(f"{count} language configuration comparisons passed")


if __name__ == "__main__":
    main()
