# Sourced by the other scripts, never run: export_env_files exports the variables of .env-style files into the
# environment of the script that sources it, for the programs it runs (envsubst, kubectl, apply-secrets.sh).
#
#   export_env_files <file> ...
#
# Each NAME=value line is exported, the files in their order - a later file's value wins - except a variable the
# environment had already: that one wins over every file (CI passes Stripe's keys that way, over example.env's
# placeholders). A value may refer to a variable named before it, as ${NAME} or ${NAME:-default}. Lines starting with
# # and blank lines are skipped.

export_env_files() {
  local file line name value
  local -A from_files=()
  for file in "$@"; do
    while IFS= read -r line || [[ -n "${line}" ]]; do
      [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
      name="${BASH_REMATCH[1]}"
      value="${BASH_REMATCH[2]}"
      if [[ -n "${!name+set}" && -z "${from_files[${name}]:-}" ]]; then
        continue
      fi
      # the value as a double-quoted string: ${...} expands, nothing else runs
      if [[ "${value}" == *'$('* || "${value}" == *'`'* ]]; then
        echo "export_env_files: ${file}: ${name}'s value may not run commands" >&2
        return 1
      fi
      eval "export ${name}=\"${value//\"/\\\"}\""
      from_files[${name}]=1
    done < "${file}"
  done
}
