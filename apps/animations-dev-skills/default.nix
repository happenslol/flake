{
  writeShellApplication,
  coreutils,
  curl,
  jq,
}:
# Replaces `npx @animationsdev/install`, which sends the token over plain HTTP
# and writes to every coding agent it detects. Rerun to update the skills.
# omp, pi and the Antigravity CLI all read ~/.agents/skills.
writeShellApplication {
  name = "animations-dev-skills";
  runtimeInputs = [coreutils curl jq];
  text = ''
    token_file="''${1:-/run/secrets/animations_dev_token}"
    skills_dirs=("$HOME/.claude/skills" "$HOME/.agents/skills")

    token="$(cat "$token_file")"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT

    # The URL goes through stdin to keep the token out of the process list.
    printf 'url = "https://animations.dev/api/install?token=%s"\n' "$token" \
      | curl --fail --silent --show-error --max-time 30 --config - --output "$tmp/manifest.json"

    jq -e '
      def safe: test("^[A-Za-z0-9_-][A-Za-z0-9._-]*$");
      (.skills | length > 0) and all(.skills[]; (.name | safe) and all(.files[]; .name | safe))
    ' "$tmp/manifest.json" >/dev/null || {
      echo "animations.dev returned an unexpected manifest" >&2
      exit 1
    }

    jq -r '.skills[] | .name as $skill | .files[] | [$skill, .name, (.content | @base64)] | @tsv' "$tmp/manifest.json" \
      | while IFS=$'\t' read -r skill file content; do
        for dir in "''${skills_dirs[@]}"; do
          mkdir -p "$dir/$skill"
          printf '%s' "$content" | base64 -d > "$dir/$skill/$file"
        done
      done

    echo "Installed $(jq '.skills | length' "$tmp/manifest.json") animations.dev skills into ''${skills_dirs[*]}"
  '';
}
