#!/usr/bin/env bash
# Tests stack-check.sh against a fake `aws`. Run: ./pulumi-preview/stack-check_test.sh
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/stack-check.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/stack-check.XXXXXX")" # left for the OS to clear
failures=0

mkdir "$tmp/bin"
cat >"$tmp/bin/aws" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >"$AWS_ARGS"
[[ "$FAKE_KEYS" == fail ]] && exit 254
echo "$FAKE_KEYS"
FAKE
chmod +x "$tmp/bin/aws"

# run <listed keys|fail> <backend url> [stack]: runs the script in a fresh
# project. `aws --output text` separates keys with tabs and prints None for none.
run() {
	dir="$(mktemp -d "$tmp/case.XXXXXX")"
	printf 'name: my-app\nruntime: go\nbackend:\n  # where state lives\n  url: %s\n' "$2" >"$dir/Pulumi.yaml"
	cp "$dir/Pulumi.yaml" "$dir/before.yaml"
	: >"$dir/output"
	status=0
	(cd "$dir" && PATH="$tmp/bin:$PATH" FAKE_KEYS="$1" AWS_ARGS="$dir/args" STACK="${3:-prod}" \
		RUNNER_TEMP="$dir/runner" GITHUB_OUTPUT="$dir/output" GITHUB_STEP_SUMMARY="$dir/summary" \
		bash "$script") >"$dir/log" 2>&1 || status=$?
}

check() {
	local name="$1"
	shift
	if "$@"; then
		echo "ok   $name"
	else
		echo "FAIL $name"
		sed 's/^/     /' "$dir/log"
		failures=$((failures + 1))
	fi
}

lacks() { ! grep -q -- "$1" "$2"; }

url='s3://state-bucket/some/prefix?region=us-east-1'
key=some/prefix/.pulumi/stacks/my-app/prod.json

run "$key" "$url"
check "deployed: succeeds" test "$status" = 0
check "deployed: new=false" grep -qx new=false "$dir/output"
check "deployed: keeps the backend" cmp -s "$dir/Pulumi.yaml" "$dir/before.yaml"
check "deployed: reads the bucket" grep -q -- '--bucket state-bucket ' "$dir/args"
check "deployed: reads the prefix" grep -q -- '--prefix some/prefix/.pulumi/stacks/my-app/prod.json ' "$dir/args"
check "deployed: reads the region" grep -q -- '--region us-east-1' "$dir/args"

run "$key"$'\t'"$key.bak" "$url"
check "state and its .bak: new=false" grep -qx new=false "$dir/output"

for ext in gz zst; do
	run "$key.$ext" "$url"
	check "compressed .$ext state: new=false" grep -qx new=false "$dir/output"
done

# `pulumi stack rm` leaves the backup behind.
run "$key.bak"$'\t'"$key.gz.bak" "$url"
check "only backups: succeeds" test "$status" = 0
check "only backups: new=true" grep -qx new=true "$dir/output"

run None "$url"
check "new stack: succeeds" test "$status" = 0
check "new stack: new=true" grep -qx new=true "$dir/output"
check "new stack: local backend" grep -qx "  url: file://$dir/runner/pulumi-state" "$dir/Pulumi.yaml"
check "new stack: backend folder exists" test -d "$dir/runner/pulumi-state"
check "new stack: says so in the summary" grep -q 'my-app/prod.*not deployed yet' "$dir/summary"

run .pulumi/stacks/my-app/prod.json 's3://state-bucket'
check "no prefix, no region: succeeds" test "$status" = 0
check "no prefix: key starts at .pulumi" grep -q -- '--prefix .pulumi/stacks/my-app/prod.json ' "$dir/args"
check "no region: leaves it to the environment" lacks --region "$dir/args"

for keys in '' fail; do
	run "$keys" "$url"
	check "listing '$keys': fails" test "$status" != 0
	check "listing '$keys': sets no output" test ! -s "$dir/output"
	check "listing '$keys': keeps the backend" cmp -s "$dir/Pulumi.yaml" "$dir/before.yaml"
done

run None 'gs://state-bucket/prefix'
check "not S3: fails" test "$status" != 0
check "not S3: says why" grep -q '::error.*s3://' "$dir/log"

run None "$url" organization/my-app/prod
check "qualified stack name: fails" test "$status" != 0
check "qualified stack name: says why" grep -q '::error.*stack-name' "$dir/log"
check "qualified stack name: keeps the backend" cmp -s "$dir/Pulumi.yaml" "$dir/before.yaml"

if ((failures > 0)); then
	echo "$failures failed"
	exit 1
fi
