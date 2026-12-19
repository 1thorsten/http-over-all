#!/usr/bin/env bash
# shellcheck disable=SC2005,SC2046,SC2155,SC2115
# SC2005: Useless echo? Instead of echo $(cmd), just use cmd
# SC2046: Quote this to prevent word splitting.
# SC2155: Declare and assign separately to avoid masking return values.
# SC2115: Use "${var:?}" to ensure this never expands to /* .
source /scripts/system-helper.sh

# parameter expansion (NFS_1_SHARE -> 10.10.0.201:/home)
function var_exp() {
  local VAR="${1}"
  local DEFAULT_VALUE="${2}"
  local EXPANDED="${!VAR}"
  if [ -z "${EXPANDED}" ]; then
    if [ -z "${DEFAULT_VALUE}" ]; then
      echo "nil"
    else
      echo "${DEFAULT_VALUE}"
    fi
  else
    decrypt "${EXPANDED}"
  fi
}

# decrypt the part of the given argument (key = CRYPT_KEY)
# VAR = "texttext{crypt:ENCRYPTED}texttext
# @return "texttextDECRYPTEDtexttext"
function decrypt() {
  local VAR="${1}"
  local ENCRYPTED=$(echo "$VAR" | grep -oP "{crypt:\K(.*)(?=\})")
  if [ "$ENCRYPTED" != "" ]; then
    local DECRYPTED=$(php -r "include 'Crypto.php'; echo Crypto::decrypt('$ENCRYPTED', true);")
    VAR=$(echo "$VAR" | perl -pe "s/{crypt:.*}/$DECRYPTED/g")
  fi
  echo "${VAR}"
}

function add_if_missing_to_protocols() {
  local name="$1"
  local number="$2"
  local comment="$3"

  local PROTO_FILE="/etc/protocols"
  if ! grep -qE "^${name}[[:space:]]+${number}[[:space:]]+${comment}" "$PROTO_FILE"; then
   echo "${PROTO_FILE}: entry for ${name} is missing – adding it."
   echo "${name} ${number} ${comment}" >> "$PROTO_FILE"
  fi
  }

