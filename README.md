# nixllm

Self-hosted LLM serving where the model store is the registry. One shared
llama-swap + llama.cpp broker owns every model on the GPU; LiteLLM runs in
front of it as a single OpenAI-compatible endpoint. The llama-swap
configuration is generated from the contents of the model store by a shell
script, so it is a derived artifact rather than a file maintained by hand.

The repository is one of the `nix*` family of repositories, each of which
owns one concern of a NixOS fleet. `nixllm` owns the LLM serving lane.

## What the repository provides

- **`nixidyModules.serving`** — a nixidy module (`modules/serving`) that
  renders the serving lane: a `llama-broker` Deployment running llama-swap on
  a ROCm llama.cpp image, a `litellm` Deployment and Service, a
  `llama-broker` Service, the `litellm-config` ConfigMap with LiteLLM's
  configuration, and the `llm-serving-gen` ConfigMap containing
  `gen-llama-swap.sh`. A `gen-init` init container generates the llama-swap
  config before the broker starts, and a `gen` sidecar re-runs the generator
  on a timer.
- **`systemManagerModules.tools`** — a host-side package-selection module
  (`modules/system-manager.nix`, importing `modules/tools.nix`) that maps a
  list of tool names to separate official-repository and AUR package lists.
  It does not install a GPU runtime.
- **`lib`** — an empty attribute set.
- **`checks`** — per-system render and catalogue tests (see below).

The generator (`modules/serving/gen-llama-swap.sh`) scans the mounted store
to a depth of two directories for `*.gguf` files. It routes serving mode by
the immediate subdirectory: `embeddings` to embedding mode, `rerankers` to
reranking mode, anything else to chat mode. Shard sets named
`-NNNNN-of-NNNNN` collapse to their first member, with the size taken as the
sum of the set. A model serves under its filename stem (minus any shard
suffix) unless the `generator.aliases` option maps a stable name to its
store-relative path. A file named `<model>.gguf.env` beside the model is
sourced if present and its `EXTRA` value is appended to the llama-server
flags. The generated file is only replaced when its content changes, so a
no-op scan does not trigger a llama-swap reload.

The fit gate uses the live VRAM total read from
`<sysMountPath>/class/drm/card*/device/<vramTotalAttr>`, falling back to
`generator.vramFallbackBytes`. A model larger than
`vram total - generator.reserveBytes` is skipped if it is dense, or if it is
a Mixture-of-Experts model whose size also reaches or exceeds the RAM ceiling
(`generator.ramCeilingPercent` of total system RAM, read from
`/proc/meminfo`, falling back to `generator.ramFallbackKb`). An oversized
Mixture-of-Experts model below the RAM ceiling is served; chat models are
launched with llama.cpp's `--fit on --fit-target <reserveBytes in MiB>`, so
offload is decided at launch against free VRAM. Models smaller than
`generator.smallModelBytes` get `generator.npSmall` parallel slots; larger
models, and all reranking models, get one slot.

