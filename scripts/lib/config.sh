# shellcheck shell=bash
# REPO_ROOT is set by the script that sources this:
# shellcheck disable=SC2154
# ──────────────────────────────────────────────────────────────────────────────
# scripts/lib/config.sh — read an env's settings the way Terraform reads them
#
# cfg_load has `terraform console` evaluate env/<ENV>.tfvars(.json) against
# examples/self-deploy/root/variables.tf, so scripts see defaults and
# validations exactly as the apply will. Needs no `terraform init`.
#
# Usage, from a script that set REPO_ROOT and runs with set -euo pipefail:
#   source "${SCRIPT_DIR}/lib/config.sh"
#   cfg_load "${ENV}"                 # sets CFG_FILE; exits on invalid settings
#   REGION=$(cfg_get region)          # "" when null; nested keys: a.b
#   if cfg_bool manage_dns_zone; then ...
# ──────────────────────────────────────────────────────────────────────────────

# Prints the settings file for an env. Exit 1: there isn't one. Exit 2: there
# are two, and Terraform reads only the one it's given.
cfg_file_for() {
  local json="${REPO_ROOT}/env/$1.tfvars.json" hcl="${REPO_ROOT}/env/$1.tfvars"
  if [[ -f "${json}" && -f "${hcl}" ]]; then
    echo "ERROR: both ${hcl} and ${json} exist. Keep the one with this env's real settings and remove the other." >&2
    return 2
  fi
  if [[ -f "${json}" ]]; then
    echo "${json}"
  elif [[ -f "${hcl}" ]]; then
    echo "${hcl}"
  else
    return 1
  fi
}

# The loaded settings file as a -var-file path relative to
# examples/self-deploy/{root,cicd}, where the scripts run terraform.
cfg_var_file() {
  echo "../../../env/${CFG_FILE##*/}"
}

# One line: older Terraform versions' console doesn't take multi-line input.
# base64 because console prints strings HCL-escaped ("${" comes out as
# "$${"), which isn't JSON. No sensitive variables: console would print the
# whole value as "(sensitive value)".
cfg_expr() {
  local fields
  fields=$(awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); names[++c] = n; next }
    /^[ \t]*sensitive[ \t]*=[ \t]*true/ { sens[c] = 1 }
    END { for (i = 1; i <= c; i++) if (!sens[i]) { printf "%s%s = var.%s", sep, names[i], names[i]; sep = ", " } }
  ' "$1")
  echo "base64encode(jsonencode({${fields}}))"
}

# The variables in the given variables.tf that have no default.
cfg_required() {
  awk '
    /^variable "/ { n = $2; gsub(/"/, "", n); names[++c] = n; next }
    /^[ \t]*default[ \t]*=/ { def[c] = 1 }
    END { for (i = 1; i <= c; i++) if (!def[i]) { printf "%s%s", sep, names[i]; sep = ", " } }
  ' "$1"
}

cfg_load() {
  local env="$1" rc=0 tmp out b64
  CFG_FILE=$(cfg_file_for "${env}") || rc=$?
  if [[ ${rc} -eq 1 ]]; then
    echo "ERROR: no settings for '${env}' -- expected ${REPO_ROOT}/env/${env}.tfvars.json or ${REPO_ROOT}/env/${env}.tfvars." >&2
  fi
  [[ ${rc} -eq 0 ]] || exit 1

  tmp=$(mktemp -d)
  cp "${REPO_ROOT}/examples/self-deploy/root/variables.tf" "${tmp}/"
  # console exits 0 and still prints the value when a validation fails, and
  # prints warnings to stdout, so the value is picked out by its shape. Both
  # streams go through the pipe: through snap's terraform wrapper, stderr
  # redirected to a file arrives empty.
  out=$(cd "${tmp}" && TF_INPUT=0 terraform console -no-color -var-file="${CFG_FILE}" <<<"$(cfg_expr "${tmp}/variables.tf")" 2>&1) || true
  b64=$(grep -E '^"[A-Za-z0-9+/=]+"$' <<<"${out}" | tail -1 | tr -d '"' || true)
  if [[ -z "${b64}" ]] || grep -q '^Error:' <<<"${out}"; then
    echo "ERROR: couldn't read the settings in ${CFG_FILE}:" >&2
    if grep -q '^Error:' <<<"${out}"; then
      awk '/^Error:/ {p = 1} /^Warning:/ || /^"[A-Za-z0-9+\/=]+"$/ {p = 0} p' <<<"${out}" >&2
    else
      echo "  a required setting is missing. These have no default: $(cfg_required "${tmp}/variables.tf")" >&2
    fi
    rm -rf "${tmp:?}"
    exit 1
  fi
  rm -rf "${tmp:?}"
  CFG_JSON=$(jq -rn --arg b "${b64}" '$b | @base64d')
}

