# shellcheck shell=bash
# Disposable integration-root staging for scripts/test-gate.sh.
#
# Relies on the gate's `repo_root`, `tmp_root` and `project_yml`, and sets its
# `integration_root`. Also defines the XcodeGen reproducibility leg, which sets
# `native_project` and uses the gate's `fail`, `require_tool` and
# `run_bounded_native_command`.

# Signing inputs that XcodeGen resolves relative to the generated project; the
# xcodebuild legs must find them there so nothing reads or writes the checkout.
wilted_gate_xcodegen_inputs=(
  WiltedMac/Info.plist
  WiltedMac/WiltedMac.entitlements
  WiltedMac/WiltedMacProduction.entitlements
  WiltediOS/Info.plist
  WiltediOS/WiltediOS.entitlements
  WiltediOS/WiltediOSProduction.entitlements
  WiltediOSIntents/Info.plist
  WiltediOSIntents/WiltediOSIntents.entitlements
  WiltediOSIntents/WiltediOSIntentsProduction.entitlements
  WiltedWatch/Info.plist
)

prepare_integration_root() {
  integration_root="$tmp_root/integration-root"
  mkdir -p "$integration_root/WiltedKit" "$integration_root/Producer" "$integration_root/CloudSync" "$integration_root/Playback" "$integration_root/scripts"
  cp "$project_yml" "$integration_root/project.yml"
  cp -R "$repo_root/Shared" "$repo_root/WiltedMac" "$repo_root/WiltedMacTests" \
    "$repo_root/WiltedMacUITests" "$repo_root/WiltediOS" "$repo_root/WiltediOSTests" \
    "$repo_root/WiltediOSIntents" "$repo_root/WiltedWatch" "$repo_root/WiltedWatchTests" \
    "$repo_root/WiltediOSUITests" "$repo_root/WiltediOS27UITests" "$integration_root/"
  cp "$repo_root/WiltedKit/Package.swift" "$integration_root/WiltedKit/Package.swift"
  cp -R "$repo_root/WiltedKit/Sources" "$repo_root/WiltedKit/Tests" "$integration_root/WiltedKit/"
  cp "$repo_root/Producer/Package.swift" "$integration_root/Producer/Package.swift"
  cp -R "$repo_root/Producer/Sources" "$repo_root/Producer/Tests" "$integration_root/Producer/"
  cp -R "$repo_root/Producer/Workers" "$integration_root/Producer/"
  mkdir -p "$integration_root/Producer/Runtime"
  cp -R "$repo_root/Producer/Runtime/src" "$integration_root/Producer/Runtime/"
  # The Cloud prepare tests check their failure codes and size bounds against the job's sources.
  if [[ -d "$repo_root/Server" ]]; then
    mkdir -p "$integration_root/Server"
    cp "$repo_root/Server/"*.py "$integration_root/Server/"
  fi
  cp "$repo_root/scripts/stage-worker-sources.sh" "$integration_root/scripts/stage-worker-sources.sh"
  # WiltedMacControlEndToEndTests runs the shipped client, so it has to be staged beside the sources.
  cp "$repo_root/scripts/wilted-ctl" "$integration_root/scripts/wilted-ctl"
  cp "$repo_root/CloudSync/Package.swift" "$integration_root/CloudSync/Package.swift"
  cp -R "$repo_root/CloudSync/Sources" "$repo_root/CloudSync/Tests" "$integration_root/CloudSync/"
  cp "$repo_root/Playback/Package.swift" "$integration_root/Playback/Package.swift"
  cp -R "$repo_root/Playback/Sources" "$repo_root/Playback/Tests" "$integration_root/Playback/"
}

generated_project_path() {
  find "$1" -maxdepth 1 -type d -name '*.xcodeproj' -print -quit
}

stage_worker_source_inputs() {
  local project_root="$1"
  mkdir -p "$project_root/Producer/Runtime" "$project_root/scripts"
  cp -R "$integration_root/Producer/Workers" "$project_root/Producer/"
  cp -R "$integration_root/Producer/Runtime/src" "$project_root/Producer/Runtime/"
  cp "$integration_root/scripts/stage-worker-sources.sh" "$project_root/scripts/stage-worker-sources.sh"
}

stage_generated_project_inputs() {
  local project_root="$1" project_file
  # XcodeGen resolves plist and entitlement paths relative to the generated
  # project, while the disposable project lives under tmp_root. Keep every
  # referenced signing input in the generated project so xcodebuild never
  # reads or writes the checkout.
  for project_file in "${wilted_gate_xcodegen_inputs[@]}"; do
    mkdir -p "$project_root/$(dirname "$project_file")"
    cp "$integration_root/$project_file" "$project_root/$project_file"
  done
  stage_worker_source_inputs "$project_root"
}

leg_xcodegen_reproducible() {
  [[ -f "$integration_root/project.yml" ]] || fail "missing integration XcodeGen source"
  require_tool xcodegen

  local check_reproducibility=1
  if declare -F wilted_gate_xcodegen_reproducibility_requested >/dev/null &&
    ! wilted_gate_xcodegen_reproducibility_requested; then
    check_reproducibility=0
  fi

  local first="$tmp_root/generated-first"
  mkdir -p "$first"
  run_bounded_native_command xcodegen generate --spec "$integration_root/project.yml" --project "$first" --project-root "$integration_root"
  stage_generated_project_inputs "$first"

  local first_project
  first_project="$(generated_project_path "$first")"
  [[ -n "$first_project" ]] || fail 'XcodeGen produced no .xcodeproj'

  if [[ "$check_reproducibility" -eq 1 ]]; then
    local second="$tmp_root/generated-second"
    mkdir -p "$second"
    run_bounded_native_command xcodegen generate --spec "$integration_root/project.yml" --project "$second" --project-root "$integration_root"
    stage_generated_project_inputs "$second"

    local second_project
    second_project="$(generated_project_path "$second")"
    [[ -n "$second_project" ]] || fail 'XcodeGen produced no .xcodeproj'
    diff -ru "$first_project" "$second_project"
    # shellcheck disable=SC2034 # read by the later xcodebuild legs
    native_project="$first_project"
    printf 'native.xcodegen.reproducible project=%s\n' "$(basename "$first_project")"
    return 0
  fi

  # shellcheck disable=SC2034 # read by the later xcodebuild legs
  native_project="$first_project"
  printf 'native.xcodegen.generated project=%s\n' "$(basename "$first_project")"
}
