#!/usr/bin/env bash

# Pi-hole: A black hole for Internet advertisements
# (c) 2017 Pi-hole, LLC (https://pi-hole.net)
# Network-wide ad blocking via your own hardware.
#
# Manage community themes of the web interface
#
# This file is copyright under the latest version of the EUPL.
# Please see LICENSE file for your rights under this license.

set -o pipefail

# setpriv keeps the working directory, which the pihole user may not be able to read
cd / || exit 1

PI_HOLE_SCRIPT_DIR="/opt/pihole"
# Themes are kept in a directory of the pihole user: the web interface checkout
# is cleaned on every update, and root must not write by name into /etc/pihole
# (the pihole user could redirect it with a symlink)
THEME_DIR="/etc/pihole/themes"

# shellcheck source="./advanced/Scripts/COL_TABLE"
source "${PI_HOLE_SCRIPT_DIR}/COL_TABLE"

MAX_PACKAGE_BYTES=5242880
MAX_THEME_BYTES=2097152
MAX_CSS_BYTES=262144
MAX_FILES=100
ID_REGEX='^[a-z0-9][a-z0-9_-]{0,63}$'
VALUE_REGEX='^[[:alnum:] ._,:@+()/-]{0,120}$'

# Everything this script writes belongs in a directory of the pihole user, so do
# the work as that user. A symlink it plants can then only lead to what it can
# reach anyway.
if [[ "$(id -u)" -eq 0 ]]; then
  exec setpriv --reuid=pihole --regid=pihole --init-groups -- "${PI_HOLE_SCRIPT_DIR}/theme.sh" "$@"
fi

usage() {
  echo "Usage: pihole theme <command>
Manage community themes of the web interface

Commands:
  list                                       List the installed themes
  info <id>                                  Show the details of an installed theme
  validate <id|directory>                    Check an installed or an unpacked theme
  install <https-url|file.zip> [options]     Install a theme from a package
                                               --sha256 <hash>  Expected SHA-256 of the package
                                               --yes            Install without --sha256 (the hash is shown)
  remove <id>                                Remove an installed theme

A theme package is a .zip with a theme.conf, a theme.css and optional images or fonts."
}

fail() {
  echo -e "  ${CROSS} ${1}" >&2
  exit 1
}

# Only the pihole user (or a regular user, which fails on its own) changes themes
require_write_access() {
  local user
  user="$(id -un)"
  if [[ "${user}" != "pihole" ]]; then
    fail "Changing themes requires root privileges, try: ${COL_GREEN}sudo pihole theme ${*}${COL_NC}"
  fi
}

valid_id() {
  [[ "${1}" =~ ${ID_REGEX} ]]
}

# Print why the CSS file ${1} is not acceptable and return 1, or return 0.
# Community CSS is untrusted: it must not load anything from outside the theme,
# because that would tell a third party who opens the web interface and when.
css_problem() {
  local file="${1}" size
  size="$(wc -c <"${file}")"
  if [[ "${size}" -gt "${MAX_CSS_BYTES}" ]]; then
    echo "is larger than ${MAX_CSS_BYTES} bytes"
    return 1
  fi
  # NUL and other control characters (tab, newline and carriage return are fine)
  if [[ "$(LC_ALL=C tr -d '\000-\010\013\014\016-\037' <"${file}" | wc -c)" -ne "${size}" ]]; then
    echo "contains control characters"
    return 1
  fi

  LC_ALL=C awk '
    BEGIN { RS = "\001" }
    {
      s = $0
      # Remove comments first, so that nothing can hide inside of them
      while ((i = index(s, "/*")) > 0) {
        rest = substr(s, i + 2)
        j = index(rest, "*/")
        if (j == 0) { s = substr(s, 1, i - 1); break }
        s = substr(s, 1, i - 1) " " substr(rest, j + 2)
      }
      s = tolower(s)
      # Escape sequences (\75 rl) can spell out anything
      if (index(s, "\\") > 0) { print "contains a backslash (escape sequences can hide URLs)"; exit 1 }
      n = split("@import|@namespace|expression(|behavior|-moz-binding|javascript:|vbscript:|</style|<script|<!--|image-set(|://|http:|https:", bad, "|")
      for (k = 1; k <= n; k++) {
        if (index(s, bad[k]) > 0) { print "contains \"" bad[k] "\""; exit 1 }
      }
      # url() may only point to a file inside of the theme
      t = s
      while ((i = index(t, "url(")) > 0) {
        t = substr(t, i + 4)
        j = index(t, ")")
        if (j == 0) { print "contains an unterminated url("; exit 1 }
        arg = substr(t, 1, j - 1)
        gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", arg)
        gsub(/^["\047]|["\047]$/, "", arg)
        if (arg !~ /^[a-z0-9_.\/-]+$/ || arg ~ /^\// || arg ~ /\.\./) {
          print "contains url(" arg "), which is not a file inside of the theme"
          exit 1
        }
        t = substr(t, j + 1)
      }
    }' "${file}"
  # awk prints the reason and exits with 1
  [[ "${PIPESTATUS[0]}" -eq 0 ]]
}

