"""Round-trip LSP values, optionally through the fork's actual serde code."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import random
import subprocess
import tempfile

from core_reference import compile_adapter

ROOT = Path(__file__).resolve().parents[1]
EXPECTED = "cc8c3ab6a95b9b74c7af7872b0ff259cf7aee06c037a54a2e8b533461fb90d90"
REFERENCE = r"""
use helix_lsp_types::*;
use std::io::{self, BufRead};
fn main() {
    for line in io::stdin().lock().lines() {
        let line = line.unwrap();
        let (name, value) = line.split_once('\t').unwrap();
        let answer = match name {
            TYPED_CASES
            _ => panic!("Unknown protocol type {name}"),
        };
        println!("{}", answer.unwrap_or_else(|| "!".to_owned()));
    }
}
"""


def semantic_cases():
    rng = random.Random(2336)
    tokens = "SemanticTokens"
    modes = ["", "PartialResult", "RangeResult", "Result", "Delta", "FullDeltaResult"]
    for raw in [None, [], {}, {"resultId": "id"}, {"data": [], "edits": []},
                {"data": [], "resultId": False, "edits": []},
                {"edits": [], "resultId": 5}, {"data": [0], "edits": [{"start": 1}]}]:
        for suffix in modes:
            yield tokens + suffix, raw
    for index in range(1200):
        values = [rng.randrange(2**32) for _ in range(5 * rng.randrange(7))]
        if index % 4 == 0:
            values.extend(range(index % 5))
        elif values and index % 4 == 1:
            values[rng.randrange(len(values))] = rng.choice([-1, 2**32, 2.0, False, None, "1", {}])
        elif index % 4 == 2:
            values = [0, 0, 2**32 - 1, 2**31, 0x80000001]
        obj = {"data": values, "ignored": True}
        if index % 7:
            obj["resultId"] = rng.choice([None, 42, False, "", 'λ\n"x"', "next"])
        for suffix in ["", "PartialResult", "RangeResult", "Result", "FullDeltaResult"]:
            yield tokens + suffix, obj
        edits = []
        for j in range(1 + index % 5):
            edit = {"start": rng.randrange(2**32), "deleteCount": rng.randrange(2**32)}
            if j == 0 and index % 13 == 0:
                edit[rng.choice(["start", "deleteCount"])] = rng.choice([2**32, None, -1, "0"])
            if j % 4 != 3:
                edit["data"] = [values, None, [], []][j % 4]
            edits.append(edit)
            yield tokens + "Edit", edit
        result = {"edits": edits}
        if "resultId" in obj:
            result["resultId"] = obj["resultId"]
        yield tokens + "Delta", result
        yield tokens + "FullDeltaResult", result
    yield tokens, {"resultId": "", "data": [1, 2, 3, 4, 5] * 4096}


def records():
    """Examples use wire names independent of the conversion script."""
    pos = {"line": 0, "character": 82}
    span = {"start": pos, "end": {"line": 9, "character": 0}}
    uri = "file:///tmp/lsp%20fixture.rs"
    doc = {"uri": uri}
    at = {"textDocument": doc, "position": pos}
    progress = {"workDoneToken": 12}
    partial = {"partialResultToken": "progress"}
    params = {"textDocument": doc, **progress, **partial}
    dynamic = {"dynamicRegistration": False}
    options = {"workDoneProgress": True}
    selector = {"language": "rust", "scheme": "file", "pattern": "src/*.rs"}
    selectors = {"documentSelector": [selector, {"pattern": "**"}]}
    registration = {**options, **selectors, "id": "test"}
    command = {"command": "server.act", "title": "Go", "arguments": [None, 42, [1], {"foo": 1}]}
    opaque = {"extra": [None, "z", False, 32, {"escaped": "\n\""}]}
    yield "Position", pos
    yield "Range", span
    yield "NumberOrString", 7
    yield "Command", command
    yield "TextDocumentIdentifier", doc
    yield "TextDocumentPositionParams", at
    yield "DocumentFilter", selector
    yield "DynamicRegistrationClientCapabilities", dynamic
    yield "TextDocumentRegistrationOptions", selectors
    yield "StaticRegistrationOptions", {"id": "static"}
    yield "WorkDoneProgressOptions", options
    yield "StaticTextDocumentRegistrationOptions", registration
    yield "PartialResultParams", partial
    yield "WorkDoneProgressParams", progress
    yield "StaticTextDocumentColorProviderOptions", registration

    for group in ("CallHierarchy", "CodeLens", "InlineCompletion", "InlineValue",
                  "LinkedEditingRange", "Moniker", "SelectionRange", "TypeHierarchy"):
        yield group + "ClientCapabilities", dynamic
        yield group + "Options", ({"resolveProvider": True} if group == "CodeLens" else options)
        if group not in ("CodeLens", "CallHierarchy"):
            yield group + "RegistrationOptions", registration
    for group in ("CodeLens", "SemanticTokens", "InlineValue"):
        yield group + "WorkspaceClientCapabilities", {"refreshSupport": True}
    for group in ("InlineValue", "LinkedEditingRange", "Moniker"):
        yield group + "ServerCapabilities", {**registration, "extra": 55}
    item = {"name": "π", "kind": 4, "tags": [1], "detail": "", "uri": uri,
            "range": span, "selectionRange": span, "data": opaque}
    yield "CallHierarchyServerCapability", options
    yield "CallHierarchyPrepareParams", {**at, **progress}
    yield "CallHierarchyItem", item
    yield "CallHierarchyIncomingCall", {"from": item, "fromRanges": [span]}
    yield "CallHierarchyOutgoingCall", {"to": item, "fromRanges": [span, span]}
    for direction in ("Incoming", "Outgoing"):
        yield "CallHierarchy" + direction + "CallsParams", {"item": item, **progress, **partial}
    # This fork declares a single tag on type items and an array on call items.
    type_item = {**item, "tags": 1}
    yield "TypeHierarchyPrepareParams", {**at, **progress}
    yield "TypeHierarchyItem", type_item
    for direction in ("Supertypes", "Subtypes"):
        yield "TypeHierarchy" + direction + "Params", {"item": type_item, **progress, **partial}

    yield "CodeLensParams", params
    yield "CodeLens", {"range": span, "command": command, "data": opaque}
    yield "FoldingRangeParams", params
    yield "FoldingRangeProviderCapability", registration
    yield "FoldingProviderOptions", {}
    kinds = {"valueSet": ["comment", "imports", "region"]}
    collapsed = {"collapsedText": True}
    yield "FoldingRangeKindCapability", kinds
    yield "FoldingRangeCapability", collapsed
    yield "FoldingRangeClientCapabilities", {**dynamic, "lineFoldingOnly": True, "rangeLimit": 512,
                                             "foldingRangeKind": kinds, "foldingRange": collapsed}
    yield "FoldingRangeKind", "imports"
    yield "FoldingRange", {"startLine": 1, "startCharacter": 2, "endLine": 6, "endCharacter": 8,
                           "kind": "region", "collapsedText": "…"}

    selected = {"range": span, "text": "ab"}
    context = {"triggerKind": 1, "selectedCompletionInfo": selected}
    completion = {"insertText": "abc", "range": span, "command": command, "filterText": "a",
                  "insertTextFormat": 2}
    yield "InlineCompletionParams", {**at, **progress, "context": context}
    yield "InlineCompletionTriggerKind", 2
    yield "SelectedCompletionInfo", selected
    yield "InlineCompletionContext", context
    yield "InlineCompletionResponse", [completion]
    yield "InlineCompletionResponse", {"items": [completion]}
    yield "InlineCompletionList", {"items": [completion, {"insertText": ""}]}
    yield "InlineCompletionItem", completion
    info = {"frameId": -3, "stoppedLocation": span}
    yield "InlineValueParams", {"textDocument": doc, **progress, "range": span, "context": info}
    yield "InlineValueContext", info
    for variant, fields in [
        ("Text", {"text": "value"}),
        ("VariableLookup", {"variableName": "x", "caseSensitiveLookup": True}),
        ("EvaluatableExpression", {"expression": "x+2"}),
    ]:
        yield "InlineValue" + variant, {"range": span, **fields}
        yield "InlineValue", {"range": span, **fields}

    yield "LinkedEditingRangeParams", {**at, **progress}
    yield "LinkedEditingRanges", {"ranges": [span, span], "wordPattern": r"\w+"}
    yield "UniquenessLevel", "global"
    yield "MonikerKind", "export"
    yield "MonikerParams", {**at, **progress, **partial}
    yield "Moniker", {"scheme": "cargo", "identifier": "p::f", "unique": "group", "kind": "local"}
    yield "SelectionRangeProviderCapability", options
    yield "SelectionRangeParams", {**params, "positions": [pos, pos]}
    yield "SelectionRange", {"range": span, "parent": {"range": span, "parent": {"range": span}}}
    yield "SetTraceParams", {"value": "messages"}
    yield "TraceValue", "off"
    yield "LogTraceParams", {"message": "msg", "verbose": "more detail"}

    legend = {"tokenTypes": ["class", "method", "custom"], "tokenModifiers": ["static", "custom"]}
    requests = {"range": False, "full": {"delta": True}}
    provider = {"legend": legend, **requests, **options}
    yield "SemanticTokenType", "decorator"
    yield "SemanticTokenModifier", "defaultLibrary"
    yield "TokenFormat", "relative"
    yield "SemanticTokensLegend", legend
    yield "SemanticTokensClientCapabilities", {
        **legend, **dynamic, "requests": requests, "formats": ["relative"],
        "overlappingTokenSupport": False, "multilineTokenSupport": True,
        "serverCancelSupport": True, "augmentsSyntaxTokens": False}
    yield "SemanticTokensClientCapabilitiesRequests", requests
    yield "SemanticTokensFullOptions", {"delta": True}
    yield "SemanticTokensOptions", provider
    yield "SemanticTokensRegistrationOptions", {**registration, **provider}
    yield "SemanticTokensServerCapabilities", {**registration, **provider}
    yield "SemanticTokensParams", params
    yield "SemanticTokensDeltaParams", {**params, "previousResultId": "123"}
    yield "SemanticTokensRangeParams", {**params, "range": span}


def lsif_examples():
    pos = {"line": 0, "character": 2}
    span = {"start": pos, "end": {"line": 9, "character": 4}}
    uri = "file:///workspace/λ.rs"
    location = {"uri": uri, "range": span}
    info = {"name": "indexer", "version": "0.1", "args": ["--lib", "a b"]}
    meta = {"version": "0.5.0", "projectRoot": uri, "positionEncoding": "utf-16", "toolInfo": info}
    project = {"resource": "untitled:hello", "content": "project", "kind": "rs"}
    doc = {"uri": uri, "languageId": "rust"}
    event = {"kind": "begin", "scope": "document", "data": "d"}
    repo = {"type": "git", "url": "file:///tmp/git", "commitId": "abc"}
    package = {"name": "abc", "manager": "cargo", "repository": repo,
               "uri": uri, "content": "lib", "version": "2"}
    moniker = {"scheme": "test", "identifier": "read", "unique": "document", "kind": "import"}
    tag = {"text": "read", "kind": 9, "fullRange": span, "detail": "()", "deprecated": False}
    based = {"id": 8, "children": [{"id": "abc", "children": []}, {"id": 4}]}
    symbol = {"name": "read", "kind": 9, "range": span, "selectionRange": span, "tags": [1]}
    hover = {"contents": [{"language": "goose", "value": "fn read()"}, "docs"], "range": span}
    link = {"target": "foo:bar", "range": span, "tooltip": "open", "data": 3}
    diagnostic = {
        "range": span, "severity": 1, "code": "E0123", "message": "a",
        "source": "lsp", "tags": [1, 2], "codeDescription": {"href": uri},
        "relatedInformation": [{"location": location, "message": "b"}], "data": [None]}
    edge = {"inV": 1, "outV": "from"}
    many = {"inVs": [1, "x", -2], "outV": "from"}
    item = {**many, "document": 1, "property": "referenceResults"}
    for kind, body in [
        ("Id", "a"), ("Encoding", "utf-16"), ("LocationOrRangeId", location),
        ("DefinitionResultType", 4), ("ToolInfo", info), ("RangeBasedDocumentSymbol", based),
        ("DocumentSymbolOrRangeBasedVec", [based]), ("DocumentSymbolOrRangeBasedVec", [symbol]),
        ("DefinitionTag", tag), ("DeclarationTag", {**tag, "deprecated": True}),
        ("ReferenceTag", {"text": "x"}), ("UnknownTag", {"text": "?"}),
        ("EventKind", "end"), ("EventScope", "project"), ("Event", event),
        ("ItemKind", "implementationResults"), ("Item", item), ("EdgeData", edge),
        ("EdgeDataMultiIn", many), ("Document", doc), ("ResultSet", {"key": "xyz"}),
        ("Project", project), ("MetaData", meta), ("PackageInformation", package),
        ("Repository", repo),
    ]:
        yield "lsif::" + kind, body
    for label in ["definition", "declaration", "reference", "unknown"]:
        yield "lsif::RangeTag", {"type": label, **tag}
    for kind, body in [
        ("Location", location), ("Diagnostic", diagnostic), ("CodeDescription", {"href": uri}),
        ("DiagnosticRelatedInformation", {"location": location, "message": "abc"}),
        ("Hover", hover), ("HoverContents", {"kind": "markdown", "value": "x"}),
        ("MarkedString", {"language": "rust", "value": "fn main()"}), ("LanguageString", "plain"),
        ("MarkupContent", {"kind": "plaintext", "value": "text"}), ("MarkupKind", "markdown"),
        ("DocumentLink", link), ("DocumentSymbol", {**symbol, "children": [symbol]}),
    ]:
        yield kind, body
    vertices = [
        ("$event", event), ("metaData", meta), ("project", project), ("document", doc),
        ("range", {**span, "tag": {"type": "definition", **tag}}), ("resultSet", {"key": "k"}),
        ("moniker", moniker), ("packageInformation", package),
        ("foldingRangeResult", {"result": [{"startLine": 1, "endLine": 2}]}),
        ("hoverResult", {"result": hover}), ("documentSymbolResult", {"result": [symbol]}),
        ("documentSymbolResult", {"result": [based]}), ("documentLinkResult", {"result": [link]}),
        ("diagnosticResult", {"result": [diagnostic]}),
        *((k + "Result", {}) for k in ("definition", "declaration", "typeDefinition",
                                      "reference", "implementation"))]
    edges = [("contains", many), ("item", item),
             *((k, edge) for k in ["moniker", "nextMoniker", "next", "packageInformation"]),
             *(("textDocument/" + k, edge) for k in [
                 "definition", "declaration", "hover", "references", "implementation",
                 "typeDefinition", "foldingRange", "documentLink", "documentSymbol", "diagnostic"])]
    for variant, values in [("Vertex", vertices), ("Edge", edges)]:
        for index, (label, data) in enumerate(values):
            variant_data = {"label": label, **data}
            element = {"type": variant.lower(), **variant_data}
            yield "lsif::" + variant, variant_data
            yield "lsif::Element", element
            yield "lsif::Entry", {"id": index, **element}


def record_cases():
    probes = [None, 0, -1, 2**31, 2**32-1, 2**32, -(2**31)-1, 2.5, True, False, "", "x", {}, [],
              [None], [0], [1, 2], ["x"], ["imports"], [{}], {"name": 1}]
    for name, value in [*records(), *lsif_examples()]:
        yield name, value
        for probe in probes:
            yield name, probe
        if not isinstance(value, dict):
            continue
        yield name, {**value, "unknown": None}
        yield name, list(value.values())
        yield name, list(value.values()) + ["extra"]
        yield name, [None] * len(value)
        for key in value:
            yield name, {k: v for k, v in value.items() if k != key}
            for probe in probes:
                yield name, {**value, key: probe}


def cases():
    yield from semantic_cases()
    # Nested serde visitors can see numeric variant indices, and LSIF's
    # internally tagged payloads can consume positional records.
    for name, value in lsif_examples():
        if name != "lsif::Entry":
            continue
        entry = {k: v for k, v in value.items() if k != "id"}
        inner = {k: v for k, v in entry.items() if k != "type"}
        payload = [v for k, v in inner.items() if k != "label"]
        variant = "lsif::" + value["type"].title()
        for index in range(-1, 19):
            yield name, {**value, "label": index}
            yield "lsif::Element", {**entry, "label": index}
            yield variant, {**inner, "label": index}
            yield "lsif::Element", [entry["type"], index, *payload]
            yield variant, [index, *payload]
        for kind in [0, 1]:
            yield name, {**value, "type": kind}
            yield "lsif::Element", {**entry, "type": kind}
    for label in ["reference", "declaration", "definition", "unknown", "bad"]:
        for deprecated in [None, True, False, "true"]:
            yield "lsif::RangeTag", {"type": label, "text": "x", "deprecated": deprecated}
    for tag in [["a"], ["a", [], None], ["a", None, "b"], {"name": "a", "args": None}]:
        yield "lsif::ToolInfo", tag
    yield from record_cases()
    for name, items in [
        ("FoldingRangeKind", ["region", "comment", "other"]),
        ("TraceValue", ["messages", "verbose", "Off"]),
        ("MonikerKind", ["local", "import", "Internal"]),
        ("UniquenessLevel", ["document", "project", "group", "scheme", "GLOBAL"]),
        ("NumberOrString", [-(2**31), 2**31-1, "token"]),
        ("InlineCompletionTriggerKind", [0, 1, 2, -1]),
    ]:
        for item in items:
            yield name, item
    position = {"line": 0, "character": 0}
    child = {"range": {"start": position, "end": position}}
    parent = child
    for _ in range(90):
        parent = {**child, "parent": parent}
        yield "SelectionRange", parent


def reference(deps, pairs, wire):
    names = sorted({name for name, _ in pairs})
    branches = "\n".join(f'"{name}" => serde_json::from_str::<{name}>(value).ok()'
                         '.map(|t| serde_json::to_string(&t).unwrap()),' for name in names)
    with tempfile.TemporaryDirectory() as d:
        executable = compile_adapter(deps.resolve(), Path(d), "protocol_reference",
                                     REFERENCE.replace("TYPED_CASES", branches),
                                     ["helix_lsp_types", "serde_json"])
        return subprocess.check_output([executable], input=wire, timeout=60)


def normalized(raw):
    return [None if s == b"!" else json.dumps(json.loads(s), sort_keys=True,
                                              separators=(",", ":"), ensure_ascii=False)
            for s in raw.splitlines()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-dir", type=Path, help="Cargo deps from a helix-lsp-types build with --features proposed")
    args = parser.parse_args()
    pairs = list(cases())
    wire = "".join(name + "\t" + json.dumps(obj, ensure_ascii=False) + "\n"
                   for name, obj in pairs).encode()
    binary = ROOT / "build/test_lsp_types"
    actual = normalized(subprocess.check_output(
        [binary, "--allow-files", "/", "--allow-env", "*", "--"], input=wire, timeout=60))
    assert len(actual) == len(pairs)
    if args.reference_dir:
        expected = normalized(reference(args.reference_dir, pairs, wire))
        errors = [i for i, (a, b) in enumerate(zip(expected, actual, strict=True)) if a != b]
        for i in errors[:5]:
            print(i, repr(pairs[i])[:400], "Helix", str(expected[i])[:250],
                  "Goose", str(actual[i])[:250])
        assert not errors, f"{len(errors)} of {len(pairs)} cases differ"
    digest = sha256(json.dumps(actual).encode()).hexdigest()
    assert digest == EXPECTED, f"Protocol digest {digest}. Use --reference-dir for details."
    print(f"{len(pairs)} LSP type round trips and malformed input checks passed")


if __name__ == "__main__":
    main()