function initialize() {
  echo "initialize"
  local process_count=8
  local idle_timeout=10s
  local memory_limit=128M

  if [ -d "/local-data" ]; then
    echo "chown www-data:www-data /local-data"
    chown "www-data:www-data" "/local-data"
  fi

  if [ -e "/var/run/force-update.lock" ]; then
    echo "rm -f /var/run/force-update.lock"
    rm -f /var/run/force-update.lock
  fi

  if [ -e "/var/run/mount.davfs" ]; then
    echo "rm -rf /var/run/mount.davfs"
    rm -rf /var/run/mount.davfs
  fi

  echo "create ${NGINX_CONF}"
  rm -rf "${NGINX_CONF}"
  mkdir -p "${NGINX_CONF}"

  echo "cp /scripts/nginx-config/nginx-default /etc/nginx/sites-enabled/default"
  cp "/scripts/nginx-config/nginx-default" "/etc/nginx/sites-enabled/default"
  if [ -n "$RELEASE" ]; then
    echo "set RELEASE ($RELEASE) to /etc/nginx/sites-enabled/default"
    sed -i "s|__RELEASE__|${RELEASE}|" "/etc/nginx/sites-enabled/default";
  fi

  echo "cp /scripts/nginx-config/mime.types /etc/nginx/mime.types"
  cp "/scripts/nginx-config/mime.types" "/etc/nginx/mime.types"

  echo "cp /scripts/nginx-config/nginx.conf /etc/nginx/nginx.conf"
  cp "/scripts/nginx-config/nginx.conf" "/etc/nginx/nginx.conf"

  configure_nginx_proxy "/etc/nginx/nginx.conf"

  VERSION_CODENAME=$(< "/etc/os-release" grep "^VERSION_CODENAME" | awk -F '=' '{print $2}')
  if [ "$VERSION_CODENAME" = "bookworm" ]; then
    echo "cp /scripts/ext-config/debian-bookworm/openssl.cnf /etc/ssl/ ($VERSION_CODENAME)"
    cp /scripts/ext-config/debian-bookworm/openssl.cnf /etc/ssl/
    chmod 644 /etc/ssl/openssl.cnf
  elif [ "$VERSION_CODENAME" = "trixie" ]; then
    echo "cp /scripts/ext-config/debian-trixie/openssl.cnf /etc/ssl/ ($VERSION_CODENAME)"
    cp /scripts/ext-config/debian-trixie/openssl.cnf /etc/ssl/
    chmod 644 /etc/ssl/openssl.cnf
  fi

  # Check and add protocol entries if missing (for nfs for example)
  add_if_missing_to_protocols "tcp" 6 "TCP"
  add_if_missing_to_protocols "udp" 17 "UDP"

  echo "cp /scripts/nginx-config/php/php${PHP_VERSION}.ini ${PHP_ETC}/fpm/php.ini"
  mv -f "${PHP_ETC}/fpm/php.ini" "${PHP_ETC}/fpm/php.ini_orig"
  cp "/scripts/nginx-config/php/php${PHP_VERSION}.ini" "${PHP_ETC}/fpm/php.ini"

  echo "adjust date.timezone from ${PHP_ETC}/fpm/php.ini -> $TZ"
  sed -i "s|^date\.timezone.*$|date.timezone = \"$TZ\"|g" "${PHP_ETC}/fpm/php.ini"

  echo "cp /scripts/nginx-config/php/fpm/pool.d/www${PHP_VERSION}.conf ${PHP_ETC}/fpm/pool.d/www.conf"
  mv -f "${PHP_ETC}/fpm/pool.d/www.conf" "${PHP_ETC}/fpm/pool.d/www.conf_orig"
  cp "/scripts/nginx-config/php/fpm/pool.d/www${PHP_VERSION}.conf" "${PHP_ETC}/fpm/pool.d/www.conf"

  if [ "$TINY_INSTANCE" = "true" ]; then
    idle_timeout=5s
    memory_limit=32M
    if [ -z "$CONNECTED_URLS" ]; then
      process_count=2
    else
      process_count=3
    fi
    echo "configure for tiny instance -> $process_count nginx workers"
    # php
    sed -i "s|^output_buffering.*$|output_buffering = Off|g" "${PHP_ETC}/fpm/php.ini"
    # nginx.conf
    sed -i "s|worker_processes.*$|worker_processes ${process_count};|g" "/etc/nginx/nginx.conf"
    sed -i "s|worker_connections.*$|worker_connections 25;|g" "/etc/nginx/nginx.conf"
  fi

  configure_php_fpm "$process_count" "$idle_timeout" "$memory_limit" || return 1

  # cat /etc/php/x.x/fpm/pool.d/www.conf | grep "^pm"
  echo "sed -i \"s|__PHP_SOCK__|${PHP_SOCK}|g\" ${PHP_ETC}/fpm/pool.d/www.conf"
  sed -i "s|__PHP_SOCK__|${PHP_SOCK}|g" "${PHP_ETC}/fpm/pool.d/www.conf"

  echo "sed -i \"s|__PHP_SOCK__|${PHP_SOCK}|g\" /etc/nginx/sites-enabled/default"
  sed -i "s|__PHP_SOCK__|${PHP_SOCK}|g" "/etc/nginx/sites-enabled/default"

  echo "sed -i \"s|__WEBDAV__|${WEBDAV}|g\" /etc/nginx/sites-enabled/default"
  sed -i "s|__WEBDAV__|${WEBDAV}|g" "/etc/nginx/sites-enabled/default"

  local PHP_INCLUDE_PATH="$(grep "^include_path" "/scripts/nginx-config/php/php${PHP_VERSION}.ini")"
  echo "adjust include_path from ${PHP_ETC}/cli/php.ini -> $PHP_INCLUDE_PATH"
  sed -i "s|^;include_path = \".:/.*$|${PHP_INCLUDE_PATH}|g" "${PHP_ETC}/cli/php.ini"

  if [ -z "$CRYPT_KEY" ]; then
    echo "no CRYPT_KEY (env) is defined. A key is defined for correct use."
    CRYPT_KEY=$(generate_crypt_key)
    echo "CRYPT_KEY: $CRYPT_KEY"
    export CRYPT_KEY="$CRYPT_KEY"
  fi

  echo "sed -i \"s|__CRYPT_KEY__|obfuscated|g\" /scripts/php/include/globals.php"
  sed -i "s|__CRYPT_KEY__|${CRYPT_KEY}|g" "/scripts/php/include/globals.php"

  # control logging
  if [ -n "$PHP_LOG_ENABLED" ]; then
    echo "sed -i \"s|'__PHP_LOG_ENABLED__'|${PHP_LOG_ENABLED}|g\" /scripts/php/include/globals.php"
    sed -i "s|'__PHP_LOG_ENABLED__'|${PHP_LOG_ENABLED}|g" "/scripts/php/include/globals.php"
  else
     echo "sed -i \"s|'__PHP_LOG_ENABLED__'|false|g\" /scripts/php/include/globals.php"
     sed -i "s|'__PHP_LOG_ENABLED__'|false|g" "/scripts/php/include/globals.php"
  fi

  # handle timeout for force-update operations (default are 16 seconds)
  if [ -z "${FORCE_UPDATE_LOCK##*[!0-9]*}" ]; then
    echo FORCE_UPDATE_LOCK="16"
    FORCE_UPDATE_LOCK="16"
  fi
  echo "sed -i \"s|'__FORCE_UPDATE_LOCK__'|${FORCE_UPDATE_LOCK}|g\" /scripts/php/include/globals.php"
  sed -i "s|'__FORCE_UPDATE_LOCK__'|${FORCE_UPDATE_LOCK}|g" "/scripts/php/include/globals.php"

  echo "sed -i \"s|__CONNECTED_URLS__|${CONNECTED_URLS}|g\" /scripts/php/include/globals.php"
  sed -i "s|__CONNECTED_URLS__|${CONNECTED_URLS}|g" "/scripts/php/include/globals.php"

  echo "adjust davfs2 (/etc/davfs2/davfs2.conf)"
  {
    echo "ignore_dav_header 1"
    echo "min_propset 1"
    # otherwise we may run into problems saving files in directories with special characters
    echo "use_locks 0"
  } >>/etc/davfs2/davfs2.conf

}