# Read the theme.conf in ${1} into the array "manifest". Only known keys and
# plain values are accepted, the file is never executed.
declare -A manifest
read_manifest() {
  local file="${1}/theme.conf" line key value
  manifest=()
  [[ -f "${file}" && ! -L "${file}" ]] || { echo "theme.conf is missing"; return 1; }
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" || "${line}" == "#"* ]] && continue
    if [[ "${line}" != *"="* ]]; then
      echo "theme.conf: line without \"=\""
      return 1
    fi
    key="${line%%=*}"
    value="${line#*=}"
    case "${key}" in
      id | name | version | author | license | base | css) ;;
      *) echo "theme.conf: unknown key \"${key}\""; return 1 ;;
    esac
    if [[ ! "${value}" =~ ${VALUE_REGEX} ]]; then
      echo "theme.conf: invalid value for \"${key}\""
      return 1
    fi
    manifest["${key}"]="${value}"
  done <"${file}"

  local required
  for required in id name version base; do
    if [[ -z "${manifest[${required}]:-}" ]]; then
      echo "theme.conf: \"${required}\" is missing"
      return 1
    fi
  done
  valid_id "${manifest[id]}" || { echo "theme.conf: invalid id"; return 1; }
  [[ "${manifest[base]}" == "dark" || "${manifest[base]}" == "light" ]] || { echo "theme.conf: base must be dark or light"; return 1; }
  manifest[css]="${manifest[css]:-theme.css}"
  [[ "${manifest[css]}" =~ ^[A-Za-z0-9_-]+\.css$ ]] || { echo "theme.conf: invalid css file name"; return 1; }
}

# Check the unpacked theme in ${1}. Print why it is not acceptable and return 1,
# or return 0.
theme_problem() {
  local dir="${1}" reason total count

  [[ -d "${dir}" && ! -L "${dir}" ]] || { echo "is not a directory"; return 1; }

  if [[ -n "$(find "${dir}" -mindepth 1 \( -type l -o \( ! -type f ! -type d \) \) -print | head -n 1)" ]]; then
    echo "contains symbolic links or special files"
    return 1
  fi
  if [[ -n "$(find "${dir}" -mindepth 1 \( -name '.*' -o -name '*[!A-Za-z0-9_.-]*' \) -print | head -n 1)" ]]; then
    echo "contains hidden files or file names with other characters than letters, digits and . _ -"
    return 1
  fi
  if [[ -n "$(find "${dir}" -type f ! \( -name '*.conf' -o -name '*.css' -o -name '*.png' -o -name '*.jpg' -o -name '*.jpeg' -o -name '*.webp' -o -name '*.woff2' -o -name '*.txt' -o -name '*.md' \) -print | head -n 1)" ]]; then
    echo "contains files that are not .conf, .css, .png, .jpg, .jpeg, .webp, .woff2, .txt or .md (SVG is not allowed)"
    return 1
  fi

  count="$(find "${dir}" -type f | wc -l)"
  if [[ "${count}" -gt "${MAX_FILES}" ]]; then
    echo "contains more than ${MAX_FILES} files"
    return 1
  fi
  total="$(find "${dir}" -type f -exec wc -c {} + | awk '$2 != "total" { s += $1 } END { print s + 0 }')"
  if [[ "${total}" -gt "${MAX_THEME_BYTES}" ]]; then
    echo "is larger than ${MAX_THEME_BYTES} bytes"
    return 1
  fi

  reason="$(read_manifest "${dir}")" || { echo "${reason}"; return 1; }
  read_manifest "${dir}" >/dev/null
  if [[ ! -f "${dir}/${manifest[css]}" ]]; then
    echo "${manifest[css]} is missing"
    return 1
  fi

  # url() may reference the files of the theme, which have to exist
  reason="$(css_problem "${dir}/${manifest[css]}")" || { echo "${manifest[css]} ${reason}"; return 1; }
  return 0
}

