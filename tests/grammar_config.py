"""Verify layered grammar configuration using Helix's typed grammar sources."""

import argparse
import hashlib
from itertools import product
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
REFERENCE = r"""
use helix_loader::{
    grammar::{GrammarConfiguration, GrammarSelection, GrammarSource},
    merge_toml_values,
};
use serde_json::{json, Value as Json};
use std::io::{self, BufRead};
use toml::Value;

fn check(files: Vec<String>) -> Result<Json, toml::de::Error> {
    let mut data = toml::from_str::<Value>("grammar=[]")?;
    for text in files {
        data = merge_toml_values(data, toml::from_str::<Value>(&text)?, 3);
    }
    let filter: Option<GrammarSelection> =
        data.get("use-grammars").cloned().map(Value::try_into).transpose()?;
    let grammars: Vec<GrammarConfiguration> = data["grammar"].clone().try_into()?;
    let mut result = Vec::new();
    for entry in grammars {
        let name = entry.grammar_id;
        let selected = match &filter {
            Some(GrammarSelection::Only { only }) => only.contains(&name),
            Some(GrammarSelection::Except { except }) => !except.contains(&name),
            None => true,
        };
        result.push(match entry.source {
            GrammarSource::Local { path } => json!([name, selected, path]),
            GrammarSource::Git {remote, revision, subpath} =>
                json!([name, selected, remote, revision, subpath.unwrap_or_default()]),
        });
    }
    Ok(Json::Array(result))
}

fn main() {
    for line in io::stdin().lock().lines() {
        let files = serde_json::from_str(&line.unwrap()).unwrap();
        println!("{}", check(files).unwrap_or(Json::Null));
    }
}
"""

SAMPLE = """[[grammar]]
name = 'a'
source = {git='sample',rev='ref',subpath='src/a'}
[[grammar]]
name = 'b'
source = {path='β path'}
[[grammar]]
name = 'c'
source = {path='~/trees/parser'}
"""


def table(**fields):
    return "{" + ",".join(f"{key}={value}" for key, value in fields.items() if value is not None) + "}"


def sources():
    for path, git, rev, subpath in product(
        (None, "'a'", "''", "'x/../y'", "'λ'", "true", "1", "[]", "{}", "1979-05-27"),
        (None, "'g'", "1", "{}", "1979-05-27"),
        (None, "'main'", "3", "true", "[]", "1979-05-27"),
        (None, "''", "'src'", "1", "false", "{}", "1979-05-27"),
    ):
        yield table(path=path, git=git, rev=rev, subpath=subpath)
    yield from ("[]", "['src']", "['g','rev']", "['g','rev','src']", "'local'", "0",
                "{path='hello',other=true}", "{git='g',rev='ref',other='topic'}")


def filters():
    values = (None, "[]", "['a']", "['a','b']", "['c']", "['b','b']", "['x','λ','a']",
              "['a',1]", "1", "{}", "'b'", "[1979-05-27]", "true")
    for only, exclude in product(values, repeat=2):
        yield "use-grammars = " + table(only=only, **{"except": exclude})
    yield from ("use-grammars=[]", "use-grammars=[['a']]", "use-grammars=false")


def inputs():
    for source in sources():
        yield ["grammar=[{name='a', source=" + source + "}]"]
    for source in ("{path='tree'}", "{git='project',rev='tip'}", "{path=''}",
                   "['tree']", "true", "{}", "{path='a',git='g'}"):
        yield ["grammar=[['sample'," + source + "]]"]
        for name in ("'a'", "'b'", "'new'", "1", "false", "{}", "1979-05-27"):
            yield [SAMPLE, "grammar=[{name=" + name + ",source=" + source + "}]"]
    for item in ("name='a'", "name='a',source={rev='main'}", "name='a',extra=1",
                 "name='b',source={path='updated'}", "name='d'", "source={path='no-name'}"):
        layer = "[[grammar]]\n" + item.replace(",", "\n", 1)
        yield [SAMPLE, layer]
    for first in filters():
        yield [SAMPLE, first]
        yield [SAMPLE, first, "use-grammars.only=['c']"]
        yield [SAMPLE, "use-grammars.except=['a']", first]


def run(command, payload):
    raw = subprocess.check_output(command, input=payload, timeout=90)
    return [json.loads(row) for row in raw.splitlines()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, default=ROOT / "build/test_grammar")
    parser.add_argument("--reference-dir", type=Path)
    args = parser.parse_args()
    cases = list(inputs())
    payload = b"".join((json.dumps(item, ensure_ascii=False) + "\n").encode() for item in cases)
    rows = run([args.binary.resolve(), "--allow-files", "/", "--allow-env", "*", "--", "--configs"], payload)
    assert len(rows) == len(cases)
    if args.reference_dir:
        with TemporaryDirectory() as work:
            exe = compile_adapter(args.reference_dir.resolve(), Path(work), "reference", REFERENCE,
                                  ["helix_core", "helix_loader", "toml", "serde_json"])
            wanted = run([exe], payload)
        for case, got, want in zip(cases, rows, wanted, strict=True):
            assert got == want, (case, got, want)
    digest = hashlib.sha256(payload + json.dumps(rows, separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()
    assert digest == "8fc9e6c9b8361f1c0207c735b03991aedc0fbc50f8b169e1cb1f8b0ecde420c2", digest
    print(f"{len(cases)} grammar configuration cases passed")


if __name__ == "__main__":
    main()