function configure_php_fpm() {
  local mode="${PHP_FPM_PM:-ondemand}"
  local max_children="${PHP_FPM_MAX_CHILDREN:-$1}"
  local idle_timeout="${PHP_FPM_PROCESS_IDLE_TIMEOUT:-$2}"
  local memory_limit="${PHP_FPM_MEMORY_LIMIT:-$3}"
  local max_requests="${PHP_FPM_MAX_REQUESTS:-250}"
  local pool_config="${PHP_ETC}/fpm/pool.d/www.conf"

  if [[ ! $mode =~ ^(ondemand|dynamic|static)$ ]]; then
    echo "PHP_FPM_PM must be ondemand, dynamic or static" >&2
    return 1
  fi
  if [[ ! $max_children =~ ^[1-9][0-9]{0,8}$ ]]; then
    echo "PHP_FPM_MAX_CHILDREN must be a positive integer (up to 9 digits)" >&2
    return 1
  fi
  if [[ ! $idle_timeout =~ ^[1-9][0-9]{0,8}[smhd]?$ ]]; then
    echo "PHP_FPM_PROCESS_IDLE_TIMEOUT must be a positive duration such as 10s or 1m" >&2
    return 1
  fi
  if [[ ! $max_requests =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
    echo "PHP_FPM_MAX_REQUESTS must be a non-negative integer (up to 9 digits)" >&2
    return 1
  fi
  if [[ ! $memory_limit =~ ^(-1|[1-9][0-9]*[KkMmGg]?)$ ]]; then
    echo "PHP_FPM_MEMORY_LIMIT must be -1 or a positive size such as 128M" >&2
    return 1
  fi

  sed -i \
    -e "s|^pm =.*$|pm = $mode|" \
    -e "s|^pm\.max_children =.*$|pm.max_children = $max_children|" \
    -e "s|^;\{0,1\}pm\.process_idle_timeout =.*$|pm.process_idle_timeout = $idle_timeout|" \
    -e "s|^;\{0,1\}pm\.max_requests =.*$|pm.max_requests = $max_requests|" \
    "$pool_config" || return 1

  if [[ $mode == dynamic && $max_children -lt 3 ]]; then
    # Keep the template's start and spare worker counts within the pool limit.
    sed -i "s|^pm\.max_spare_servers =.*$|pm.max_spare_servers = $max_children|" "$pool_config" || return 1
    if [[ $max_children == 1 ]]; then
      sed -i "s|^pm\.start_servers =.*$|pm.start_servers = 1|" "$pool_config" || return 1
    fi
  fi

  sed -i "s|^memory_limit =.*$|memory_limit = $memory_limit|" "${PHP_ETC}/fpm/php.ini"
}

function configure_nginx_proxy() {
  # http://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_cache_path
  local NGINX_CONF_FILE=$1
  local MAX_SIZE="${PROXY_MAX_SIZE:-10g}"
  local INACTIVE="${PROXY_INACTIVE:-1d}"

  echo -e "\nconfigure_nginx_proxy"
  echo "sed -i \"s|__MAX_SIZE__|${MAX_SIZE}|g\" ${NGINX_CONF_FILE}"
  sed -i "s|__MAX_SIZE__|${MAX_SIZE}|g" "${NGINX_CONF_FILE}"

  echo "sed -i \"s|__INACTIVE__|${INACTIVE}|g\" ${NGINX_CONF_FILE}"
  sed -i "s|__INACTIVE__|${INACTIVE}|g" "${NGINX_CONF_FILE}"
}

function clean_up() {
  echo "clean up -> reinitialize ${HTDOCS}"
  rm -rf "${HTDOCS:?}"/{.,}*

  echo "clean up -> reinitialize ${WEBDAV}"
  rm -rf "${WEBDAV}"
  mkdir -p "${WEBDAV}"
  chown "www-data:www-data" "${WEBDAV}"
}

# define permitted resources and only link available resources
function link_permitted_resource() {
  local START_PATH="${1}"
  local DST_PATH="${2}"
  # remove leading and trailing whitespaces and tabs
  local PERMITTED_RESOURCE=$(echo "${3}" | awk '{$1=$1}1')

  # START_PATH w/o trailing slash, PERMITTED_RESOURCE w/o leading slash
  local SRC="${START_PATH%/}/${PERMITTED_RESOURCE#/}"
  local DST="${DST_PATH%/}/${PERMITTED_RESOURCE#/}"

  # echo "link_permitted_resource: SRC=${SRC} DST=${DST}"

  if [ -e "${SRC}" ]; then
    if [ ! -e "${DST}" ]; then
      DST_DIRNAME="$(dirname "${DST}")"
      if [ ! -d "${DST_DIRNAME}" ]; then
        mkdir -p "${DST_DIRNAME}"
      fi

      ln -s "${SRC}" "${DST}"
    else
      echo "${DST} already exists -> ignore"
    fi
  else
    echo "does not exists -> ignore (${SRC})"
  fi
}

function periodic_job_update_permitted_resources() {
  local PERMITTED_RESOURCES_DIR="/tmp/permitted_resources/"
  local RESOURCES_FILE="resources.txt"

  local DIRS=""
  if [ -e "${PERMITTED_RESOURCES_DIR}" ]; then
    local DIRS="$(find "${PERMITTED_RESOURCES_DIR}" -name "${RESOURCES_FILE}" -exec dirname {} \;)"
  fi

  for DIR in ${DIRS}; do
    echo -e "\nperiodic_job_update_permitted_resources: check sha1sum ${DIR}/${RESOURCES_FILE}"
    if ! sha1sum -c "${DIR}/${RESOURCES_FILE}"; then
      echo "periodic_job_update_permitted_resources: update ${DIR}/${RESOURCES_FILE}"
      local PERMISSION_FILE="$(awk '{print$2}' <"${DIR}/${RESOURCES_FILE}")"
      if [ ! -e "${PERMISSION_FILE}" ]; then
        echo "ERROR: permission_file does not exists -> ${PERMISSION_FILE} ; ignore it for the moment"
      else
        local START_PATH="$(<"${DIR}/START_PATH")"
        local DST_PATH="$(<"${DIR}/DST_PATH")"
        local ENV_NAME="$(basename "$DIR")"
        process_permitted_resources "update" "${ENV_NAME}" "${PERMISSION_FILE}" "${START_PATH}" "${DST_PATH}"
      fi
    fi
  done
}

# create symlink for the resources. In case of the existing of xxx_SUB_DIR sub-dir handling is done, too
# for smb (mount_smb_shares) and git (connect_or_update_git_repos)
function create_symlinks_for_resources() {
  # SMB_MOUNT
  local RESOURCE_SRC="${1}"
  # SMB_${COUNT}_NAME
  local RESOURCE_NAME="${2}"
  # GIT_${COUNT}
  # SMB_${COUNT}
  local BASE="${3}"
  # DAV_ACTIVE
  local DAV_ACTIVE="${4}"
  # HTTP_ACTIVE
  local HTTP_ACTIVE="${5}"

  local MAIN_PATH="${HTDOCS%/}"

  if [ "${HTTP_ACTIVE}" = "false" ]; then
    echo "HTTP: not active"
    MAIN_PATH="/tmp/http-over-all/no-http"
    rm -rf "${MAIN_PATH}"
    mkdir -p "${MAIN_PATH}"
  fi

  # clear the webserver directory
  echo "rm -rf ${MAIN_PATH}/${RESOURCE_NAME}"
  rm -rf "${MAIN_PATH:?}/${RESOURCE_NAME:?}"

  # no restrictions to sub directories / share the whole thing
  local SUB_DIR="${BASE}_SUB_DIR"

  # look for sub dirs
  local SUB_DIRS=$(env | grep -o "^${SUB_DIR}_PATH_[0-9]*" | awk -F '_' '{print $6}' | sort -nu)

  # permitted files
  local RESOURCE_RESTRICTION=false
  if [ "$(var_exp "${BASE}_PERMITTED_RESOURCES")" != "nil" ]; then
    if [ "$SUB_DIRS" != "" ]; then echo "ignore SUB_DIRS for ${BASE} b/c of ${BASE}_PERMITTED_RESOURCES"; fi
    RESOURCE_RESTRICTION=true
    local DESTINATION="${MAIN_PATH}/${RESOURCE_NAME}"
    validate_and_process_permitted_resources "${BASE}_PERMITTED_RESOURCES" "${RESOURCE_SRC}" "${DESTINATION}"
  elif [ "$SUB_DIRS" = "" ]; then
    echo "SUB-DIR-MODE: not active"
    echo "ln -fs ${RESOURCE_SRC} ${MAIN_PATH}/${RESOURCE_NAME}"
    ln -fs "${RESOURCE_SRC}" "${MAIN_PATH}/${RESOURCE_NAME}"
  else
    echo mkdir -p "${MAIN_PATH}/${RESOURCE_NAME}"
    mkdir -p "${MAIN_PATH}/${RESOURCE_NAME}"
    for COUNT_SUB_DIR in $SUB_DIRS; do
      # SMB_1_SHARE_SUB_DIR_PATH_1=downloads
      local SUB_DIR_PATH="$(var_exp "${SUB_DIR}_PATH_${COUNT_SUB_DIR}")"
      # to support the whole resource as well (=/)
      SUB_DIR_PATH="${SUB_DIR_PATH%/}"
      # SMB_1_SHARE_SUB_DIR_NAME_1=d
      local SUB_DIR_NAME="$(var_exp "${SUB_DIR}_NAME_${COUNT_SUB_DIR}")"
      echo "SUB-DIR-MODE: active: ${COUNT_SUB_DIR} -> ${SUB_DIR_NAME}"
      if [ -d "${RESOURCE_SRC}/${SUB_DIR_PATH}" ]; then
        local DESTINATION="${MAIN_PATH}/${RESOURCE_NAME}/${SUB_DIR_NAME}"
        if [ "$(var_exp "${SUB_DIR}_PERMITTED_RESOURCES_${COUNT_SUB_DIR}")" != "nil" ]; then
          echo "${SUB_DIR_NAME}: check permitted resources"
          RESOURCE_RESTRICTION=true
          validate_and_process_permitted_resources "${SUB_DIR}_PERMITTED_RESOURCES_${COUNT_SUB_DIR}" "${RESOURCE_SRC}" "${DESTINATION}" "${SUB_DIR_PATH}"
        else
          echo "${SUB_DIR_NAME}: enabled -> ${SUB_DIR_PATH}/"
          local LNK_SRC="${RESOURCE_SRC}/${SUB_DIR_PATH}"
          echo ln -fs "${LNK_SRC}" "${DESTINATION}"
          ln -fs "${LNK_SRC}" "${DESTINATION}"
        fi
      else
        echo "${SUB_DIR_NAME}: ignore b/c ${RESOURCE_SRC}/${SUB_DIR_PATH} not existing"
      fi
    done
  fi

  if [ "$DAV_ACTIVE" = "true" ]; then
    echo "DAV: active"
    if [ -e "${WEBDAV}/${RESOURCE_NAME}" ]; then
      echo "rm -rf ${WEBDAV}/${RESOURCE_NAME}"
      rm -rf "${WEBDAV:?}/${RESOURCE_NAME}"
    fi
    echo "ln -fs ${MAIN_PATH}/${RESOURCE_NAME} ${WEBDAV}/${RESOURCE_NAME}"
    ln -fs "${MAIN_PATH}/${RESOURCE_NAME}" "${WEBDAV}/${RESOURCE_NAME}"
  fi

  if ! $RESOURCE_RESTRICTION; then
    return 1
  else
    return 0
  fi
}

function validate_and_process_permitted_resources() {
  local ENV_NAME="${1}"
  local RESOURCE_SRC="${2}"
  local DST="${3}"
  local SUB_DIR="${4}"
  local PERMISSION_FILE="$(var_exp "${ENV_NAME}")"

  if [ ! -e "${PERMISSION_FILE}" ]; then
    PERMISSION_FILE="${RESOURCE_SRC%/}/${PERMISSION_FILE}"
    echo "validation: try to retrieve resource from resource source: ${PERMISSION_FILE}"
  fi
  if [ ! -e "${PERMISSION_FILE}" ]; then
    echo "validation: permitted resource not found -> ignore resource"
  else
    process_permitted_resources "create" "${ENV_NAME}" "${PERMISSION_FILE}" "${RESOURCE_SRC}" "${DST}" "${SUB_DIR}"
  fi
}

function process_permitted_resources() {
  # CREATE | UPDATE
  local TYPE="${1}"
  # e.g. GIT_1_REPO_PERMITTED_RESOURCES
  local ENV_NAME="${2}"
  local PERMISSION_FILE="${3}"
  local START_PATH="${4}"
  local DST_PATH="${5}"
  local SUB_DIR="${6}"

  local PERMITTED_RESOURCES_DIR="/tmp/permitted_resources"
  local RESOURCES_FILE="resources.txt"

  echo "process_permitted_resources (${TYPE}): ${PERMISSION_FILE}"

  # if SUB_DIR (Scanner) than modify START_PATH (/) -> /Scanner
  if [ -n "$SUB_DIR" ]; then START_PATH="${START_PATH}/${SUB_DIR}"; fi

  if [ "$TYPE" = "create" ]; then
    mkdir -p "${PERMITTED_RESOURCES_DIR}/${ENV_NAME}"
    sha1sum "${PERMISSION_FILE}" >"${PERMITTED_RESOURCES_DIR}/${ENV_NAME}/${RESOURCES_FILE}"
    echo "START_PATH = ${START_PATH}"
    echo "${START_PATH}" >"${PERMITTED_RESOURCES_DIR}/${ENV_NAME}/START_PATH"

    echo "DST_PATH = ${DST_PATH}"
    echo "${DST_PATH}" >"${PERMITTED_RESOURCES_DIR}/${ENV_NAME}/DST_PATH"
  elif [ "$TYPE" = "update" ]; then
    sha1sum "${PERMISSION_FILE}" >"${PERMITTED_RESOURCES_DIR}/${ENV_NAME}/${RESOURCES_FILE}"

    echo "rm -rf ${DST_PATH}"
    rm -rf "${DST_PATH}"
  fi

  while IFS='' read -r line || [ -n "$line" ]; do
    if [ "$line" != "" ]; then
      # ignore comments
      if [[ $line == "#"* ]]; then continue; fi
      local normalizedResource="$(echo "${line}" | tr -d '\r' | tr -d '\n')"
      # if normalizedResource (Scanner/Alt) starts with SUB_DIR (Scanner) -> /Alt
      if [ -n "$SUB_DIR" ] && [[ $normalizedResource == ${SUB_DIR}* ]]; then
        normalizedResource="${normalizedResource#${SUB_DIR}*}"
      fi
      link_permitted_resource "${START_PATH}" "${DST_PATH}" "$normalizedResource"
    fi
  done <"$PERMISSION_FILE"
}

# overwrite log directive (default is configuration from nginx.conf)
function handle_log() {
  local TEMP_FILE="${1}"
  local LOG_ACCESS="$(var_exp "${2}")"
  local LOG_ERROR="$(var_exp "${3}")"

  if [ "$LOG_ACCESS" != "nil" ]; then
    local LOG="access_log ${LOG_ACCESS%;}; "
  fi

  if [ "$LOG_ERROR" != "nil" ]; then
    local LOG="${LOG}error_log ${LOG_ERROR%;};"
  fi

  if [ -n "$LOG" ]; then
    SED_PATTERN="s|#LOG|${LOG%}|;"

    echo "handle_log -> sed -i '${SED_PATTERN}' ${TEMP_FILE}"
    sed -i "${SED_PATTERN}" "${TEMP_FILE}"
  else
    echo "handle_log -> use log directive from base"
  fi
}

function handle_basic_auth() {
  # PROXY_${COUNT}_HTTP_AUTH or ${BASE_VAR}_${TYPE}_AUTH
  local AUTH="$(var_exp "${1}")"
  # proxy_${PROXY_NAME} or ${TYPE_LC}_${RESOURCE_NAME}
  local HTPASSWD_FILE_EXT="${2}"
  # /tmp/new_proxy_${PROXY_NAME}
  local TEMP_FILE="${3}"

  if [ "${AUTH}" != "nil" ]; then
    local AUTH_USER="$(cut -d ':' -f 1 <<<"${AUTH}")"
    local AUTH_PASS="$(cut -d ':' -f 2- <<<"${AUTH}")"
    echo "handle_basic_auth: ${AUTH_USER} / obfuscated"
    echo "printf \"${AUTH_USER}:\$(openssl passwd -apr1 obfuscated)\" > /etc/nginx/htpasswd_${HTPASSWD_FILE_EXT}"
    printf '%s:%s\n' "${AUTH_USER}" "$(openssl passwd -apr1 "${AUTH_PASS}")" >"/etc/nginx/htpasswd_${HTPASSWD_FILE_EXT}"
    SED_HTPASSWD="s|#auth_basic|auth_basic|;"

    sed -i "${SED_HTPASSWD}" "${TEMP_FILE}"
  fi
}

function create_nginx_location() {
  # resource base -> LOCAL_1 OR SMB_2
  local BASE_VAR="${1}"
  # HTTP or DAV
  local TYPE="${2}"
  local TYPE_LC="${2,,}"
  local CACHE_ACTIVE=${3}
  # 0 (true) or 1 (false; no restriction)
  local RESOURCE_RESTRICTION=${4}

  local RESOURCE_NAME="$(var_exp "${BASE_VAR}_NAME")"
  local TEMPLATE_TYPE=${TYPE_LC}
  if [ "${CACHE_ACTIVE}" = "false" ]; then
    TEMPLATE_TYPE="${TYPE_LC}-no-cache"
  else
    echo "$@" >> /tmp/nginx_proxy_cache_active.check
  fi
  echo "location $TYPE_LC: $RESOURCE_NAME | CACHE: ${CACHE_ACTIVE}"

  local TEMPLATE="nginx-config/location-${TEMPLATE_TYPE}.template"
  local TEMP_FILE="${NGINX_CONF}/location_${TYPE_LC}_${RESOURCE_NAME}.conf"

  local IP_RESTRICTION=$(var_exp "${BASE_VAR}_${TYPE}_IP_RESTRICTION" "allow all")
  if [[ ${IP_RESTRICTION,,} != *"satisfy"* ]]; then
    IP_RESTRICTION="satisfy all; $IP_RESTRICTION"
  fi
  local SED_PATTERN="s|__RESOURCE_NAME__|${RESOURCE_NAME%/}|; s|#IP_RESTRICTION|${IP_RESTRICTION%;};|;"
  if [ "${TYPE_LC}" = "dav" ]; then
    SED_PATTERN="${SED_PATTERN} s|__WEBDAV__|${WEBDAV}|;"
    local DAV_METHODS="$(var_exp "${BASE_VAR}_DAV_METHODS")"

    if [ "${DAV_METHODS}" = "nil" ] && [ "$RESOURCE_RESTRICTION" -eq 1 ]; then
      DAV_METHODS="PUT DELETE MKCOL COPY MOVE"
      echo "dav_methods not defined; activate ${DAV_METHODS}"
    fi

    if [ "$RESOURCE_RESTRICTION" -eq 0 ]; then
      DAV_METHODS="DELETE"
      echo "RESOURCE_RESTRICTION detected -> restrict DAV_METHODS [${DAV_METHODS}]"
    fi
    DAV_METHODS_PATTERN="dav_methods ${DAV_METHODS^^};"
    echo "${DAV_METHODS_PATTERN}"
    SED_PATTERN="${SED_PATTERN} s|#DAV_METHODS|${DAV_METHODS_PATTERN}|;"
  fi

  echo "sed '${SED_PATTERN}' ${TEMPLATE} > ${TEMP_FILE}"
  sed "${SED_PATTERN}" "${TEMPLATE}" >"${TEMP_FILE}"

  handle_log "${TEMP_FILE}" "${BASE_VAR}_${TYPE}_LOG_ACCESS" "${BASE_VAR}_${TYPE}_LOG_ERROR"
  handle_basic_auth "${BASE_VAR}_${TYPE}_AUTH" "${TYPE_LC}_${RESOURCE_NAME}" "${TEMP_FILE}"

  # remove comments
  sed -i "/#/d" "${TEMP_FILE}"
}

function initial_create_symlinks_for_resources() {
  local RESOURCE_NAME="$1"
  # NFS_${COUNT}
  local BASE="$2"
  # ${NFS_MOUNT}
  local MOUNT="$3"
  local HTTP_ACTIVE="$4"
  local DAV_ACTIVE="$5"
  local CACHE_ACTIVE="$6"

  create_symlinks_for_resources "${MOUNT}" "${RESOURCE_NAME}" "${BASE}" "${DAV_ACTIVE}" "${HTTP_ACTIVE}"
  local RESOURCE_RESTRICTION="$?"

  if [ "${HTTP_ACTIVE}" = "true" ]; then create_nginx_location "${BASE}" "HTTP" "${CACHE_ACTIVE}" "$RESOURCE_RESTRICTION"; fi
  if [ "${DAV_ACTIVE}" = "true" ]; then create_nginx_location "${BASE}" "DAV" "false" "$RESOURCE_RESTRICTION"; fi
}

function clone_git_repo() {
  local GIT_REPO_PATH="${1}"
  local REPO_URL="${2}"
  local OBF_REPO_URL="${3}"
  local RESOURCE_NAME="${4}"
  local SHALLOW_CLONE="${5}"
  local REPO_BRANCH="${6}"
  local SEPARATE_GIT_DIR="${7}"

  echo mkdir -p "${GIT_REPO_PATH}"
  mkdir -p "${GIT_REPO_PATH}"

  local GIT_CLONE="clone"
  if [ "${SHALLOW_CLONE}" = "true" ]; then GIT_CLONE="clone --depth=1 --branch=${REPO_BRANCH}"; fi
  if [ "${SEPARATE_GIT_DIR}" = "true" ]; then GIT_CLONE="$GIT_CLONE --separate-git-dir=${GIT_REPO_PATH}.git"; fi
  echo git -C "${GIT_REPO_PATH}" "${GIT_CLONE}" "${OBF_REPO_URL}"
  # shellcheck disable=SC2086
  if ! git -C "${GIT_REPO_PATH}" ${GIT_CLONE} "${REPO_URL}"; then
    echo "cloning repo failed"
    return 1
  fi

  echo "$(date +'%T'): git repo cloned: ${RESOURCE_NAME}"
}

function clone_git_repo_safe() {
  local GIT_REPO_PATH="${1}"
  local REPO_URL="${2}"
  local OBF_REPO_URL="${3}"
  local RESOURCE_NAME="${4}"
  local SHALLOW_CLONE="${5}"
  local REPO_BRANCH="${6}"

  local PATH_SAFE="${GIT_REPO_PATH}_safe"
  rm -rf "${PATH_SAFE}"
  mkdir -p "${PATH_SAFE}"

  local GIT_CLONE="clone"
  if [ "${SHALLOW_CLONE}" = "true" ]; then GIT_CLONE="clone --depth=1 --branch=${REPO_BRANCH}"; fi

  echo git -C "${PATH_SAFE}" "${GIT_CLONE}" "${OBF_REPO_URL}"
  # shellcheck disable=SC2086
  if git -C "${PATH_SAFE}" ${GIT_CLONE} "${REPO_URL}"; then
    echo "cloning repo succeeded"
    rm -f "${GIT_REPO_PATH}.error"
    echo rm -rf "${GIT_REPO_PATH}"
    if ! rm -rf "${GIT_REPO_PATH}" 2>/dev/null; then
      echo "rm -rf ${GIT_REPO_PATH}: failed -> use rsync"
      echo rsync -a "${PATH_SAFE%/}/" "${GIT_REPO_PATH%/}/"
      rsync -a "${PATH_SAFE%/}/" "${GIT_REPO_PATH%/}/"
      echo rm -rf "${PATH_SAFE}"
      rm -rf "${PATH_SAFE}"
    else
      echo "mv ${PATH_SAFE} ${GIT_REPO_PATH}"
      mv "${PATH_SAFE}" "${GIT_REPO_PATH}"
    fi
  else
    echo "cloning repo failed"
    rm -rf "${PATH_SAFE}" "${GIT_REPO_PATH}"
    return 1
  fi

  echo "$(date +'%T'): git repo safe cloned: ${RESOURCE_NAME}"
}

# Function to calculate and return the next execution time as a string
get_next_execution_time() {
    local wait_value=${1%[smhd]}  # Remove the suffix (s, m, h, d)
    local wait_unit=${1: -1}      # Extract the last character (s, m, h, d)

    # Check if no suffix is provided
    if [[ $wait_unit =~ [0-9] ]]; then
        wait_unit="s"  # Default to seconds
        wait_value=$1   # Use the entire value as seconds
    fi

    # Calculate the next execution time using the system's time zone
    case $wait_unit in
        s)
            echo $(date -d "+$wait_value seconds" "+%X")  # Only time
            ;;
        m)
            echo $(date -d "+$wait_value minutes" "+%X")  # Only time
            ;;
        h)
            echo $(date -d "+$wait_value hours" "+%X")    # Only time
            ;;
        d)
            echo $(date -d "+$wait_value days" "+%x %X")  # Date and time
            ;;
        *)
            echo $(date -d "+$wait_value seconds" "+%X")  # Default to only time
            ;;
    esac
}