# The web interface cannot list a directory: write the list of the installed
# themes as index.json. The values come from theme.conf, which only accepts
# characters that are safe to put in a JSON string (no quotes or backslashes).
write_index() {
  local dir id entries="" tmp
  for dir in "${THEME_DIR}"/*/; do
    [[ -d "${dir}" && ! -L "${dir%/}" ]] || continue
    id="$(basename -- "${dir}")"
    valid_id "${id}" || continue
    read_manifest "${dir%/}" >/dev/null 2>&1 || continue
    entries+="${entries:+,}{\"id\":\"${id}\",\"name\":\"${manifest[name]}\",\"version\":\"${manifest[version]}\",\"author\":\"${manifest[author]:-}\",\"base\":\"${manifest[base]}\",\"css\":\"${manifest[css]}\"}"
  done
  tmp="$(mktemp "${THEME_DIR}/.index.XXXXXX")" || return 1
  printf '{"themes":[%s]}\n' "${entries}" >"${tmp}"
  chmod 644 "${tmp}"
  mv -f -- "${tmp}" "${THEME_DIR}/index.json"
}

cmd_list() {
  local dir id found=false
  if [[ ! -d "${THEME_DIR}" ]]; then
    echo -e "  ${INFO} No community themes installed"
    return 0
  fi
  for dir in "${THEME_DIR}"/*/; do
    [[ -d "${dir}" && ! -L "${dir%/}" ]] || continue
    id="$(basename -- "${dir}")"
    valid_id "${id}" || continue
    found=true
    if read_manifest "${dir%/}" >/dev/null 2>&1; then
      echo -e "  ${TICK} ${id}  ${manifest[name]} ${manifest[version]} (${manifest[base]})"
    else
      echo -e "  ${CROSS} ${id}  invalid theme.conf"
    fi
  done
  if [[ "${found}" == false ]]; then
    echo -e "  ${INFO} No community themes installed"
  fi
}

# Resolve the argument of info/validate to a directory: an installed theme or a path
resolve_theme() {
  local arg="${1}"
  if valid_id "${arg}" && [[ -d "${THEME_DIR}/${arg}" ]]; then
    echo "${THEME_DIR}/${arg}"
  elif [[ -d "${arg}" ]]; then
    echo "${arg%/}"
  else
    return 1
  fi
}

cmd_validate() {
  local dir problem
  [[ -n "${1:-}" ]] || { usage; exit 1; }
  dir="$(resolve_theme "${1}")" || fail "${1} is neither an installed theme nor a directory"
  if problem="$(theme_problem "${dir}")"; then
    echo -e "  ${TICK} ${dir} is a valid theme"
  else
    fail "${dir} ${problem}"
  fi
}

cmd_info() {
  local dir problem key
  [[ -n "${1:-}" ]] || { usage; exit 1; }
  valid_id "${1}" && [[ -d "${THEME_DIR}/${1}" ]] || fail "Theme ${1} is not installed"
  dir="${THEME_DIR}/${1}"
  if ! problem="$(theme_problem "${dir}")"; then
    fail "${dir} ${problem}"
  fi
  # theme_problem ran in a subshell, load the manifest again to show it
  read_manifest "${dir}" >/dev/null
  for key in id name version author license base css; do
    [[ -n "${manifest[${key}]:-}" ]] && echo "  ${key}: ${manifest[${key}]}"
  done
  echo "  directory: ${dir}"
}

cmd_remove() {
  local id="${1:-}"
  require_write_access remove "$@"
  [[ -n "${id}" ]] || { usage; exit 1; }
  valid_id "${id}" || fail "Invalid theme id"
  if [[ -L "${THEME_DIR}/${id}" || ! -d "${THEME_DIR}/${id}" ]]; then
    fail "Theme ${id} is not installed"
  fi
  rm -rf -- "${THEME_DIR:?}/${id}"
  write_index
  echo -e "  ${TICK} Removed theme ${id}"
}

TMP_DIRS=()
cleanup() {
  local dir
  for dir in "${TMP_DIRS[@]}"; do
    [[ -n "${dir}" ]] && rm -rf -- "${dir}"
  done
}