The module implements behaviours B4, B10, B14 and B15 of the
[nixgpu contract](https://github.com/corbet-nix/nixgpu-corbet-ch/blob/main/CONTRACT.md).
GPU device infrastructure (device tokens, the priority-class ladder, VRAM
pressure handling) is not provided here; the module only consumes that
contract through the `gpu.*` options.

## Flake outputs

| Output | Value |
|---|---|
| `description` | `nixllm - self-hosted LLM serving where the model store IS the registry` |
| `nixidyModules.serving` | `./modules/serving` |
| `nixidyModules.default` | the same module as `nixidyModules.serving` |
| `systemManagerModules.tools` | `./modules/system-manager.nix` |
| `lib` | `{ }` |
| `checks.<system>.*` | render and catalogue checks, for `x86_64-linux` and `aarch64-linux` |
| `formatter.<system>` | `nixfmt` from nixpkgs, for both systems |

There are no `nixosModules`, `homeManagerModules` or `packages` outputs.

## Usage

The serving module is evaluated through nixidy's `mkEnv` and rendered to
manifests. `modelStoreHostPath`, `gpu.nodeSelector` and
`gpu.hsaOverrideGfxVersion` have no default and must be set.

`flake.nix`:

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    nixidy = {
      url = "github:arnarg/nixidy";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixllm.url = "github:corbet-nix/nixllm-corbet-ch";
  };

  outputs = { nixpkgs, nixidy, nixllm, ... }:
    let
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      env = nixidy.lib.mkEnv {
        inherit pkgs;
        modules = [
          nixllm.nixidyModules.serving
          ./values.nix
        ];
      };
    in {
      packages.x86_64-linux.default = env.environmentPackage;
    };
}
```

`values.nix`:

```nix
{
  nixidy.target.repository = "https://example.org/example-org/example-gitops.git";
  nixidy.target.branch = "main";

  nixllm.serving = {
    enable = true;

    # Required: absolute host path to the model store root.
    modelStoreHostPath = "/srv/models";
    modelMounts = [ "embeddings" "rerankers" "chat" ];

    gpu = {
      # Required: this cluster's label convention for GPU-bearing nodes.
      nodeSelector = { gpu = "amd"; };
      # Required: this card's ROCm override; use "" if ROCm supports the card natively.
      hsaOverrideGfxVersion = "10.3.0";
    };

    # Optional: an existing Secret holding LiteLLM's DATABASE_URL.
    litellm.databaseSecretName = "litellm-database";

    # Optional: pin stable app-facing model names.
    generator.aliases = {
      "chat-default" = "chat/Example-Chat-Model-Q8_0.gguf";
      "embed-default" = "embeddings/Example-Embedding-Model-F16.gguf";
    };
  };
}
```

The LiteLLM master key is read from an existing Secret named by
`litellm.existingSecretName` (default `litellm-secrets`), key
`litellm.masterKeySecretKey` (default `LITELLM_MASTER_KEY`). The module does
not create that Secret. LiteLLM proxies every request to the broker at
`http://llama-broker.<namespace>.svc.cluster.local:<brokerPort>/v1` using a
wildcard model entry.

The tools module only declares package intent for a host reconciler:

```nix
{
  imports = [ inputs.nixllm.systemManagerModules.tools ];

  nixllm.tools = [ "lmstudio" "whisper-cpp" ];
  # Result:
  #   nixllm.archPackages = [ "whisper-cpp" ];
  #   nixllm.aurPackages  = [ "lmstudio-bin" ];
}
```

## Options

### `nixllm.serving`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixllm.serving.enable` | bool | `false` | Enable the serving module. |
| `nixllm.serving.namespace` | str | `"llm"` | Namespace for the broker and LiteLLM Deployments. |
| `nixllm.serving.appName` | str | `"llm-serving"` | Name of the generated nixidy/Argo application; override it to adopt an existing application in place. |
| `nixllm.serving.createNamespace` | bool | `true` | Whether the application creates its own namespace. |
| `nixllm.serving.project` | str | `"apps"` | nixidy AppProject the application is filed under. |
| `nixllm.serving.modelStoreHostPath` | str | **required** | Absolute host path to the model-store root. |
| `nixllm.serving.modelMounts` | list of str | `[ "embeddings" "rerankers" ]` | Store subdirectories to bind-mount read-only, one hostPath volume each. Volume names lowercase the entry and replace `.` and `_` with `-`. |
| `nixllm.serving.storeMountPath` | str | `"/models"` | In-pod mount root for the model subdirectories; the generator's `STORE`. |
| `nixllm.serving.sysHostPath` | str | `"/sys"` | Host path bind-mounted read-only for live VRAM readings. |
| `nixllm.serving.brokerPort` | port | `8080` | Port llama-swap listens on and LiteLLM targets. |

### `nixllm.serving.gpu`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixllm.serving.gpu.priorityClassName` | str | `"gpu-interactive"` | PriorityClass for the broker pod. |
| `nixllm.serving.gpu.nodeSelector` | attrs of str | **required** | Node selector restricting the broker to GPU-bearing nodes. |
| `nixllm.serving.gpu.deviceResourceName` | str | `"devic.es/rocm-compute"` | Extended-resource name the broker requests. |
| `nixllm.serving.gpu.deviceResourceCount` | positive int | `1` | Number of device-resource slots requested. |
| `nixllm.serving.gpu.managedLabelKey` | str | `"nixgpu.corbet.ch/managed"` | Pod label key marking the broker as nixgpu-managed (set to `"true"`). |
| `nixllm.serving.gpu.engineLabelKey` | str | `"nixgpu.corbet.ch/engine"` | Pod label key naming the GPU engine. |
| `nixllm.serving.gpu.engineLabelValue` | str | `"compute"` | Value for `engineLabelKey`. |
| `nixllm.serving.gpu.hsaOverrideGfxVersion` | str | **required** | `HSA_OVERRIDE_GFX_VERSION` passed to the broker container; `""` omits the variable. |

