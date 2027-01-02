#!/usr/bin/env bash

workdir="${GITHUB_WORKSPACE}/build"
docker_files=$(find "${workdir}/" -name "bareos-*.tar" 2>/dev/null)
rm_tags=()
rm_tags_dockerhub=()
declare -A blocked_build_tags
declare -A repo_primary_seen
declare -A repo_dockerhub_seen

mkdir -p "${workdir}/sarif"

digest_file="${workdir}/pushed_digests.txt"
: > "${digest_file}"

strip_tag() {
  local ref="$1" tag
  tag="${ref##*:}"
  if [[ "${tag}" == */* ]]; then
    printf '%s\n' "${ref}"
  else
    printf '%s\n' "${ref%:*}"
  fi
}

record_digest() {
  local ref="$1" output="$2" digest name
  digest=$(printf '%s' "${output}" | grep -oE 'sha256:[0-9a-f]{64}' | tail -1)
  if [[ -n "${digest}" ]]; then
    name=$(strip_tag "${ref}")
    echo "${name}@${digest}" >> "${digest_file}"
  fi
}

# Docker Hub's Hub API access token is short-lived (~5 minutes). Any caller
# that needs one must fetch it right before use, not reuse a token obtained
# earlier in the run — the primary-registry prune loop alone can take
# several minutes (each regctl call is a real network round-trip), which is
# long enough for a token minted before it to expire by the time Docker
# Hub's own turn comes up. Prints nothing and returns the header file path
# on success; prints a warning and returns non-zero on failure.
dockerhub_authenticate() {
  local response_file token header_file
  response_file=$(mktemp)
  chmod 600 "${response_file}"
  if ! (set -o pipefail
        jq -n '{identifier: env.INPUT_DOCKERHUB_USER, secret: env.INPUT_DOCKERHUB_PASS}' \
          | curl --fail -sS -H 'Content-Type: application/json' --data-binary @- \
              https://hub.docker.com/v2/auth/token) > "${response_file}"; then
    echo "::warning:: failed to authenticate to Docker Hub API" >&2
    rm -f "${response_file}"
    return 1
  fi
  token=$(jq -r '.access_token' < "${response_file}")
  rm -f "${response_file}"
  if [[ -z "${token}" || "${token}" == "null" ]]; then
    echo "::warning:: failed to authenticate to Docker Hub API" >&2
    return 1
  fi
  header_file=$(mktemp)
  chmod 600 "${header_file}"
  printf 'Authorization: Bearer %s\n' "${token}" > "${header_file}"
  printf '%s' "${header_file}"
}

# Enable experimental feature in Docker
export DOCKER_CLI_EXPERIMENTAL="enabled"

# wizcli reads these automatically for scan/tag; no separate auth step needed
export WIZ_CLIENT_ID="${INPUT_WIZ_CLIENT_ID}"
export WIZ_CLIENT_SECRET="${INPUT_WIZ_CLIENT_SECRET}"

# Fixed set of Wiz policies enforced on every container-image scan
wiz_policies='[ddl] Default secrets policy,[ddl] Default sensitive data policy,[ddl] Default software license policy,[ddl] Default vulnerabilities policy'

# Strip any http/https scheme prefix and trailing slash
registry="${INPUT_REGISTRY#https://}"
registry="${registry#http://}"
registry="${registry%/}"
registry="${registry%%[[:space:]]}"

# Docker Hub is an optional second push target, alongside the primary
# registry above. Images are already scanned once against the primary
# registry tag below; the Docker Hub retag/push reuses that scan result
# instead of scanning the same image content again.
dockerhub_enabled=0
if [[ -n "${INPUT_DOCKERHUB_USER:-}" && -n "${INPUT_DOCKERHUB_PASS:-}" ]]; then
  dockerhub_enabled=1
  dockerhub_prefix="${INPUT_DOCKERHUB_IMAGE_PREFIX:-darkvex/bareos}"
fi

# Load Dockerfiles
echo ::group::Load Dockerfile
echo "${docker_files}"
for file in $docker_files; do
  docker load --input "$file"
done
echo ::endgroup::

HAS_ERROR=0

# Connect to the primary registry
if ! printf '%s' "${INPUT_DOCKER_PASS}" | docker login "${registry}" -u "${INPUT_DOCKER_USER}" --password-stdin; then
  echo "::error:: docker login failed for primary registry ${registry}"
  exit 1
fi

# Connect to Docker Hub, if enabled. Docker Hub is optional, so a failure
# here must not abort primary-registry pushes that would otherwise succeed.
if [[ ${dockerhub_enabled} -eq 1 ]]; then
  if ! printf '%s' "${INPUT_DOCKERHUB_PASS}" | docker login -u "${INPUT_DOCKERHUB_USER}" --password-stdin; then
    echo "::error:: docker login failed for Docker Hub; skipping all Docker Hub pushes for this run"
    HAS_ERROR=1
    dockerhub_enabled=0
  fi
fi

# Push tags and manfiests
echo ::group::Push build tags
while read -r app version arch app_path ; do
  build_tag=${version}
  img_prefix="${INPUT_IMAGE_PREFIX:-${registry}/${GITHUB_REPOSITORY}}"
  re='^[0-9]+-alpine.*$'
  if [[ $version =~ $re ]] ; then
    build_tag="${version}-${arch}"
  fi
  # Re-tag local image with registry-qualified name then push
  local_name="bareos-${app}:${build_tag}"
  remote_name="${img_prefix}-${app}:${build_tag}"
  docker tag "${local_name}" "${remote_name}"
  sarif_file="${workdir}/sarif/${app}-${build_tag}.sarif"
  wiz_scan_ok=1
  if ! wizcli scan container-image "${remote_name}" \
      --dockerfile "${app_path}/Dockerfile" \
      --policies="${wiz_policies}" \
      --sarif-output-file "${sarif_file}"; then
    wiz_scan_ok=0
  fi
  if [[ -s "${sarif_file}" ]]; then
    # Directory uploads require a stable, unique category for every SARIF run.
    if ! jq --arg category "wiz/${app}-${build_tag}" \
        '.runs |= (to_entries | map(.value.automationDetails.id = ($category + "-" + (.key | tostring) + "/") | .value))' \
        "${sarif_file}" > "${sarif_file}.tmp"; then
      echo "::warning:: Failed to add a unique category to ${sarif_file}"
      rm -f "${sarif_file}" "${sarif_file}.tmp"
    else
      mv "${sarif_file}.tmp" "${sarif_file}"
    fi
  else
    rm -f "${sarif_file}" "${sarif_file}.tmp"
  fi
  if [[ ${wiz_scan_ok} -eq 0 ]]; then
    echo "::error:: Wiz scan failed for ${remote_name}; not publishing"
    HAS_ERROR=1
    blocked_build_tags["${app}|${build_tag}"]=1
  else
    if [[ $version =~ $re ]] ; then
      rm_tags+=("${img_prefix}-${app}:${build_tag}")
    fi
    push_output=$(docker push "${remote_name}" 2>&1)
    push_rc=$?
    printf '%s\n' "${push_output}"
    if [[ ${push_rc} -eq 0 ]]; then
      wizcli tag "${remote_name}"
      repo_primary_seen["$(strip_tag "${remote_name}")"]=1
      if [[ ! $version =~ $re ]] ; then
        record_digest "${remote_name}" "${push_output}"
      fi
    else
      echo "::error:: docker push failed for ${remote_name}"
      HAS_ERROR=1
    fi
    if [[ ${dockerhub_enabled} -eq 1 ]]; then
      dockerhub_name="${dockerhub_prefix}-${app}:${build_tag}"
      if [[ $version =~ $re ]] ; then
        rm_tags_dockerhub+=("${dockerhub_prefix}-${app}:${build_tag}")
      fi
      docker tag "${local_name}" "${dockerhub_name}"
      dockerhub_push_output=$(docker push "${dockerhub_name}" 2>&1)
      dockerhub_push_rc=$?
      printf '%s\n' "${dockerhub_push_output}"
      if [[ ${dockerhub_push_rc} -eq 0 ]]; then
        repo_dockerhub_seen["$(strip_tag "${dockerhub_name}")"]=1
        if [[ ! $version =~ $re ]] ; then
          record_digest "${dockerhub_name}" "${dockerhub_push_output}"
        fi
      else
        echo "::error:: docker push failed for ${dockerhub_name}"
        HAS_ERROR=1
      fi
    fi
  fi
done < "${workdir}/app_build.txt"
echo ::endgroup::

echo ::group::Push additional tags
while read -r build_app s_tag t_tag ; do
  img_prefix="${INPUT_IMAGE_PREFIX:-${registry}/${GITHUB_REPOSITORY}}"
  # Push additional tags for Ubuntu
  if [[ $s_tag =~ ^[a-z0-9]+-ubuntu.*$ ]]; then
    if [[ -n "${blocked_build_tags["${build_app}|${s_tag}"]:-}" ]]; then
      echo "::warning:: skipping ${img_prefix}-${build_app}:${t_tag}, source ${build_app}:${s_tag} was blocked by Wiz scan"
    else
      docker tag "${img_prefix}-${build_app}:${s_tag}" \
        "${img_prefix}-${build_app}:${t_tag}"
      tag_push_output=$(docker push "${img_prefix}-${build_app}:${t_tag}" 2>&1)
      tag_push_rc=$?
      printf '%s\n' "${tag_push_output}"
      if [[ ${tag_push_rc} -eq 0 ]]; then
        wizcli tag "${img_prefix}-${build_app}:${t_tag}"
        record_digest "${img_prefix}-${build_app}:${t_tag}" "${tag_push_output}"
      else
        echo "::error:: docker push failed for ${img_prefix}-${build_app}:${t_tag}"
        HAS_ERROR=1
      fi
    fi
  fi
  # Create and push manifest for Alpine, from whichever per-arch tags were
  # actually built for this version (see app_build.txt) — not every alpine
  # version supports the same arch set.
  if [[ $s_tag =~ ^[a-z0-9]+-alpine.*$ ]]; then
    manifest_refs=()
    while read -r arch; do
      if [[ -z "${blocked_build_tags["${build_app}|${s_tag}-${arch}"]:-}" ]]; then
        manifest_refs+=("${img_prefix}-${build_app}:${s_tag}-${arch}")
      fi
    done < <(awk -v app="${build_app}" -v tag="${s_tag}" \
        '$1 == app && $2 == tag { print $3 }' "${workdir}/app_build.txt" | sort -u)
    if [[ ${#manifest_refs[@]} -eq 0 ]]; then
      echo "::error:: no per-arch tags found in app_build.txt for ${build_app}:${s_tag}, skipping manifest"
    elif ! docker manifest create "${img_prefix}-${build_app}:${t_tag}" "${manifest_refs[@]}"; then
      echo "::error:: docker manifest create failed for ${img_prefix}-${build_app}:${t_tag}"
      HAS_ERROR=1
    else
      manifest_push_output=$(docker manifest push "${img_prefix}-${build_app}:${t_tag}" 2>&1)
      manifest_push_rc=$?
      printf '%s\n' "${manifest_push_output}"
      if [[ ${manifest_push_rc} -eq 0 ]]; then
        record_digest "${img_prefix}-${build_app}:${t_tag}" "${manifest_push_output}"
      else
        echo "::error:: docker manifest push failed for ${img_prefix}-${build_app}:${t_tag}"
        HAS_ERROR=1
      fi
    fi
  fi
  if [[ ${dockerhub_enabled} -eq 1 ]]; then
    if [[ $s_tag =~ ^[a-z0-9]+-ubuntu.*$ ]]; then
      if [[ -z "${blocked_build_tags["${build_app}|${s_tag}"]:-}" ]]; then
        docker tag "${dockerhub_prefix}-${build_app}:${s_tag}" \
          "${dockerhub_prefix}-${build_app}:${t_tag}"
        dockerhub_tag_push_output=$(docker push "${dockerhub_prefix}-${build_app}:${t_tag}" 2>&1)
        dockerhub_tag_push_rc=$?
        printf '%s\n' "${dockerhub_tag_push_output}"
        if [[ ${dockerhub_tag_push_rc} -eq 0 ]]; then
          record_digest "${dockerhub_prefix}-${build_app}:${t_tag}" "${dockerhub_tag_push_output}"
        else
          echo "::error:: docker push failed for ${dockerhub_prefix}-${build_app}:${t_tag}"
          HAS_ERROR=1
        fi
      fi
    fi
    if [[ $s_tag =~ ^[a-z0-9]+-alpine.*$ ]]; then
      dockerhub_manifest_refs=()
      while read -r arch; do
        if [[ -z "${blocked_build_tags["${build_app}|${s_tag}-${arch}"]:-}" ]]; then
          dockerhub_manifest_refs+=("${dockerhub_prefix}-${build_app}:${s_tag}-${arch}")
        fi
      done < <(awk -v app="${build_app}" -v tag="${s_tag}" \
          '$1 == app && $2 == tag { print $3 }' "${workdir}/app_build.txt" | sort -u)
      if [[ ${#dockerhub_manifest_refs[@]} -eq 0 ]]; then
        echo "::error:: no per-arch tags found in app_build.txt for ${build_app}:${s_tag}, skipping Docker Hub manifest"
      elif ! docker manifest create "${dockerhub_prefix}-${build_app}:${t_tag}" "${dockerhub_manifest_refs[@]}"; then
        echo "::error:: docker manifest create failed for ${dockerhub_prefix}-${build_app}:${t_tag}"
        HAS_ERROR=1
      else
        dockerhub_manifest_push_output=$(docker manifest push "${dockerhub_prefix}-${build_app}:${t_tag}" 2>&1)
        dockerhub_manifest_push_rc=$?
        printf '%s\n' "${dockerhub_manifest_push_output}"
        if [[ ${dockerhub_manifest_push_rc} -eq 0 ]]; then
          record_digest "${dockerhub_prefix}-${build_app}:${t_tag}" "${dockerhub_manifest_push_output}"
        else
          echo "::error:: docker manifest push failed for ${dockerhub_prefix}-${build_app}:${t_tag}"
          HAS_ERROR=1
        fi
      fi
    fi
  fi
done < "${workdir}/tag_build.txt"
echo ::endgroup::

# Clean Alpine build_tag (amd/arm)
echo ::group::Clean
if [[ ${#rm_tags[@]} -gt 0 ]]; then
  for tag in "${rm_tags[@]}"; do
    if regctl tag delete "${tag}" \
        --host "reg=${registry},tls=enabled" \
        --ignore-missing; then
      echo "removed: ${tag}"
    else
      echo "::warning:: failed to delete tag ${tag}"
    fi
  done
fi

dockerhub_auth_header_file=""
if [[ ${dockerhub_enabled} -eq 1 && ${#rm_tags_dockerhub[@]} -gt 0 ]]; then
  dockerhub_auth_header_file=$(dockerhub_authenticate) || dockerhub_auth_header_file=""
fi

if [[ ${#rm_tags_dockerhub[@]} -gt 0 && -n "${dockerhub_auth_header_file}" ]]; then
  for tag in "${rm_tags_dockerhub[@]}"; do
    ns_repo="${tag%%:*}"
    dh_tag_name="${tag##*:}"
    dh_namespace="${ns_repo%%/*}"
    dh_repo="${ns_repo#*/}"
    dockerhub_delete_status=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE \
      -H @"${dockerhub_auth_header_file}" \
      "https://hub.docker.com/v2/repositories/${dh_namespace}/${dh_repo}/tags/${dh_tag_name}/")
    if [[ "${dockerhub_delete_status}" =~ ^(200|202|204|404)$ ]]; then
      echo "removed: ${tag}"
    else
      echo "::warning:: failed to delete Docker Hub tag ${tag}"
    fi
  done
fi
[[ -n "${dockerhub_auth_header_file}" ]] && rm -f "${dockerhub_auth_header_file}"
echo ::endgroup::

# Prune orphaned legacy cosign sig/att tags: cosign v3 writes both signatures
# and attestations as OCI 1.1 subject-linked referrers (creating no new
# sha256-<hex>.sig or .att tags), so this loop is kept as a transition-window
# cleanup for pre-existing legacy tags. Any sha256-<hex>.sig / .att tag in a
# repo touched this run whose digest doesn't match any *other, real* tag
# currently in that repo is orphaned — nothing human-readable points at what
# it signs — and once a repo has zero legacy sig/att tags left, the delete
# loops harmlessly no-op (pruned=0 kept=0). The live set is derived from the
# registry's own current tags, not from pushed_digests.txt: a version can be
# live in a registry without being part of this run at all (e.g. a deprecated
# version excluded from CI but whose previously published tags are
# intentionally left in place — see CLAUDE.md's "Deprecated versions"
# section), so pushed_digests.txt is never a complete live-digest set on its
# own, only a record of what changed.
#
# Only runs when this job had zero errors: a partial run (a blocked Wiz
# scan, a failed push) can leave a tag this job normally touches pointing at
# whatever digest a prior run left it at, and that's still a live registry
# tag this loop would see and use — so this gate isn't strictly required for
# correctness the way it is for the pushed_digests.txt-based design this
# replaced, but a run with errors is a bad time to be deleting anything, so
# keep it.
echo ::group::Prune
sig_att_re='^sha256-([0-9a-f]{64})\.(sig|att)$'
pruned_count=0
kept_count=0

if [[ ${HAS_ERROR} -ne 0 ]]; then
  echo "Skipping prune: this run had errors."
else
  for repo in "${!repo_primary_seen[@]}"; do
    if ! tags=$(regctl tag ls "${repo}" --host "reg=${registry},tls=enabled" 2>/dev/null); then
      echo "::warning:: failed to list tags for ${repo}; skipping prune for this repo"
      continue
    fi
    live=" "
    sig_att_tags=()
    # "Every real tag's digest resolved" is the invariant the delete loop
    # below relies on — a failed or empty lookup must never be silently
    # treated as "that tag doesn't exist", since that's exactly what makes
    # its sig/att tags look orphaned. Fail closed: skip this whole repo.
    live_complete=1
    while IFS= read -r tag; do
      [[ -z "${tag}" ]] && continue
      if [[ "${tag}" =~ ${sig_att_re} ]]; then
        sig_att_tags+=("${tag}")
      else
        digest_output=$(regctl image digest "${repo}:${tag}" --host "reg=${registry},tls=enabled" 2>&1)
        digest_rc=$?
        hexdigest=$(printf '%s' "${digest_output}" | grep -oE 'sha256:[0-9a-f]{64}' | tail -1)
        hexdigest="${hexdigest#sha256:}"
        if [[ ${digest_rc} -ne 0 || -z "${hexdigest}" ]]; then
          echo "::warning:: could not resolve digest for ${repo}:${tag}; skipping prune for this repo: ${digest_output}"
          live_complete=0
          break
        fi
        live+="${hexdigest} "
      fi
    done <<< "${tags}"
    if [[ ${live_complete} -ne 1 ]]; then
      continue
    fi
    for tag in "${sig_att_tags[@]}"; do
      [[ "${tag}" =~ ${sig_att_re} ]] || continue
      hexdigest="${BASH_REMATCH[1]}"
      if [[ "${live}" == *" ${hexdigest} "* ]]; then
        kept_count=$((kept_count + 1))
      elif regctl tag delete "${repo}:${tag}" \
          --host "reg=${registry},tls=enabled" \
          --ignore-missing; then
        echo "pruned: ${repo}:${tag}"
        pruned_count=$((pruned_count + 1))
      else
        echo "::warning:: failed to prune tag ${repo}:${tag}"
      fi
    done
  done

  # Fresh token, not the one (if any) obtained above for the rm_tags_dockerhub
  # cleanup: the primary-registry loop just above can take several minutes
  # (a real network round-trip per tag), long enough for that earlier token
  # to have expired by now.
  prune_dockerhub_auth_header_file=""
  if [[ ${dockerhub_enabled} -eq 1 && ${#repo_dockerhub_seen[@]} -gt 0 ]]; then
    prune_dockerhub_auth_header_file=$(dockerhub_authenticate) || prune_dockerhub_auth_header_file=""
  fi
  if [[ -n "${prune_dockerhub_auth_header_file}" ]]; then
    for repo in "${!repo_dockerhub_seen[@]}"; do
      dh_namespace="${repo%%/*}"
      dh_repo="${repo#*/}"
      live=" "
      # Collect every orphan candidate across all pages before deleting any
      # of them — deleting mid-pagination shifts page offsets and silently
      # skips tags on later pages. A tag's own live/real status can also be
      # confirmed only after every page has been seen.
      orphan_candidates=()
      # Same fail-closed invariant as the primary-registry loop above: a
      # real tag with a missing/null digest must abort this repo's prune,
      # not just be skipped, or its sig/att tags look orphaned.
      live_complete=1
      next_url="https://hub.docker.com/v2/repositories/${dh_namespace}/${dh_repo}/tags/?page_size=100"
      while [[ -n "${next_url}" && "${next_url}" != "null" && ${live_complete} -eq 1 ]]; do
        # An expired/invalid token (or any other Hub API hiccup) returns a
        # body like {"message":"unauthorized",...} — no "results" key at
        # all. That's a different failure than "a real tag has no digest
        # field" and needs its own check: without it, `.results[]` on a
        # non-array just iterates zero times, which looks identical to
        # "this page had no matching tags" and lets the whole prune for this
        # repo silently no-op instead of failing closed. The fresh token
        # fetched above should make this a non-issue in practice, but a
        # short retry costs nothing and covers any other transient hiccup;
        # if it's still malformed after 3 attempts, fail closed for this
        # repo same as everywhere else here.
        page_ok=0
        for attempt in 1 2 3; do
          tags_response=$(curl -sS -H @"${prune_dockerhub_auth_header_file}" "${next_url}")
          results_type=$(printf '%s' "${tags_response}" | jq -r 'if type == "object" and has("results") then (.results | type) else "invalid" end' 2>/dev/null)
          if [[ "${results_type}" == "array" ]]; then
            page_ok=1
            break
          fi
          [[ ${attempt} -lt 3 ]] && sleep "$((attempt * 2))"
        done
        if [[ ${page_ok} -ne 1 ]]; then
          echo "::warning:: unexpected Docker Hub tags response for ${repo} after 3 attempts; skipping prune for this repo"
          live_complete=0
          break
        fi
        while IFS=$'\t' read -r name digest; do
          [[ -z "${name}" ]] && continue
          if [[ "${name}" =~ ${sig_att_re} ]]; then
            orphan_candidates+=("${name}")
          else
            hexdigest="${digest#sha256:}"
            if [[ -z "${hexdigest}" || "${hexdigest}" == "null" ]]; then
              echo "::warning:: Docker Hub tag ${repo}:${name} has no resolvable digest; skipping prune for this repo"
              live_complete=0
              break
            fi
            live+="${hexdigest} "
          fi
        done < <(printf '%s' "${tags_response}" | jq -r '.results[] | [.name, .digest] | @tsv')
        next_url=$(printf '%s' "${tags_response}" | jq -r '.next // empty')
      done
      if [[ ${live_complete} -ne 1 ]]; then
        continue
      fi
      for tag in "${orphan_candidates[@]}"; do
        [[ "${tag}" =~ ${sig_att_re} ]] || continue
        hexdigest="${BASH_REMATCH[1]}"
        if [[ "${live}" == *" ${hexdigest} "* ]]; then
          kept_count=$((kept_count + 1))
        else
          dockerhub_prune_status=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE \
            -H @"${prune_dockerhub_auth_header_file}" \
            "https://hub.docker.com/v2/repositories/${dh_namespace}/${dh_repo}/tags/${tag}/")
          if [[ "${dockerhub_prune_status}" =~ ^(200|202|204|404)$ ]]; then
            echo "pruned: ${repo}:${tag}"
            pruned_count=$((pruned_count + 1))
          else
            echo "::warning:: failed to prune Docker Hub tag ${repo}:${tag}"
          fi
        fi
      done
    done
    [[ -n "${prune_dockerhub_auth_header_file}" ]] && rm -f "${prune_dockerhub_auth_header_file}"
  fi

  echo "Prune summary: pruned=${pruned_count} kept=${kept_count}"
fi

echo ::endgroup::

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "pushed_digests_file=build/pushed_digests.txt" >> "${GITHUB_OUTPUT}"
fi

if [[ ${HAS_ERROR} -ne 0 ]]; then
  exit 1
fi

#EOF