# cfg_get <key>: the setting's value; nested keys as "a.b". Prints "" for
# null, true/false for booleans, JSON for lists and objects.
cfg_get() {
  jq -r --arg k "$1" 'getpath($k | split(".")) | if . == null then "" elif type == "string" then . else tojson end' <<<"${CFG_JSON}"
}

cfg_bool() {
  [[ "$(cfg_get "$1")" == "true" ]]
}

# cfg_path <key>: a file-path setting (tls.cert_file, ...) resolved the way
# examples/self-deploy/root resolves it -- relative to the repo root.
cfg_path() {
  local p
  p=$(cfg_get "$1")
  [[ -n "${p}" ]] || return 0
  [[ "${p}" == \~/* ]] && p="${HOME}/${p#\~/}"
  if [[ "${p}" == /* ]]; then
    echo "${p}"
  else
    echo "${REPO_ROOT}/${p}"
  fi
}

# ── A copy of the settings next to the state ─────────────────────────────────
# env/ is gitignored, so it exists only where the env was deployed from. The
# copy lets self-deploy-destroy.sh run elsewhere; the state in the same
# bucket already holds these values.
CFG_TLS_FILES="cert_file key_file chain_file"

# cfg_bucket <env> <region> <account ID>: the state bucket's name. S3 bucket
# names are global, hence the account ID.
cfg_bucket() {
  echo "ekai-terraform-state-$1-$2-$3"
}

# cfg_write_backend <env> <bucket> <region> <env value>
cfg_write_backend() {
  local state
  for state in combined cicd; do
    cat >"${REPO_ROOT}/env/backend-$1$([[ ${state} == cicd ]] && echo -cicd).tfbackend" <<EOT
bucket  = "$2"
key     = "$4/${state}.tfstate"
region  = "$3"
encrypt = true
EOT
  done
}

# The settings file's name, as given to the scripts: the IAM user and its
# policies are named after it, not after the settings' env value.
cfg_name() {
  local name="${CFG_FILE##*/}"
  name=${name%.json}
  echo "${name%.tfvars}"
}

# cfg_backup <bucket> <region>, after cfg_load. The copy is stored under the
# settings' env value, with the file name in its settings-name metadata.
cfg_backup() {
  local prefix f src ext=tfvars
  prefix="s3://$1/$(cfg_get env)/settings"
  [[ "${CFG_FILE}" == *.json ]] && ext=tfvars.json
  aws s3 cp "${CFG_FILE}" "${prefix}/settings.${ext}" --region "$2" --only-show-errors \
    --metadata "settings-name=$(cfg_name)" || return 1
  # A certificate file no longer in the settings (tls.source changed, or no
  # chain_file now) goes, every version of it: key_file is a private key.
  for f in ${CFG_TLS_FILES}; do
    src=""
    [[ "$(cfg_get tls.source)" == "file" ]] && src=$(cfg_path "tls.${f}")
    if [[ -n "${src}" ]]; then
      aws s3 cp "${src}" "${prefix}/tls/${f}" --region "$2" --only-show-errors || return 1
    elif ! cfg_purge "$1" "$2" "$(cfg_get env)/settings/tls/${f}"; then
      echo "⚠ couldn't delete s3://$1/$(cfg_get env)/settings/tls/${f}, left from an earlier tls.source = \"file\"; delete every version of it by hand." >&2
    fi
  done
}

# cfg_purge <bucket> <region> <key>: deletes every version of the key, and
# its delete markers, from the versioned state bucket. DeleteObjects
# reports a key it couldn't delete in Errors, still with exit 0.
cfg_purge() {
  local versions out
  versions=$(aws s3api list-object-versions --bucket "$1" --region "$2" --prefix "$3" --output json) || return 1
  [[ -n "${versions}" ]] || versions='{}'
  versions=$(jq -c --arg k "$3" '{Objects: [((.Versions // []) + (.DeleteMarkers // []))[] | select(.Key == $k) | {Key, VersionId}]}' <<<"${versions}") || return 1
  [[ "$(jq '.Objects | length' <<<"${versions}")" -gt 0 ]] || return 0
  out=$(aws s3api delete-objects --bucket "$1" --region "$2" --delete "${versions}" --output json) || return 1
  [[ -z "${out}" || "$(jq '.Errors // [] | length' <<<"${out}")" -eq 0 ]]
}

# cfg_settings_key <bucket> <region> <env value>: the newest settings copy's
# key, or "" (the newest wins if the env changed format).
cfg_settings_key() {
  local key
  key=$(aws s3api list-objects-v2 --bucket "$1" --region "$2" --prefix "$3/settings/settings." \
    --query 'sort_by(Contents || `[]`, &LastModified)[-1].Key' --output text) || return 1
  [[ "${key}" == "None" ]] && key=""
  echo "${key}"
}

# cfg_copy_name <bucket> <region> <key>: the file name a settings copy was
# made from, or "-" for a copy made before cfg_backup recorded it.
cfg_copy_name() {
  local name
  name=$(aws s3api head-object --bucket "$1" --region "$2" --key "$3" \
    --query 'Metadata."settings-name"' --output text 2>/dev/null) || name=""
  [[ -z "${name}" || "${name}" == "None" ]] && name="-"
  echo "${name}"
}

# How a list of "<bucket> <region> <env value> <file name>" lines reads in a
# message.
cfg_list_copies() {
  awk 'NF {
    printf "  s3://%s/%s/settings/  ", $1, $3
    if ($4 == "-") print "(file name not recorded)"; else print "(deployed as env/" $4 ")"
  }'
}

