"""Record formatting requests and return a visible edit for each response."""
import json
from peer import read, write


def serve():
    with open("formatting.log", "a") as out:
        while message := read():
            method = message.get("method")
            params = message.get("params", {})
            print(json.dumps([method, params]), file=out, flush=True)
            result = None
            if method == "initialize":
                result = dict(capabilities=dict(textDocumentSync=dict(change=1, save=True),
                                                documentFormattingProvider=True,
                                                documentRangeFormattingProvider=True))
            elif method == "textDocument/didOpen":
                write(dict(jsonrpc="2.0", method="window/showMessage", params=dict(type=3, message="FORMATREADY")))
            elif method in ("textDocument/formatting", "textDocument/rangeFormatting"):
                target = dict(start=dict(line=0, character=0), end=dict(line=0, character=2))
                result = [dict(range=target, newText="RF" if "range" in params else "DF")]
            elif method == "exit":
                break
            if "id" in message:
                write(dict(jsonrpc="2.0", id=message["id"], result=result))


if __name__ == "__main__":
    serve()