function periodic_jobs() {
  local WAIT="$(var_exp "PERIODIC_JOB_INTERVAL" "5m")"
  # assume minutes are meant if only digits are given
  if [[ ! $WAIT =~ [^[:digit:]] ]]; then WAIT="${WAIT}m"; fi
  local LOCK_FILE="/var/run/force-update.lock"
  while true; do
    NEXT_EXEC=$(get_next_execution_time "$WAIT")
    echo "$(date +'%T'): periodic_jobs (${RELEASE}): next execution -> $NEXT_EXEC (interval ${WAIT})"
    sleep "$WAIT"
    if [ -f "/var/run/sds.ready" ]; then
      UPDATE_OK=true
      handle_update_jobs_lock "${LOCK_FILE}" "no-trap"
      if ! connect_or_update_git_repos "update"; then
        UPDATE_OK=false
      fi

      if ! connect_or_update_docker "update"; then
        UPDATE_OK=false
      fi

      if [ ! "$UPDATE_OK" ]; then
        echo "$(date +'%T'): periodic_jobs (${RELEASE}): shutdown services"
        echo "sudo -E /scripts/shutdown-services.sh"
        sudo -E /scripts/shutdown-services.sh
        break
      fi

      periodic_job_update_permitted_resources
      rm -f "${LOCK_FILE}"
      echo
    else
      echo "$(date +'%T'): periodic_jobs (${RELEASE}): sds is not ready!!!"
    fi
  done
}