# cfg_find_settings <name> <account ID>: prints "<bucket> <region> <env
# value>" for the state bucket holding the settings copy of env/<name>. The
# region is part of the bucket name and the settings' env value can differ
# from the file name, so every state bucket in the account is searched: the
# copy recorded as made from env/<name> wins; for copies older than that
# record, the one whose env value is <name>. Both bucket calls answer for
# every region from us-east-1, and work with no default region. If buckets
# can't be listed or located, asks for the region.
cfg_find_settings() {
  local names name loc ev key found="" pick n legacy only_ev only_name answer="" region="" bucket listed=0 located=0
  if names=$(aws s3api list-buckets --region us-east-1 --output text \
    --query "Buckets[?starts_with(Name, 'ekai-terraform-state-') && ends_with(Name, '-$2')].Name" 2>/dev/null); then
    listed=1
    for name in ${names}; do
      loc=$(aws s3api get-bucket-location --bucket "${name}" --region us-east-1 --query LocationConstraint --output text 2>/dev/null) || continue
      located=$((located + 1))
      # us-east-1 buckets have a null LocationConstraint.
      [[ "${loc}" == "None" || -z "${loc}" ]] && loc=us-east-1
      ev=${name#ekai-terraform-state-}
      ev=${ev%-"$2"}
      [[ "${ev}" == *-"${loc}" ]] || continue
      ev=${ev%-"${loc}"}
      key=$(cfg_settings_key "${name}" "${loc}" "${ev}" 2>/dev/null) || continue
      [[ -n "${key}" ]] || continue
      found="${found}${name} ${loc} ${ev} $(cfg_copy_name "${name}" "${loc}" "${key}")"$'\n'
    done
    # Buckets listed but none located: no better off than not listing them.
    if [[ -n "${names//[[:space:]]/}" && ${located} -eq 0 ]]; then
      echo "Couldn't look up the state buckets' regions (s3:GetBucketLocation)." >&2
      listed=0
    fi
  fi
  if [[ ${listed} -eq 1 ]]; then
    pick=$(awk -v e="$1" '$4 == e' <<<"${found}")
    [[ -n "${pick}" ]] || pick=$(awk -v e="$1" '$4 == "-" && $3 == e' <<<"${found}")
    n=$(grep -c . <<<"${found}" || true)
    # Copies that don't record their file name could be any env/<name>'s.
    legacy=$(awk '$4 == "-"' <<<"${found}")
    read -r _ _ only_ev only_name <<<"${found}" || true
    if [[ $(grep -c . <<<"${pick}" || true) -gt 1 ]]; then
      echo "ERROR: env/$1 has a settings copy in more than one state bucket:" >&2
      cfg_list_copies <<<"${pick}" >&2
      return 1
    elif [[ -z "${pick}" && $(grep -c . <<<"${legacy}" || true) -eq 1 ]]; then
      pick=${legacy}
      read -r bucket _ ev _ <<<"${pick}"
      echo "The settings copy in s3://${bucket}/${ev}/settings/ (env \"${ev}\") doesn't record which" >&2
      echo "file name it was deployed from. The destroy uses the IAM user named after that" >&2
      echo "file name, ekai-terraform-<name>: restore it as env/$1 only if it was deployed" >&2
      echo "as env/$1." >&2
      read -rp "Restore it as env/$1? [y/N] " answer </dev/tty
      [[ "${answer}" =~ ^[Yy]$ ]] || return 1
    elif [[ -z "${pick}" && ${n} -eq 1 ]]; then
      echo "ERROR: the only settings copy, s3://${found%% *}/${only_ev}/settings/, was made from" >&2
      echo "  env/${only_name}, not env/$1. The destroy uses the IAM user named after that file" >&2
      echo "  (ekai-terraform-${only_name}): run it with ${only_name} instead of $1." >&2
      return 1
    elif [[ -z "${pick}" && ${n} -gt 1 ]]; then
      echo "ERROR: no settings copy made from env/$1. The copies there are:" >&2
      cfg_list_copies <<<"${found}" >&2
      echo "  Run this with the name of the settings file the env was deployed from: the" >&2
      echo "  IAM user the destroy uses, ekai-terraform-<name>, is named after it." >&2
      if [[ -n "${legacy}" ]]; then
        echo "  For a copy with no file name recorded, download its settings.tfvars(.json)" >&2
        echo "  to env/<that name>.tfvars(.json) by hand instead." >&2
      fi
      return 1
    elif [[ -z "${pick}" ]]; then
      echo "ERROR: no settings copy in any ekai-terraform-state-*-$2 bucket. init-state-backend.sh" >&2
      echo "  puts it there; this env hasn't been deployed since that was added." >&2
      return 1
    fi
    # Without the file name: "<bucket> <region> <env value>".
    echo "${pick% *}"
    return 0
  fi
  read -rp "AWS region $1 was deployed into: " region </dev/tty
  [[ -n "${region}" ]] || return 1
  bucket=$(cfg_bucket "$1" "${region}" "$2")
  if ! aws s3api head-bucket --bucket "${bucket}" --region "${region}" 2>/dev/null; then
    echo "ERROR: no state bucket ${bucket} in this account ($2)." >&2
    return 1
  fi
  echo "${bucket} ${region} $1"
}

# cfg_restore <env>: restores the settings as env/<env>.tfvars[.json], a
# "file" certificate and the backend files from the state bucket.
cfg_restore() {
  local account found bucket region ev prefix key file f dest
  account=$(aws sts get-caller-identity --query Account --output text) || return 1
  found=$(cfg_find_settings "$1" "${account}") || return 1
  read -r bucket region ev <<<"${found}"
  key=$(cfg_settings_key "${bucket}" "${region}" "${ev}") || return 1
  if [[ -z "${key}" ]]; then
    echo "ERROR: no copy of the settings in s3://${bucket}/${ev}/settings/. init-state-backend.sh" >&2
    echo "  puts it there; this env hasn't been deployed since that was added." >&2
    return 1
  fi
  file="${REPO_ROOT}/env/$1.${key##*/settings.}"
  mkdir -p "${REPO_ROOT}/env"
  (umask 077 && aws s3 cp "s3://${bucket}/${key}" "${file}" --region "${region}" --only-show-errors) || return 1
  cfg_load "$1"
  # Where cfg_backup put them: under the settings' own env value.
  ev=$(cfg_get env)
  prefix="${ev}/settings"
  # The destroy doesn't need these, so a path that can't be written here (one
  # from another machine, say) is only a warning.
  if [[ "$(cfg_get tls.source)" == "file" ]]; then
    for f in ${CFG_TLS_FILES}; do
      dest=$(cfg_path "tls.${f}")
      [[ -n "${dest}" && ! -f "${dest}" ]] || continue
      if ! { mkdir -p "$(dirname "${dest}")" 2>/dev/null &&
        (umask 077 && aws s3 cp "s3://${bucket}/${prefix}/tls/${f}" "${dest}" --region "${region}" --only-show-errors); }; then
        echo "⚠ couldn't restore tls.${f} to ${dest}; the destroy doesn't need it." >&2
      fi
    done
  fi
  cfg_write_backend "$1" "${bucket}" "${region}" "${ev}"
}