# Check the list of the files of a package before anything is extracted
package_problem() {
  local zip="${1}" name count=0 total
  while IFS= read -r name; do
    count=$((count + 1))
    # Absolute paths, parent directories, backslashes and control characters
    if [[ "${name}" == /* || "${name}" == *".."* || "${name}" == *"\\"* || "${name}" =~ [[:cntrl:]] ]]; then
      echo "contains the unsafe path \"${name}\""
      return 1
    fi
  done < <(unzip -Z1 "${zip}" 2>/dev/null || unzip -l "${zip}" 2>/dev/null | awk 'NR > 3 && NF >= 4 { print $NF }')
  if [[ "${count}" -eq 0 ]]; then
    echo "is empty or not a valid zip file"
    return 1
  fi
  if [[ "${count}" -gt "${MAX_FILES}" ]]; then
    echo "contains more than ${MAX_FILES} entries"
    return 1
  fi
  # Uncompressed size, to refuse a zip bomb before extracting
  total="$(unzip -l "${zip}" 2>/dev/null | awk 'END { print $1 + 0 }')"
  if [[ "${total}" -gt "${MAX_THEME_BYTES}" ]]; then
    echo "would unpack to more than ${MAX_THEME_BYTES} bytes"
    return 1
  fi
  return 0
}

cmd_install() {
  local source="" sha256="" assume_yes=false
  require_write_access install "$@"

  while [[ $# -gt 0 ]]; do
    case "${1}" in
      --sha256) sha256="${2:-}"; shift ;;
      --yes) assume_yes=true ;;
      -*) fail "Unknown option ${1}" ;;
      *) [[ -z "${source}" ]] || fail "Only one package can be installed at a time"; source="${1}" ;;
    esac
    shift
  done
  [[ -n "${source}" ]] || { usage; exit 1; }
  if [[ -n "${sha256}" ]] && [[ ! "${sha256}" =~ ^[0-9a-fA-F]{64}$ ]]; then
    fail "--sha256 needs a SHA-256 hash of 64 hexadecimal characters"
  fi
  sha256="$(tr 'A-F' 'a-f' <<<"${sha256}")"
  for tool in unzip sha256sum; do
    command -v "${tool}" >/dev/null || fail "${tool} is required to install themes"
  done

  # Work in a directory below the themes directory: the final step is a rename
  # in the same file system, which is atomic
  if [[ -L "${THEME_DIR}" ]]; then
    fail "${THEME_DIR} is a symbolic link"
  fi
  mkdir -p "${THEME_DIR}" || fail "Unable to create ${THEME_DIR}"
  local work package
  work="$(mktemp -d "${THEME_DIR}/.install.XXXXXX")" || fail "Unable to create a temporary directory"
  TMP_DIRS+=("${work}")
  trap cleanup EXIT
  package="${work}/package.zip"

  if [[ "${source}" == https://* ]]; then
    [[ "${source}" =~ ^https://[A-Za-z0-9._~:/?\&=%+@,-]+$ ]] || fail "The URL contains characters that are not allowed"
    echo -e "  ${INFO} Downloading ${source}"
    curl --proto '=https' --proto-redir '=https' --max-redirs 3 --connect-timeout 10 --max-time 60 \
      --max-filesize "${MAX_PACKAGE_BYTES}" --fail --silent --show-error --location \
      --output "${package}" "${source}" || fail "Download failed"
  elif [[ "${source}" == http://* || "${source}" == *"://"* ]]; then
    fail "Only https:// URLs and local .zip files are supported"
  else
    [[ -f "${source}" && ! -L "${source}" && "${source}" == *.zip ]] || fail "${source} is not a .zip file"
    cp -- "${source}" "${package}" || fail "Unable to read ${source}"
  fi

  if [[ "$(wc -c <"${package}")" -gt "${MAX_PACKAGE_BYTES}" ]]; then
    fail "The package is larger than ${MAX_PACKAGE_BYTES} bytes"
  fi

  local actual
  actual="$(sha256sum "${package}" | awk '{ print $1 }')"
  if [[ -n "${sha256}" ]]; then
    [[ "${actual}" == "${sha256}" ]] || fail "SHA-256 mismatch: expected ${sha256}, the package has ${actual}"
    echo -e "  ${TICK} SHA-256 matches"
  elif [[ "${assume_yes}" == true ]]; then
    echo -e "  ${INFO} SHA-256 of the package: ${actual}"
  else
    echo -e "  ${INFO} SHA-256 of the package: ${actual}"
    fail "Refusing to install a package whose hash is not known. Use --sha256 <hash> to check it, or --yes to accept it"
  fi

  local reason
  reason="$(package_problem "${package}")" || fail "The package ${reason}"

  local stage="${work}/stage"
  mkdir "${stage}"
  unzip -qq "${package}" -d "${stage}" >/dev/null 2>&1 || fail "Unable to unpack the package"

  reason="$(theme_problem "${stage}")" || fail "The theme ${reason}"
  read_manifest "${stage}" >/dev/null

  local id="${manifest[id]}"
  if [[ -e "${THEME_DIR}/${id}" || -L "${THEME_DIR}/${id}" ]]; then
    fail "Theme ${id} is already installed. Remove it first with: pihole theme remove ${id}"
  fi
  find "${stage}" -type d -exec chmod 755 {} +
  find "${stage}" -type f -exec chmod 644 {} +
  mv -- "${stage}" "${THEME_DIR}/${id}" || fail "Unable to install the theme"
  write_index
  echo -e "  ${TICK} Installed theme ${id} (${manifest[name]} ${manifest[version]})"
}

case "${1:-}" in
  list) cmd_list ;;
  info) cmd_info "${2:-}" ;;
  validate) cmd_validate "${2:-}" ;;
  install) shift; cmd_install "$@" ;;
  remove) cmd_remove "${2:-}" ;;
  "" | -h | --help | help) usage ;;
  *) usage; exit 1 ;;
esac
