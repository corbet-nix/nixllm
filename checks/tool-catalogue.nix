# SPDX-License-Identifier: MIT OR Apache-2.0
{
  lib,
  pkgs,
  toolsModule,
}:
let
  check = name: ok: detail: { inherit name ok detail; };
  eval =
    values:
    (lib.evalModules {
      modules = [
        toolsModule
        values
      ];
    }).config;
  all = eval {
    nixllm.tools = [
      "anythingllm-cli"
      "intel-llm"
      "intel-llm-convert"
      "litert-lm"
      "llama-cpp-sycl"
      "lmstudio"
      "openvino-genai"
      "python-openai"
      "python-openai-whisper"
      "python-transformers"
      "whisper-cpp"
    ];
  };
  single = eval { nixllm.tools = [ "llama-cpp-sycl" ]; };
  empty = eval { };
  duplicates = eval {
    nixllm.tools = [
      "llama-cpp-sycl"
      "llama-cpp-sycl"
      "lmstudio"
      "lmstudio"
    ];
  };
  results = [
    (check "tools/official-packages-stay-out-of-aur" (
      all.nixllm.archPackages == [
        "llama-cpp"
        "ggml-sycl"
        "python-openai"
        "python-openai-whisper"
        "python-transformers"
        "whisper-cpp"
      ]
    ) "got: ${builtins.toJSON all.nixllm.archPackages}")
    (check "tools/aur-packages-stay-out-of-pacman" (
      all.nixllm.aurPackages == [
        "anythingllm-cli-bin"
        "intel-llm"
        "intel-llm-convert"
        "litert-lm"
        "lmstudio-bin"
        "openvino-genai-bin"
      ]
    ) "got: ${builtins.toJSON all.nixllm.aurPackages}")
    (check "tools/llama-cpp-sycl-emits-engine-and-backend" (
      single.nixllm.archPackages == [
        "llama-cpp"
        "ggml-sycl"
      ]
      && single.nixllm.aurPackages == [ ]
    ) "got: ${builtins.toJSON { inherit (single.nixllm) archPackages aurPackages; }}")
    (check "tools/empty-selection-emits-empty-lists" (
      empty.nixllm.archPackages == [ ] && empty.nixllm.aurPackages == [ ]
    ) "got: ${builtins.toJSON { inherit (empty.nixllm) archPackages aurPackages; }}")
    (check "tools/duplicate-selections-are-deduplicated" (
      duplicates.nixllm.archPackages == [
        "llama-cpp"
        "ggml-sycl"
      ]
      && duplicates.nixllm.aurPackages == [ "lmstudio-bin" ]
    ) "got: ${builtins.toJSON { inherit (duplicates.nixllm) archPackages aurPackages; }}")
  ];
  failed = lib.filter (result: !result.ok) results;
in
if failed == [ ] then
  # A real derivation, not `builtins.toFile` — a flake `checks.<system>.<name>` output must be one
  # (drvPath and all) or `nix flake check` rejects it with "is not a derivation" even though the
  # tests above all passed. `pkgs.writeText` matches the sibling `sysfs-attr-mirror.nix` check's use
  # of `pkgs.runCommand` for the same reason.
  pkgs.writeText "nixllm-tool-catalogue"
    "all ${toString (builtins.length results)} NixLLM tool-catalogue tests passed\n"
else
  throw "nixllm tool-catalogue tests failed: ${builtins.toJSON failed}"