function handle_update_jobs_lock() {
  local LOCK_FILE="${1}"
  local TRAP="${2}"
  while [ -e "${LOCK_FILE}" ]; do
    echo "$(date +'%T'): ${LOCK_FILE} exists -> another force-update process is running"
    echo "----------------------------------"
    cat "${LOCK_FILE}"
    sleep 2
  done

  echo "force-update started: $(date)" >"${LOCK_FILE}"
  echo "----------------------------------" >>"${LOCK_FILE}"
  if [ "${TRAP}" = "handle-trap" ]; then
    # shellcheck disable=SC2064
    trap "echo \"remove ${LOCK_FILE}\" ; rm -f ${LOCK_FILE}" EXIT TERM QUIT
  fi
}

function parse_url() {
  local PROJECT_URL=$1
  # Extract the protocol (includes trailing "://").
  export PARSED_PROTO="$(echo "$PROJECT_URL" | sed -nr 's,^(.*://).*,\1,p')"

  # Remove the protocol from the URL.
  PARSED_URL="${PROJECT_URL/$PARSED_PROTO/}"

  # Extract the user (includes trailing "@").
  export PARSED_USER="$(echo "$PARSED_URL" | sed -nr 's,^(.*@).*,\1,p')"

  # Remove the user from the URL.
  PARSED_URL="${PARSED_URL/$PARSED_USER/}"

  # Extract the port (includes leading ":").
  export PARSED_PORT="$(echo "$PARSED_URL" | sed -nr 's,.*(:[0-9]+).*,\1,p')"

  # Remove the port from the URL.
  export PARSED_URL="${PARSED_URL/$PARSED_PORT/}"

  # Extract the path (includes leading "/" or ":").
  export PARSED_PATH="$(echo "$PARSED_URL" | sed -nr 's,[^/:]*([/:].*),\1,p')"

  # Remove the path from the URL.
  export PARSED_HOST="${PARSED_URL/$PARSED_PATH/}"
}

