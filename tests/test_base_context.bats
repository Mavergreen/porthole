#!/usr/bin/env bats
# platform: host-agnostic -- inspect the actual assembled context, not build-script text
@test "base build context contains every local COPY source including screen helper" {
  local w
  w=$(mktemp -d "${TMPDIR:-/tmp}/pbasectx.XXXXXX")
  mkdir -p "$w/bin"
  cat > "$w/bin/docker" <<'EOF'
#!/bin/sh
[ "$1" = build ] || exit 99
for context do :; done
awk '$1 == "COPY" && $0 !~ / --from=/ { for (i=2;i<NF;i++) if ($i !~ /^--/) print $i }' "$context/Dockerfile" |
while IFS= read -r file; do
  [ -e "$context/$file" ] || { echo "missing context source: $file"; exit 42; }
done || exit 42
echo 'context complete'
exit 43
EOF
  chmod +x "$w/bin/docker"
  run env PATH="$w/bin:$PATH" sh "$BATS_TEST_DIRNAME/../build/build-base-image.sh" demo:test
  rm -rf "$w"
  [ "$status" -eq 43 ] || { echo "$output"; return 1; }
  [[ "$output" == *'context complete'* ]] || false
}