### `nixllm.serving.images`

| Option | Type | Default |
|---|---|---|
| `nixllm.serving.images.llamaSwapExtractor` | str | `ghcr.io/mostlygeek/llama-swap:cpu@sha256:d7198db443239bdd8161ee9250376636ed40abc98b58ff83838c6b9fffed9d37` |
| `nixllm.serving.images.llamaCpp` | str | `ghcr.io/ggml-org/llama.cpp:server-rocm@sha256:c39b292d5928055fc3202ee1e8a12852e8c40a912e062d8575ae99969e1f85d6` |
| `nixllm.serving.images.gen` | str | `busybox:stable@sha256:73aaf090f3d85aa34ee199857f03fa3a95c8ede2ffd4cc2cdb5b94e566b11662` |
| `nixllm.serving.images.litellm` | str | `ghcr.io/berriai/litellm:main-latest@sha256:abf2a5f7d023696afeeafd623d9524225f65deb977b531da9304cd130e6958be` |

### `nixllm.serving.litellm`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixllm.serving.litellm.existingSecretName` | str | `"litellm-secrets"` | Existing Secret holding the master key; not created by this module. |
| `nixllm.serving.litellm.masterKeySecretKey` | str | `"LITELLM_MASTER_KEY"` | Key within that Secret. |
| `nixllm.serving.litellm.databaseSecretName` | null or str | `null` | Optional existing Secret holding LiteLLM's PostgreSQL URL; enables durable virtual keys and usage accounting. |
| `nixllm.serving.litellm.databaseUrlSecretKey` | str | `"DATABASE_URL"` | Key within `databaseSecretName`. |
| `nixllm.serving.litellm.port` | port | `4000` | Port LiteLLM listens on. |
| `nixllm.serving.litellm.clusterIP` | null or str | `null` | Optional fixed ClusterIP for the LiteLLM Service. |
| `nixllm.serving.litellm.requestTimeout` | positive int | `900` | LiteLLM's `request_timeout` in seconds. |