# set permission to access the socket
# first it check whether others have read/write access
# then it checks whether the group has read/write access and the given user belongs to it
# otherwise try to add the user to the group
# if group permission is not sufficient or adding the user to the group failed it set the permission of the socket
function socket_permission() {
  local socket=$1
  local user="www-data"
  if [ ! -S "$socket" ]; then
    echo "no unix-socket detected for: $socket"
    return 1
  fi

  local access_rights=$(stat -c '%a' "$socket")
  local r_group=$((${access_rights:1:1} + 0))
  local r_other=$((${access_rights:2:1} + 0))

  if [[ $r_other -ge 6 ]]; then
    echo "others have enough rights: $r_other"
    return 0
  fi

  # only if group rights sufficient
  if [[ $r_group -ge 6 ]]; then
    local user_groups=$(id -Gn "$user")

    # UNKNOWN when group is not existing
    local socket_group_name=$(stat -c '%G' "$socket")
    if [ "$socket_group_name" != "UNKNOWN" ]; then
      for user_group in $user_groups; do
        if [ "$user_group" = "$socket_group_name" ]; then
          echo "$user belongs to group '$socket_group_name' (permission: $r_group)"
          return 0
        fi
      done
    else
      echo "$socket belongs to a group that does not exist"
      local socket_group_id=$(stat -c '%g' "$socket")
      echo "create group g$socket_group_id -> groupadd -g $socket_group_id g$socket_group_id"
      # delete with gpasswd -d www-data 999
      groupadd -g "$socket_group_id" "g$socket_group_id"
      socket_group_name=$(stat -c '%G' "$socket")
    fi

    echo "add $user to $socket_group_name -> usermod -aG $socket_group_name $user"
    if usermod -aG "$socket_group_name" "$user"; then
      echo "$user belongs to group '$socket_group_name' (permission: $r_group)"
      return 0
    fi
  fi

  echo "set permission to $socket -> chmod o+rw $socket"
  if chmod o+rw "$socket"; then
    return 0
  fi
  return 1
}

