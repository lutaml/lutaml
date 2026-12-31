"use strict";

const vscode = require("vscode");
const { LanguageClient } = require("vscode-languageclient/node");

let client;

function serverOptions() {
  // lutaml-lml-lsp is installed by the lutaml gem. LUTAML_LML_LSP
  // overrides its path for a checkout or a custom toolchain.
  return {
    command: process.env.LUTAML_LML_LSP || "lutaml-lml-lsp",
    args: [],
  };
}

function clientOptions() {
  return {
    documentSelector: [
      { scheme: "file", language: "lml" },
      { scheme: "file", language: "lutaml" },
    ],
  };
}

async function startClient() {
  client = new LanguageClient(
    "lutaml-lml",
    "LutaML LML",
    serverOptions(),
    clientOptions()
  );
  await client.start();
}

function activate(context) {
  context.subscriptions.push(
    vscode.commands.registerCommand("lutaml.lml.format", async () => {
      if (vscode.window.activeTextEditor) {
        await vscode.commands.executeCommand("editor.action.formatDocument");
      }
    }),
    vscode.commands.registerCommand("lutaml.lml.restart", async () => {
      if (client) {
        await client.stop();
        client = undefined;
      }
      await startClient();
    })
  );
  startClient().catch((error) => {
    vscode.window.showErrorMessage(`lutaml-lml-lsp failed to start: ${error}`);
  });
}

function deactivate() {
  return client ? client.stop() : undefined;
}

module.exports = { activate, deactivate };