### `nixllm.serving.generator`

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixllm.serving.generator.pollIntervalSeconds` | positive int | `60` | Interval between refresh-sidecar store scans. |
| `nixllm.serving.generator.outputConfigPath` | str | `"/config.d/config.yaml"` | In-pod path the generator writes the llama-swap config to. |
| `nixllm.serving.generator.sysMountPath` | str | `"/host/sys"` | In-pod mount path for `sysHostPath`; the generator's `SYS`. |
| `nixllm.serving.generator.vramTotalAttr` | str | `"mem_info_vram_total"` | sysfs attribute read for total VRAM. Mirrors `nixgpu.sysfs.vramTotalAttr` when nixgpu is imported into the same environment; used as the fallback otherwise. |
| `nixllm.serving.generator.reserveBytes` | unsigned int | `2147483648` | VRAM headroom reserved for KV cache and runtime overhead. |
| `nixllm.serving.generator.ttlSeconds` | positive int | `300` | llama-swap idle TTL before an unused model unloads. |
| `nixllm.serving.generator.healthCheckTimeoutSeconds` | positive int | `900` | llama-swap `healthCheckTimeout`, sized for the slowest cold load. |
| `nixllm.serving.generator.skipDirs` | list of str | `[ ]` | Store subdirectory names to exclude from the scan. |
| `nixllm.serving.generator.aliases` | attrs of str | `{ }` | Stable model name to store-relative `.gguf` path. |
| `nixllm.serving.generator.vramFallbackBytes` | unsigned int | `17163091968` | VRAM total used when the sysfs reading is unavailable. |
| `nixllm.serving.generator.ramFallbackKb` | unsigned int | `131072000` | System RAM total (KiB) used when `/proc/meminfo` is unreadable. |
| `nixllm.serving.generator.ramCeilingPercent` | int between 1 and 100 | `80` | Percentage of RAM an oversized Mixture-of-Experts model may occupy before it is skipped. |
| `nixllm.serving.generator.smallModelBytes` | unsigned int | `6442450944` | Size below which a model gets `npSmall` parallel slots. |
| `nixllm.serving.generator.npSmall` | positive int | `4` | Parallel slot count for models under `smallModelBytes`. |
| `nixllm.serving.generator.contextSizeChat` | positive int | `16384` | Context window for chat-mode models. |
| `nixllm.serving.generator.contextSizeEmbedRerank` | positive int | `8192` | Context window for embedding- and reranking-mode models. |
| `nixllm.serving.generator.batchSizeEmbedRerank` | positive int | `8192` | Batch and micro-batch size for embedding- and reranking-mode models. |

### `nixllm` (tools module)

| Option | Type | Default | Purpose |
|---|---|---|---|
| `nixllm.tools` | list of one of the catalogue names below | `[ ]` | Workstation tools to declare. |
| `nixllm.archPackages` | list of str | read-only | Selected official-repository Arch package names. |
| `nixllm.aurPackages` | list of str | read-only | Selected AUR package names. |

Catalogue names, accepted by `nixllm.tools`, and the Arch package each
selects:

| Tool name | Arch package | Repository |
|---|---|---|
| `anythingllm-cli` | `anythingllm-cli-bin` | AUR |
| `intel-llm` | `intel-llm` | AUR |
| `intel-llm-convert` | `intel-llm-convert` | AUR |
| `litert-lm` | `litert-lm` | AUR |
| `llama-cpp-sycl` | `llama-cpp`, `ggml-sycl` | official |
| `lmstudio` | `lmstudio-bin` | AUR |
| `openvino-genai` | `openvino-genai-bin` | AUR |
| `python-openai` | `python-openai` | official |
| `python-openai-whisper` | `python-openai-whisper` | official |
| `python-transformers` | `python-transformers` | official |
| `whisper-cpp` | `whisper-cpp` | official |

## Checks and tests

`checks.<system>` exists for `x86_64-linux` and `aarch64-linux`:

| Check | What it verifies |
|---|---|
| `serving-renders` | `nixidy.lib.mkEnv` builds an environment from the values of `nixidyModules` (both keys name the same module) plus `examples/all/values.nix`; the resulting `environmentPackage` is the check output. |
| `sysfs-attr-mirror-absent` | With no `nixgpu` namespace in the environment, the rendered `llama-broker` Deployment carries `VRAM_TOTAL_ATTR` `mem_info_vram_total` at least twice (the `gen-init` container and the `gen` sidecar). |
| `sysfs-attr-mirror-present` | With a stand-in module declaring `nixgpu.sysfs.vramTotalAttr = "vram_total_bytes_v2"`, the rendered value changes to match it. |
| `sysfs-attr-mirror-renamed` | With a stand-in module declaring only `nixgpu.deviceTokens.enable`, the rendered value falls back to `mem_info_vram_total`. |
| `sysfs-attr-mirror-warning-absent` | No mirror-drift warning is present on `applications.llm-serving.warnings` when nixgpu is absent. |
| `sysfs-attr-mirror-warning-present` | No warning when nixgpu's option resolves correctly. |
| `sysfs-attr-mirror-warning-renamed` | A warning is present when nixgpu contributes options but `nixgpu.sysfs.vramTotalAttr` does not resolve. |
| `tool-catalogue` | Evaluates `modules/tools.nix` with all eleven catalogue names and asserts the exact split between `nixllm.archPackages` and `nixllm.aurPackages`, including multi-package `llama-cpp-sycl`, empty selection, and deduplication. |
| `gen-llama-swap` | Runs `modules/serving/gen-llama-swap.sh` under `pkgs.busybox` against a synthetic store and fake sysfs VRAM reading; asserts POSIX syntax, mode routing, aliases, shard collapsing, `SKIP_DIRS`, per-model `.gguf.env`, dense and Mixture-of-Experts fit gates, small-model concurrency, sysfs fallback, and idempotent no-op preservation. |
| `serving-options` | Renders `modules/serving/default.nix` with `examples/all/values.nix` plus focused overrides; asserts DNS-1123 `modelMounts` volume names, empty `hsaOverrideGfxVersion` omission, optional `litellm.databaseSecretName` and `litellm.clusterIP`, `appName` override, and `generator.outputConfigPath` propagation. |

The three mirror cases and the three warning cases are produced by
`checks/sysfs-attr-mirror.nix` using stand-in modules rather than the nixgpu
flake, so the check does not add a nixgpu dependency. The catalogue check is
`checks/tool-catalogue.nix`; it returns a `pkgs.writeText` derivation on
success and throws on failure.

`nix flake check` evaluates and builds these outputs. CI selection is
declared in `.ci/ccid.toml`, which defines the check selectors `native`,
`eval`, `list` and `all-systems`:

- the `verify` job, wired to `.forgejo/workflows/ci.yml`, runs on pushes to
  `main`, pull requests and manual dispatch, and selects `native,list`;
- the `heavy` job, wired to `.forgejo/workflows/heavy.yml`, is manual only and
  selects `all-systems`.

Both jobs execute `bash .ci/run-cached.sh`, which accepts `native,eval,list`,
`native,list` or `all-systems` and runs each selected check through the
shared `ccid` runner with content-keyed result reuse. The `eval` selector is
declared in `.ci/ccid.toml` but is not selected by either job.

## Relationship to the sibling repositories

The only flake inputs are `nixpkgs` (`nixos-unstable`) and `nixidy`
(`github:arnarg/nixidy`, with its `nixpkgs` input following this repository's
`nixpkgs`). No sibling `nix*` repository is a flake input, and no sibling
repository lists this one as an input.

- **nixgpu** — not a flake dependency. When nixgpu's modules are imported
  into the same nixidy environment as `nixllm.serving`, the module reads
  `config.nixgpu.sysfs.vramTotalAttr` and uses it for `VRAM_TOTAL_ATTR`. If
  nixgpu contributes anything under `nixgpu.*` but that option does not
  resolve, the module falls back to `generator.vramTotalAttr` and adds a
  warning to `applications.<appName>.warnings`. If nixgpu is absent, the
  fallback is used silently. The `gpu.deviceResourceName`,
  `gpu.priorityClassName` and the managed/engine label keys carry the nixgpu
  contract values; their defaults are in the option tables above.
- **nixk3s** — not a flake dependency. The module emits nixidy applications,
  which is the rendering step of the nixidy → Argo CD delivery path.
- **nixapps** — not a flake dependency. The comment in `flake.nix` describes
  the `serving` module as having graduated out of the sibling app cookbook.

## Repository layout

| Path | Contents |
|---|---|
| `flake.nix` | Flake inputs and outputs. |
| `modules/serving/default.nix` | The `nixllm.serving` nixidy module. |
| `modules/serving/gen-llama-swap.sh` | Store scanner and llama-swap config generator. |
| `modules/tools.nix` | The `nixllm.tools`, `nixllm.archPackages` and `nixllm.aurPackages` options. |
| `modules/system-manager.nix` | `systemManagerModules.tools` entry point; imports `modules/tools.nix`. |
| `lib/tools.nix` | The tool catalogue that `nixllm.tools` selects from. |
| `examples/all/values.nix` | Placeholder values used by the render checks. |
| `checks/sysfs-attr-mirror.nix` | The VRAM-attribute mirror checks. |
| `checks/tool-catalogue.nix` | The tool-catalogue split check. |
| `checks/gen-llama-swap.nix` | The offline `gen-llama-swap.sh` generator check. |
| `checks/serving-options.nix` | The serving option branch render checks. |
| `.ci/ccid.toml` | CI check selectors and job definitions. |
| `.ci/run-cached.sh` | CI entry point that runs the selected checks. |
| `site/` | Static project page. |

## Licence

Outbound licence is `MIT OR Apache-2.0`. See `LICENSE-MIT` and `LICENSE-APACHE`; every source file carries `SPDX-License-Identifier: MIT OR Apache-2.0`.