function resource_version_path_available() {
    local version_file="$1"
    local resource_type="$2"
    local id_field="$3"

    if [ ! -e "$version_file" ] && [ ! -L "$version_file" ]; then
        return 0
    fi
    if [ ! -L "$version_file" ] && [ -f "$version_file" ] &&
        jq -e --arg type "$resource_type" --arg field "$id_field" \
            '.type == $type and (.[$field] | type == "string")' "$version_file" >/dev/null 2>&1; then
        return 0
    fi
    echo "ERR: $version_file already exists and is not resource version metadata" >&2
    return 1
}

function publish_resource_version() {
    local version_file="$1"
    local version_json="$2"
    local tmp_file

    if cmp -s "$version_file" - <<< "$version_json"; then
        return 0
    fi
    tmp_file=$(mktemp "${version_file}.tmp.XXXXXXXX") || return 1
    if printf '%s\n' "$version_json" > "$tmp_file" &&
        chmod 0644 "$tmp_file" && mv -fT -- "$tmp_file" "$version_file"; then
        return 0
    fi
    rm -f -- "$tmp_file"
    return 1
}

function publish_git_resource_version() {
    local mount="$1"
    local version_file="${mount%/}/version.json"
    local commit_id="$2"
    local commit_log="$3"
    local committed_at version_json

    if git -C "$mount" ls-files --error-unmatch -- version.json >/dev/null 2>&1; then
        echo "ERR: $version_file is tracked by Git and will be kept as source content" >&2
        return 1
    fi
    resource_version_path_available "$version_file" git commit_id || return 1
    if jq -e --arg id "$commit_id" --arg log "$commit_log" \
        '.commit_id == $id and .last_commit_log == $log' "$version_file" >/dev/null 2>&1; then
        return 0
    fi
    committed_at=$(git -C "$mount" log -1 --format=%cI "$commit_id") || return 1
    version_json=$(jq -n --arg id "$commit_id" --arg log "$commit_log" --arg date "$committed_at" \
        '{type: "git", commit_id: $id, last_commit_log: $log, committed_at: $date}') || return 1
    publish_resource_version "$version_file" "$version_json"
}

