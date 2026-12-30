// helix-lsp/src/client.rs::initialize. Keep the advertised symbol and
// action kinds in sync with the handlers. Servers use these lists to
// decide which symbols and refactorings to send to this client.
namespace lsp;

import std;
import json;

fn symbol_capabilities(p: u8[>..]&, document: bool) {
    p.append("{\"dynamicRegistration\":false,");
    if document { p.append("\"hierarchicalDocumentSymbolSupport\":false,"); }
    p.append("\"symbolKind\":{\"valueSet\":[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26]}}");
}

fn workspace_capabilities(p: u8[>..]&) {
    p.append("{\"applyEdit\":true,\"configuration\":true,\"workspaceFolders\":true,");
    p.append("\"workspaceEdit\":{\"documentChanges\":true,\"resourceOperations\":[\"create\",\"rename\",\"delete\"],");
    p.append("\"failureHandling\":\"abort\",\"normalizesLineEndings\":false},");
    p.append("\"diagnostic\":{\"refreshSupport\":true},");
    // Requests invalidate all cached view ranges for this provider.
    p.append("\"inlayHint\":{\"refreshSupport\":true},");
    p.append("\"fileOperations\":{\"willCreate\":true,\"willRename\":true,\"willDelete\":true,");
    p.append("\"didCreate\":true,\"didRename\":true,\"didDelete\":true},");
    p.append("\"didChangeConfiguration\":{\"dynamicRegistration\":false},");
    p.append("\"didChangeWatchedFiles\":{\"dynamicRegistration\":true,\"relativePatternSupport\":true},");
    p.append("\"executeCommand\":{\"dynamicRegistration\":false},\"symbol\":");
    symbol_capabilities(p, false);
    p.push('}');
}

fn text_document_capabilities(p: u8[>..]&, snippets: bool) {
    p.append("{\"completion\":{\"completionItem\":{\"snippetSupport\":");
    json::format_bool(p, snippets);
    p.append(",\"insertReplaceSupport\":true,\"deprecatedSupport\":true,\"tagSupport\":{\"valueSet\":[1]},");
    p.append("\"resolveSupport\":{\"properties\":[\"documentation\",\"detail\",\"additionalTextEdits\"]}},");
    p.append("\"completionItemKind\":{}},");
    p.append("\"hover\":{\"contentFormat\":[\"markdown\"]},");
    p.append("\"signatureHelp\":{\"signatureInformation\":{\"documentationFormat\":[\"markdown\"],");
    p.append("\"parameterInformation\":{\"labelOffsetSupport\":true},\"activeParameterSupport\":true}},");
    p.append("\"documentSymbol\":");
    symbol_capabilities(p, true);
    p.append(",\"rename\":{\"dynamicRegistration\":false,\"prepareSupport\":true,\"honorsChangeAnnotations\":false},");
    p.append("\"formatting\":{\"dynamicRegistration\":false},");
    p.append("\"codeAction\":{\"codeActionLiteralSupport\":{\"codeActionKind\":{\"valueSet\":[");
    p.append("\"\",\"quickfix\",\"refactor\",\"refactor.extract\",\"refactor.inline\",\"refactor.rewrite\",");
    p.append("\"source\",\"source.organizeImports\",\"source.fixAll\"]}},");
    p.append("\"isPreferredSupport\":true,\"disabledSupport\":true,\"dataSupport\":true,");
    p.append("\"resolveSupport\":{\"properties\":[\"edit\",\"command\"]}},");
    p.append("\"publishDiagnostics\":{\"versionSupport\":true,\"tagSupport\":{\"valueSet\":[1,2]}},");
    p.append("\"documentLink\":{\"dynamicRegistration\":false,\"tooltipSupport\":false},");
    p.append("\"diagnostic\":{\"dynamicRegistration\":false,\"relatedDocumentSupport\":true},");
    p.append("\"inlayHint\":{\"dynamicRegistration\":false},\"colorProvider\":{\"dynamicRegistration\":false},");
    p.append("\"callHierarchy\":{\"dynamicRegistration\":false}}");
}

fn client_capabilities(p: u8[>..]&, snippets: bool) {
    p.append("{\"general\":{\"positionEncodings\":[\"utf-8\",\"utf-32\",\"utf-16\"]},");
    p.append("\"window\":{\"workDoneProgress\":true,\"showDocument\":{\"support\":true},");
    p.append("\"showMessage\":{\"messageActionItem\":{\"additionalPropertiesSupport\":true}}},");
    p.append("\"workspace\":");
    workspace_capabilities(p);
    p.append(",\"textDocument\":");
    text_document_capabilities(p, snippets);
    p.push('}');
}
