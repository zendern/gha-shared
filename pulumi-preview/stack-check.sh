#!/usr/bin/env bash
# Is $STACK of the Pulumi project in the current directory deployed yet?
#
# A stack that was never deployed has no state, and creating it would need a
# state write that a read-only preview role does not have. For one, this points
# Pulumi.yaml at a throwaway local backend instead, so the preview shows every
# resource as a create (or an import, for adopted resources).
#
# Reads the S3 location from backend.url in Pulumi.yaml. Sets new=true|false.
set -euo pipefail

fail() {
	echo "::error title=pulumi-preview::$1"
	exit 1
}

name="$(sed -nE "s/^name:[[:space:]]*[\"']?([^\"'[:space:]]+).*/\1/p" Pulumi.yaml)"
url="$(sed -nE "/^backend:/,/^[^[:space:]#]/s/^[[:space:]]+url:[[:space:]]*[\"']?([^\"'[:space:]]+).*/\1/p" Pulumi.yaml)"
# A qualified name (organization/project/stack) would look for the wrong key and
# preview a deployed stack as new.
[[ "$STACK" != */* ]] || fail "stack-name must be a bare name such as prod, got '$STACK'."
[[ -n "$name" ]] || fail "Pulumi.yaml has no name."
[[ "$url" == s3://* ]] || fail "backend.url in Pulumi.yaml must be an s3:// URL, got '$url'."

# s3://bucket[/prefix][?region=...]
location="${url#s3://}"
query=""
if [[ "$location" == *\?* ]]; then
	query="${location#*\?}"
	location="${location%%\?*}"
fi
bucket="${location%%/*}"
prefix="${location#"$bucket"}"
prefix="${prefix#/}"
prefix="${prefix%/}"
key="${prefix:+$prefix/}.pulumi/stacks/$name/$STACK.json"

args=(s3api list-objects-v2 --bucket "$bucket" --prefix "$key" --query 'Contents[].Key' --output text)
if [[ "&$query" =~ \&region=([^\&]+) ]]; then
	args+=(--region "${BASH_REMATCH[1]}")
fi
listed="$(aws "${args[@]}")"
# The CLI prints "None" for an empty listing, so no output means the check broke.
[[ -n "$listed" ]] || fail "Could not list the state of $name/$STACK: aws printed nothing."

# The state is <stack>.json, or .json.gz/.json.zst when compressed. The prefix
# also matches .bak files, which outlive a removed stack, so those don't count.
if tr '\t' '\n' <<<"$listed" | grep -qxF -e "$key" -e "$key.gz" -e "$key.zst"; then
	echo "new=false" >>"$GITHUB_OUTPUT"
	exit 0
fi

state="$RUNNER_TEMP/pulumi-state"
mkdir -p "$state"
# Through a copy, since sed -i differs between GNU and BSD.
sed -E "/^backend:/,/^[^[:space:]#]/s|^([[:space:]]+url:).*|\1 file://$state|" Pulumi.yaml >"$RUNNER_TEMP/Pulumi.yaml"
cp "$RUNNER_TEMP/Pulumi.yaml" Pulumi.yaml
echo "new=true" >>"$GITHUB_OUTPUT"
echo "> Stack \`$name/$STACK\` is not deployed yet; previewing a first deploy." >>"$GITHUB_STEP_SUMMARY"
