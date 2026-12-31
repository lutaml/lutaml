# frozen_string_literal: true

require "spec_helper"
require "json"

RSpec.describe "LML editor integration fixtures" do
  let(:repo_root) { File.expand_path("../../../..", __dir__) }
  let(:vscode_root) { File.join(repo_root, "editors", "vscode") }
  let(:neovim_config) { File.join(repo_root, "editors", "neovim", "lml.lua") }

  def read_json(path)
    JSON.parse(File.read(path))
  end

  it "ships a VS Code language extension that launches lutaml-lml-lsp" do
    manifest = read_json(File.join(vscode_root, "package.json"))
    languages = manifest.dig("contributes", "languages")
    grammar = manifest.dig("contributes", "grammars").first

    expect(manifest["main"]).to eq("./extension.js")
    expect(languages.map { |language| language["id"] }).to contain_exactly("lml", "lutaml")
    expect(languages.flat_map { |language| language["extensions"] })
      .to contain_exactly(".lml", ".lutaml")
    expect(File.file?(File.join(vscode_root, manifest["main"]))).to be(true)
    expect(File.file?(File.join(vscode_root, grammar["path"]))).to be(true)

    extension = File.read(File.join(vscode_root, "extension.js"))
    expect(extension).to include("lutaml-lml-lsp")
    expect(extension).to include("LUTAML_LML_LSP")
    expect(extension).to include("vscode-languageclient")

    grammar_json = read_json(File.join(vscode_root, grammar["path"]))
    expect(grammar_json["scopeName"]).to eq("source.lml")
    expect(grammar_json["patterns"]).not_to be_empty
  end

  it "ships VS Code tasks for fmt, fmt --check, and lint" do
    tasks = read_json(File.join(vscode_root, "tasks.json")).fetch("tasks")
    commands = tasks.map { |task| task["command"] }

    expect(commands).to include("lutaml lml fmt ${file}")
    expect(commands).to include("lutaml lml fmt --check ${relativeFile}")
    expect(commands).to include("lutaml lml lint ${file}")
  end

  it "ships a Neovim configuration for lml and lutaml files" do
    lua = File.read(neovim_config)

    expect(lua).to include("lutaml-lml-lsp")
    expect(lua).to include("vim.filetype.add")
    expect(lua).to include("lml = \"lml\"")
    expect(lua).to include("lutaml = \"lutaml\"")
    expect(lua).to include("vim.lsp.buf.format")
    expect(lua).to include("lml-package.json")
    expect(lua).to include("BufWritePre")
  end

  it "documents the tooling and the published package example" do
    tooling = File.read(File.join(repo_root, "docs", "_guides", "lml-tooling.adoc"))
    registry = File.read(File.join(repo_root, "docs", "_guides", "lml-package-registry.adoc"))
    index = File.read(File.join(repo_root, "docs", "_guides", "index.adoc"))

    expect(tooling).to include("lutaml lml fmt --check")
    expect(tooling).to include("lutaml lml lint")
    expect(tooling).to include("lutaml-lml-lsp")
    expect(tooling).to include("editors/vscode")
    expect(tooling).to include("editors/neovim/lml.lua")
    expect(tooling).to include("Not supported")
    expect(registry).to include("examples/lml-packages")
    expect(registry).to include("lml-package.json")
    expect(registry).to include("lml-registry.json")
    expect(index).to include("lml-tooling")
    expect(index).to include("lml-package-registry")
  end
end