function sync_files_from_docker_container() (
    local replace_content="$1"
    local COUNT="$2"
    local DOCKER_MOUNT="${3%/}"
    local RESOURCE_NAME="$4"
    local image_id="$5"
    local version_json="$6"
    local version_subdir="$7"
    local SRC_DIRS="$(var_exp "DOCKER_${COUNT}_SRC_DIRS" "./")"
    local EXCLUDES="$(var_exp "DOCKER_${COUNT}_EXCL")"

    local tmp_dir
    tmp_dir=$(mktemp -d -t docker-copy-XXXXXXXXXXXX) || return 1
    trap 'rm -rf -- "$tmp_dir"' EXIT
    mkdir "$tmp_dir/content" || return 1

    local source="$tmp_dir/content"
    doclig -action copy -image "$image_id" -srcPaths="$SRC_DIRS" -dst="$source" > /dev/null || return 1

    if [ -L "$source/version.json" ] || [ -e "$source/version.json" ]; then
        echo "ERR: $RESOURCE_NAME contains a reserved version.json in the image" >&2
        return 1
    fi
    resource_version_path_available "$DOCKER_MOUNT/version.json" docker image_id || return 1

    local -a filters=(--exclude=/version.json)
    if [ -n "$version_subdir" ] && [ -d "$source/$version_subdir" ] && [ ! -L "$source/$version_subdir" ]; then
        if [ -L "$source/$version_subdir/version.json" ] || [ -e "$source/$version_subdir/version.json" ]; then
            echo "ERR: $RESOURCE_NAME contains a reserved $version_subdir/version.json in the image" >&2
            return 1
        fi
        if [ -L "$DOCKER_MOUNT/$version_subdir" ]; then
            echo "ERR: $DOCKER_MOUNT/$version_subdir is a symbolic link" >&2
            return 1
        fi
        resource_version_path_available "$DOCKER_MOUNT/$version_subdir/version.json" docker image_id || return 1
        filters+=("--exclude=/$version_subdir/version.json")
    else
        version_subdir=""
    fi

    if [ "$EXCLUDES" != "nil" ]; then
        local excl
        for excl in ${EXCLUDES//,/ }; do
            filters+=("--exclude=$excl")
        done
    fi
    if [ "$replace_content" = "true" ]; then
        filters+=(--ignore-times)
    else
        filters+=(--update)
    fi

    local original_timestamp
    original_timestamp=$(stat -c "%Y" "$DOCKER_MOUNT") || return 1
    touch -d "@$original_timestamp" "$source" || return 1
    rsync_with_logging "$RESOURCE_NAME" "$source/" "$DOCKER_MOUNT" "${filters[@]}" || return 1

    if [ -n "$version_subdir" ] && [ -d "$DOCKER_MOUNT/$version_subdir" ]; then
        publish_resource_version "$DOCKER_MOUNT/$version_subdir/version.json" "$version_json" || return 1
    fi
    publish_resource_version "$DOCKER_MOUNT/version.json" "$version_json"
)

rsync_with_logging() {
    local project_name=$1
    local source_dir=$2
    local target_dir=$3
    shift 3
    local output_file="/tmp/rsync_${project_name}.out"

    # Temporary file to store the current rsync output
    local temp_output
    temp_output=$(mktemp) || return 1

    # Run rsync command and save the output in the temporary file
    if ! rsync -rt --perms --links --delete --stats --human-readable "$@" "$source_dir" "$target_dir" > "$temp_output"; then
        cat "$temp_output"
        rm -f "$temp_output"
        return 1
    fi

    # Check if the output file exists
    if [[ ! -f "$output_file" ]]; then
        # File does not exist, print output to the console and save it to the file
        tee "$output_file" < "$temp_output"
    else
        # File exists, extract the relevant line from the old and new output
        local old_line new_line
        old_line=$(grep "^Number of files:" "$output_file")
        new_line=$(grep "^Number of files:" "$temp_output")

        if [[ "$old_line" != "$new_line" ]]; then
            # The line has changed, print output to the console and save it to the file
            tee "$output_file" < "$temp_output"
        else
            # The line has not changed, just save the output to the file
            cat "$temp_output" > "$output_file"
        fi
    fi

    # Remove the temporary file
    rm "$temp_output"
}
