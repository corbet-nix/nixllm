# SPDX-License-Identifier: MIT OR Apache-2.0
# Offline check for the option branches of modules/serving/default.nix that
# the plain render check does not distinguish: DNS-1123 modelMounts volume
# names, omitting HSA_OVERRIDE_GFX_VERSION when the override is empty, the
# optional LiteLLM database secret and clusterIP, and appName /
# generator.outputConfigPath propagation.
{
  pkgs,
  nixidy,
  servingModule,
  valuesModule,
}:
let
  lib = pkgs.lib;

  mkEnv =
    extraModules:
    nixidy.lib.mkEnv {
      inherit pkgs;
      modules = [
        servingModule
        valuesModule
      ]
      ++ extraModules;
    };

  render = extraModules: (mkEnv extraModules).environmentPackage;

  base = render [ ];

  mounts = render [
    {
      nixllm.serving.modelMounts = [
        "embeddings"
        "rerankers"
        "Qwen3.5_MoE"
      ];
    }
  ];

  hsaEmpty = render [
    { nixllm.serving.gpu.hsaOverrideGfxVersion = lib.mkForce ""; }
  ];

  databaseNull = render [
    { nixllm.serving.litellm.databaseSecretName = lib.mkForce null; }
  ];

  clusterIPSet = render [
    { nixllm.serving.litellm.clusterIP = "192.0.2.42"; }
  ];

  custom = render [
    {
      nixllm.serving.appName = lib.mkForce "custom-llm";
      nixllm.serving.generator.outputConfigPath = lib.mkForce "/var/run/swap/models.yaml";
    }
  ];
in
pkgs.runCommand "nixllm-serving-options" { } ''
  assert_contains() {
    if ! grep -Fq -e "$2" "$1"; then
      echo "FAIL: expected to find [$2] in $1" >&2
      echo "--- $1 ---" >&2
      cat "$1" >&2
      exit 1
    fi
  }

  assert_not_contains() {
    if grep -Fq -e "$2" "$1"; then
      echo "FAIL: expected NOT to find [$2] in $1" >&2
      echo "--- $1 ---" >&2
      cat "$1" >&2
      exit 1
    fi
  }

  baseBroker="${base}/llm-serving/Deployment-llama-broker.yaml"
  baseLitellm="${base}/llm-serving/Deployment-litellm.yaml"
  baseService="${base}/llm-serving/Service-litellm.yaml"
  mountsBroker="${mounts}/llm-serving/Deployment-llama-broker.yaml"
  hsaBroker="${hsaEmpty}/llm-serving/Deployment-llama-broker.yaml"
  databaseLitellm="${databaseNull}/llm-serving/Deployment-litellm.yaml"
  clusterService="${clusterIPSet}/llm-serving/Service-litellm.yaml"
  customBroker="${custom}/custom-llm/Deployment-llama-broker.yaml"

  # 1. modelMounts DNS-1123 volume-name sanitization; mount and host paths
  #    keep the entry verbatim.
  assert_contains "$mountsBroker" "name: models-qwen3-5-moe"
  assert_contains "$mountsBroker" "mountPath: /models/Qwen3.5_MoE"
  assert_contains "$mountsBroker" "path: /var/lib/example/models/Qwen3.5_MoE"

  # 2. Empty hsaOverrideGfxVersion omits the env var; the base render carries it.
  assert_contains "$baseBroker" "HSA_OVERRIDE_GFX_VERSION"
  assert_contains "$baseBroker" "value: 10.3.0"
  assert_not_contains "$hsaBroker" "HSA_OVERRIDE_GFX_VERSION"

  # 3. Null databaseSecretName omits DATABASE_URL; the base render carries it.
  assert_contains "$baseLitellm" "DATABASE_URL"
  assert_contains "$baseLitellm" "name: example-litellm-database"
  assert_not_contains "$databaseLitellm" "DATABASE_URL"

  # 4. clusterIP: absent by default, rendered when set (RFC 5737 TEST-NET-1).
  assert_not_contains "$baseService" "clusterIP:"
  assert_contains "$clusterService" "clusterIP: 192.0.2.42"

  # 5. appName override and outputConfigPath propagation.
  [ -f "$customBroker" ] || { echo "FAIL: expected $customBroker to exist" >&2; exit 1; }
  [ ! -e "${custom}/llm-serving" ] || { echo "FAIL: expected ${custom}/llm-serving to not exist" >&2; exit 1; }
  assert_contains "$customBroker" "mountPath: /var/run/swap"
  assert_contains "$customBroker" "--config /var/run/swap/models.yaml"
  assert_contains "$customBroker" "value: /var/run/swap/models.yaml"

  # 6. Extractor image is pinned by immutable digest in the base render.
  assert_contains "$baseBroker" "ghcr.io/mostlygeek/llama-swap:cpu@sha256:d7198db443239bdd8161ee9250376636ed40abc98b58ff83838c6b9fffed9d37"

  touch "$out"
''
